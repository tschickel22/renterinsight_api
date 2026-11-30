# frozen_string_literal: true

module Api
  module V1
    # First-use help (E120 phase 2): offer a screen's tour or video the first
    # time someone opens it, and keep their answer. Each dealer can switch it
    # off in Settings, Training.
    class FirstUseController < ApplicationController
      include SignInTime
      before_action :authenticate_user!
      before_action :set_company_scope, only: %i[settings update_settings]
      before_action :require_admin!, only: %i[update_settings]

      # GET /api/v1/first_use?path=/deals&tab=&feature=page:/deals
      def show
        # Usage is not recorded for platform admins working in dealers' accounts,
        # so every screen would look new to them. They see offers by viewing as
        # someone, which shows exactly what that person would get.
        return render(json: { offer: nil }) if staff? && !impersonating?

        company = ::Company.find_by(id: current_company_id) || current_user.company
        fu = Guide::FirstUse.new(user: current_user, company: company, path: params[:path], tab: params[:tab],
                                 feature: params[:feature], signed_in_at: impersonating? ? nil : signed_in_at)
        offer = fu.offer
        # A platform admin viewing as someone sees what they would, recording nothing.
        offer = offer.merge(preview: true) if offer && impersonating?
        render json: { offer: offer }
      end

      # POST /api/v1/first_use/record  { screen, feature, act: shown | tour | video | article | ask | later | never }
      def record
        return head(:no_content) if impersonating?

        FirstUseOffer.record!(current_user, params[:screen].to_s, params[:act].to_s, feature_key: params[:feature])
        head :no_content
      rescue ArgumentError => e
        render json: { error: e.message }, status: :unprocessable_entity
      end

      # GET /api/v1/first_use/settings
      def settings
        render json: { enabled: Setting.get('Company', @company.id, Guide::FirstUse::COMPANY) != false,
                       paused_for_everyone: Guide::FirstUse.paused? }
      end

      # PUT /api/v1/first_use/settings  { enabled }
      def update_settings
        on = ActiveModel::Type::Boolean.new.cast(params[:enabled])
        Setting.set('Company', @company.id, Guide::FirstUse::COMPANY, on ? true : false)
        render json: { enabled: on, paused_for_everyone: Guide::FirstUse.paused? }
      end

      private

      def staff?
        current_user.platform_admin? || current_user.try(:super_admin?)
      end

      def require_admin!
        return if current_user&.effective_admin? || current_user&.role == 'manager'

        render json: { error: 'Only company admins can change this' }, status: :forbidden
      end
    end
  end
end
