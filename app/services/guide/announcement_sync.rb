# frozen_string_literal: true

module Guide
  # Production copies the announcements written on staging (E120), the same
  # way it copies training videos: matched by uid, words, dates, audience and
  # publish state follow staging. Each server keeps its own receipts.
  class AnnouncementSync
    FIELDS = %w[title body training_video_uid link_label link_url starts_at ends_at audience is_published published_at].freeze

    # remote: staging's announcements (GuideSyncController#announcements). Returns how many changed.
    def apply(remote)
      remote = Array(remote)
      changed = remote.count { |r| apply_one(r) }
      # Deleted on staging: unpublished here, not deleted, so the numbers stay.
      Announcement.where.not(source: {}).where.not(uid: remote.map { |r| r['uid'] }).where(is_published: true)
                  .update_all(is_published: false, updated_at: Time.current)
      changed
    end

    private

    def apply_one(r)
      a = Announcement.find_or_initialize_by(uid: r['uid'])
      # A draft stays on staging until it is published there.
      return false if a.new_record? && !r['is_published']
      return false if a.persisted? && a.source['updated_at'] == r['updated_at']

      a.assign_attributes(r.slice(*FIELDS))
      a.source = { 'updated_at' => r['updated_at'] }
      a.save!
      true
    rescue StandardError => e
      Rails.logger.warn("[Guide::AnnouncementSync] #{r['uid']}: #{e.class} #{e.message}")
      false
    end
  end
end
