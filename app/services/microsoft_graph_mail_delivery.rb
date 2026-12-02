# frozen_string_literal: true

# ActionMailer delivery through Microsoft Graph, for a company or location
# whose own mailbox is a Microsoft 365 sign-in (provider oauth_microsoft).
#
# System mailers (approvals, notifications, comment alerts, invoices) used to
# send those over SMTP. Microsoft turns SMTP sign-in off for a 365 tenant by
# default ("535 5.7.139 SmtpClientAuthentication is disabled for the Tenant"),
# so they failed for Coastal Breeze and Factory Direct even with a correctly
# connected mailbox (2026-12-02). CommunicationService already sends these
# mailboxes through Graph, which needs no SMTP setting; this hands the mail to
# the same provider.
class MicrosoftGraphMailDelivery
  attr_accessor :settings

  # settings: { company_id:, location_id: }
  def initialize(settings)
    @settings = settings || {}
  end

  def deliver!(mail)
    company = Company.find_by(id: settings[:company_id])
    location = Location.find_by(id: settings[:location_id]) if settings[:location_id]
    provider = Providers::Email::MicrosoftGraphProvider.new(company: company, location: location)

    html = mail.html_part&.decoded
    text = mail.text_part&.decoded
    body = html || text || mail.body.decoded
    content_type = html || (!text && mail.mime_type.to_s.include?('html')) ? 'text/html' : 'text/plain'

    provider.send_message(
      to: Array(mail.to),
      # Graph sends as the signed-in mailbox; the configured from address is
      # that mailbox, as on every other send through it.
      from: provider.config[:from_email],
      subject: mail.subject.to_s,
      body: body,
      cc: Array(mail.cc).presence,
      bcc: Array(mail.bcc).presence,
      reply_to: Array(mail.reply_to).presence,
      attachments: mail.attachments.map { |a| { filename: a.filename, content: a.decoded, content_type: a.mime_type } },
      content_type: content_type
    )
  end
end
