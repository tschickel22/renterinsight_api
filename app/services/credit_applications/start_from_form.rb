# frozen_string_literal: true

module CreditApplications
  # A buyer on a dealer's website sends name, phone and email on a form set to
  # start a credit application (IntakeForm#credit_application_template). The
  # form has already made or matched the lead; this opens the application for
  # them and answers with their signing page.
  #
  # The buyer is a lead the moment they send the form, so a dealer can follow
  # up on an application started and never finished.
  #
  # Always a new agreement, never one already open for the same person: the
  # form is public, and handing back an application in progress to whoever
  # types its owner's email would hand over their answers. The texted code
  # (PhoneCheck) goes to the phone stored on the signer, not to whoever asks.
  class StartFromForm
    # code_failed: the code could not be texted, so the page cannot open it; the
    # buyer is told the dealership will reach out and the rep is told why.
    Result = Struct.new(:agreement, :signer, :signing_url, :token, :code_failed, keyword_init: true)

    def self.call(...) = new(...).call

    def initialize(form:, submission:)
      @form = form
      @submission = submission
      @company = form.company
    end

    # @return [Result, nil] nil when the form starts no application or the
    #   buyer left out what the application needs (email and a mobile number).
    def call
      template = @form.credit_application_template
      return nil unless template && AgreementTemplate.available_for_company(@company).where(id: template.id).exists?

      person = applicant
      return nil if person[:email].blank? || person[:phone].blank? || person[:name].blank?

      agreement, signer = OpenApplication.call(
        company: @company, template: template, person: person, owner: owner,
        links: { lead: (entity if entity.is_a?(Lead)), contact: (entity if entity.is_a?(Contact)) },
        location_id: entity&.try(:location_id) || @form.location_id,
        metadata: { 'source' => 'website', 'intake_form_id' => @form.id, 'intake_submission_id' => @submission.id }
      )

      AgreementAuditLog.log!(agreement, AgreementAuditLog::ACTION_CREATED,
                             metadata: { 'source' => 'website', 'intake_form_id' => @form.id })
      # They fill it in right there (on the dealer's website or the dealer's
      # own tablet), so the code goes now and the page asks for it. No "please
      # sign" email or text: the link is sent when they choose Finish later,
      # and in reminders (CreditApplications::Messages).
      unless code_sent?(signer)
        code_failed!(agreement, signer)
        return Result.new(agreement: agreement, signer: signer, code_failed: true)
      end

      Result.new(agreement: agreement, signer: signer, token: signer.access_token,
                 signing_url: OpenApplication.link_for(agreement, signer))
    end

    private

    def code_sent?(signer)
      PhoneCheck.new(signer).send_code![:success] == true
    rescue StandardError => e
      Rails.logger.error("[CreditApplications::StartFromForm] code not texted for signer #{signer.id}: #{e.class}: #{e.message}")
      false
    end

    # The application stays on the lead. The rep is told, and on the
    # application's menu Send again lets them fix the mobile or email and send
    # it (Tom, 2026-12-08: without this the buyer saw a plain Thank you).
    def code_failed!(agreement, signer)
      agreement.update_columns(metadata: agreement.metadata.to_h.merge('code_not_sent' => true).deep_stringify_keys)
      rep = owner
      return unless rep

      NotificationService.create(
        recipient: rep, notification_type: :credit_application_code_failed, notifiable: agreement,
        message: "#{signer.name} started a credit application on your website, but we could not text their code to #{signer.phone}. " \
                 'Open it and use Send again to fix the mobile number, or call them.',
        action_url: "/agreements/#{agreement.id}", deliver_now: true,
        company_id: @company.id, location_id: agreement.location_id
      )
    rescue StandardError => e
      Rails.logger.error("[CreditApplications::StartFromForm] code failure notice failed: #{e.class}: #{e.message}")
    end

    # The lead the form made, or the lead or contact it matched.
    def entity
      @entity ||= @submission.resolved_entity || @submission.lead
    end

    def applicant
      data = (@submission.data || {}).to_h.transform_keys(&:to_s)
      pick = ->(*keys) { keys.lazy.map { |k| data[k].to_s.strip }.find(&:present?) }

      # What the buyer typed comes first: the form may have matched an existing
      # record by phone or email, and the person applying is the one typing
      # (staging 2026-12-07: Tom's number matched a demo lead named Rosa).
      first = pick.call('first_name', 'firstName', 'First Name') || entity&.try(:first_name).presence
      last  = pick.call('last_name', 'lastName', 'Last Name') || entity&.try(:last_name).presence
      name  = [first, last].compact.join(' ').strip.presence || pick.call('name', 'full_name', 'fullName')
      {
        name: name,
        first_name: first, last_name: last,
        email: (pick.call('email', 'Email') || entity&.try(:email)).to_s.strip.downcase.presence,
        phone: pick.call('phone', 'mobile', 'mobile_phone', 'cell', 'Phone', 'Phone Number', 'Mobile') || entity&.try(:mobile_phone).presence || entity&.try(:phone)
      }
    end

    # Who hears when it is signed (SealAgreementJob writes to prepared_by): the
    # rep the lead went to, else the form's notified person, else an admin.
    def owner
      entity&.try(:owner) || @form.notified_user ||
        @company.users.where(role: 'company_admin', deleted_at: nil).order(:id).first
    end
  end
end
