# frozen_string_literal: true

# When the current sign-in started: the last sign-in on record, else when the
# token was issued. "Later" means "at the next sign-in" (E120).
module SignInTime
  private

  def signed_in_at
    return current_user.last_sign_in_at if current_user.last_sign_in_at

    iat = JsonWebToken.decode(request.headers['Authorization'].to_s.split(' ').last)&.dig(:iat)
    iat && Time.zone.at(iat.to_i)
  end
end
