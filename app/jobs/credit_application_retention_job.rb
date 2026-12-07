# frozen_string_literal: true

# Deletes credit applications past their keep date (CreditApplications::Retention).
class CreditApplicationRetentionJob < ApplicationJob
  queue_as :low

  def perform
    result = CreditApplications::Retention.run
    Rails.logger.info("[CreditApplicationRetentionJob] deleted #{result.inspect}")
  end
end
