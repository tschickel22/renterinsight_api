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
      before_action :set_record, only: %i[start_options start]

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

        people = CreditApplications::StartForRecord.people_for(@record).map { |p| p[:contact] }
        allowed = people.select { |p| p.is_a?(Contact) }.map(&:id)
        # On a lead the person is the lead itself (people_for), not a contact.
        contact = people.find { |p| p.id == params[:contact_id].to_i }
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

      # POST /api/v1/credit_applications/new_customer
      #   first_name, last_name, email, phone
      # New Application on the Agreements page, for someone typed in (Tom,
      # 2026-12-08): staff taking an application have a customer, so a customer
      # and contact are made, not a lead. Someone already here by email or
      # mobile is used instead of a second copy.
      def new_customer
        return unless authorize_action!('agreements', 'create')

        first = params[:first_name].to_s.strip
        last = params[:last_name].to_s.strip
        email = params[:email].to_s.strip.downcase.presence
        phone = params[:phone].to_s.strip
        return render(json: { error: 'Enter their first and last name.' }, status: :unprocessable_entity) if first.blank? || last.blank?
        unless phone.gsub(/\D/, '').length.between?(10, 11)
          return render(json: { error: 'Enter their mobile number. We text a code to it so only they can open the application.' }, status: :unprocessable_entity)
        end

        existing = CreditApplications::ConvertLead.matching_contact(@company, email: email, phone: phone)
        return render(json: { entity_type: 'Contact', entity_id: existing.id, existing: true, name: [existing.first_name, existing.last_name].compact.join(' ') }) if existing

        contact = ActiveRecord::Base.transaction do
          account = @company.accounts.create!(name: "#{first} #{last}", status: 'active', email: email, phone: phone,
                                              owner_id: current_user.id, location_id: Current.location_id)
          @company.contacts.create!(first_name: first, last_name: last, email: email, phone: phone, account_id: account.id,
                                    owner_id: current_user.id, location_id: Current.location_id, is_primary: true)
        end
        render json: { entity_type: 'Contact', entity_id: contact.id, existing: false, name: "#{first} #{last}" }, status: :created
      rescue ActiveRecord::RecordInvalid => e
        render json: { error: e.record.errors.full_messages.to_sentence }, status: :unprocessable_entity
      end

      # GET /api/v1/credit_applications/for_lead?lead_id=1
      # The lead page links to an application the lead started; nothing shows
      # when there is none (Tom, 2026-12-08).
      def for_lead
        return unless authorize_action!('agreements', 'read')

        lead = @company.leads.find_by(id: params[:lead_id])
        return render(json: { error: 'Not found' }, status: :not_found) unless lead

        apps = lead.agreements.credit_applications.where.not(status: Agreement::STATUS_VOIDED).order(created_at: :desc).limit(10)
        render json: { applications: apps.map { |a|
          { id: a.id, title: a.title, status: a.status, created_at: a.created_at, completed_at: a.completed_at,
            code_not_sent: a.metadata.to_h['code_not_sent'] == true }
        } }
      end

      # POST /api/v1/credit_applications/:id/send_again
      #   signer_id, email, phone
      # From the application's menu: fix the mobile or email and send the link
      # again (Tom, 2026-12-08; for a website application whose code could not
      # be texted). The person's record is corrected too.
      def send_again
        return unless authorize_action!('agreements', 'update')

        agreement = @company.agreements.credit_applications.find_by(id: params[:id])
        return render(json: { error: 'Not found' }, status: :not_found) unless agreement
        if agreement.status.in?([Agreement::STATUS_COMPLETED, Agreement::STATUS_VOIDED])
          return render(json: { error: 'This application is already finished or voided.' }, status: :unprocessable_entity)
        end

        signer = agreement.agreement_signers.find_by(id: params[:signer_id]) || agreement.agreement_signers.order(:signing_order, :id).first
        email = params[:email].to_s.strip.downcase
        phone = params[:phone].to_s.strip
        return render(json: { error: 'Enter their mobile number.' }, status: :unprocessable_entity) unless phone.gsub(/\D/, '').length.between?(10, 11)
        return render(json: { error: 'That email does not look right.' }, status: :unprocessable_entity) if email.present? && !email.match?(URI::MailTo::EMAIL_REGEXP)

        phone_changed = phone.gsub(/\D/, '').last(10) != signer.phone.to_s.gsub(/\D/, '').last(10)
        signer.update!({ email: email, phone: phone }.merge(phone_changed ? { phone_code_digest: nil, phone_code_sent_at: nil, phone_code_attempts: 0 } : {}))
        person = signer.signable
        person.update!(email: email.presence || person.email, phone: phone) if person.is_a?(Contact) || person.is_a?(Lead)
        agreement.update_columns(metadata: agreement.metadata.to_h.except('code_not_sent'))
        AgreementAuditLog.log!(agreement, 'signer_contact_updated', agreement_signer: signer, performed_by: current_user,
                                                                     metadata: { 'via' => 'send_again', 'phone_changed' => phone_changed })

        sent = CreditApplications::Messages.new(signer).invite![:sent]
        return render(json: { error: 'We could not send it. Check the email and mobile number and try again.' }, status: :unprocessable_entity) if sent.empty?

        render json: { sent: sent, email: signer.email.presence, phone: CreditApplications::PhoneCheck.masked(signer.phone) }
      rescue ActiveRecord::RecordInvalid => e
        render json: { error: e.record.errors.full_messages.to_sentence }, status: :unprocessable_entity
      end

      private

      def set_record
        @record = case params[:entity_type].to_s
                  when 'Deal' then @company.deals.find_by(id: params[:entity_id])
                  when 'Account' then @company.accounts.find_by(id: params[:entity_id])
                  when 'Contact' then @company.contacts.where(is_deleted: [false, nil]).find_by(id: params[:entity_id])
                  when 'Lead' then @company.leads.find_by(id: params[:entity_id])
                  end
        render json: { error: 'Not found' }, status: :not_found unless @record
      end
    end
  end
end
