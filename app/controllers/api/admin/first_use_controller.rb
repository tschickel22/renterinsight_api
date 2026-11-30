# frozen_string_literal: true

module Api
  module Admin
    # Knowledge admin, Adoption: first-use offers across every dealer (E120
    # phase 2): how often each screen's offer was shown and what people chose,
    # and the switch that turns them off for everyone.
    class FirstUseController < ApplicationController
      before_action :authenticate_user!
      before_action :require_platform_admin!

      def index
        answers = FirstUseOffer.where.not(answer: nil).group(:screen_key, :answer).count
        shown = FirstUseOffer.where.not(offered_at: nil).group(:screen_key).count
        screens = (shown.keys + answers.keys.map(&:first)).uniq.map do |key|
          row = { screen: key, shown: shown[key].to_i }
          FirstUseOffer::ANSWERS.each { |a| row[a] = answers[[key, a]].to_i }
          row
        end
        render json: { paused: Guide::FirstUse.paused?, screens: screens.sort_by { |r| -r[:shown] } }
      end

      # PUT /api/admin/first_use  { paused }
      def update
        paused = ActiveModel::Type::Boolean.new.cast(params[:paused])
        Setting.set('Platform', 0, Guide::FirstUse::PAUSED, paused ? true : false)
        render json: { paused: Guide::FirstUse.paused? }
      end
    end
  end
end
