module Public
  class AgreementSigningController < ApplicationController
    skip_before_action :authenticate
    include AbuseRateLimit
    # A code texts the dealer's number: a handful per application, not a loop.
    # Tries at the code are capped per code too (PhoneCheck::MAX_TRIES).
    abuse_limit to: 5, within: 10.minutes, only: :send_code, name: 'sign-send-code', by: -> { params[:token].to_s }
    abuse_limit to: 30, within: 10.minutes, only: :send_code, name: 'sign-send-code-ip'
    abuse_limit to: 30, within: 10.minutes, only: :verify_code, name: 'sign-verify-code'
    abuse_limit to: 3, within: 10.minutes, only: :finish_later, name: 'sign-finish-later', by: -> { params[:token].to_s }
    abuse_limit to: 5, within: 10.minutes, only: :add_co_applicant, name: 'sign-co-applicant', by: -> { params[:token].to_s }

    before_action :find_signer
    before_action :validate_agreement_status, except: [:show, :download]
    # A website credit application opens only for the browser that passed the
    # code texted to the signer's phone (CreditApplications::PhoneCheck).
    before_action :require_phone_pass, except: [:show, :send_code, :verify_code]

    # GET /sign/:token
    def show
      return sensitive_closed if sensitive_completed?
      return phone_check_page unless phone_passed?

      company = @agreement.company

      # Determine signer's index in the ordered list (matches field_placements signerIndex)
      ordered_signers = @agreement.agreement_signers.order(:signing_order, :id)
      current_signer_index = ordered_signers.index { |s| s.id == @signer.id } || 0

      # Resolve branding waterfall: Location → Company → Platform
      branding = resolve_branding(company, @agreement.location_id)

      # Resolve effective document URL: sealed (completed) > merged PDF > single upload > first from array
      effective_doc_url = if @agreement.status == Agreement::STATUS_COMPLETED && @agreement.sealed_document_url.present?
        @agreement.sealed_document_url
      else
        @agreement.document_url.presence ||
          (@agreement.document_urls.is_a?(Array) ? @agreement.document_urls.first : nil)
      end

      render json: {
        agreement: {
          id: @agreement.id,
          title: @agreement.title,
          description: @agreement.description,
          agreement_number: @agreement.agreement_number,
          status: @agreement.status,
          document_url: PrivateFiles.url(effective_doc_url),
          document_urls: @agreement.document_urls_links,
          content: @agreement.content,
          content_type: @agreement.content_type || (@agreement.document_urls.present? ? 'upload' : 'editor'),
          field_placements: combined_field_placements(@agreement),
          merge_field_values: build_combined_merge_values,
          message_to_signers: @agreement.message_to_signers,
          expires_at: @agreement.expires_at,
          # A credit application has no print-to-read copy: its answers are for the dealer only.
          printable: printable?,
          created_at: @agreement.created_at
        },
        signer: {
          id: @signer.id,
          name: @signer.name,
          email: @signer.email,
          # Shown on Finish later, to confirm where the link goes. Past the
          # code (or at the desk) only, so it is their own number.
          phone: @signer.phone,
          # At the dealer's desk now: Finish later may correct the mobile too.
          in_person: @signer.in_person_until.present? && @signer.in_person_until.future?,
          role: @signer.role,
          status: @signer.status,
          signing_order: @signer.signing_order,
          signer_index: current_signer_index,
          signed_at: @signer.signed_at
        },
        # Answers this signer saved part-way (finish later). Only a website
        # application keeps them, and only past the phone code.
        saved_values: (@agreement.phone_check_required? ? @signer.draft_answers : nil),
        # A credit application with a co-applicant part asks the applicant,
        # before they sign, whether anyone is applying with them.
        co_applicant: co_applicant_json(ordered_signers, current_signer_index),
        all_signers: ordered_signers.map { |s|
          { id: s.id, name: s.name, role: s.role, status: s.status, signing_order: s.signing_order, signed_at: s.signed_at }
        },
        company: {
          name: branding[:company_name],
          logo: branding[:logo_url],
          primary_color: branding[:primary_color]
        }
      }
    end

    # POST /sign/:token/view
    def view_agreement
      @signer.view!(request.remote_ip, request.user_agent)
      render json: { success: true }
    end

    # POST /sign/:token/sign
    def sign
      signature_url = params[:signature_url] || params[:signature_data]
      signature_method = params[:signature_method]
      initials_url = params[:initials_url] || params[:initials_data]

      # A signer draws (a data URI) or types (plain text). A URL here would be
      # fetched and stamped into the PDF from wherever it pointed.
      if [signature_url, initials_url].any? { |v| v.to_s.match?(%r{\A[a-z][a-z0-9+.-]*://}i) }
        return render json: { error: 'Signature must be drawn or typed' }, status: :unprocessable_entity
      end

      if @signer.requires_signature? && signature_url.blank? && params[:typed_signature].blank?
        return render json: { error: 'Signature is required' }, status: :unprocessable_entity
      end

      # CRITICAL: Save field values BEFORE sign! because sign! may trigger
      # complete! → SealAgreementJob which needs these values to stamp onto the PDF.
      # In dev/test, SealAgreementJob.perform_now runs synchronously inside sign!.
      if params[:field_values].present?
        signer_values = params[:field_values].to_unsafe_h rescue params[:field_values].to_h
        if @agreement.sensitive?
          # Encrypted, never sent to the other signers, cleared once the PDF is sealed.
          @agreement.add_sensitive_answers!(signer_values)
        else
          existing = @agreement.merge_field_values || {}
          @agreement.update!(merge_field_values: existing.merge(signer_values))
        end
      end

      # The answers are in the agreement now: drop the part-way copy.
      @signer.update_columns(draft_values: nil) if @signer.draft_values.present?

      result = @signer.sign!(
        signature_url: signature_url,
        signature_method: signature_method,
        initials_url: initials_url,
        initials_method: params[:initials_method],
        typed_signature: params[:typed_signature],
        typed_initials: params[:typed_initials],
        signature_font: params[:signature_font],
        ip_address: request.remote_ip,
        user_agent: request.user_agent
      )

      if result
        agreement = @agreement.reload
        completed = agreement.status == Agreement::STATUS_COMPLETED
        render json: {
          success: true,
          agreement_status: agreement.status,
          completed: completed,
          message: if agreement.sensitive?
                     "Thank you for signing. #{agreement.company.name} has your signed application."
                   elsif completed
                     'All signers have signed. Your completed document is ready for download.'
                   else
                     'Thank you for signing! You will receive the fully signed document by email once all signers have completed.'
                   end
        }
      else
        render json: { error: 'Unable to sign. This agreement may have already been signed or declined.' }, status: :unprocessable_entity
      end
    end

    # POST /sign/:token/send_code
    # Texts the 6-digit code to the phone on the signer (never to a number sent here).
    def send_code
      return render(json: { error: 'Not needed for this document' }, status: :unprocessable_entity) unless @agreement.phone_check_required?

      result = CreditApplications::PhoneCheck.new(@signer).send_code!
      render json: result, status: result[:success] ? :ok : :unprocessable_entity
    end

    # POST /sign/:token/verify_code
    def verify_code
      return render(json: { error: 'Not needed for this document' }, status: :unprocessable_entity) unless @agreement.phone_check_required?

      result = CreditApplications::PhoneCheck.new(@signer).verify!(params[:code], ip: request.remote_ip)
      render json: result, status: result[:success] ? :ok : :unprocessable_entity
    end

    # POST /sign/:token/progress
    # Saves answers part-way, encrypted on the signer, so a buyer can finish
    # later. Only this signer's own boxes are kept.
    def save_progress
      return render(json: { error: 'Not available for this document' }, status: :unprocessable_entity) unless @agreement.phone_check_required?

      values = save_progress_values
      render json: { success: true, saved: values.size, saved_at: Time.current }
    end

    # POST /sign/:token/finish_later
    # Saves what they have and sends the link to finish, by email and text,
    # in plain words (CreditApplications::Messages).
    def finish_later
      return render(json: { error: 'Not available for this document' }, status: :unprocessable_entity) unless @agreement.phone_check_required?

      save_progress_values
      problem = update_finish_later_contact
      return render(json: { error: problem }, status: :unprocessable_entity) if problem

      result = CreditApplications::Messages.new(@signer).finish_later!
      # Back to the texted code from here on (Tom, 2026-12-08). Saved at the
      # desk, the half-hour in-person window used to stay open, so the link
      # just emailed would open without the code from anywhere until it lapsed.
      @signer.update_columns(in_person_until: nil) if @signer.in_person_until.present?
      render json: { success: true, sent: result[:sent], email: @signer.email,
                     phone: CreditApplications::PhoneCheck.masked(@signer.phone) }
    end

    # POST /sign/:token/co_applicant
    # The applicant adds the person applying with them, before signing. They
    # become the second signer and get their own link and code.
    def add_co_applicant
      unless CreditApplications::CoApplicant.can_add?(@agreement, @signer)
        return render json: { error: 'A co-applicant cannot be added to this application.' }, status: :unprocessable_entity
      end

      name = [params[:first_name], params[:last_name]].map { |v| v.to_s.strip }.compact_blank.join(' ')
      co = CreditApplications::CoApplicant.add!(@agreement, { name: name, email: params[:email], phone: params[:phone] })
      AgreementAuditLog.log!(@agreement, 'co_applicant_added', agreement_signer: @signer, ip_address: request.remote_ip)
      result = CreditApplications::Messages.new(co).co_invite!(@signer.name)
      render json: { success: true, name: co.name, phone: CreditApplications::PhoneCheck.masked(co.phone), sent: result[:sent] }
    rescue CreditApplications::CoApplicant::Problem => e
      render json: { error: e.message }, status: :unprocessable_entity
    end

    # POST /sign/:token/decline
    def decline
      reason = params[:decline_reason] || params[:reason]
      unless reason.present?
        return render json: { error: 'Decline reason is required' }, status: :unprocessable_entity
      end

      if @signer.decline!(reason, request.remote_ip, request.user_agent)
        render json: { success: true }
      else
        render json: { error: 'Unable to decline' }, status: :unprocessable_entity
      end
    end

    # GET /sign/:token/download
    def download
      return sensitive_closed if sensitive_completed?

      unless @agreement.status == Agreement::STATUS_COMPLETED
        return render json: {
          error: 'Document not ready yet',
          message: 'The signed document will be available once all signers have completed. You will receive it by email.',
          agreement_status: @agreement.status
        }, status: :accepted
      end

      # If completed but not yet sealed, the background job is still running
      unless @agreement.sealed_document_url.present?
        return render json: {
          error: 'Document is being sealed',
          message: 'The signed document is being prepared. Please try again in a few moments.',
          agreement_status: @agreement.status,
          retry_after: 3
        }, status: :accepted
      end

      url = PrivateFiles.url(@agreement.sealed_document_url, filename: "#{@agreement.agreement_number}.pdf",
                                                            disposition: 'attachment')

      AgreementAuditLog.log!(
        @agreement, AgreementAuditLog::ACTION_DOWNLOADED,
        agreement_signer: @signer,
        ip_address: request.remote_ip,
        user_agent: request.user_agent,
        performed_by: @signer
      )

      render json: { url: url }
    end

    # GET /sign/:token/print
    # The agreement as it stands, filled in and drawn into its real PDF, so a signer
    # can print it and read it on paper before signing. The same copy the dealer
    # prints; a signed one is downloaded instead (validate_agreement_status).
    def print_copy
      unless printable?
        return render json: { error: "This document can't be printed from here. #{@agreement.company.name} can give you a copy." },
                      status: :forbidden
      end

      pdf = AgreementPdfService.new(@agreement).print_copy_pdf
      return render json: { error: 'This agreement has no PDF to print' }, status: :not_found if pdf.blank?

      AgreementAuditLog.log!(
        @agreement, AgreementAuditLog::ACTION_DOWNLOADED,
        agreement_signer: @signer,
        ip_address: request.remote_ip,
        user_agent: request.user_agent,
        performed_by: @signer,
        metadata: { 'via' => 'print_before_signing' }
      )
      send_data pdf, type: 'application/pdf', disposition: 'inline', filename: "#{@agreement.agreement_number}.pdf"
    end

    private

    # A sensitive agreement (credit application) is left out: its print copy carries
    # every signer's answers, and no signer sees another's.
    def printable?
      !@agreement.sensitive?
    end


    # Merge both placement columns — AcroForm fields (field_placements) and
    # builder/custom fields (merge_field_placements) into a single array.
    # CRITICAL: merge_field_placements (builder edits) takes priority over
    # field_placements (template copy). The builder always saves the complete
    # set to merge_field_placements, so when both exist with the same ID,
    # the builder version wins.
    def combined_field_placements(agreement)
      fp = agreement.field_placements || []
      mfp = agreement.merge_field_placements || []
      (mfp + fp).uniq { |p| p = p.stringify_keys; p['id'] || "#{p['fieldKey']}_#{p['page'] || p['pageIndex']}_#{p['x']}_#{p['y']}" }
    end

    # A signed credit application is not handed out again through a signing link
    # (every signer, a non-applicant spouse included, has one): the dealer shares it.
    def sensitive_completed?
      @agreement.sensitive? && @agreement.status == Agreement::STATUS_COMPLETED
    end

    def sensitive_closed
      render json: { error: "This document has been signed. #{@agreement.company.name} has the signed copy; ask them if you need one.",
                     status: @agreement.status }, status: :gone
    end

    def co_applicant_json(ordered_signers, index)
      return nil unless @agreement.phone_check_required? && CreditApplications::CoApplicant.slot?(@agreement)

      co = ordered_signers[CreditApplications::CoApplicant::INDEX]
      { can_add: CreditApplications::CoApplicant.can_add?(@agreement, @signer),
        name: (co&.name if index.zero?) }
    end

    def save_progress_values
      raw = params[:field_values].respond_to?(:to_unsafe_h) ? params[:field_values].to_unsafe_h : params[:field_values].to_h
      mine = own_field_keys
      values = raw.to_h.select { |k, _| mine.include?(k.to_s) }.transform_values(&:to_s)
      @signer.save_draft!(values) if values.any?
      values
    end

    # Finish later asks where to send the link (Tom, 2026-12-08): the record's
    # details can be old or wrong, and the link is how they get back in.
    # The email can change any time, since they are already past the code.
    # The mobile changes only at the dealer's desk, where staff are there:
    # from a link, a new number would move the code to someone else's phone.
    # At the desk the contact on file is corrected too.
    # @return [String, nil] what is wrong, or nil
    def update_finish_later_contact
      email = params[:email].to_s.strip.downcase.presence
      phone = params[:phone].to_s.strip.presence
      return nil if email.nil? && phone.nil?
      return 'Enter an email address like name@example.com.' if email && !email.match?(URI::MailTo::EMAIL_REGEXP)

      in_person = @signer.in_person_until.present? && @signer.in_person_until.future?
      digits = ->(v) { v.to_s.gsub(/\D/, '').sub(/\A1(?=\d{10}\z)/, '') }
      changes = {}
      changes[:email] = email if email && email != @signer.email.to_s.downcase
      if phone && digits.call(phone) != digits.call(@signer.phone)
        return 'Enter a 10-digit mobile number.' unless digits.call(phone).length == 10
        return 'To change your mobile number, ask the dealership.' unless in_person

        changes.merge!(phone: phone, phone_code_digest: nil, phone_code_sent_at: nil, phone_code_attempts: 0)
      end
      return nil if changes.empty?

      @signer.update!(changes)
      contact = @signer.signable
      if in_person && contact.is_a?(Contact) && contact.company_id == @agreement.company_id
        contact.update(changes.slice(:email, :phone))
      end
      AgreementAuditLog.log!(@agreement, 'signer_contact_updated', agreement_signer: @signer, ip_address: request.remote_ip,
                                                                   metadata: { 'fields' => changes.slice(:email, :phone).keys.map(&:to_s),
                                                                               'in_person' => in_person })
      nil
    end

    def phone_passed?
      return true if @signer.in_person_until&.future? # at the dealer's desk, signed in there

      CreditApplications::PhoneCheck.passed?(@signer, request.headers['X-Signer-Pass'])
    end

    def require_phone_pass
      return if phone_passed?

      render json: { error: 'Enter the code we texted you first.', phone_check_required: true }, status: :forbidden
    end

    # What the page shows before the code: who it is from and where the code
    # goes, nothing of the application itself.
    def phone_check_page
      branding = resolve_branding(@agreement.company, @agreement.location_id)
      render json: {
        phone_check: { required: true, phone_hint: CreditApplications::PhoneCheck.masked(@signer.phone),
                       # A code went out moments ago (the form sends one): ask for it straight away.
                       code_sent: @signer.phone_code_digest.present? &&
                                  @signer.phone_code_sent_at&.after?(CreditApplications::PhoneCheck::CODE_MINUTES.minutes.ago) || false },
        agreement: { id: @agreement.id, title: @agreement.title, status: @agreement.status },
        signer: { id: @signer.id, first_name: @signer.name.to_s.split.first, status: @signer.status },
        company: { name: branding[:company_name], logo: branding[:logo_url], primary_color: branding[:primary_color] }
      }
    end

    # The boxes this signer fills in, by the key the signing page sends.
    def own_field_keys
      ordered = @agreement.agreement_signers.order(:signing_order, :id)
      index = ordered.index { |s| s.id == @signer.id } || 0
      combined_field_placements(@agreement).filter_map do |p|
        p = p.to_h.stringify_keys
        next unless p['isSignerField'] && p['signerIndex'].to_i == index

        keys = [(p['fieldKey'].presence || p['id']).to_s]
        # A step-by-step yes/no that is not on the PDF ("Do you have a second
        # job?"), kept with the saved answers so it comes back on return.
        gate = p['askFirst'].is_a?(Hash) ? p['askFirst']['id'].to_s : ''
        keys << "gate.#{gate}" if gate.match?(/\A[a-z0-9_]+\z/)
        keys
      end.flatten.to_set
    end

    def find_signer
      @signer = AgreementSigner.find_by!(access_token: params[:token])
      @agreement = @signer.agreement
    rescue ActiveRecord::RecordNotFound
      render json: { error: 'Agreement not found or link has expired' }, status: :not_found
    end

    def validate_agreement_status
      if @agreement.status.in?(%w[voided expired completed declined])
        render json: {
          error: "This agreement is #{@agreement.status}",
          status: @agreement.status
        }, status: :gone
      end
    end

    def resolve_branding(company, location_id)
      branding = { company_name: 'Platform DMS', logo_url: nil, primary_color: '#3b82f6' }

      # Platform
      platform_b = Setting.get('Platform', 0, 'branding', {})
      merge_brand!(branding, platform_b) if platform_b.is_a?(Hash)

      # Company
      if company
        company_b = Setting.get('Company', company.id, 'branding', {})
        merge_brand!(branding, company_b) if company_b.is_a?(Hash)
        branding[:company_name] = company.name if company.name.present?
      end

      # Location (highest priority)
      if location_id.present?
        location_b = Setting.get('Location', location_id, 'branding', {})
        merge_brand!(branding, location_b) if location_b.is_a?(Hash)
      end

      # Ensure logo is absolute URL
      if branding[:logo_url].present? && !branding[:logo_url].start_with?('http')
        api_base = ENV['RAILS_API_URL'] || 'https://localhost:3001'
        branding[:logo_url] = "#{api_base}#{branding[:logo_url]}"
      end

      branding
    end

    # Combine ALL value sources into one hash for the signing view:
    # 1. Live-resolved merge fields from linked entities (most reliable)
    # 2. Stored merge_field_values (fallback)
    # 3. Custom field values with 'custom.' prefix
    def build_combined_merge_values
      combined = {}
      company = @agreement.company

      # 1. Resolve live values from linked entities
      contact = company.contacts.find_by(id: @agreement.contact_id) if @agreement.contact_id.present?
      account = company.accounts.find_by(id: @agreement.account_id) if @agreement.account_id.present?
      deal = company.deals.find_by(id: @agreement.deal_id) if @agreement.deal_id.present?
      vehicle = nil
      if deal&.respond_to?(:vehicle_id) && deal.vehicle_id.present?
        vehicle = company.vehicles.find_by(id: deal.vehicle_id)
      end

      if contact
        combined['contact.first_name'] = contact.first_name.to_s
        combined['contact.last_name'] = contact.last_name.to_s
        combined['contact.full_name'] = [contact.first_name, contact.last_name].compact.join(' ')
        combined['contact.email'] = contact.email.to_s
        combined['contact.phone'] = contact.phone.to_s
        combined['contact.mobile_phone'] = (contact.try(:mobile_phone) || contact.try(:cell_phone)).to_s
        combined['contact.street'] = (contact.try(:street) || contact.try(:address)).to_s
        combined['contact.city'] = contact.try(:city).to_s
        combined['contact.state'] = contact.try(:state).to_s
        combined['contact.zip'] = (contact.try(:zip) || contact.try(:postal_code)).to_s
      end

      if account
        combined['account.name'] = account.name.to_s
      end

      if deal
        combined['deal.name'] = (deal.respond_to?(:title) ? deal.title : deal.name).to_s
        combined['deal.amount'] = (deal.respond_to?(:amount) ? deal.amount : deal.try(:value)).to_s
        combined['deal.owner_name'] = deal.respond_to?(:owner) ? [deal.owner&.first_name, deal.owner&.last_name].compact.join(' ') : ''
      end

      if vehicle
        combined['vehicle.make'] = vehicle.try(:make).to_s
        combined['vehicle.model'] = vehicle.try(:model).to_s
        combined['vehicle.year'] = vehicle.try(:year).to_s
        combined['vehicle.vin'] = (vehicle.try(:vin) || vehicle.try(:serial_number)).to_s
        combined['vehicle.stock_number'] = vehicle.try(:stock_number).to_s
        combined['vehicle.condition'] = vehicle.try(:condition)&.titleize.to_s
        combined['vehicle.sections'] = vehicle.try(:sections).to_s
        combined['vehicle.bedrooms'] = vehicle.try(:bedrooms).to_s
        combined['vehicle.bathrooms'] = (vehicle.try(:bathrooms) || vehicle.try(:baths)).to_s
        combined['vehicle.length'] = vehicle.try(:length).to_s
        combined['vehicle.width'] = vehicle.try(:width).to_s
        combined['vehicle.exterior_color'] = (vehicle.try(:exterior_color) || vehicle.try(:color)).to_s
        combined['vehicle.price'] = (vehicle.try(:price) || vehicle.try(:msrp) || vehicle.try(:sale_price)).to_s
      end

      combined['company.name'] = company.name.to_s
      combined['company.email'] = company.try(:email).to_s
      dealer_location = ::Agreements::DealerContact.location_id_for(@agreement, deal: deal)
      combined['company.phone'] = ::Agreements::DealerContact.phone(company, location_id: dealer_location).to_s
      combined['company.address'] = ::Agreements::DealerContact.address(company, location_id: dealer_location).to_s
      combined['date.today'] = Date.today.strftime('%m/%d/%Y')
      combined['date.current_year'] = Date.today.year.to_s

      # 1b. Flatten deal line items into indexed keys (deal.line_items[i].field)
      #     so bulk-dropped table rows on the template resolve to real items.
      #     See Agreements::LineItemValuesFlattener.
      ::Agreements::LineItemValuesFlattener.apply!(combined, deal) if deal

      # 2. Merge stored values — OVERRIDE live-resolved values because these
      #    include signer-entered text inputs and preparer-set values which
      #    should take precedence over auto-resolved entity data.
      if @agreement.merge_field_values.present?
        @agreement.merge_field_values.each do |key, value|
          next if value.nil? || value.to_s.strip.empty?
          combined[key] = value.to_s
        end
      end

      # 3. Add custom field values with 'custom.' prefix
      if @agreement.custom_field_values.present?
        @agreement.custom_field_values.each do |key, value|
          next if value.nil? || value.to_s.strip.empty?
          # A signer's saved answer to this box wins over what the preparer started.
          next if @agreement.merge_field_values.to_h["custom.#{key}"].to_s.strip.present?

          combined["custom.#{key}"] = value.to_s
        end
      end

      # The dealer logo always comes from Location / Company branding, never
      # from a stored value.
      combined[::Agreements::DealerLogo::KEY] = ::Agreements::DealerLogo.for_agreement(@agreement, deal: deal)

      # Remove empty string values
      combined.reject { |_, v| v.blank? }
    end

    def merge_brand!(target, source)
      s = source.stringify_keys
      target[:company_name]  = s['companyName']  if s['companyName'].present?
      target[:logo_url]      = s['logo']         if s['logo'].present?
      target[:primary_color] = s['primaryColor'] if s['primaryColor'].present?
    end
  end
end
