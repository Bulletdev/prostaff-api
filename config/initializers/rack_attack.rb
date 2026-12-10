# frozen_string_literal: true

# Use the IP resolved by ActionDispatch::RemoteIp (which runs earlier in the stack
# and honors config.action_dispatch.trusted_proxies). This prevents X-Forwarded-For
# spoofing: attackers cannot bypass throttles by rotating the X-Forwarded-For header.
module Rack
  class Attack
    class Request < ::Rack::Request
      def remote_ip
        @remote_ip ||= env['action_dispatch.remote_ip']&.to_s || ip
      end
    end
    # Disable entirely in test - specs use Rack::Test which sends no User-Agent
    # and IP is 127.0.0.1 but the safelist proc order doesn't guarantee it runs first.
    Rack::Attack.enabled = false if Rails.env.test?

    # Enable caching for Rack::Attack
    # Development: MemoryStore (simples e rapido)
    # Production: Redis DB 0 (persistente, compartilhado entre replicas)
    # Falls back to MemoryStore if Redis is unavailable
    Rack::Attack.cache.store = begin
      if Rails.env.production? && ENV['REDIS_URL'].present?
        ActiveSupport::Cache::RedisCacheStore.new(
          url: ENV['REDIS_URL'],
          reconnect_attempts: 3,
          error_handler: lambda { |_method:, _returning:, exception:|
            Rails.logger.warn "Rack::Attack Redis error: #{exception.message}"
          },
          namespace: 'rack_attack'
        )
      else
        ActiveSupport::Cache::MemoryStore.new
      end
    rescue StandardError => e
      Rails.logger.warn(
        "Rack::Attack Redis fallback to MemoryStore: #{e.message}"
      )
      ActiveSupport::Cache::MemoryStore.new
    end

    # Allow health check endpoints (Docker healthchecks, monitoring, load balancers)
    HEALTH_PATHS = %w[/health /health/live /health/ready /health/detailed /up /api/health].freeze

    safelist('allow health checks') do |req|
      HEALTH_PATHS.any? { |p| req.path == p }
    end

    # Allow SEO-friendly endpoints (sitemap, robots.txt)
    safelist('allow seo endpoints') do |req|
      ['/sitemap.xml', '/robots.txt'].include?(req.path)
    end

    # Allow localhost and Docker bridge in development and test environments
    # Docker uses 172.16.0.0/12 range for bridge networks (172.16–172.31)
    safelist('allow from localhost') do |req|
      next false unless Rails.env.development? || Rails.env.test?

      ip = req.ip.to_s
      ip == '127.0.0.1' || ip == '::1' ||
        (ip.start_with?('172.') && ip.split('.')[1].to_i >= 16 && ip.split('.')[1].to_i <= 31)
    end

    # Block known malicious bots and scrapers
    MALICIOUS_BOTS = %w[
      AhrefsBot SemrushBot MJ12bot DotBot rogerBot SiteExplorer OpenLinkProfiler
      SEOkicks Lipperhey Exabot BLEXBot MegaIndex.ru Cliqzbot PetalBot AspiegelBot
      ZoominfoBot DataForSeoBot Bytespider GPTBot ChatGPT-User CCBot anthropic-ai
      Claude-Web cohere-ai PerplexityBot EmailCollector EmailSiphon EmailWolf HTTrack
      WebCopier Teleport TeleportPro WebReaper WebStripper WebZip BackDoorBot
    ].push('Screaming Frog SEO Spider').freeze

    blocklist('block malicious bots') do |req|
      user_agent = req.user_agent.to_s.downcase
      MALICIOUS_BOTS.any? { |bot| user_agent.include?(bot.downcase) }
    end

    # Block suspicious requests (no user agent)
    # Allow OPTIONS requests (CORS preflight) and health probes even without user agent
    blocklist('block requests without user agent') do |req|
      req.user_agent.blank? &&
        HEALTH_PATHS.none? { |p| req.path == p } &&
        req.request_method != 'OPTIONS'
    end

    # Block requests with suspicious patterns
    blocklist('block sql injection attempts') do |req|
      req.params.any? { |_k, v| v.to_s =~ /(\bunion\b|\bselect\b|\bfrom\b|\bwhere\b)/i }
    end

    # Throttle all requests by IP
    throttle('req/ip', limit: ENV.fetch('RACK_ATTACK_LIMIT', 300).to_i,
                       period: ENV.fetch('RACK_ATTACK_PERIOD', 300).to_i) do |req|
      req.remote_ip
    end

    # Throttle login attempts by IP
    throttle('logins/ip', limit: 5, period: 20.seconds) do |req|
      req.remote_ip if req.path == '/api/v1/auth/login' && req.post?
    end

    # Account lockout: block login for a specific email after 10 failed attempts in 15 minutes.
    # Fail2Ban counts only requests where the block returns truthy (failed logins),
    # and bans the discriminator (email) once maxretry is exceeded.
    # The response status is not available in Rack::Attack (runs before the app),
    # so we throttle all login attempts per email as a proxy - legitimate users
    # won't hit 10 attempts in 15 minutes.
    throttle('logins/email', limit: 10, period: 15.minutes) do |req|
      if req.path == '/api/v1/auth/login' && req.post?
        req.params['email']&.downcase&.strip.presence
      end
    end

    # Stricter throttle on admin endpoints (sensitive cross-tenant operations)
    throttle('admin/ip', limit: 30, period: 1.minute) do |req|
      req.remote_ip if req.path.start_with?('/api/v1/admin')
    end

    # Stricter throttle on scouting endpoints
    throttle('scouting/ip', limit: 60, period: 1.minute) do |req|
      req.remote_ip if req.path.start_with?('/api/v1/scouting')
    end

    # Throttle registration — 10/hour per IP to allow shared NAT (office, household)
    throttle('register/ip', limit: 10, period: 1.hour) do |req|
      req.remote_ip if req.path == '/api/v1/auth/register' && req.post?
    end

    # Throttle player self-registration (ArenaBR) — 5/hour per IP
    throttle('player-register/ip', limit: 5, period: 1.hour) do |req|
      req.remote_ip if req.path == '/api/v1/auth/player-register' && req.post?
    end

    # Throttle player login — mesma política que login de staff
    throttle('player-logins/ip', limit: 5, period: 20.seconds) do |req|
      req.remote_ip if req.path == '/api/v1/auth/player-login' && req.post?
    end

    # Throttle password reset requests
    throttle('password_reset/ip', limit: 5, period: 1.hour) do |req|
      req.remote_ip if req.path == '/api/v1/auth/forgot-password' && req.post?
    end

    # Throttle public lobby endpoint — unauthenticated, runs heavy joins
    throttle('lobby/ip', limit: 60, period: 1.minute) do |req|
      req.remote_ip if req.path == '/api/v1/scrims/lobby' && req.get?
    end

    # Throttle API requests per authenticated user
    throttle('req/authenticated_user', limit: 1000, period: 1.hour) do |req|
      req.env['rack.jwt.payload']['user_id'] if req.env['rack.jwt.payload']
    end

    # Add Retry-After header to throttled responses so clients can self-throttle
    Rack::Attack.throttled_responder = lambda do |req|
      match_data  = req.env['rack.attack.match_data']
      period      = match_data[:period].to_i
      epoch_time  = match_data[:epoch_time].to_i
      retry_after = period - (epoch_time % period)

      headers = {
        'Content-Type' => 'application/json',
        'Retry-After' => retry_after.to_s
      }
      body = { error: { code: 'RATE_LIMITED', message: 'Too many requests. Please retry later.' } }.to_json
      [429, headers, [body]]
    end

    # Log blocked and throttled requests
    ActiveSupport::Notifications.subscribe('rack.attack') do |_name, _start, _finish, _request_id, payload|
      req = payload[:request]

      # Only log if request was actually blocked or throttled
      if %i[throttle blocklist].include?(req.env['rack.attack.match_type'])
        discriminator = req.env['rack.attack.matched']
        match_type = req.env['rack.attack.match_type'].to_s.capitalize
        Rails.logger.warn(
          "[Rack::Attack] #{match_type} #{discriminator}: " \
          "#{req.env['REQUEST_METHOD']} #{req.url} from #{req.remote_ip}"
        )
      end
    end
  end
end
