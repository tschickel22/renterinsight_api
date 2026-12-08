# frozen_string_literal: true

module CreditApplications
  # Makes a credit application (an agreement from a credit application
  # template) addressed to one applicant, ready to fill in. Shared by the
  # website form (StartFromForm) and the New application button on a deal or
  # account (StartForRecord), so both open it the same way: one signer, the
  # texted code before anything shows, answers saved as they go.
  class OpenApplication
    # @param person [Hash] name, first_name, last_name, email, phone
    # @param links [Hash] contact:, account:, deal:, lead: (any may be nil)
    # @param metadata [Hash] extra agreement metadata (source and its ids)
    # @return [Array(Agreement, AgreementSigner)] the applicant's signer
    # @param co_person [Hash, nil] the co-applicant (second signer), with :contact
    def self.call(company:, template:, person:, owner:, links: {}, location_id: nil, metadata: {}, co_person: nil)
      contact = links[:contact]
      agreement = nil
      signer = nil
      Agreement.transaction do
        agreement = company.agreements.new(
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
          merge_field_values: (template.merge_fields || {}).to_h.merge(prefill(company, person)).deep_stringify_keys,
          sensitive: template.sensitive,
          contact_id: contact&.id,
          account_id: links[:account]&.id,
          deal_id: links[:deal]&.id,
          lead_id: links[:lead]&.id,
          location_id: location_id,
          prepared_by: owner,
          delivery_method: 'both',
          signing_order: 'parallel',
          expires_at: 30.days.from_now,
          metadata: { 'credit_application' => true, 'verify_phone' => true, 'lead_id' => links[:lead]&.id }
                      .merge(metadata.to_h).compact.deep_stringify_keys
        )
        agreement.save!
        agreement.initialize_field_definitions_from_template!
        signer = agreement.agreement_signers.create!(
          role: AgreementSigner::ROLE_SIGNER, signing_order: 1,
          # The column is NOT NULL; a buyer with no email is stored blank (texted only).
          name: person[:name], email: person[:email].to_s, phone: person[:phone],
          signable: links[:lead] || contact
        )
        CoApplicant.add!(agreement, co_person, signable: co_person[:contact]) if co_person
        agreement.send_to_signers!(nil)
      end
      [agreement, signer]
    end

    # What the signing page fills in for them (placements' prefillFrom).
    def self.prefill(company, person)
      {
        'contact.first_name' => person[:first_name], 'contact.last_name' => person[:last_name],
        'contact.full_name' => person[:name], 'contact.email' => person[:email],
        'contact.phone' => person[:phone], 'contact.mobile_phone' => person[:phone],
        'company.name' => company.name
      }.compact
    end

    # Every buyer link opens step by step and asks for the texted code first.
    def self.link_for(agreement, signer)
      "#{frontend_base(agreement)}#{signer.signing_url}?view=steps"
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
end
