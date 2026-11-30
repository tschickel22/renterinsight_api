# frozen_string_literal: true

# One person's first-use offer on one screen (E120 phase 2): when help offered
# the screen's tour or video, and what they chose.
class FirstUseOffer < ApplicationRecord
  ANSWERS = %w[tour video article ask later never].freeze
  # Any of these ends the offers for that screen. Later brings it back at the
  # next sign-in.
  FINAL = %w[tour video article ask never].freeze
  ACTS = (%w[shown] + ANSWERS).freeze

  def self.record!(user, screen_key, act, feature_key: nil)
    raise ArgumentError, "Unknown answer #{act}" unless ACTS.include?(act)

    row = find_or_initialize_by(user_id: user.id, screen_key: screen_key.to_s.first(255))
    row.company_id ||= user.company_id
    row.feature_key ||= feature_key.presence&.first(200)
    now = Time.current
    if act == 'shown'
      row.offered_at = now
      row.times_offered += 1
    else
      row.answer = act
      row.answered_at = now
    end
    row.save!
    row
  end
end
