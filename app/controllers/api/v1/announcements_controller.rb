# frozen_string_literal: true

module Api
  module V1
    # The "what's new" pop-up after sign-in (backlog E120). One announcement
    # per sign-in; the person's answer (View now, Later, Dismiss) is kept so
    # Later brings it back at the next sign-in and Dismiss ends it.
    class AnnouncementsController < ApplicationController
      before_action :authenticate_user!
      before_action :set_announcement, only: %i[record progress]

      # GET /api/v1/announcements  - the Help panel's What's new: the live
      # announcements for this person, newest first, whether or not they
      # dismissed the pop-up, so one can be found again.
      def index
        list = Announcement.live.newest_first.limit(20).to_a.select { |a| a.for?(current_user) }.first(5)
        opened = AnnouncementReceipt.where(user_id: current_user.id, announcement_id: list.map(&:id))
                                    .where.not(opened_at: nil).pluck(:announcement_id).to_set
        render json: { announcements: list.map { |a| a.as_user_json.merge(new: !opened.include?(a.id)) } }
      end

      # GET /api/v1/announcements/next
      def next
        # A platform admin viewing as someone sees what that person would see
        # (Tom, 2026-11-29), marked preview: nothing they do is recorded (see
        # record and progress), so the person's own pop-up still waits for them.
        if impersonating?
          a = Announcement.next_for(current_user, nil)
          return render(json: { announcement: a && a.as_user_json.merge(preview: true) })
        end

        a = Announcement.next_for(current_user, signed_in_at)
        render json: { announcement: a&.as_user_json }
      end

      # POST /api/v1/announcements/:id/record  { act: shown | opened | later | dismissed }
      def record
        return head(:no_content) if impersonating?

        AnnouncementReceipt.record!(@announcement, current_user, params[:act].to_s)
        head :no_content
      rescue ArgumentError => e
        render json: { error: e.message }, status: :unprocessable_entity
      end

      # POST /api/v1/announcements/:id/progress  { position, seconds, started }
      # Watching the video in the pop-up counts like watching it anywhere,
      # even while the Learning Center's videos are switched off.
      def progress
        video = @announcement.playable_video
        return render(json: { error: 'Not found' }, status: :not_found) unless video
        return head(:no_content) if impersonating?

        view = TrainingVideoView.record!(user: current_user, video: video, position: params[:position].to_f,
                                         seconds: params[:seconds].to_f, started: ActiveModel::Type::Boolean.new.cast(params[:started]))
        render json: { progress: view.as_progress_json }
      end

      private

      def set_announcement
        @announcement = Announcement.live.find_by(id: params[:id])
        render json: { error: 'Not found' }, status: :not_found unless @announcement && @announcement.for?(current_user)
      end

      # When this sign-in started: the last sign-in on record, else when the
      # token was issued.
      def signed_in_at
        return current_user.last_sign_in_at if current_user.last_sign_in_at

        iat = JsonWebToken.decode(request.headers['Authorization'].to_s.split(' ').last)&.dig(:iat)
        iat && Time.zone.at(iat.to_i)
      end
    end
  end
end
