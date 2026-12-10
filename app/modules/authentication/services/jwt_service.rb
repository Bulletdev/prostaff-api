# frozen_string_literal: true

# JWT Service
# Handles JSON Web Token generation and validation
#
# Dependencies:
# - Requires TokenBlacklist model with methods: blacklisted?(jti), add_to_blacklist(jti, expires_at)
# - Requires User model with attributes: id, organization_id, role, email
class JwtService
  # jwt >= 3.2.0 rejects nil/empty HMAC keys (CVE-2026-45363).
  # Raise at boot time so a missing env var is caught immediately, not at first request.
  SECRET_KEY = ENV.fetch('JWT_SECRET_KEY') { Rails.application.secret_key_base }.tap do |key|
    raise 'JWT_SECRET_KEY / secret_key_base must not be blank' if key.blank?
  end
  EXPIRATION_HOURS = ENV.fetch('JWT_EXPIRATION_HOURS', 24).to_i
  REFRESH_EXPIRATION_DAYS = ENV.fetch('JWT_REFRESH_EXPIRATION_DAYS', 7).to_i

  # Custom error classes for granular error handling
  class AuthenticationError < StandardError; end
  class TokenExpiredError < AuthenticationError; end
  class TokenRevokedError < AuthenticationError; end
  class TokenInvalidError < AuthenticationError; end
  class UserNotFoundError < AuthenticationError; end

  class << self
    # Encodes a payload into a JWT token
    # @param payload [Hash] The payload to encode
    # @param custom_expiration [Integer] Optional custom expiration time in seconds from now
    # @return [String] The encoded JWT token
    def encode(payload, custom_expiration: nil)
      payload[:jti] ||= SecureRandom.uuid
      payload[:exp] = custom_expiration || EXPIRATION_HOURS.hours.from_now.to_i
      payload[:iat] = Time.current.to_i

      JWT.encode(payload, SECRET_KEY, 'HS256')
    end

    # Decodes and validates a JWT token
    # @param token [String] The JWT token to decode
    # @return [HashWithIndifferentAccess] The decoded payload
    # @raise [TokenInvalidError, TokenExpiredError, TokenRevokedError]
    def decode(token)
      decoded = JWT.decode(token, SECRET_KEY, true, { algorithm: 'HS256' })
      payload = HashWithIndifferentAccess.new(decoded[0])

      if payload[:jti].present? && TokenBlacklist.blacklisted?(payload[:jti])
        raise TokenRevokedError, 'Token has been revoked'
      end

      payload
    rescue JWT::ExpiredSignature
      raise TokenExpiredError, 'Token has expired'
    rescue JWT::DecodeError => e
      raise TokenInvalidError, "Invalid token: #{e.message}"
    end

    # Generates both access and refresh tokens for a player (individual access)
    #
    # The refresh token JTI is pre-generated and embedded in the access token as
    # +linked_refresh_jti+, allowing the logout endpoint to invalidate both tokens
    # using only the access token from the Authorization header.
    #
    # @param player [Player] The player to generate tokens for
    # @return [Hash] Contains access_token, refresh_token, expires_in, and token_type
    def generate_player_tokens(player)
      refresh_jti = SecureRandom.uuid

      access_payload = {
        entity_type: 'player',
        player_id: player.id,
        organization_id: player.organization_id,
        type: 'access',
        linked_refresh_jti: refresh_jti
      }

      refresh_payload = {
        entity_type: 'player',
        player_id: player.id,
        organization_id: player.organization_id,
        type: 'refresh',
        jti: refresh_jti
      }

      {
        access_token: encode(access_payload),
        refresh_token: encode(refresh_payload, custom_expiration: REFRESH_EXPIRATION_DAYS.days.from_now.to_i),
        expires_in: EXPIRATION_HOURS.hours.to_i,
        token_type: 'Bearer'
      }
    end

    # Generates both access and refresh tokens for a user
    #
    # The refresh token JTI is pre-generated and embedded in the access token as
    # +linked_refresh_jti+, allowing the logout endpoint to invalidate both tokens
    # using only the access token from the Authorization header.
    #
    # @param user [User] The user to generate tokens for
    # @return [Hash] Contains access_token, refresh_token, expires_in, and token_type
    def generate_tokens(user)
      refresh_jti = SecureRandom.uuid

      access_payload = {
        user_id: user.id,
        organization_id: user.organization_id,
        role: user.role,
        email: user.email,
        type: 'access',
        linked_refresh_jti: refresh_jti
      }

      refresh_payload = {
        user_id: user.id,
        organization_id: user.organization_id,
        type: 'refresh',
        jti: refresh_jti
      }

      {
        access_token: encode(access_payload),
        refresh_token: encode(refresh_payload, custom_expiration: REFRESH_EXPIRATION_DAYS.days.from_now.to_i),
        expires_in: EXPIRATION_HOURS.hours.to_i,
        token_type: 'Bearer'
      }
    end

    # Decodes a JWT token without checking the blacklist
    #
    # Used exclusively by logout to read the +linked_refresh_jti+ from an access
    # token that has already been blacklisted in the same request. Calling the
    # regular +decode+ after blacklisting would raise +TokenRevokedError+.
    #
    # @param token [String] The JWT token to decode
    # @return [HashWithIndifferentAccess] The decoded payload
    # @raise [TokenInvalidError, TokenExpiredError]
    def decode_without_blacklist_check(token)
      decoded = JWT.decode(token, SECRET_KEY, true, { algorithm: 'HS256' })
      HashWithIndifferentAccess.new(decoded[0])
    rescue JWT::ExpiredSignature
      raise TokenExpiredError, 'Token has expired'
    rescue JWT::DecodeError => e
      raise TokenInvalidError, "Invalid token: #{e.message}"
    end

    # Refreshes the access token using a valid refresh token
    #
    # Uses a Redis SET NX claim (via TokenBlacklist.claim_for_rotation) before any
    # state mutation to prevent TOCTOU race conditions. Concurrent requests carrying
    # the same refresh token will be rejected after the first one successfully claims
    # the jti. The database blacklist (add_to_blacklist) is the durable record that
    # survives beyond the Redis TTL.
    #
    # The old access token (passed via Authorization header) is also blacklisted so
    # that a stolen token cannot survive past a legitimate refresh.
    #
    # Flow:
    #   1. JWT.decode (signature + expiry) - no blacklist DB check yet
    #   2. Redis SET NX claim on jti - atomic gate against concurrent replays
    #   3. type == 'refresh' assertion
    #   4. User lookup
    #   5. Persist DB blacklist entry for old refresh token
    #   6. Blacklist old access token (via linked_refresh_jti in its payload)
    #   7. Generate new token pair
    #
    # @param refresh_token [String] The refresh token
    # @param old_access_token [String, nil] The current access token to revoke
    # @return [Hash] New access and refresh tokens
    # @raise [TokenInvalidError, TokenExpiredError, TokenRevokedError, UserNotFoundError]
    def refresh_access_token(refresh_token, old_access_token: nil)
      raw = JWT.decode(refresh_token, SECRET_KEY, true, { algorithm: 'HS256' })
      payload = HashWithIndifferentAccess.new(raw[0])

      # Reject already-blacklisted tokens (DB check — covers post-TTL replays)
      if payload[:jti].present? && TokenBlacklist.blacklisted?(payload[:jti])
        raise TokenRevokedError, 'Refresh token has been revoked'
      end

      # Atomic Redis gate — first caller wins; concurrent replays are rejected here
      jti = payload[:jti]
      unless jti.present? && TokenBlacklist.claim_for_rotation(jti)
        raise TokenRevokedError, 'Refresh token already used'
      end

      raise TokenInvalidError, 'Invalid refresh token' unless payload[:type] == 'refresh'

      user = User.find(payload[:user_id])

      # Persist durable blacklist entry so the token is rejected after Redis TTL too
      blacklist_token(refresh_token, payload: payload)

      # Revoke old access token so a stolen token cannot outlive a refresh
      blacklist_token(old_access_token) if old_access_token.present?

      generate_tokens(user)
    rescue JWT::ExpiredSignature
      raise TokenExpiredError, 'Refresh token has expired'
    rescue JWT::DecodeError => e
      raise TokenInvalidError, "Invalid token: #{e.message}"
    rescue ActiveRecord::RecordNotFound
      raise UserNotFoundError, 'User not found'
    end

    # Extracts and returns the user from a valid token
    # @param token [String] The JWT token
    # @return [User] The user associated with the token
    # @raise [UserNotFoundError]
    def extract_user_from_token(token)
      payload = decode(token)
      User.find(payload[:user_id])
    rescue ActiveRecord::RecordNotFound
      raise UserNotFoundError, 'User not found'
    end

    # Adds a token to the blacklist
    # @param token [String] The JWT token to blacklist
    # @param payload [Hash] Optional pre-decoded payload to avoid re-decoding
    # @return [void]
    def blacklist_token(token, payload: nil)
      # Use provided payload or decode the token
      unless payload
        decoded = JWT.decode(token, SECRET_KEY, true, { algorithm: 'HS256' })
        payload = HashWithIndifferentAccess.new(decoded[0])
      end

      return unless payload[:jti].present?

      expires_at = Time.at(payload[:exp]) if payload[:exp]
      expires_at ||= EXPIRATION_HOURS.hours.from_now

      TokenBlacklist.add_to_blacklist(payload[:jti], expires_at)
    rescue JWT::DecodeError, JWT::ExpiredSignature => e
      # Log for debugging, but silently fail to not break the flow
      Rails.logger.warn("Failed to blacklist token: #{e.message}")
      nil
    end
  end
end
