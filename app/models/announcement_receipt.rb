# frozen_string_literal: true

# One person's answer to one announcement (E120): when it was last shown,
# whether they opened it (View now), put it off (Later) or dismissed it.
class AnnouncementReceipt < ApplicationRecord
  belongs_to :announcement

  ACTIONS = %w[shown opened later dismissed].freeze

  def self.record!(announcement, user, action)
    raise ArgumentError, "Unknown action #{action}" unless ACTIONS.include?(action)

    r = find_or_initialize_by(announcement_id: announcement.id, user_id: user.id)
    r.company_id ||= user.company_id
    now = Time.current
    case action
    when 'shown' then r.shown_at = now; r.times_shown += 1
    when 'opened' then r.opened_at ||= now
    when 'later' then r.later_at = now
    when 'dismissed' then r.dismissed_at ||= now
    end
    r.save!
    r
  end
end
