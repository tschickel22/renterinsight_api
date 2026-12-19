# frozen_string_literal: true

module Api
  module V1
    # Forms picked together for one agreement: Quick Print on a deal, and the
    # builder when more than one template is chosen.
    class AgreementFormsController < ApplicationController
      before_action :set_company_scope

      # GET /api/v1/agreement_forms?deal_id=
      # The forms that can be printed, and the deal's unsent drafts of them.
      def index
        return unless authorize_action!('agreements', 'read')

        templates = AgreementTemplate.available_for_company(@company).where(status: 'active')
                                     .select { |t| Agreements::CombineForms.combinable?(t) }
                                     .sort_by { |t| [t.is_platform_template ? 1 : 0, t.name.to_s.downcase] }
        render json: {
          templates: templates.map do |t|
            { id: t.id, name: t.name, template_type: t.template_type, form_type: t.form_type, state_code: t.state_code,
              is_platform_template: t.is_platform_template }
          end,
          drafts: drafts
        }
      end

      # GET /api/v1/agreement_forms/dealer_signers
      # Who can sign for the dealership: the rep making it is often not the one who
      # signs (a GM does). Names and emails only, so it does not need user access.
      def dealer_signers
        return unless authorize_action!('agreements', 'read')

        people = @company.users.active.where(deleted_at: nil).where.not(email: [nil, '']).order(:first_name, :last_name)
        render json: { items: people.map { |u| { id: u.id, name: u.full_name, email: u.email, title: u.title.presence } } }
      end

      # POST /api/v1/agreement_forms/combine { template_ids: [] }
      def combine
        return unless authorize_action!('agreements', 'create')

        render json: Agreements::CombineForms.new(@company, params[:template_ids]).call
      rescue Agreements::CombineForms::NotPossible, Agreements::PdfJoiner::Error => e
        render json: { error: e.message }, status: :unprocessable_entity
      end

      private

      def drafts
        deal = params[:deal_id].present? && @company.deals.find_by(id: params[:deal_id])
        return [] unless deal

        @company.agreements.active.where(deal_id: deal.id, status: Agreement::STATUS_DRAFT).order(updated_at: :desc).filter_map do |a|
          next if a.metadata.to_h.values_at('packet', 'buyer_change_order').any?(&:present?)

          ids = Array(a.metadata.to_h['template_ids']).presence || [a.agreement_template_id].compact
          { id: a.id, title: a.title, template_ids: ids.map(&:to_i), updated_at: a.updated_at } if ids.any?
        end
      end
    end
  end
end
