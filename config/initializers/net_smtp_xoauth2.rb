# frozen_string_literal: true

require 'net/smtp'

# net-smtp sends XOAUTH2 as one line: "AUTH XOAUTH2 <base64 token>". A Google
# token fits. A Microsoft 365 token is a JWT of 1,500 to 3,000 characters, and
# Office 365 refuses that line with "555 5.5.2 Syntax error, command line too
# long", raised as SMTPAuthenticationError. Every system email sent through a
# company's own Microsoft mailbox failed this way (23 since 2026-06, the last
# a Coastal Breeze social post approval on 2026-12-02).
#
# A long token goes the two-step way Microsoft documents instead: "AUTH
# XOAUTH2", the server's 334, then the token on its own line. Short tokens
# (Google) keep the one-line form they have always used.
module NetSmtpXoauth2TwoStep
  INLINE_UP_TO = 500

  def auth(user, secret)
    encoded = base64_encode(xoauth2_string(user, secret))
    return super if encoded.length <= INLINE_UP_TO

    continue('AUTH XOAUTH2')
    finish(encoded)
  end
end

Net::SMTP::AuthXoauth2.prepend(NetSmtpXoauth2TwoStep)
