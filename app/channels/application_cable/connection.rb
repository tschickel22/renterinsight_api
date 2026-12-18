# frozen_string_literal: true

module ApplicationCable
  # Live updates (pop-ups, import progress) open with the same sign-in token
  # the API takes. A browser can't set headers on a WebSocket except the list of
  # subprotocols, so the token rides there as "dt-auth.<token>". It used to be
  # ?token= in the address, which put working sign-in tokens in Render's request
  # log (2026-12-18). Until 2026-10-16 this trusted a user_id the
  # browser sent, and with none fell back to the first user in the database,
  # so anyone could listen to anyone's pop-ups.
  class Connection < ActionCable::Connection::Base
    identified_by :current_user

    AUTH_PROTOCOL_PREFIX = 'dt-auth.'

    def connect
      self.current_user = find_verified_user
    end

    private

    def find_verified_user
      token = header_token || request.params[:token].presence
      decoded = token && JsonWebToken.decode(token)
      user = decoded && User.find_by(id: decoded[:user_id])
      user && !user.deactivated? ? user : reject_unauthorized_connection
    end

    # ?token= above stays only for tabs opened before the change. Remove it once
    # they have reloaded.
    def header_token
      request.headers['Sec-WebSocket-Protocol'].to_s.split(',').map(&:strip)
             .find { |p| p.start_with?(AUTH_PROTOCOL_PREFIX) }
             &.delete_prefix(AUTH_PROTOCOL_PREFIX).presence
    end
  end
end
