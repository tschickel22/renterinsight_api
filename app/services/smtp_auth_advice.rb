# Turns an SMTP login refusal into what the dealer should do about it.
#
# Microsoft 365 (including Microsoft 365 bought through GoDaddy, where the
# tenant admin cannot turn it back on) and Gmail no longer accept a password
# sign-in for sending. The server says so in codes nobody reads
# ("504 5.7.4 Unrecognized authentication type"), so dealers retried the same
# password and assumed we were broken. Both providers work through the
# Connect Microsoft 365 / Connect Google buttons, which need no password.
module SmtpAuthAdvice
  MICROSOFT_HOST = /(\A|\.)(office365|outlook)\.com\z/i
  GOOGLE_HOST    = /(\A|\.)(gmail|googlemail|google)\.com\z/i

  # Server replies that mean "password sign-in is switched off", as opposed
  # to "wrong password".
  MICROSOFT_DISABLED = /5\.7\.4|unrecognized authentication|basic authentication is disabled|smtpclientauthentication is disabled|security defaults/i
  GOOGLE_DISABLED    = /5\.7\.9|application-specific password|5\.7\.8/i

  module_function

  def microsoft_host?(host)
    host.to_s.strip.match?(MICROSOFT_HOST)
  end

  def google_host?(host)
    host.to_s.strip.match?(GOOGLE_HOST)
  end

  # The message to store and show for a Net::SMTPAuthenticationError.
  def message(host, server_reply)
    reply = server_reply.to_s.strip

    if microsoft_host?(host) && reply.match?(MICROSOFT_DISABLED)
      "Microsoft 365 does not allow this mailbox to send with a password " \
        "(this is normal for Microsoft 365, including accounts bought through GoDaddy). " \
        "Remove this connection and click Connect Microsoft 365 instead. No password is needed. " \
        "(Microsoft said: #{reply})"
    elsif google_host?(host) && reply.match?(GOOGLE_DISABLED)
      "Gmail does not allow sending with your regular password. " \
        "Remove this connection and click Connect Google instead. No password is needed. " \
        "(Google said: #{reply})"
    elsif microsoft_host?(host)
      "Microsoft refused the sign-in. Check the password, or click Connect Microsoft 365 instead, " \
        "which needs no password. (Microsoft said: #{reply})"
    else
      "Authentication failed: #{reply}"
    end
  end
end
