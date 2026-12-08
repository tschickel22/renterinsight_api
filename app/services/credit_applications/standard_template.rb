# frozen_string_literal: true

module CreditApplications
  # The platform's standard Credit Application (Tom, 2026-12-07): one template
  # we keep, offered to every dealer, with the step-by-step rules on it. The
  # website's Credit Application tile opens it.
  #
  # Marked by form_number, so a dealer's own copy (or Coastal Breeze's 21st
  # template) is never mistaken for it. It is national (no state), sensitive,
  # and its PDF is copied into the owner company's folder so no dealer's own
  # file sits under it.
  class StandardTemplate
    FORM_NUMBER = 'DT-CREDIT-APP'
    NAME = 'Credit Application'

    def self.current
      AgreementTemplate.find_by(form_number: FORM_NUMBER, is_platform_template: true, is_deleted: false, status: 'active')
    end

    # Makes it from a template already laid out (or refreshes it from one).
    # @return [AgreementTemplate]
    def self.build!(source:, owner:)
      template = AgreementTemplate.find_by(form_number: FORM_NUMBER, is_platform_template: true, is_deleted: false) ||
                 AgreementTemplate.new(form_number: FORM_NUMBER, is_platform_template: true)
      document = source.document_url.present? ? PrivateFiles.copy(source.document_url, folder: "agreements/#{owner.id}/documents")[:ref] : nil
      template.assign_attributes(
        company_id: owner.id, name: NAME, template_type: source.template_type, category: source.category,
        document_url: document || source.document_url, document_urls: source.document_urls,
        merge_fields: source.merge_fields, field_placements: source.field_placements,
        merge_field_placements: source.merge_field_placements, custom_field_definitions: source.custom_field_definitions,
        default_signers: source.default_signers, form_type: AgreementTemplate::FORM_TYPE_OTHER,
        state_code: nil, is_master: false, sensitive: true, status: 'active', is_deleted: false
      )
      template.save!
      GuidedRules.apply!(template)
      template.reload
    end
  end
end
