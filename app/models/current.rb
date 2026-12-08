# frozen_string_literal: true

# Current is a thread-safe store for request-specific attributes
# Use this to pass context (like current user, company, location) to models
# without passing them explicitly through every method call
#
# Set values in ApplicationController:
#   Current.user = current_user
#   Current.company_id = current_company_id
#   Current.location_id = current_location_id
#
# Read values anywhere (controllers, models, services):
#   Current.location_id
#   Current.location_filtered? 
#
class Current < ActiveSupport::CurrentAttributes
  # `suppress_workflow_events` is set by ProcessWorkflowStepJob while a workflow
  # step is executing. Model after_commit hooks that call WorkflowEngine.emit
  # check this flag and skip emission so a workflow that updates an entity
  # doesn't retrigger its own rule (see rule 63 on staging: 291 runs in 8min).
  attribute :user, :original_user, :company_id, :location_id, :ip_address, :suppress_workflow_events
  # Set while ProjectLinkSync writes one company's phase from the other's, so
  # that write doesn't sync straight back (E68 step 5d).
  attribute :project_link_sync
  # A user id whose contact and account "assigned to you" notices are skipped
  # because a fuller notice already tells them (a finished credit application
  # converting its lead says so in one notice, not three).
  attribute :assignment_notice_covered_for
  
  # Check if we're filtering by a specific location
  def location_filtered?
    location_id.present?
  end
  
  # Get the current location object
  def location
    @location ||= location_id ? Location.find_by(id: location_id) : nil
  end
  
  # Get the current company object  
  def company
    @company ||= company_id ? Company.find_by(id: company_id) : nil
  end
  
  # Reset cached objects when attributes change
  def reset
    @location = nil
    @company = nil
    super
  end
end
