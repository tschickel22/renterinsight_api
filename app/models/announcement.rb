# frozen_string_literal: true

# A "what's new" pop-up shown after sign-in (backlog E120). Written on
# staging by DealerTide staff and copied to production (Guide::AnnouncementSync).
#
# Who sees it: everyone, unless the audience narrows it to roles, a module the
# company has, or company admins. When: one per sign-in, newest first. Later
# brings it back at the next sign-in; Dismiss ends it for that person.
class Announcement < ApplicationRecord
  has_many :receipts, class_name: 'AnnouncementReceipt', dependent: :destroy

  validates :title, presence: true
  validates :link_url, format: { with: %r{\A(https://|/)}, message: 'must start with https:// or /' }, allow_blank: true
  validate :ends_after_start

  scope :live, lambda {
    now = Time.current
    where(is_published: true)
      .where('starts_at IS NULL OR starts_at <= ?', now)
      .where('ends_at IS NULL OR ends_at > ?', now)
  }
  scope :newest_first, -> { order(Arel.sql('COALESCE(starts_at, published_at, created_at) DESC'), id: :desc) }

  before_save { self.published_at ||= Time.current if is_published }

  def video
    return nil if training_video_uid.blank?

    @video ||= TrainingVideo.find_by(uid: training_video_uid)
  end

  # The video only plays for dealers once it is published with a file.
  def playable_video
    v = video
    v if v&.is_published && v.video_url.present?
  end

  def for?(user)
    a = (audience || {}).with_indifferent_access
    return false if a[:admins_only] && !(user.effective_admin? || user.company_admin?)

    roles = Array(a[:roles]).map(&:to_s).reject(&:blank?)
    return false if roles.any? && !roles.include?(user.role.to_s)

    key = a[:module_key].to_s
    return false if key.present? && !(user.company && ModuleAccessService.new(user.company).has_module?(key))

    true
  end

  # The announcement this person should see now, or nil. signed_in_at is when
  # their current sign-in started: anything shown or put off since then waits
  # for the next one.
  def self.next_for(user, signed_in_at)
    live.newest_first.limit(20).to_a.select { |a| a.for?(user) }.find do |a|
      r = AnnouncementReceipt.find_by(announcement_id: a.id, user_id: user.id)
      next true unless r
      next false if r.dismissed_at

      last = [r.shown_at, r.later_at].compact.max
      last.nil? || signed_in_at.nil? || last < signed_in_at
    end
  end

  def as_user_json
    v = playable_video
    {
      id: id, title: title, body: body, link_label: link_label.presence, link_url: link_url.presence,
      video: v && v.as_api_json.slice(:id, :title, :description, :duration_seconds, :video_url, :poster_url, :chapters)
    }
  end

  def as_admin_json
    v = video
    as_json(only: %i[id uid title body training_video_uid link_label link_url starts_at ends_at audience
                     is_published published_at created_at updated_at])
      .merge('video' => v && { 'id' => v.id, 'title' => v.title, 'is_published' => v.is_published },
             'from_staging' => source.present?)
  end

  private

  def ends_after_start
    errors.add(:ends_at, 'must be after the start') if starts_at && ends_at && ends_at <= starts_at
  end
end
