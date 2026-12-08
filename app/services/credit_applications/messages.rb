# frozen_string_literal: true

module CreditApplications
  # What a buyer receives about a credit application they started on a
  # dealer's website (or that the dealer sent from a deal or account), in plain words (Tom, 2026-12-07: "please sign a document"
  # on starting an application was confusing).
  #
  # Nothing goes out when they start: they are filling it in right there, and
  # the only text is the code. The link comes when they choose Finish later, and
  # in reminders while it is unfinished. Every link opens step by step
  # (?view=steps) and asks for a texted code before it shows anything.
  class Messages
    def initialize(signer)
      @signer = signer
      @agreement = signer.agreement
      sender = SendAgreementJob.new
      @branding = sender.send(:load_branding, @agreement)
      @link = OpenApplication.link_for(@agreement, signer)
    end

    def self.code_text(company_name, code, minutes)
      "#{company_name}: #{code} is your code for your credit application. It works for #{minutes} minutes."
    end

    # @return [Hash] { sent: [channels], errors: [String] }
    def finish_later!
      deliver(
        sms: "#{dealer}: your credit application is saved. Finish it here: #{@link} We will text you a code to open it.",
        subject: "Your credit application with #{dealer} is saved",
        heading: 'Your answers are saved',
        lines: ["Hi #{first_name}, your credit application with #{dealer} is saved.",
                'When you are ready, open it to pick up where you left off. ' \
                "We will text a code to #{PhoneCheck.masked(@signer.phone) || 'your mobile'} to open it."],
        button: 'Finish my application', kind: 'credit_application_saved'
      )
    end

    # Sent from a deal or account (New application, Send it). The dealer chose
    # to send it, so it says who asked and what to expect.
    def invite!
      deliver(
        sms: "#{dealer}: here is your credit application. Fill it in step by step: #{@link} We will text you a code to open it.",
        subject: "Your credit application with #{dealer}",
        heading: 'Your credit application',
        lines: ["Hi #{first_name}, #{dealer} sent you a credit application to fill in.",
                'It goes step by step, and you can save it and finish later. ' \
                "We will text a code to #{PhoneCheck.masked(@signer.phone) || 'your mobile'} to open it, so only you can see your answers."],
        button: 'Start my application', kind: 'credit_application_invite'
      )
    end

    # To a co-applicant, added by the dealer or by the applicant.
    def co_invite!(applicant_name)
      by = applicant_name.to_s.strip.presence
      deliver(
        sms: "#{dealer}: #{by ? "#{by} added you" : 'you were added'} as co-applicant on a credit application. Fill in your part here: #{@link} We will text you a code to open it.",
        subject: "Your part of a credit application with #{dealer}",
        heading: 'Fill in your part of the credit application',
        lines: ["Hi #{first_name}, #{by ? "#{by} added you" : 'you were added'} as co-applicant on a credit application with #{dealer}.",
                'Open it to fill in your part, step by step. You only see and answer your own questions. ' \
                "We will text a code to #{PhoneCheck.masked(@signer.phone) || 'your mobile'} to open it."],
        button: 'Fill in my part', kind: 'credit_application_co_invite'
      )
    end

    def reminder!
      deliver(
        sms: "#{dealer}: your credit application is not finished yet. Pick up where you left off: #{@link}",
        subject: "Your credit application with #{dealer} is not finished",
        heading: 'Your credit application is not finished',
        lines: ["Hi #{first_name}, your credit application with #{dealer} is not finished yet.",
                'Your answers are saved. Open it to pick up where you left off. ' \
                'We will text you a code to open it.'],
        button: 'Finish my application', kind: 'credit_application_reminder'
      )
    end

    private

    def dealer = @branding[:company_name].presence || @agreement.company.name

    def first_name = @signer.name.to_s.split.first.presence || 'there'

    def deliver(sms:, subject:, heading:, lines:, button:, kind:)
      out = { sent: [], errors: [] }
      common = { communicable: @signer.signable || @agreement, category: 'agreements', skip_preference_check: true,
                 portal_visible: false, send_async: false,
                 metadata: { 'agreement_id' => @agreement.id, 'signer_id' => @signer.id, 'type' => kind } }
      if @signer.email.present?
        one(out, 'email') { CommunicationService.send_email(**common, to: @signer.email, subject: subject, body: email_html(heading, lines, button)) }
      end
      if @signer.phone.present?
        one(out, 'sms') { CommunicationService.send_sms(**common, to: @signer.phone, body: sms) }
      end
      out
    end

    def one(out, channel)
      result = yield
      result.is_a?(Hash) && result[:success] ? out[:sent] << channel : out[:errors] << channel
    rescue StandardError => e
      Rails.logger.error("[CreditApplications::Messages] #{channel} failed for signer #{@signer.id}: #{e.class} #{e.message}")
      out[:errors] << channel
    end

    def email_html(heading, lines, button)
      esc = ->(t) { ERB::Util.html_escape(t.to_s) }
      color = @branding[:primary_color].presence || '#3b82f6'
      logo = @branding[:logo_url].present? ? %(<img src="#{esc.call(@branding[:logo_url])}" alt="#{esc.call(dealer)}" style="max-height:48px;margin-bottom:16px;">) : ''
      expires = @agreement.expires_at ? "<p style=\"color:#64748b;font-size:13px;\">This link works until #{@agreement.expires_at.strftime('%B %-d, %Y')}.</p>" : ''
      <<~HTML
        <div style="font-family:-apple-system,BlinkMacSystemFont,'Segoe UI',Roboto,sans-serif;max-width:560px;margin:0 auto;padding:24px;">
          #{logo}
          <h2 style="color:#1e293b;font-size:20px;margin:0 0 12px;">#{esc.call(heading)}</h2>
          #{lines.map { |l| "<p style=\"color:#475569;font-size:15px;line-height:1.5;\">#{esc.call(l)}</p>" }.join}
          <p style="text-align:center;margin:24px 0;"><a href="#{esc.call(@link)}" style="display:inline-block;padding:12px 28px;background:#{esc.call(color)};color:#fff;text-decoration:none;border-radius:8px;font-weight:600;">#{esc.call(button)}</a></p>
          #{expires}
          <p style="color:#94a3b8;font-size:12px;">#{esc.call(dealer)}. Your answers are never sent by email.</p>
        </div>
      HTML
    end
  end
end
