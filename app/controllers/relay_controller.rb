# frozen_string_literal: true

# Handles external URL redirects via a relay endpoint.
# Restricted to allowed hosts to prevent open-redirect abuse.
class RelayController < ApplicationController
  ALLOWED_HOSTS = %w[
    prostaff.gg
    api.prostaff.gg
    app.prostaff.gg
    localhost
  ].freeze

  def redirect
    target = params[:to].to_s
    return head :bad_request if target.blank?

    uri = URI.parse(target)
    unless ALLOWED_HOSTS.any? { |h| uri.host&.end_with?(h) }
      return render json: { error: 'Redirect target not allowed' }, status: :forbidden
    end

    redirect_to( # nosemgrep: avoid-redirect, check-redirect-to
      uri.to_s, allow_other_host: true, status: :found
    )
  rescue URI::InvalidURIError
    head :bad_request
  end
end
