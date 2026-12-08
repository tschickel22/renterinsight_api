# frozen_string_literal: true

module Api
  module V1
    # New application on a deal's or account's Agreements & Applications tab
    # (Tom, 2026-12-08). Send it to the person, or have them fill it in here.
    class CreditApplicationsController < ApplicationController
      include FeatureGating
      before_action :set_company_scope
      # Only for dealers with Credit Applications turned on (Tom, 2026-12-08).
      require_module! 'finance.applications'
      before_action :set_record

      # GET /api/v1/credit_applications/start_options?entity_type=Deal&entity_id=1
      def start_options
        return unless authorize_action!('agreements', 'create')

        # One application, the one the dealer's website uses, else the standard
        # (Tom, 2026-12-08: offering two was confusing).
        templates = CreditApplications::StartForRecord.templates_for(@company).to_a
        default = CreditApplications::StartForRecord.default_template(@company, templates)
        render json: {
          templates: [default].compact.map do |t|
            { id: t.id, name: t.name,
              co_applicant: CreditApplications::CoApplicant.slot?(t) }
          end,
          default_template_id: default&.id,
          # A co-applicant typed in is made the deal's Co-Buyer only when it has none.
          new_co_applicant_becomes_co_buyer: CreditApplications::StartForRecord.makes_co_buyer?(@record),
          people: CreditApplications::StartForRecord.people_for(@record).map do |p|
            c = p[:contact]
            { contact_id: c.id, name: [c.first_name, c.last_name].compact.join(' '), role: p[:role],
              email: c.email, phone: c.phone }
          end
        }
      end

      # POST /api/v1/credit_applications/start
      #   entity_type, entity_id, template_id, contact_id, delivery (send|here)
      def start
        return unless authorize_action!('agreements', 'create')

        templates = CreditApplications::StartForRecord.templates_for(@company)
        template = templates.find_by(id: params[:template_id])
        return render(json: { error: 'Choose a credit application.' }, status: :unprocessable_entity) unless template

        allowed = CreditApplications::StartForRecord.people_for(@record).map { |p| p[:contact].id }
        contact = @company.contacts.find_by(id: params[:contact_id]) if allowed.include?(params[:contact_id].to_i)
        return render(json: { error: 'Choose who is applying.' }, status: :unprocessable_entity) unless contact

        # A typed-in co-applicant is saved only if the application opens.
        result = ActiveRecord::Base.transaction do
          co_contact = nil
          if params[:co_new].present?
            co_contact = CreditApplications::StartForRecord.new_co_applicant!(@record, **params.require(:co_new).permit(:first_name, :last_name, :email, :phone).to_h.symbolize_keys)
          elsif params[:co_contact_id].present?
            co_contact = @company.contacts.find_by(id: params[:co_contact_id]) if allowed.include?(params[:co_contact_id].to_i)
            raise CreditApplications::StartForRecord::Problem, 'Choose who is applying with them.' unless co_contact
          end

          CreditApplications::StartForRecord.call(record: @record, template: template, contact: contact,
                                                  delivery: params[:delivery].to_s, user: current_user, co_contact: co_contact)
        end
        render json: { agreement_id: result.agreement.id, signer_id: result.signer.id, sent: result.sent, signing_url: result.signing_url,
                       co_applicant: result.co_signer && { name: result.co_signer.name, sent: result.co_sent,
                                                           signer_id: result.co_signer.id, signing_url: result.co_signing_url } }
      rescue CreditApplications::StartForRecord::Problem => e
        render json: { error: e.message }, status: :unprocessable_entity
      end

      private

      def set_record
        @record = case params[:entity_type].to_s
                  when 'Deal' then @company.deals.find_by(id: params[:entity_id])
                  when 'Account' then @company.accounts.find_by(id: params[:entity_id])
                  end
        render json: { error: 'Not found' }, status: :not_found unless @record
      end
    end
  end
end
