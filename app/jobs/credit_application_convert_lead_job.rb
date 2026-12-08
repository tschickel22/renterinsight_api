# frozen_string_literal: true

# Converts the lead behind a finished credit application (CreditApplications::ConvertLead).
class CreditApplicationConvertLeadJob < ApplicationJob
  queue_as :default

  def perform(agreement_id)
    agreement = Agreement.find_by(id: agreement_id)
    CreditApplications::ConvertLead.call(agreement) if agreement
  end
end
