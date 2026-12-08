# frozen_string_literal: true

module NotifiableContact
  extend ActiveSupport::Concern

  included do
    after_create :notify_assigned_owner,  if: -> { owner_id.present? && !skip_notifications }
    after_update :notify_on_owner_change, if: -> { saved_change_to_owner_id? && !skip_notifications }
    after_update :notify_followers_of_owner_change, if: -> { saved_change_to_owner_id? && !skip_notifications }
  end

  private

  def notify_assigned_owner
    return unless owner.present? && owner != Current.user
    return if Current.assignment_notice_covered_for.present? && Current.assignment_notice_covered_for == owner_id

    NotificationService.create(
      recipient: owner,
      notification_type: :contact_assigned,
      notifiable: self,
      actor: Current.user,
      message: assignment_message,
      deliver_now: true,
      company_id: company_id,
      location_id: location_id
    )
  rescue => e
    Rails.logger.error("Failed to send contact assignment notification: #{e.message}")
  end

  def notify_on_owner_change
    return unless owner.present? && owner != Current.user
    return if Current.assignment_notice_covered_for.present? && Current.assignment_notice_covered_for == owner_id

    NotificationService.create(
      recipient: owner,
      notification_type: :contact_assigned,
      notifiable: self,
      actor: Current.user,
      message: assignment_message,
      deliver_now: true,
      company_id: company_id,
      location_id: location_id
    )
  rescue => e
    Rails.logger.error("Failed to send contact reassignment notification: #{e.message}")
  end

  # A contact made with no one signed in (a lead converted by itself when its
  # credit application is finished) says it was assigned, not "Someone assigned".
  def assignment_message
    by = Current.user&.name.presence
    by ? "#{by} assigned contact '#{full_name}' to you" : "Contact '#{full_name}' was assigned to you"
  end
end
