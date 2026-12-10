# frozen_string_literal: true

# Provides application health check endpoints for container orchestration and monitoring.
#
# Endpoint design (from FAILURE_MODE_ANALYSIS.md):
#   GET /health/live  — liveness probe: is the process alive?
#                       Never checks dependencies — a Redis failure must NOT restart the container.
#   GET /health/ready — readiness probe: can the app handle traffic?
#                       Checks PostgreSQL, Redis, and Meilisearch.
#   GET /health/detailed — legacy alias kept for backwards compatibility.
#   GET /health       — static JSON handled inline in routes.rb (no DB hit).
#
# WARNING: Do NOT add dependency checks to /health/live.
# If Redis is down and the liveness probe fails, the orchestrator will restart
# the container, causing a reconnect storm that worsens the incident.
class HealthController < ActionController::API
  skip_before_action :verify_authenticity_token, raise: false

  # GET /health/live
  #
  # Liveness probe — answers: "is the process alive and able to serve requests?"
  # Must return 200 as long as Puma is running, regardless of dependency state.
  # Used by Coolify/Kubernetes restart policy.
  #
  # @return [JSON] 200 always while process is alive
  def live
    render json: {
      status: 'ok',
      timestamp: Time.current.iso8601,
      service: 'ProStaff API'
    }, status: :ok
  end

  # GET /health/ready
  #
  # Readiness probe — answers: "should traffic be routed to this instance?"
  # Checks all critical dependencies. Returns 503 if any dependency is unavailable
  # so the load balancer can remove the instance from the pool.
  #
  # @return [JSON] 200 when all dependencies are healthy, 503 when degraded
  def ready
    checks = {
      database: check_database,
      redis: check_redis,
      meilisearch: check_meilisearch,
      events_service: check_events_service,
      scraper_api: check_scraper_api,
      riot_gateway: check_riot_gateway,
      propay: check_propay
    }

    # 'disabled' means the service is not configured (expected in some environments).
    # Only 'error' status means the service is configured but unreachable.
    all_healthy = checks.values.all? { |c| %w[ok disabled].include?(c[:status]) }
    http_status = all_healthy ? :ok : :service_unavailable

    response_body = {
      status: all_healthy ? 'ok' : 'degraded',
      timestamp: Time.current.iso8601,
      service: 'ProStaff API'
    }
    response_body[:checks] = checks unless Rails.env.production?

    render json: response_body, status: http_status
  end

  # GET /health/detailed
  #
  # Legacy endpoint — kept for backwards compatibility with existing monitoring.
  # Delegates to #ready for full dependency check.
  #
  # @return [JSON] same format as #ready
  def show
    ready
  end

  private

  def parse_health_body(body_str)
    JSON.parse(body_str, symbolize_names: true)
  rescue JSON::ParserError
    {}
  end

  # Executes a minimal query against PostgreSQL to confirm the connection is alive.
  #
  # @return [Hash] { status: 'ok'|'error', message: String }
  def check_database
    ActiveRecord::Base.connection.execute('SELECT 1')
    { status: 'ok' }
  rescue StandardError => e
    Rails.logger.error "[HealthCheck] Database check failed: #{e.message}"
    { status: 'error', message: e.message }
  end

  # PINGs Redis to confirm the connection is alive.
  # Uses a dedicated short-lived connection to avoid polluting connection pools.
  #
  # @return [Hash] { status: 'ok'|'disabled'|'error', message: String }
  def check_redis
    redis_url = ENV['REDIS_URL']

    return { status: 'disabled', message: 'REDIS_URL not configured' } unless redis_url.present?

    client = RedisClient.new(url: redis_url, timeout: 2.0)
    client.call('PING')
    client.close
    { status: 'ok' }
  rescue StandardError => e
    Rails.logger.error "[HealthCheck] Redis check failed: #{e.message}"
    { status: 'error', message: e.message }
  end

  # Pings the prostaff-events Phoenix service GET /health endpoint.
  # Non-critical: events service being down does not break Rails (Redis is the transport).
  # Reports as disabled if PHOENIX_EVENTS_ENABLED is not set to 'true'.
  #
  # @return [Hash] { status: 'ok'|'disabled'|'error', message: String }
  def check_events_service
    return { status: 'disabled', message: 'prostaff-events not enabled' } unless ENV['PHOENIX_EVENTS_ENABLED'] == 'true'

    events_url = ENV['PHOENIX_EVENTS_URL'].presence || 'http://localhost:4000'

    conn = Faraday.new { |f| f.options.timeout = 2 }
    response = conn.get("#{events_url}/health") { |req| req.headers['X-Forwarded-Proto'] = 'https' }

    if response.success?
      body = parse_health_body(response.body)
      { status: 'ok' }.merge(body.slice(:service, :vsn))
    else
      { status: 'error', message: "HTTP #{response.status}" }
    end
  rescue StandardError => e
    Rails.logger.warn "[HealthCheck] prostaff-events check failed: #{e.message}"
    { status: 'error', message: e.message }
  end

  # Calls Meilisearch /health to confirm the search service is reachable.
  # Non-critical: if Meilisearch is disabled (no URL), reports as disabled rather than error.
  #
  # @return [Hash] { status: 'ok'|'disabled'|'error', message: String }
  def check_meilisearch
    return { status: 'disabled', message: 'MEILISEARCH_URL not configured' } unless ENV['MEILISEARCH_URL'].present?

    client = defined?(MEILISEARCH_CLIENT) ? MEILISEARCH_CLIENT : nil
    return { status: 'disabled', message: 'Meilisearch client not initialized' } unless client

    client.health
    { status: 'ok' }
  rescue StandardError => e
    Rails.logger.error "[HealthCheck] Meilisearch check failed: #{e.message}"
    { status: 'error', message: e.message }
  end

  # Calls the ProStaff Scraper FastAPI GET /health endpoint.
  #
  # @return [Hash] { status: 'ok'|'disabled'|'error', ... }
  def check_scraper_api
    url = ENV['SCRAPER_API_URL'].presence
    return { status: 'disabled', message: 'SCRAPER_API_URL not configured' } unless url

    conn = Faraday.new { |f| f.options.timeout = 2 }
    response = conn.get("#{url}/health")

    if response.success?
      body = parse_health_body(response.body)
      { status: 'ok' }.merge(body.slice(:service, :elasticsearch))
    else
      { status: 'error', message: "HTTP #{response.status}" }
    end
  rescue StandardError => e
    Rails.logger.warn "[HealthCheck] scraper_api check failed: #{e.message}"
    { status: 'error', message: e.message }
  end

  # Calls the Riot Gateway GET /health endpoint.
  #
  # @return [Hash] { status: 'ok'|'disabled'|'error', ... }
  def check_riot_gateway
    url = ENV['RIOT_GATEWAY_URL'].presence
    return { status: 'disabled', message: 'RIOT_GATEWAY_URL not configured' } unless url

    conn = Faraday.new { |f| f.options.timeout = 2 }
    response = conn.get("#{url}/health")

    if response.success?
      body = parse_health_body(response.body)
      { status: 'ok' }.merge(body.slice(:version, :redis, :circuit_breakers))
    else
      { status: 'error', message: "HTTP #{response.status}" }
    end
  rescue StandardError => e
    Rails.logger.warn "[HealthCheck] riot_gateway check failed: #{e.message}"
    { status: 'error', message: e.message }
  end

  # Calls the ProPay service GET /health endpoint.
  #
  # @return [Hash] { status: 'ok'|'disabled'|'error', ... }
  def check_propay
    url = ENV['PROPAY_URL'].presence
    return { status: 'disabled', message: 'PROPAY_URL not configured' } unless url

    conn = Faraday.new { |f| f.options.timeout = 2 }
    response = conn.get("#{url}/health")

    if response.success?
      body = parse_health_body(response.body)
      { status: 'ok' }.merge(body.slice(:version))
    else
      { status: 'error', message: "HTTP #{response.status}" }
    end
  rescue StandardError => e
    Rails.logger.warn "[HealthCheck] propay check failed: #{e.message}"
    { status: 'error', message: e.message }
  end
end
