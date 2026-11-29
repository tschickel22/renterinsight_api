# frozen_string_literal: true

module Api
  module Admin
    # Knowledge admin, Announcements (backlog E120). Platform admins write
    # them on staging; production copies them (Guide::AnnouncementSync).
    class AnnouncementsController < ApplicationController
      before_action :authenticate_user!
      before_action :require_platform_admin!
      before_action :set_announcement, only: %i[update destroy stats]

      def index
        list = Announcement.order(created_at: :desc).to_a
        counts = AnnouncementReceipt.where(announcement_id: list.map(&:id)).group(:announcement_id)
                                    .pluck(:announcement_id, Arel.sql('COUNT(*)'), Arel.sql('COUNT(opened_at)'),
                                           Arel.sql('COUNT(later_at) FILTER (WHERE dismissed_at IS NULL)'), Arel.sql('COUNT(dismissed_at)'))
                                    .to_h { |id, shown, opened, later, dismissed| [id, { shown: shown, opened: opened, later: later, dismissed: dismissed }] }
        render json: {
          announcements: list.map do |a|
            a.as_admin_json.merge('stats' => (counts[a.id] || { shown: 0, opened: 0, later: 0, dismissed: 0 }).merge(watched: watched_count(a)))
          end,
          videos: TrainingVideo.where.not(video_url: [nil, '']).ordered.map { |v| v.slice(:uid, :title, :is_published, :poster_url, :video_url, :duration_seconds, :module_key, :position, :created_at) },
          roles: User.where.not(role: [nil, '']).distinct.order(:role).pluck(:role),
          modules: PlatformModule::MODULES.map { |k, m| { key: k, name: m[:name] } }
        }
      end

      def create
        a = Announcement.new(announcement_params)
        return render(json: { announcement: a.as_admin_json }, status: :created) if a.save

        render json: { error: a.errors.full_messages.to_sentence }, status: :unprocessable_entity
      end

      def update
        return render(json: { announcement: @announcement.as_admin_json }) if @announcement.update(announcement_params)

        render json: { error: @announcement.errors.full_messages.to_sentence }, status: :unprocessable_entity
      end

      def destroy
        @announcement.destroy!
        head :no_content
      end

      # GET /api/admin/announcements/:id/stats  - by company and by role
      def stats
        rows = @announcement.receipts.joins('JOIN users ON users.id = announcement_receipts.user_id')
                            .joins('LEFT JOIN companies ON companies.id = announcement_receipts.company_id')
        cols = [Arel.sql('COUNT(*)'), Arel.sql('COUNT(announcement_receipts.opened_at)'),
                Arel.sql('COUNT(announcement_receipts.later_at) FILTER (WHERE announcement_receipts.dismissed_at IS NULL)'),
                Arel.sql('COUNT(announcement_receipts.dismissed_at)')]
        shape = ->(name, s, o, l, d) { { name: name || 'No company', shown: s, opened: o, later: l, dismissed: d } }
        render json: {
          by_company: rows.group('companies.name').order(Arel.sql('COUNT(*) DESC')).limit(50).pluck(Arel.sql('companies.name'), *cols).map { |r| shape.call(*r) },
          by_role: rows.group('users.role').order(Arel.sql('COUNT(*) DESC')).pluck(Arel.sql('users.role'), *cols).map { |r| shape.call(*r) }
        }
      end

      private

      def set_announcement
        @announcement = Announcement.find_by(id: params[:id])
        render json: { error: 'Not found' }, status: :not_found unless @announcement
      end

      # Watched: the video reached 90% (training video views) after the
      # announcement was first shown to that person.
      def watched_count(a)
        v = a.video
        return 0 unless v

        TrainingVideoView.joins('JOIN announcement_receipts r ON r.user_id = training_video_views.user_id')
                         .where('r.announcement_id = ? AND r.shown_at IS NOT NULL', a.id)
                         .where(training_video_id: v.id).where.not(completed_at: nil).count
      end

      def announcement_params
        p = params.require(:announcement).permit(:title, :body, :training_video_uid, :link_label, :link_url,
                                                 :starts_at, :ends_at, :is_published, audience: [:admins_only, :module_key, { roles: [] }])
        if p.key?(:audience)
          a = p[:audience].to_h
          p[:audience] = {
            'roles' => Array(a['roles']).map(&:to_s).reject(&:blank?),
            'module_key' => a['module_key'].to_s.presence,
            'admins_only' => ActiveModel::Type::Boolean.new.cast(a['admins_only']) || nil
          }.compact.reject { |_, v| v.respond_to?(:empty?) && v.empty? }
        end
        p[:training_video_uid] = p[:training_video_uid].presence if p.key?(:training_video_uid)
        p
      end
    end
  end
end
