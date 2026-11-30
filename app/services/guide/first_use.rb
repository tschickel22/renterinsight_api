# frozen_string_literal: true

module Guide
  # The first time someone opens a screen, offer what teaches it (E120 phase 2):
  # the screen's tour, its training video and its article, the same help the
  # Learn icon finds (Knowledge::ScreenHelp). Offered only when there is a tour
  # or a video they have not finished, never twice in one sign-in, and not
  # again once they choose anything but Later.
  class FirstUse
    PAUSED = 'first_use_paused'      # Platform: off for everyone
    COMPANY = 'first_use_offers'     # Company: false turns it off for that dealer
    # The usage tracker may record this very visit before the offer is asked
    # for, so a first use within this window still counts as new.
    JUST_NOW = 30.minutes

    def self.paused?
      Setting.get('Platform', 0, PAUSED) == true
    end

    def self.on_for?(company)
      !paused? && !(company && Setting.get('Company', company.id, COMPANY) == false)
    end

    def initialize(user:, company:, path:, tab: nil, feature: nil, signed_in_at: nil)
      @user = user
      @company = company
      @path = path.to_s.split('?').first.to_s.chomp('/').presence || '/'
      @tab = tab.presence
      @feature = feature.to_s.presence
      @signed_in_at = signed_in_at
    end

    def screen_key = "#{@path}|#{@tab}"

    # { screen:, tour:, video:, article: } or nil.
    def offer
      return nil unless self.class.on_for?(@company)

      row = FirstUseOffer.find_by(user_id: @user.id, screen_key: screen_key)
      if row
        return nil if FirstUseOffer::FINAL.include?(row.answer)
        return nil if this_sign_in?(row.answer == 'later' ? row.answered_at : row.offered_at)
        # Offered before and passed by without an answer: they have seen the screen.
        return nil if row.answer.nil?
      elsif used_before?
        return nil
      end

      help = Knowledge::ScreenHelp.new(path: @path, tab: @tab, admin: false)
      finished_tours = UserTourCompletion.where(user_id: @user.id).where.not(completed_at: nil).pluck(:tour_id)
      watched = TrainingVideoView.where(user_id: @user.id).where.not(completed_at: nil).pluck(:training_video_id)
      tour = most_specific(help.tours.reject { |t| finished_tours.include?(t.id) }) { |t| [t.menu_paths.size, t.position] }
      video = most_specific(help.videos.reject { |v| watched.include?(v.id) }) do |v|
        [settings_video_elsewhere?(v) ? 1 : 0, Array(v.covers['routes']).size, v.position]
      end
      return nil unless tour || video

      article = help.articles.first
      {
        screen: screen_key,
        tour: tour && { id: tour.id, name: copy(tour.name), steps: tour.steps.size },
        video: video && { id: video.id, title: copy(video.title), duration_seconds: video.duration_seconds },
        article: article && { slug: article.slug, title: copy(article.title) }
      }
    end

    private

    # Several can match a screen equally. The one made for it covers the fewest
    # screens: on a lead's page "Inside a lead" beats "Quick Log settings",
    # which also lists that page.
    def most_specific(records, &key) = records.min_by(&key)

    # A Settings video belongs in Settings, even when it also shows another screen.
    def settings_video_elsewhere?(video)
      video.module_key == 'company_settings' && @path != Knowledge::ScreenHelp::SETTINGS_PATH
    end

    def this_sign_in?(time)
      time && @signed_in_at && time >= @signed_in_at
    end

    # A screen counts as used once its page was first recorded a while ago.
    # No feature key: nothing to go on, so no offer.
    def used_before?
      return true unless @feature

      GuideFeatureUsage.where(user_id: @user.id, feature_key: @feature).where('first_used_at < ?', JUST_NOW.ago).exists?
    end

    def copy(text) = Guide::Copy.render(text.to_s, company: @company)
  end
end
