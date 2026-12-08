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
    Result = Struct.new(:agreement, :signer, :signing_url, :token, keyword_init: true)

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

      agreement = nil
      signer = nil
      Agreement.transaction do
        agreement = build_agreement(template, person)
        agreement.save!
        agreement.initialize_field_definitions_from_template!
        signer = agreement.agreement_signers.create!(
          role: AgreementSigner::ROLE_SIGNER, signing_order: 1,
          name: person[:name], email: person[:email], phone: person[:phone],
          signable: entity.is_a?(Lead) || entity.is_a?(Contact) ? entity : nil
        )
        agreement.send_to_signers!(nil)
      end

      AgreementAuditLog.log!(agreement, AgreementAuditLog::ACTION_CREATED,
                             metadata: { 'source' => 'website', 'intake_form_id' => @form.id })
      # They fill it in right there (on the dealer's website or the dealer's
      # own tablet), so the code goes now and the page asks for it. No "please
      # sign" email or text: the link is sent when they choose Finish later,
      # and in reminders (CreditApplications::Messages).
      PhoneCheck.new(signer).send_code!

      Result.new(agreement: agreement, signer: signer, token: signer.access_token,
                 signing_url: "#{CreditApplications.frontend_base(agreement)}#{signer.signing_url}?view=steps")
    end

    private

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

    def build_agreement(template, person)
      @company.agreements.new(
        title: template.name,
        description: template.description,
        category: template.category,
        agreement_template: template,
        content: template.content,
        content_type: template.agreement_content_type,
        document_url: template.document_url,
        document_urls: template.document_urls,
        field_placements: template.field_placements,
        merge_field_placements: template.merge_field_placements,
        merge_field_values: (template.merge_fields || {}).to_h.merge(prefill(person)).deep_stringify_keys,
        sensitive: template.sensitive,
        contact_id: (entity.id if entity.is_a?(Contact)),
        location_id: entity&.try(:location_id) || @form.location_id,
        prepared_by: owner,
        delivery_method: 'both',
        signing_order: 'parallel',
        expires_at: 30.days.from_now,
        metadata: {
          'credit_application' => true,
          'verify_phone' => true,
          'source' => 'website',
          'intake_form_id' => @form.id,
          'intake_submission_id' => @submission.id,
          'lead_id' => (entity.id if entity.is_a?(Lead))
        }.compact
      )
    end

    # What the signing page fills in for them (placements' prefillFrom).
    def prefill(person)
      {
        'contact.first_name' => person[:first_name], 'contact.last_name' => person[:last_name],
        'contact.full_name' => person[:name], 'contact.email' => person[:email],
        'contact.phone' => person[:phone], 'contact.mobile_phone' => person[:phone],
        'company.name' => @company.name
      }.compact
    end

    # Who hears when it is signed (SealAgreementJob writes to prepared_by): the
    # rep the lead went to, else the form's notified person, else an admin.
    def owner
      entity&.try(:owner) || @form.notified_user ||
        @company.users.where(role: 'company_admin', deleted_at: nil).order(:id).first
    end
  end

  # The app address a signing link starts with: the dealer's own domain when
  # they have one, else the platform's (as SendAgreementJob builds it).
  def self.frontend_base(agreement)
    [agreement.location, agreement.company].each do |owner|
      domain = owner.try(:custom_domain)
      return "https://#{domain}" if domain.present?
    end
    ENV['FRONTEND_URL'].presence || Brand.app_url(company: agreement.company)
  end
end
