# frozen_string_literal: true

module NotifiableAccount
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
      notification_type: :account_assigned,
      notifiable: self,
      actor: Current.user,
      message: assignment_message,
      deliver_now: true,
      company_id: company_id,
      location_id: location_id
    )
  rescue => e
    Rails.logger.error("Failed to send account assignment notification: #{e.message}")
  end

  def notify_on_owner_change
    return unless owner.present? && owner != Current.user
    return if Current.assignment_notice_covered_for.present? && Current.assignment_notice_covered_for == owner_id

    NotificationService.create(
      recipient: owner,
      notification_type: :account_assigned,
      notifiable: self,
      actor: Current.user,
      message: assignment_message,
      deliver_now: true,
      company_id: company_id,
      location_id: location_id
    )
  rescue => e
    Rails.logger.error("Failed to send account reassignment notification: #{e.message}")
  end

  # An account made with no one signed in (a lead converted by itself when its
  # credit application is finished) says it was assigned, not "Someone assigned".
  def assignment_message
    by = Current.user&.name.presence
    by ? "#{by} assigned account '#{name}' to you" : "Account '#{name}' was assigned to you"
  end
end
