module Public
  class FormsController < ApplicationController
    # Skip authentication for public forms
    skip_before_action :authenticate_user!, raise: false
    skip_before_action :authenticate, raise: false

    include AbuseRateLimit
    # Declared before set_form so a refused bot never reaches the database. A trade
    # show tablet submits many forms from one address, hence 20 in 10 minutes.
    abuse_limit to: 20, within: 10.minutes, only: :submit, name: 'form-submit'

    before_action :set_form
    
    def show
      # Anyone with the form link reaches this, so it gets the visitor's view
      # of the form, not the builder's configuration.
      response = @form.public_as_json

      # Include the company's active locations so the public form can offer
      # a "which location is closest to you?" picker when the admin left the
      # form's location_id unset. Hidden when the form is already bound to
      # a specific location (admin's choice wins — no need to ask the visitor)
      # or when the company has a single location (nothing to pick).
      if @form.location_id.blank?
        locations = @form.company.locations.active.order(:name)
        if locations.count > 1
          response['company_locations'] = locations.map do |l|
            { id: l.id, name: l.name, city: l.city, state: l.state }
          end
        end
      end

      # Resolved conversion-tracking IDs (company default, with the form's
      # location override applied per-key). Absent when nothing is configured.
      # Bound to a location => that location's effective config; unbound =>
      # company default. Consumed verbatim by the frontend tracking helper.
      tracking = @form.company.resolved_tracking(@form.location)
      response['tracking'] = tracking if tracking.present?

      render json: response
    end
    
    def submit
      Rails.logger.info "Form submission received for public_id: #{params[:public_id]}"

      # Parse the JSON body
      data = JSON.parse(request.body.read) rescue {}
      Rails.logger.info "Parsed submission data: #{data.inspect}"

      # CAPTCHA gate — pulled out of the submission data so it never lands in
      # the stored lead record. Fails closed if the form requires it and the
      # token is missing or invalid.
      if @form.captcha_required
        token = data.delete('captcha_token') || data.delete('captchaToken')
        unless TurnstileVerifier.verify(token, remote_ip: request.remote_ip)
          Rails.logger.warn "[Public::FormsController] Turnstile verification failed for form #{@form.id}"
          render json: { success: false, error: 'CAPTCHA verification failed. Please try again.' }, status: :forbidden and return
        end
      end

      # Marketing consent, pulled out of the submission data the same way the
      # CAPTCHA token is, so it never lands in the stored lead record as if it
      # were an answer to a question the dealer asked.
      #
      # Absence is refusal. An unchecked box sends nothing at all, and a forged
      # or replayed payload that omits the key is treated as no consent rather
      # than as consent, which is the only safe direction for this default.
      consent_raw = data.delete('marketing_consent')
      data.delete('marketingConsent').tap { |v| consent_raw = v if consent_raw.nil? }
      consented = @form.marketing_consent? &&
                  ActiveModel::Type::Boolean.new.cast(consent_raw) == true

      # The separate box for texts about this inquiry. Same rules: pulled out
      # of the answers, and absence is refusal.
      sms_raw = data.delete('sms_consent')
      data.delete('smsConsent').tap { |v| sms_raw = v if sms_raw.nil? }
      sms_consented = @form.sms_consent? &&
                      ActiveModel::Type::Boolean.new.cast(sms_raw) == true

      submission = @form.intake_submissions.build(
        data: data,
        ip_address: request.remote_ip,
        user_agent: request.user_agent,
        referrer: request.referrer,
        submitted_at: Time.current,
        marketing_consent: consented,
        # The wording copied as shown, not referenced, so editing the form later
        # cannot rewrite what this person agreed to.
        marketing_consent_text: (@form.resolved_marketing_consent_text if consented),
        marketing_consent_at: (Time.current if consented),
        sms_consent: sms_consented,
        sms_consent_text: (@form.resolved_sms_consent_text if sms_consented),
        sms_consent_at: (Time.current if sms_consented)
      )
      
      if submission.save
        Rails.logger.info "Submission saved with ID: #{submission.id}"
        Rails.logger.info "Lead created: #{submission.lead_created}, Lead ID: #{submission.lead_id}"
        
        # Force lead creation if it didn't happen automatically
        if !submission.lead_created && !submission.lead_id
          Rails.logger.info "Attempting manual lead creation..."
          lead = submission.create_lead_from_submission
          Rails.logger.info "Manual lead creation result: #{lead ? "Lead ID #{lead.id}" : "Failed"}"
          submission.reload
        end
        
        # A form that starts a credit application sends the buyer straight on
        # to it (CreditApplications::StartFromForm). A failure here still
        # leaves the lead, so the dealer can follow up by hand.
        application = start_credit_application(submission)

        render json: { 
          success: true, 
          message: @form.thank_you_message || 'Thank you for your submission!',
          redirect_url: (application&.code_failed ? nil : application&.signing_url) || @form.redirect_url,
          # token: the page opens the application in place, on the dealer's site.
          # code_failed: the code could not be texted; the page says the dealership
          # will reach out instead of a plain Thank you.
          credit_application: credit_application_answer(application),
          lead_created: submission.lead_created,
          submission_id: submission.id,
          # The buyer can keep talking with Quinn on the page (E96).
          # Not while they go on to a credit application.
          chat: (chat_after_form(submission) unless application)
        }.compact
      else
        Rails.logger.error "Submission failed: #{submission.errors.full_messages}"
        render json: { 
          success: false,
          errors: submission.errors.full_messages 
        }, status: :unprocessable_entity
      end
    rescue => e
      Rails.logger.error "Error processing submission: #{e.message}"
      Rails.logger.error e.backtrace.join("\n")
      render json: { success: false, error: 'Internal server error' }, status: :internal_server_error
    end
    
    private

    def credit_application_answer(application)
      return nil unless application
      return { code_failed: true, message: "We could not text your code. #{@form.company.name} will contact you to finish your application." } if application.code_failed

      { next_url: application.signing_url, token: application.token }
    end

    def start_credit_application(submission)
      return nil unless @form.starts_credit_application?

      CreditApplications::StartFromForm.call(form: @form, submission: submission)
    rescue StandardError => e
      Rails.logger.error("[Public::Forms] credit application not started for form #{@form.id}: #{e.class}: #{e.message}")
      nil
    end

    # Opens a website chat on the new lead when the dealer has the chat, so
    # the page can show it straight away: { key: } for the widget.
    def chat_after_form(submission)
      lead = submission.lead_id && @form.company.leads.find_by(id: submission.lead_id)
      return nil unless lead && ModuleAccessService.new(@form.company).module_enabled?(Assistant::Settings::CHAT_MODULE_KEY)

      conversation = Assistant::WebChat.after_form!(lead: lead, page_url: request.referrer)
      { key: conversation.visitor_token }
    rescue StandardError => e
      Rails.logger.warn("[Public::Forms] chat after form failed: #{e.class}: #{e.message}")
      nil
    end
    
    def set_form
      @form = IntakeForm.active.find_by!(public_id: params[:public_id])
    rescue ActiveRecord::RecordNotFound
      render json: { error: 'Form not found or inactive' }, status: :not_found
    end
  end
end
