module Api
  module V1
    class AgreementsController < ApplicationController
      before_action :set_company_scope
      before_action :set_agreement, only: [
        :show, :update, :destroy, :send_agreement, :sign_in_person, :void, :remind, :remind_signer,
        :duplicate, :save_as_template, :audit_log, :download, :print_copy, :certificate, :prepare_signature, :preparer_sign,
        :add_signer, :update_signer, :remove_signer, :add_attachment, :remove_attachment,
        :calculate, :vision_scan, :upload_signed_document,
        :list_custom_fields, :add_custom_field, :update_custom_field, :remove_custom_field,
        :rebuild_from_deal_sheet, :validate_formula_field, :share_options, :locked_copy, :renew_sharing, :send_password, :share
      ]
      # A credit application's PDF and answers: company and platform admins, and
      # roles granted Credit Applications: Read (CreditApplications::Access).
      before_action :require_credit_application_access, only: [
        :download, :print_copy, :share_options, :locked_copy, :renew_sharing, :send_password, :share, :certificate,
        # Copies carry the answers, and signing in person shows them on screen.
        :duplicate, :save_as_template, :sign_in_person
      ]

      SORTABLE_COLUMNS = %w[agreement_number title status category created_at expires_at].freeze

      # GET /api/v1/agreements
      def index
        return unless authorize_action!('agreements', 'read')

        agreements = @company.agreements.active

        # RBAC location filtering
        if current_user.uses_rbac? && !current_user.effective_admin?
          location_ids = permission_service&.accessible_location_ids
          agreements = agreements.where(location_id: location_ids) if location_ids&.any?
        end

        # Location selector filter
        agreements = agreements.for_current_location if Current.location_filtered?

        # Entity filter (explicit columns)
        if params[:entity_type].present? && params[:entity_id].present?
          agreements = agreements.for_entity(params[:entity_type], params[:entity_id])
        end
        agreements = agreements.for_contact(params[:contact_id]) if params[:contact_id].present?
        agreements = agreements.for_account(params[:account_id]) if params[:account_id].present?
        agreements = agreements.for_deal(params[:deal_id]) if params[:deal_id].present?

        # Category & prepared_by filters (apply before stats)
        agreements = agreements.by_category(params[:category]) if params[:category].present?
        # The list's Category filter sends the category's id, and an agreement
        # keeps its category by name. It used to be ignored (Tom, 2026-12-08).
        if params[:category_id].present?
          name = @company.agreement_categories.where(is_deleted: false).find_by(id: params[:category_id])&.name
          agreements = name ? agreements.where('LOWER(agreements.category) = ?', name.downcase) : agreements.none
        end
        agreements = agreements.where(prepared_by_id: params[:prepared_by_id]) if params[:prepared_by_id].present?
        # Agreements or Applications (credit applications), before stats too.
        case params[:kind]
        when 'applications' then agreements = agreements.credit_applications
        when 'agreements' then agreements = agreements.not_credit_applications
        end

        # Date range filters (apply before stats — tiles reflect date range)
        if params[:created_after].present?
          agreements = agreements.where('agreements.created_at >= ?', params[:created_after])
        end
        if params[:created_before].present?
          agreements = agreements.where('agreements.created_at <= ?', params[:created_before])
        end
        if params[:expires_before].present?
          agreements = agreements.where('agreements.expires_at <= ?', params[:expires_before])
        end

        # Stats BEFORE status filter & search — 1 GROUP BY query instead of 9 COUNT queries
        status_counts = agreements.group(:status).count
        stats = {
          total: status_counts.values.sum,
          draft: status_counts['draft'] || 0,
          sent: status_counts['sent'] || 0,
          viewed: status_counts['viewed'] || 0,
          partially_signed: status_counts['partially_signed'] || 0,
          completed: status_counts['completed'] || 0,
          expired: status_counts['expired'] || 0,
          voided: status_counts['voided'] || 0,
          declined: status_counts['declined'] || 0
        }

        # Status filter AFTER stats (clicking a tile doesn't change tile counts)
        agreements = agreements.by_status(params[:status]) if params[:status].present?

        # Search AFTER stats
        if params[:search].present?
          search_term = "%#{params[:search]}%"
          agreements = agreements.where(
            "agreements.title ILIKE ? OR agreements.agreement_number ILIKE ?",
            search_term, search_term
          )
        end

        # Sort
        # Clicking a column header sorts the whole list, not just the page
        # (Tom, 2026-12-08). Only these columns: any other name is ignored.
        sort_by = SORTABLE_COLUMNS.include?(params[:sort_by]) ? params[:sort_by] : 'created_at'
        sort_order = params[:sort_order]&.downcase == 'asc' ? :asc : :desc
        agreements = agreements.order(Agreement.arel_table[sort_by].send(sort_order).nulls_last).order(id: sort_order)

        # Paginate
        page = (params[:page] || 1).to_i
        per_page = [(params[:per_page] || 50).to_i, 200].min
        total = agreements.count
        agreements = agreements
          .offset((page - 1) * per_page)
          .limit(per_page)
          .includes(:agreement_signers, :prepared_by, :location, :contact, :account, :deal)

        render json: {
          items: agreements.map { |a| agreement_json(a) },
          meta: {
            total: total,
            page: page,
            per_page: per_page,
            total_pages: (total.to_f / per_page).ceil,
            stats: stats
          }
        }
      rescue => e
        Rails.logger.error "Error in agreements#index: #{e.message}\n#{e.backtrace.first(5).join("\n")}"
        render json: { error: e.message }, status: :internal_server_error
      end

      # GET /api/v1/agreements/:id
      def show
        return unless authorize_action!('agreements', 'read')

        render json: agreement_json(@agreement, detailed: true)
      end

      # POST /api/v1/agreements
      def create
        return unless authorize_action!('agreements', 'create')

        agreement = @company.agreements.new(agreement_params)
        agreement.prepared_by = current_user
        agreement.location_id ||= Current.location_id

        # RBAC fallback for location
        if agreement.location_id.nil? && current_user.uses_rbac? && !current_user.effective_admin?
          location_ids = permission_service&.accessible_location_ids
          agreement.location_id = location_ids&.first
        end

        # Set default expiry
        agreement.expires_at ||= 30.days.from_now

        # Copy template data if template_id provided
        if params.dig(:agreement, :agreement_template_id).present?
          template = AgreementTemplate.available_for_company(@company)
                      .find_by(id: params[:agreement][:agreement_template_id])
          if template && combined_forms?
            # Several forms: the document and boxes sent here are the forms put together,
            # and this one template's own would print over them.
            agreement.agreement_template = template
          elsif template
            agreement.agreement_template = template
            agreement.content = template.content if agreement.content.blank?
            agreement.document_url = template.document_url if agreement.document_url.blank?
            agreement.document_urls = template.document_urls if agreement.document_urls.blank?
            agreement.content_type = template.agreement_content_type if params.dig(:agreement, :content_type).blank?
            agreement.field_placements = template.field_placements if agreement.field_placements.blank?
            agreement.merge_field_placements = template.merge_field_placements if agreement.merge_field_placements.blank?
            agreement.merge_field_values = template.merge_fields if agreement.merge_field_values.blank?
            agreement.sensitive = true if template.sensitive
          end
        end

        # Snapshot deal line items if deal is linked
        if agreement.deal_id.present?
          agreement.optional_equipment_snapshot = build_equipment_snapshot(agreement.deal_id)
          # Which Deal Sheet version it was made from (the LIVE one).
          agreement.stamp_deal_sheet!
        end

        # All or nothing: when a signer will not save (the builder auto-saves
        # while signer slots are still blank) the 422 must not leave the
        # agreement behind, or the builder, which never learns its id, makes a
        # second one on the next save and the deal keeps an empty Draft.
        saved = false
        Agreement.transaction do
          saved = agreement.save
          raise ActiveRecord::Rollback unless saved

          # Copy template's custom_field_definitions to the agreement
          agreement.initialize_field_definitions_from_template!

          # Create initial signers if provided
          sync_signers(agreement) if params.dig(:agreement, :signers).present?
        end

        if saved
          render json: agreement_json(agreement.reload, detailed: true), status: :created
        else
          render json: { errors: agreement.errors.full_messages }, status: :unprocessable_entity
        end
      rescue => e
        Rails.logger.error "Error in agreements#create: #{e.message}\n#{e.backtrace.first(5).join("\n")}"
        render json: { error: e.message }, status: :unprocessable_entity
      end

      # PATCH /api/v1/agreements/:id
      def update
        return unless authorize_action!('agreements', 'update')

        unless @agreement.can_edit?
          return render json: { error: 'This agreement can no longer be edited: someone has signed it. Void it and make a new one to change it.' }, status: :unprocessable_entity
        end

        # Merge custom field values (don't replace)
        if params[:agreement][:custom_field_values].present?
          existing = @agreement.custom_field_values || {}
          merged = existing.merge(params[:agreement][:custom_field_values].to_unsafe_h)
          params[:agreement][:custom_field_values] = merged
        end

        # The builder auto-saves a draft as soon as there is a title, often before a
        # template is picked, so the template usually arrives here, not in create.
        # Without this the agreement kept the template's form and boxes but lost the
        # link, and with it the template's sensitive flag (credit applications).
        # (attach_template runs below, inside the lock.)

        # Two windows on one draft (two people, or one person in two tabs or while
        # proxied in as someone else) each auto-save their own copy, and the last save
        # silently put back whatever the other changed (agreement 94 lost its buyers'
        # signature boxes that way). The builder sends the edit number it loaded; an
        # older number means another window saved since, so this save is refused.
        conflict = nil
        saved = false
        @agreement.with_lock do
          expected = params[:edit_version]
          if expected.present? && expected.to_i != @agreement.edit_version
            conflict = @agreement.metadata.to_h['last_edited_by'] || {}
            next
          end

          attach_template(@agreement, params.dig(:agreement, :agreement_template_id))
          # Boxes copied from the template it started with, before more forms were added.
          @agreement.field_placements = [] if combined_forms?
          saved = @agreement.update(agreement_params)
          next unless saved

          @agreement.update_column(:metadata, @agreement.metadata.to_h.merge(
            'edit_version' => @agreement.edit_version + 1,
            'last_edited_by' => last_edited_by_stamp
          ))
        end

        if conflict
          return render json: {
            error: edited_elsewhere_message(conflict),
            code: 'edited_elsewhere',
            edited_by: conflict['name'],
            edited_at: conflict['at'],
            edit_version: @agreement.edit_version
          }, status: :conflict
        end

        if saved
          # Sync signers if provided (full replace while in draft)
          sync_signers(@agreement) if params.dig(:agreement, :signers).present?

          render json: agreement_json(@agreement.reload, detailed: true)
        else
          render json: { errors: @agreement.errors.full_messages }, status: :unprocessable_entity
        end
      end

      # DELETE /api/v1/agreements/:id
      def destroy
        return unless authorize_action!('agreements', 'delete')

        unless @agreement.status == Agreement::STATUS_DRAFT
          return render json: { error: 'Only draft agreements can be deleted' }, status: :unprocessable_entity
        end

        @agreement.update!(is_deleted: true)
        head :no_content
      end

      # POST /api/v1/agreements/:id/send_agreement
      def send_agreement
        return unless authorize_action!('agreements', 'update')

        if @agreement.has_unsigned_preparer_fields?
          return render json: {
            error: 'Preparer signature/initials fields must be filled before sending. Go to the Fill Form step and sign.',
            code: 'preparer_signature_required'
          }, status: :unprocessable_entity
        end

        if (no_email = @agreement.signers_without_email).any?
          return render json: { error: "#{no_email.to_sentence} has no email address. Add one to the signer, have them sign here in person, or sign on paper and upload the signed copy." }, status: :unprocessable_entity
        end

        unless @agreement.can_send?
          return render json: { error: 'Agreement cannot be sent. Ensure it is in draft status with at least one signer.' }, status: :unprocessable_entity
        end

        if @agreement.deal_id && (problem = Agreements::DealSheetLock.send_problem(@agreement))
          return render json: { error: problem, code: 'deal_sheet_changed' }, status: :unprocessable_entity
        end

        if @agreement.send_to_signers!(current_user)
          SendAgreementJob.perform_later(@agreement.id) if defined?(SendAgreementJob)
          begin
            ActivityLogService.log(
              company: @company,
              trackable: @agreement,
              action: 'agreement_sent',
              module_name: 'finance',
              description: "Sent agreement #{@agreement.title || @agreement.agreement_number} to signers",
              metadata: {}
            )
          rescue => e
            Rails.logger.error("[Agreements] Failed to log agreement sent: #{e.message}")
          end
          render json: agreement_json(@agreement.reload, detailed: true)
        else
          render json: { error: 'Failed to send agreement' }, status: :unprocessable_entity
        end
      end

      # POST /api/v1/agreements/:id/sign_in_person
      # Hands this screen to a signer standing at the desk. Nothing is emailed or
      # texted, a draft stays a draft (Agreement#start_in_person!), and the signer's
      # own signing token comes back for the app to open the signing view with.
      def sign_in_person
        return unless authorize_action!('agreements', 'update')

        signer = @agreement.agreement_signers.find(params[:signer_id])

        unless signer.requires_signature? && !signer.is_cc?
          return render json: { error: "#{signer.name} has nothing to sign" }, status: :unprocessable_entity
        end
        unless [AgreementSigner::STATUS_PENDING, AgreementSigner::STATUS_VIEWED].include?(signer.status)
          return render json: { error: "#{signer.name} has already #{signer.status} this agreement" }, status: :unprocessable_entity
        end

        if @agreement.has_unsigned_preparer_fields?
          return render json: {
            error: 'Your own signature and initials fields have to be filled in before the buyer signs. Go to the Fill Form step and sign.',
            code: 'preparer_signature_required'
          }, status: :unprocessable_entity
        end

        # Signing locks the Deal Sheet version this agreement was made from, so the
        # same check that guards sending guards handing over the screen.
        if @agreement.status == Agreement::STATUS_DRAFT && @agreement.deal_id &&
           (problem = Agreements::DealSheetLock.send_problem(@agreement))
          return render json: { error: problem, code: 'deal_sheet_changed' }, status: :unprocessable_entity
        end

        unless @agreement.start_in_person!(current_user)
          return render json: { error: 'This agreement cannot be signed right now. It needs at least one signer and must not be voided, expired or already complete.' }, status: :unprocessable_entity
        end

        signer.start_in_person!(current_user)

        AgreementAuditLog.log!(
          @agreement, AgreementAuditLog::ACTION_IN_PERSON_HANDOFF,
          agreement_signer: signer, performed_by: current_user,
          ip_address: request.remote_ip, user_agent: request.user_agent,
          metadata: { signer_id: signer.id, signer_name: signer.name }.deep_stringify_keys
        )

        render json: {
          token: signer.access_token,
          signer_id: signer.id,
          signer_name: signer.name,
          expires_at: signer.in_person_until,
          agreement: agreement_json(@agreement.reload, detailed: true)
        }
      rescue ActiveRecord::RecordNotFound
        render json: { error: 'Signer not found' }, status: :not_found
      end

      # POST /api/v1/agreements/:id/void
      def void
        return unless authorize_action!('agreements', 'update')

        reason = params[:void_reason] || params[:reason]
        unless reason.present?
          return render json: { error: 'Void reason is required' }, status: :unprocessable_entity
        end

        if @agreement.void!(current_user, reason)
          begin
            ActivityLogService.log(
              company: @company,
              trackable: @agreement,
              action: 'status_changed',
              module_name: 'finance',
              description: "Voided agreement #{@agreement.title || @agreement.agreement_number}"
            )
          rescue => e
            Rails.logger.error("[Agreements] Failed to log agreement void: #{e.message}")
          end
          render json: agreement_json(@agreement.reload, detailed: true)
        else
          render json: { error: 'Agreement cannot be voided in its current status' }, status: :unprocessable_entity
        end
      end

      # POST /api/v1/agreements/:id/upload_signed_document
      def upload_signed_document
        return unless authorize_action!('agreements', 'update')

        file = params[:document]
        unless file.present?
          return render json: { error: 'Document file is required' }, status: :unprocessable_entity
        end

        if file.size > 25.megabytes
          return render json: { error: 'File size exceeds 25MB limit' }, status: :unprocessable_entity
        end

        # Signed on paper: a draft or one out for signature completes, the
        # same as an e-signed one (the Deal Sheet locks, a change order
        # applies). A completed one only gets its document replaced. A voided,
        # declined or expired agreement stays as it is.
        completing = [Agreement::STATUS_DRAFT, *Agreements::DealSheetLock::OPEN].include?(@agreement.status)
        unless completing || @agreement.status == Agreement::STATUS_COMPLETED
          return render json: { error: "A #{@agreement.status} agreement cannot take a signed document. Make a new one." }, status: :unprocessable_entity
        end
        if completing && @agreement.status == Agreement::STATUS_DRAFT && (problem = Agreements::DealSheetLock.send_problem(@agreement))
          return render json: { error: problem }, status: :unprocessable_entity
        end

        begin
          folder = "agreements/#{@company.id}/#{@agreement.id}/signed"
          result = PrivateFiles.upload(file, folder: folder)

          if completing
            @agreement.update!(sealed_document_url: result[:ref], status: Agreement::STATUS_COMPLETED, completed_at: Time.current)
            @agreement.deal_sheet_completed
          else
            @agreement.update!(sealed_document_url: result[:ref])
          end

          AgreementAuditLog.log!(
            @agreement,
            'signed_document_uploaded',
            performed_by: current_user,
            metadata: { filename: file.original_filename, uploaded_by: current_user.email }
          )

          render json: {
            sealed_document_url: @agreement.sealed_document_url_link,
            status: 'completed',
            message: 'Signed document uploaded successfully'
          }
        rescue => e
          Rails.logger.error "Signed document upload error: #{e.message}\n#{e.backtrace.first(5).join("\n")}"
          render json: { error: 'Failed to upload signed document' }, status: :unprocessable_entity
        end
      end

      # POST /api/v1/agreements/:id/remind
      def remind
        return unless authorize_action!('agreements', 'update')

        @agreement.pending_signers.each do |signer|
          @agreement.agreement_reminders.create!(
            agreement_signer: signer,
            scheduled_at: Time.current,
            reminder_type: 'manual',
            channel: 'email'
          )
          SendAgreementReminderJob.perform_later(@agreement.id, signer.id)
        end

        AgreementAuditLog.log!(@agreement, AgreementAuditLog::ACTION_REMINDER_SENT, performed_by: current_user)
        render json: { success: true, message: 'Reminders queued for all pending signers' }
      end

      # POST /api/v1/agreements/:id/remind_signer
      def remind_signer
        return unless authorize_action!('agreements', 'update')

        signer = @agreement.agreement_signers.find(params[:signer_id])

        unless Agreement::ACTIVE_STATUSES.include?(@agreement.status)
          return render json: { error: 'Reminders can only be sent while the agreement is out for signature' }, status: :unprocessable_entity
        end
        unless signer.requires_signature? && !signer.is_cc? &&
               [AgreementSigner::STATUS_PENDING, AgreementSigner::STATUS_VIEWED].include?(signer.status)
          return render json: { error: "#{signer.name} has nothing left to sign" }, status: :unprocessable_entity
        end

        @agreement.agreement_reminders.create!(
          agreement_signer: signer,
          scheduled_at: Time.current,
          reminder_type: 'manual',
          channel: 'email'
        )
        SendAgreementReminderJob.perform_later(@agreement.id, signer.id)

        AgreementAuditLog.log!(@agreement, AgreementAuditLog::ACTION_REMINDER_SENT, performed_by: current_user, metadata: { signer_id: signer.id })
        render json: { success: true, message: "Reminder sent to #{signer.name}" }
      rescue ActiveRecord::RecordNotFound
        render json: { error: 'Signer not found' }, status: :not_found
      end

      # POST /api/v1/agreements/:id/duplicate
      def duplicate
        return unless authorize_action!('agreements', 'create')

        new_agreement = @agreement.duplicate!(current_user)
        render json: agreement_json(new_agreement, detailed: true), status: :created
      rescue => e
        render json: { error: e.message }, status: :unprocessable_entity
      end

      # POST /api/v1/agreements/:id/save_as_template
      def save_as_template
        return unless authorize_action!('agreements', 'create')

        name = params[:name]&.strip
        return render json: { error: 'Template name is required' }, status: :unprocessable_entity if name.blank?

        # Find or create category matching the agreement's category
        category = @company.agreement_categories.find_by(name: @agreement.category) if @agreement.category.present?

        # Map agreement content_type to template_type (upload/editor)
        template_type = case @agreement.content_type
                        when 'rich_text', 'editor', 'html' then 'editor'
                        else 'upload'
                        end

        # Build signer index → generic label map BEFORE creating template
        # signerIndex in field_placements is 0-based, matches signing_order - 1
        ordered_signers = @agreement.agreement_signers.order(:signing_order).to_a
        signer_labels = ordered_signers.each_with_index.map do |s, i|
          [i, s.role.titleize]  # e.g. 0 => "Signer", 1 => "Signer"
        end.to_h

        # Normalize field placements — strip actual signer names from fieldLabel
        # e.g. "Signature — Tom Admin" => "Signature — Signer 1"
        normalize_placements = ->(placements) {
          return placements unless placements.is_a?(Array)
          placements.map do |p|
            p = p.is_a?(Hash) ? p.dup : p.to_h
            if p['isSignerField'] || p[:isSignerField]
              idx = (p['signerIndex'] || p[:signerIndex] || 0).to_i
              generic_label = "Signer #{idx + 1}"
              field_label = p['fieldLabel'] || p[:fieldLabel] || ''
              # Replace everything after " — " (em dash or regular dash) with generic label
              normalized = field_label.sub(/\s*[—\-–]\s*.+$/, " — #{generic_label}")
              p['fieldLabel'] = normalized
              p[:fieldLabel] = normalized if p.key?(:fieldLabel)
            end
            p
          end
        }

        normalized_field_placements = normalize_placements.call(@agreement.field_placements)
        normalized_merge_field_placements = normalize_placements.call(@agreement.merge_field_placements)

        template = @company.agreement_templates.new(
          name: name,
          description: params[:description]&.strip,
          template_type: template_type,
          content: @agreement.content,
          document_url: @agreement.document_url,
          field_placements: normalized_field_placements,
          merge_fields: @agreement.merge_field_values,
          agreement_category: category,
          status: 'draft',
          created_by: current_user
        )

        # Set JSONB columns that may have been added via migration
        template.document_urls = @agreement.document_urls if template.respond_to?(:document_urls=)
        template.merge_field_placements = normalized_merge_field_placements if template.respond_to?(:merge_field_placements=)

        # Copy default signers from agreement signers (structure only, no personal data)
        if ordered_signers.any?
          template.default_signers = ordered_signers
            .each_with_index
            .map { |s, i| { role: s.role, order_index: i, label: "Signer #{i + 1}" } }
        end

        if template.save
          AgreementAuditLog.log!(@agreement, 'saved_as_template', performed_by: current_user,
            metadata: { template_id: template.id, template_name: template.name })
          render json: {
            id: template.id,
            name: template.name,
            description: template.description,
            status: template.status,
            created_at: template.created_at
          }, status: :created
        else
          render json: { errors: template.errors.full_messages }, status: :unprocessable_entity
        end
      rescue => e
        Rails.logger.error "Error in agreements#save_as_template: #{e.message}\n#{e.backtrace.first(3).join("\n")}"
        render json: { error: e.message }, status: :unprocessable_entity
      end

      # GET /api/v1/agreements/:id/audit_log
      def audit_log
        return unless authorize_action!('agreements', 'read')

        logs = @agreement.agreement_audit_logs.order(created_at: :asc).includes(:agreement_signer)

        render json: {
          items: logs.map { |log|
            # Resolve actor name from polymorphic performed_by
            actor_name = if log.agreement_signer.present?
              log.agreement_signer.name
            elsif log.performed_by.is_a?(User)
              log.performed_by.name rescue nil
            elsif log.performed_by.is_a?(AgreementSigner)
              log.performed_by.name rescue nil
            end

            {
              id: log.id,
              action: log.action,
              ip_address: log.ip_address,
              geolocation: log.geolocation,
              performed_by_type: log.performed_by_type,
              performed_by_id: log.performed_by_id,
              performed_by_name: actor_name,
              signer_name: log.agreement_signer&.name,
              metadata: log.metadata,
              created_at: log.created_at
            }
          }
        }
      end

      # POST /api/v1/agreements/:id/rebuild_from_deal_sheet
      # A draft made from the Deal Sheet, drawn again from the LIVE one. Its numbers
      # are part of the PDF, so editing the deal cannot reach them any other way.
      def rebuild_from_deal_sheet
        return unless authorize_action!('agreements', 'update')
        return render json: { error: 'This agreement is not linked to a deal' }, status: :unprocessable_entity unless @agreement.deal

        build = @agreement.deal.home_build
        Truebuild::DealBuild.new(build).reprice! if build && !build.locked? && Truebuild::DealBuild.stale?(build)
        Agreements::FromDealSheet.new(@agreement.deal, user: current_user).rebuild!(@agreement, edited_by: last_edited_by_stamp)
        render json: agreement_json(@agreement.reload, detailed: true)
      rescue Agreements::FromDealSheet::NotReady => e
        render json: { error: e.message }, status: :unprocessable_entity
      end

      # GET /api/v1/agreements/:id/download
      def download
        return unless authorize_action!('agreements', 'read')

        if @agreement.status == Agreement::STATUS_COMPLETED
          unless @agreement.sealed_document_url.present?
            return render json: {
              error: 'Document is being sealed',
              message: 'The signed document is being prepared. Please try again in a few moments.',
              retry_after: 3
            }, status: :accepted
          end
          url = @agreement.sealed_document_url
        else
          url = @agreement.document_url.presence ||
            (@agreement.document_urls.is_a?(Array) ? @agreement.document_urls.first : nil)
        end

        unless url.present?
          return render json: { error: 'No document available' }, status: :not_found
        end

        AgreementAuditLog.log!(@agreement, AgreementAuditLog::ACTION_DOWNLOADED, performed_by: current_user)
        filename = "#{@agreement.agreement_number}.pdf"
        # inline: View opens the PDF in a browser tab; the default saves it.
        disposition = params[:disposition] == 'inline' ? 'inline' : 'attachment'
        render json: { url: PrivateFiles.url(url, filename: filename, disposition: disposition), filename: filename }
      end

      # GET /api/v1/agreements/:id/print_copy
      # The agreement filled in and drawn into its real PDF, for printing. Printing
      # used to send pictures of the pages made at screen resolution, and the small
      # print on a dealer's contract came out blurry on paper.
      def print_copy
        return unless authorize_action!('agreements', 'read')

        pdf = AgreementPdfService.new(@agreement).print_copy_pdf
        return render json: { error: 'This agreement has no PDF to print' }, status: :not_found if pdf.blank?

        AgreementAuditLog.log!(@agreement, AgreementAuditLog::ACTION_DOWNLOADED, performed_by: current_user,
                               metadata: { 'via' => 'print' })
        send_data pdf, type: 'application/pdf', disposition: 'inline', filename: "#{@agreement.agreement_number}.pdf"
      end

      # GET /api/v1/agreements/:id/share_options
      # Who the Share dialog suggests (the agreement's contact, its signers, the
      # account's contacts) and the link that would be sent.
      def share_options
        return unless authorize_action!('agreements', 'read')
        return unless shareable!

        # A sensitive agreement has no standing link: each Copy link or Send makes a
        # fresh password-locked copy (locked_copy / share).
        render json: { recipients: Agreements::Share.recipients(@agreement),
                       link: @agreement.sensitive? ? nil : Agreements::Share.link(@agreement),
                       expires_in_days: Agreements::Share::LINK_DAYS,
                       sensitive: @agreement.sensitive, share_until: @agreement.share_open_until }
      end

      # POST /api/v1/agreements/:id/locked_copy
      # A sensitive agreement's signed PDF, password-locked, for the dealer to send
      # to a lender themselves: a download link (10 minutes), a share link (until the
      # share window closes) and the password, shown this once and stored nowhere.
      def locked_copy
        return unless authorize_action!('agreements', 'read')
        return unless shareable!
        unless @agreement.sensitive?
          return render json: { error: 'Only sensitive agreements are locked.' }, status: :unprocessable_entity
        end

        link, password = Agreements::Share.locked_link(@agreement)
        file = Agreements::Share.resolve(link.split('/').last).last
        AgreementAuditLog.log!(@agreement, 'shared', performed_by: current_user,
                                                     metadata: { 'locked_copy' => true, 'via' => params[:via].to_s.presence || 'download' })
        render json: { password: password, link: link, share_until: @agreement.share_open_until,
                       download_url: PrivateFiles.url(file, expires_in: 10.minutes, disposition: 'attachment',
                                                            filename: "#{@agreement.title.to_s.tr('/\\', '-')}.pdf") }
      end

      # POST /api/v1/agreements/:id/send_password
      # Texts or emails a locked copy's password, separately from the PDF.
      def send_password
        return unless authorize_action!('agreements', 'read')
        return unless shareable!

        p = params.permit(:password, :channel, :to)
        result = Agreements::Share.send_password(@agreement, user: current_user, password: p[:password],
                                                             channel: p[:channel] == 'sms' ? 'sms' : 'email', to: p[:to].to_s.strip)
        render json: result, status: result[:success] ? :ok : :unprocessable_entity
      end

      # POST /api/v1/agreements/:id/renew_sharing
      # Opens a sensitive agreement's share window for another 30 days. Company and
      # platform admins only.
      def renew_sharing
        return unless authorize_action!('agreements', 'read')
        unless current_user.effective_admin?
          return render json: { error: 'Only a company admin can allow more time to share.' }, status: :forbidden
        end
        unless @agreement.sensitive? && @agreement.status == Agreement::STATUS_COMPLETED
          return render json: { error: 'Only a signed sensitive agreement has a share window.' }, status: :unprocessable_entity
        end

        @agreement.renew_sharing!
        AgreementAuditLog.log!(@agreement, 'share_window_renewed', performed_by: current_user,
                                                                  metadata: { 'share_until' => @agreement.share_until.iso8601 })
        render json: { share_until: @agreement.share_open_until }
      end

      # POST /api/v1/agreements/:id/share
      # Sends the signed agreement as a link by email and/or text. Goes through
      # CommunicationService, so opt-outs are honoured and the message lands on
      # the contact's (or account's) history.
      def share
        return unless authorize_action!('agreements', 'read')
        return unless shareable!

        p = params.permit(:to_email, :to_phone, :message, :contact_id, channels: [])
        contact = p[:contact_id].present? ? @company.contacts.find_by(id: p[:contact_id]) : nil
        result = Agreements::Share.new(@agreement, user: current_user, contact: contact)
                                  .deliver(channels: Array(p[:channels]), to_email: p[:to_email], to_phone: p[:to_phone],
                                           message: p[:message])
        status = result[:sent].any? ? :ok : :unprocessable_entity
        render json: { success: result[:sent].any?, sent: result[:sent], errors: result[:errors],
                       password: result[:password] }.compact, status: status
      end

      # GET /api/v1/agreements/:id/certificate
      def certificate
        return unless authorize_action!('agreements', 'read')

        unless @agreement.status == Agreement::STATUS_COMPLETED
          return render json: { error: 'Certificate only available for completed agreements' }, status: :unprocessable_entity
        end

        logs = @agreement.agreement_audit_logs.order(created_at: :asc)
        signers = @agreement.agreement_signers.where(role: [AgreementSigner::ROLE_SIGNER, AgreementSigner::ROLE_COUNTER_SIGNER])

        render json: {
          agreement_number: @agreement.agreement_number,
          title: @agreement.title,
          completed_at: @agreement.completed_at,
          signers: signers.map { |s|
            {
              name: s.name,
              email: s.email,
              role: s.role,
              signed_at: s.signed_at,
              ip_address: s.ip_address,
              signature_method: s.signature_method,
              signature_hash: s.signature_hash,
              # Signed at the desk on a dealer screen, and which employee handed it over.
              signed_in_person: s.signed_in_person,
              hosted_by: s.hosted_by&.name
            }
          },
          audit_trail: logs.map { |l|
            { action: l.action, created_at: l.created_at, ip_address: l.ip_address }
          }
        }
      end

      # POST /api/v1/agreements/:id/prepare_signature
      def prepare_signature
        return unless authorize_action!('agreements', 'update')

        unless @agreement.can_edit?
          return render json: { error: 'Agreement must be in draft status' }, status: :unprocessable_entity
        end

        # Signature images are stamped into the PDF, so only a data URI or this
        # company's own stored file is accepted.
        [params[:signature_url], params[:initials_url]].each do |v|
          next if v.blank? || v.to_s.start_with?('data:') || PrivateFiles.owned_by?(v, @company.id)
          next unless v.to_s.include?('://')

          return render json: { error: 'Invalid signature file' }, status: :unprocessable_entity
        end

        # Find or create preparer signer for current user
        preparer = @agreement.agreement_signers.find_or_initialize_by(
          email: current_user.email,
          role: AgreementSigner::ROLE_PREPARER
        )
        preparer.name = current_user.name
        preparer.save!

        preparer.sign!(
          signature_url: params[:signature_url],
          signature_method: params[:signature_method],
          initials_url: params[:initials_url],
          initials_method: params[:initials_method],
          ip_address: request.remote_ip,
          user_agent: request.user_agent
        )

        render json: agreement_json(@agreement.reload, detailed: true)
      rescue => e
        render json: { error: e.message }, status: :unprocessable_entity
      end

      # PUT /api/v1/agreements/:id/preparer_sign
      # Stamps preparer's signature/initials onto the agreement PDF at all preparer-assigned
      # signature/initials field placements, then uploads the stamped PDF as document_url.
      def preparer_sign
        return unless authorize_action!('agreements', 'update')

        unless @agreement.can_edit?
          return render json: { error: 'Agreement must be in draft status' }, status: :unprocessable_entity
        end

        # Identify preparer signature/initials placements
        placements = @agreement.merge_field_placements || []
        preparer_placements = placements.select do |p|
          p = p.stringify_keys
          field_type = (p['fieldType'] || p['field_type']).to_s.downcase
          is_signer = p['isSignerField'] || p['is_signer_field']
          %w[signature initials].include?(field_type) && !is_signer
        end

        if preparer_placements.empty?
          return render json: { error: 'No preparer signature/initials fields found' }, status: :unprocessable_entity
        end

        # Build signature data from params (or fall back to saved user signature)
        sig_data = {
          signature_url: params[:signature_data].presence || current_user.signature_url,
          signature_method: params[:signature_method] || 'draw',
          typed_signature: params[:typed_signature].presence || current_user.typed_signature,
          signature_font: params[:signature_font].presence || current_user.signature_font,
          initials_url: params[:initials_data].presence || current_user.initials_url,
          typed_initials: params[:typed_initials].presence || current_user.typed_initials
        }

        has_signature = sig_data[:signature_url].present? || sig_data[:typed_signature].present?
        has_initials = sig_data[:initials_url].present? || sig_data[:typed_initials].present?

        needs_signature = preparer_placements.any? { |p| (p.stringify_keys['fieldType'] || p.stringify_keys['field_type']).to_s.downcase == 'signature' }
        needs_initials = preparer_placements.any? { |p| (p.stringify_keys['fieldType'] || p.stringify_keys['field_type']).to_s.downcase == 'initials' }

        if needs_signature && !has_signature
          return render json: { error: 'Signature data is required' }, status: :unprocessable_entity
        end
        if needs_initials && !has_initials
          return render json: { error: 'Initials data is required' }, status: :unprocessable_entity
        end

        # Stamp the preparer fields onto the PDF
        service = PreparerSigningService.new(@agreement, current_user, sig_data)
        result = service.stamp_preparer_fields(preparer_placements)

        unless result[:success]
          return render json: { error: result[:error] || 'Failed to stamp preparer signature' }, status: :unprocessable_entity
        end

        # Record preparer signing via existing prepare_signature flow
        preparer = @agreement.agreement_signers.find_or_initialize_by(
          email: current_user.email,
          role: AgreementSigner::ROLE_PREPARER
        )
        preparer.name = current_user.name
        preparer.save!
        preparer.sign!(
          signature_url: sig_data[:signature_url],
          signature_method: sig_data[:signature_method],
          typed_signature: sig_data[:typed_signature],
          typed_initials: sig_data[:typed_initials],
          signature_font: sig_data[:signature_font],
          initials_url: sig_data[:initials_url],
          ip_address: request.remote_ip,
          user_agent: request.user_agent
        )

        # Optionally save signature for reuse
        if params[:save_signature]
          current_user.update(
            signature_url: sig_data[:signature_url],
            initials_url: sig_data[:initials_url],
            typed_signature: sig_data[:typed_signature],
            typed_initials: sig_data[:typed_initials],
            signature_font: sig_data[:signature_font]
          )
        end

        render json: agreement_json(@agreement.reload, detailed: true)
      rescue => e
        Rails.logger.error("[PreparerSign] Failed for agreement #{@agreement.id}: #{e.message}\n#{e.backtrace.first(5).join("\n")}")
        render json: { error: e.message }, status: :unprocessable_entity
      end

      # POST /api/v1/agreements/:id/calculate
      # Runs FormulaEngine against field definitions (agreement-level first, template fallback).
      # Does NOT persist — returns calculated values for frontend display.
      def calculate
        return unless authorize_action!('agreements', 'read')

        field_defs = @agreement.custom_field_definitions.presence ||
                     @agreement.agreement_template&.custom_field_definitions

        unless field_defs.present?
          return render json: { error: 'No field definitions found on agreement or template' }, status: :unprocessable_entity
        end

        input_values = (@agreement.custom_field_values || {}).merge(
          (params[:custom_field_values] || {}).to_unsafe_h
        )

        merge_values = (@agreement.merge_field_values || {}).merge(formula_merge_values)
        engine = FormulaEngine.new
        calculated = engine.evaluate(field_defs, input_values, merge_values)

        render json: { calculated_values: calculated }
      rescue FormulaEngine::CircularDependencyError, FormulaEngine::InvalidFormulaError => e
        render json: { error: e.message }, status: :unprocessable_entity
      end

      # POST /api/v1/agreements/preview_calculate
      # Same as calculate but works without an agreement (for the builder wizard before save).
      def preview_calculate
        return unless authorize_action!('agreements', 'read')

        template = AgreementTemplate.available_for_company(@company).find_by(id: params[:template_id])
        definitions = template&.custom_field_definitions
        if Array(params[:template_ids]).length > 1
          definitions = Agreements::CombineForms.new(@company, params[:template_ids]).definitions
        end
        unless definitions.present?
          return render json: { error: 'Template not found or has no field definitions' }, status: :unprocessable_entity
        end

        input_values = (params[:custom_field_values] || {}).to_unsafe_h

        engine = FormulaEngine.new
        calculated = engine.evaluate(definitions, input_values, formula_merge_values)

        render json: { calculated_values: calculated }
      rescue Agreements::CombineForms::NotPossible, FormulaEngine::CircularDependencyError, FormulaEngine::InvalidFormulaError => e
        render json: { error: e.message }, status: :unprocessable_entity
      end

      # GET /api/v1/agreements/stats
      def stats
        return unless authorize_action!('agreements', 'read')

        agreements = @company.agreements.active

        if current_user.uses_rbac? && !current_user.effective_admin?
          location_ids = permission_service&.accessible_location_ids
          agreements = agreements.where(location_id: location_ids) if location_ids&.any?
        end

        agreements = agreements.for_current_location if Current.location_filtered?

        status_counts = agreements.group(:status).count

        render json: {
          total: agreements.count,
          draft: status_counts['draft'] || 0,
          sent: status_counts['sent'] || 0,
          viewed: status_counts['viewed'] || 0,
          partially_signed: status_counts['partially_signed'] || 0,
          completed: status_counts['completed'] || 0,
          expired: status_counts['expired'] || 0,
          voided: status_counts['voided'] || 0,
          declined: status_counts['declined'] || 0,
          this_month: agreements.where('agreements.created_at >= ?', Time.current.beginning_of_month).count,
          expiring_soon: agreements.expiring_soon(7).count
        }
      end

      # GET /api/v1/agreements/entity_context
      def entity_context
        return unless authorize_action!('agreements', 'read')

        entity_type = params[:entity_type]
        entity_id = params[:entity_id]

        result = { contacts: [], account: nil, deals: [] }

        case entity_type
        when 'Contact'
          contact = @company.contacts.find_by(id: entity_id)
          if contact
            result[:contacts] = [{ id: contact.id, name: [contact.first_name, contact.last_name].compact.join(' '), email: contact.email, phone: contact.phone }]
            if contact.account_id.present?
              account = @company.accounts.find_by(id: contact.account_id)
              result[:account] = { id: account.id, name: account.name } if account
            end
            # Find deals associated with this contact
            if @company.respond_to?(:deals)
              deals = @company.deals.where(contact_id: contact.id).where(deleted_at: nil)
              result[:deals] = deals.map { |d| { id: d.id, name: d.respond_to?(:title) ? d.title : d.name, stage: d.respond_to?(:stage) ? d.stage : nil } }
            end
          end
        when 'Account'
          account = @company.accounts.find_by(id: entity_id)
          if account
            result[:account] = { id: account.id, name: account.name }
            contacts = @company.contacts.where(account_id: account.id).where(is_deleted: [false, nil]).limit(50)
            result[:contacts] = contacts.map { |c| { id: c.id, name: [c.first_name, c.last_name].compact.join(' '), email: c.email, phone: c.phone } }
            if @company.respond_to?(:deals)
              deals = @company.deals.where(account_id: account.id).where(deleted_at: nil)
              result[:deals] = deals.map { |d| { id: d.id, name: d.respond_to?(:title) ? d.title : d.name, stage: d.respond_to?(:stage) ? d.stage : nil } }
            end
          end
        when 'Deal'
          if @company.respond_to?(:deals)
            deal = @company.deals.find_by(id: entity_id)
            if deal
              result[:deals] = [{ id: deal.id, name: deal.respond_to?(:title) ? deal.title : deal.name, stage: deal.respond_to?(:stage) ? deal.stage : nil }]
              # Everyone buying, Buyer 1 first: the builder fills their signer spots.
              result[:buyers] = deal.agreement_buyers.map do |c|
                { id: c.id, name: [c.first_name, c.last_name].compact.join(' '), email: c.email, phone: c.phone }
              end
              if deal.respond_to?(:account_id) && deal.account_id.present?
                account = @company.accounts.find_by(id: deal.account_id)
                result[:account] = { id: account.id, name: account.name } if account
              end
              if deal.respond_to?(:contact_id) && deal.contact_id.present?
                contact = @company.contacts.find_by(id: deal.contact_id)
                result[:contacts] = [{ id: contact.id, name: [contact.first_name, contact.last_name].compact.join(' '), email: contact.email, phone: contact.phone }] if contact
              elsif result[:account].present?
                # Load account's contacts as signer options
                contacts = @company.contacts.where(account_id: result[:account][:id]).where(is_deleted: [false, nil]).limit(50)
                result[:contacts] = contacts.map { |c| { id: c.id, name: [c.first_name, c.last_name].compact.join(' '), email: c.email, phone: c.phone } }
              end
            end
          end
        end

        render json: result
      rescue => e
        Rails.logger.error "Error in agreements#entity_context: #{e.message}"
        render json: { contacts: [], account: nil, deals: [] }
      end

      # === AI Vision Scan ===

      # POST /api/v1/agreements/:id/vision_scan
      # Sends the agreement PDF to Claude Vision API to auto-detect form fields
      #
      # Usage limits: Tracked per company per month via audit logs.
      # Default: 50 scans/month. Configurable via Company setting 'ai_scan_monthly_limit'.
      # Cost: ~$0.03/page (Claude Sonnet input + output tokens)
      #
      def vision_scan
        return unless authorize_action!('agreements', 'update')

        unless @agreement.document_url.present?
          return render json: { error: 'No PDF document uploaded for this agreement' }, status: :unprocessable_entity
        end

        api_key = ENV['ANTHROPIC_API_KEY'] || Rails.application.credentials.dig(:anthropic, :api_key)
        unless api_key.present?
          return render json: { error: 'AI scanning is not configured. Please add an Anthropic API key.' }, status: :service_unavailable
        end

        # Check monthly usage limits
        usage = ai_scan_usage
        if usage[:remaining] <= 0
          return render json: {
            error: "Monthly AI scan limit reached (#{usage[:limit]} scans). Resets #{usage[:resets_at]}.",
            usage: usage
          }, status: :too_many_requests
        end

        begin
          service = AgreementVisionScanService.new(api_key)
          result = service.scan(@agreement.document_url, max_pages: params[:max_pages]&.to_i || 16)

          # Log successful scan for usage tracking
          AgreementAuditLog.log!(@agreement, 'vision_scan', performed_by: current_user, metadata: {
            pages_scanned: result[:pages_scanned],
            total_pages: result[:total_pages],
            fields_detected: result[:fields]&.length || 0,
            scanned_at: Time.current.iso8601
          })

          updated_usage = ai_scan_usage

          render json: {
            fields: result[:fields],
            pages_scanned: result[:pages_scanned],
            total_pages: result[:total_pages],
            usage: updated_usage,
          }
        rescue AgreementVisionScanService::ScanError => e
          render json: { error: e.message }, status: :unprocessable_entity
        rescue => e
          Rails.logger.error "[VisionScan] Unexpected error: #{e.message}\n#{e.backtrace&.first(5)&.join("\n")}"
          render json: { error: 'Vision scan failed unexpectedly. Please try again.' }, status: :internal_server_error
        end
      end

      # GET /api/v1/agreements/ai_scan_usage
      # Returns current month's AI scan usage for the company
      def ai_scan_usage_info
        return unless authorize_action!('agreements', 'read')
        render json: { usage: ai_scan_usage }
      end

      # === Agreement-Level Custom Field CRUD ===

      # GET /api/v1/agreements/:id/custom_fields
      def list_custom_fields
        return unless authorize_action!('agreements', 'read')

        definitions = @agreement.custom_field_definitions || []
        engine = FormulaEngine.new
        all_keys = definitions.map { |d| d['key'] || d[:key] }

        grouped = definitions.group_by { |d| (d['group'] || d[:group] || 'general').to_s }
        grouped.transform_values! do |fields|
          fields.map do |field|
            f = field.stringify_keys
            if f['formula'].present? && f['formula'].start_with?('=')
              validation = engine.validate_formula(f['formula'], all_keys)
              f.merge('formula_valid' => validation[:valid], 'formula_error' => validation[:error])
            else
              f
            end
          end
        end

        render json: { grouped_fields: grouped, all_fields: definitions }
      end

      # POST /api/v1/agreements/:id/custom_fields
      def add_custom_field
        return unless authorize_action!('agreements', 'update')

        unless @agreement.can_edit?
          return render json: { error: 'Custom fields can only be added in draft status' }, status: :unprocessable_entity
        end

        field_params = agreement_custom_field_params
        definitions = (@agreement.custom_field_definitions || []).map(&:stringify_keys)

        key = field_params['key'].presence || "cf_#{field_params['label'].to_s.parameterize(separator: '_')}"
        field_params['key'] = key

        if definitions.any? { |d| d['key'] == key }
          return render json: { error: "Field key '#{key}' already exists" }, status: :unprocessable_entity
        end

        unless FormulaEngine::VALID_FIELD_TYPES.include?(field_params['type'])
          return render json: { error: "Invalid field type '#{field_params['type']}'. Valid types: #{FormulaEngine::VALID_FIELD_TYPES.join(', ')}" }, status: :unprocessable_entity
        end

        if field_params['formula'].present?
          # Include custom field keys + standard merge field keys (for vehicle.price, deal.amount, etc.)
          all_keys = definitions.map { |d| d['key'] } + [key]
          all_keys += standard_merge_field_keys
          validation = FormulaEngine.new.validate_formula(field_params['formula'], all_keys)
          unless validation[:valid]
            return render json: { error: "Invalid formula: #{validation[:error]}" }, status: :unprocessable_entity
          end
        end

        definitions << field_params
        @agreement.update!(custom_field_definitions: definitions)

        render json: { custom_field_definitions: @agreement.custom_field_definitions }, status: :created
      rescue => e
        render json: { error: e.message }, status: :unprocessable_entity
      end

      # PATCH /api/v1/agreements/:id/custom_fields/:field_key
      def update_custom_field
        return unless authorize_action!('agreements', 'update')

        unless @agreement.can_edit?
          return render json: { error: 'Custom fields can only be updated in draft status' }, status: :unprocessable_entity
        end

        definitions = (@agreement.custom_field_definitions || []).map(&:stringify_keys)
        field_index = definitions.index { |d| d['key'] == params[:field_key] }

        unless field_index
          return render json: { error: "Field '#{params[:field_key]}' not found" }, status: :not_found
        end

        updates = agreement_custom_field_params.except('key')

        if updates['formula'].present?
          all_keys = definitions.map { |d| d['key'] }
          all_keys += standard_merge_field_keys
          validation = FormulaEngine.new.validate_formula(updates['formula'], all_keys)
          unless validation[:valid]
            return render json: { error: "Invalid formula: #{validation[:error]}" }, status: :unprocessable_entity
          end
        end

        if updates['type'].present? && !FormulaEngine::VALID_FIELD_TYPES.include?(updates['type'])
          return render json: { error: "Invalid field type '#{updates['type']}'" }, status: :unprocessable_entity
        end

        definitions[field_index] = definitions[field_index].merge(updates)
        @agreement.update!(custom_field_definitions: definitions)

        render json: { custom_field_definitions: @agreement.custom_field_definitions }
      rescue => e
        render json: { error: e.message }, status: :unprocessable_entity
      end

      # DELETE /api/v1/agreements/:id/custom_fields/:field_key
      def remove_custom_field
        return unless authorize_action!('agreements', 'update')

        unless @agreement.can_edit?
          return render json: { error: 'Custom fields can only be removed in draft status' }, status: :unprocessable_entity
        end

        definitions = (@agreement.custom_field_definitions || []).map(&:stringify_keys)
        original_count = definitions.length
        definitions.reject! { |d| d['key'] == params[:field_key] }

        if definitions.length == original_count
          return render json: { error: "Field '#{params[:field_key]}' not found" }, status: :not_found
        end

        @agreement.update!(custom_field_definitions: definitions)

        # Optionally remove the orphaned value
        if params[:remove_value] == 'true' && @agreement.custom_field_values&.key?(params[:field_key])
          values = @agreement.custom_field_values.except(params[:field_key])
          @agreement.update_column(:custom_field_values, values)
        end

        render json: { custom_field_definitions: @agreement.custom_field_definitions }
      end

      # POST /api/v1/agreements/:id/custom_fields/validate_formula
      def validate_formula_field
        return unless authorize_action!('agreements', 'read')

        formula = params[:formula].to_s
        definitions = @agreement.custom_field_definitions || []
        all_keys = definitions.map { |d| d['key'] || d[:key] }

        result = FormulaEngine.new.validate_formula(formula, all_keys)
        render json: result
      end

      # === Nested Signer Actions ===

      # POST /api/v1/agreements/:id/signers
      def add_signer
        return unless authorize_action!('agreements', 'update')

        unless %w[draft sent].include?(@agreement.status)
          return render json: { error: 'Signers can only be added to draft or sent agreements' }, status: :unprocessable_entity
        end

        signer = @agreement.agreement_signers.new(signer_params)
        if signer.save
          AgreementAuditLog.log!(@agreement, AgreementAuditLog::ACTION_SIGNER_ADDED, performed_by: current_user, metadata: { signer_name: signer.name })
          render json: agreement_json(@agreement.reload, detailed: true), status: :created
        else
          render json: { errors: signer.errors.full_messages }, status: :unprocessable_entity
        end
      end

      # PATCH /api/v1/agreements/:id/signers/:signer_id
      def update_signer
        return unless authorize_action!('agreements', 'update')

        signer = @agreement.agreement_signers.find(params[:signer_id])

        # Out for signature (even unsigned) goes below: a new address there retires
        # the old link and sends the invite again.
        if @agreement.status == Agreement::STATUS_DRAFT
          if signer.update(signer_params)
            render json: agreement_json(@agreement.reload, detailed: true)
          else
            render json: { errors: signer.errors.full_messages }, status: :unprocessable_entity
          end
          return
        end

        # Out for signature: a signer who has not signed yet can have a wrong or
        # dead address corrected. Role and order stay put, since the document's
        # fields are already placed for them.
        unless Agreement::ACTIVE_STATUSES.include?(@agreement.status)
          return render json: { error: 'Signers can only be changed while the agreement is a draft or out for signature' }, status: :unprocessable_entity
        end
        if [AgreementSigner::STATUS_SIGNED, AgreementSigner::STATUS_DECLINED].include?(signer.status)
          return render json: { error: "#{signer.name} has already #{signer.status}, so their details can't be changed" }, status: :unprocessable_entity
        end

        before = signer.slice(:name, :email, :phone)
        signer.assign_attributes(params.require(:signer).permit(:name, :email, :phone))
        changed = signer.changed & %w[name email phone]
        return render json: agreement_json(@agreement.reload, detailed: true) if changed.empty?

        reach_changed = (changed & %w[email phone]).any?
        AgreementSigner.transaction do
          signer.save!
          # The old link went to the old address; retire it.
          signer.rotate_access_token! if reach_changed
        end

        AgreementAuditLog.log!(
          @agreement, AgreementAuditLog::ACTION_SIGNER_UPDATED,
          agreement_signer: signer, performed_by: current_user,
          metadata: { changes: changed.to_h { |f| [f, { 'from' => before[f], 'to' => signer[f] }] }, resent: reach_changed }
        )
        SendAgreementJob.perform_later(@agreement.id, signer.id) if reach_changed

        render json: agreement_json(@agreement.reload, detailed: true)
      rescue ActiveRecord::RecordInvalid => e
        render json: { errors: e.record.errors.full_messages }, status: :unprocessable_entity
      rescue ActiveRecord::RecordNotFound
        render json: { error: 'Signer not found' }, status: :not_found
      end

      # DELETE /api/v1/agreements/:id/signers/:signer_id
      def remove_signer
        return unless authorize_action!('agreements', 'update')

        unless @agreement.can_edit?
          return render json: { error: 'Signers can only be removed in draft status' }, status: :unprocessable_entity
        end

        signer = @agreement.agreement_signers.find(params[:signer_id])
        signer_name = signer.name
        signer.destroy!
        AgreementAuditLog.log!(@agreement, AgreementAuditLog::ACTION_SIGNER_REMOVED, performed_by: current_user, metadata: { signer_name: signer_name })
        render json: agreement_json(@agreement.reload, detailed: true)
      rescue ActiveRecord::RecordNotFound
        render json: { error: 'Signer not found' }, status: :not_found
      end

      # === Nested Attachment Actions ===

      # POST /api/v1/agreements/:id/attachments
      def add_attachment
        return unless authorize_action!('agreements', 'update')

        file = params[:file]

        if file.present?
          # File-based attachment — upload to S3
          if file.size > 25.megabytes
            return render json: { error: 'File size exceeds 25MB limit' }, status: :unprocessable_entity
          end

          begin
            folder = "agreements/#{@company.id}/#{@agreement.id}/attachments"
            result = PrivateFiles.upload(file, folder: folder)

            attachment = @agreement.agreement_attachments.new(
              filename: file.original_filename,
              file_url: result[:ref],
              file_content_type: file.content_type,
              byte_size: file.size,
              attached_by: current_user
            )
          rescue => e
            Rails.logger.error "S3 upload error: #{e.message}"
            return render json: { error: 'Failed to upload file' }, status: :unprocessable_entity
          end
        else
          # Entity-link attachment
          attachment = @agreement.agreement_attachments.new(
            attachable_type: params[:attachable_type],
            attachable_id: params[:attachable_id],
            attached_by: current_user
          )
        end

        if attachment.save
          AgreementAuditLog.log!(@agreement, AgreementAuditLog::ACTION_ATTACHMENT_ADDED, performed_by: current_user, metadata: { filename: attachment.filename })
          render json: agreement_json(@agreement.reload, detailed: true), status: :created
        else
          render json: { errors: attachment.errors.full_messages }, status: :unprocessable_entity
        end
      end

      # DELETE /api/v1/agreements/:id/attachments/:attachment_id
      def remove_attachment
        return unless authorize_action!('agreements', 'update')

        attachment = @agreement.agreement_attachments.find(params[:attachment_id])
        attachment.destroy!
        AgreementAuditLog.log!(@agreement, AgreementAuditLog::ACTION_ATTACHMENT_REMOVED, performed_by: current_user)
        render json: agreement_json(@agreement.reload, detailed: true)
      rescue ActiveRecord::RecordNotFound
        render json: { error: 'Attachment not found' }, status: :not_found
      end

      private

      # Calculate AI scan usage for the current company this month
      def ai_scan_usage
        month_start = Time.current.beginning_of_month
        month_end = Time.current.end_of_month

        # Count scans this month across all company agreements
        company_agreement_ids = @company.agreements.pluck(:id)
        scans_this_month = AgreementAuditLog.where(
          agreement_id: company_agreement_ids,
          action: 'vision_scan'
        ).where('created_at >= ?', month_start).count

        # Configurable limit: check company setting, default 50/month
        limit = 50
        begin
          custom_limit = Setting.get('Company', @company.id, 'ai_scan_monthly_limit', nil)
          limit = custom_limit.to_i if custom_limit.present? && custom_limit.to_i > 0
        rescue => e
          Rails.logger.debug "[VisionScan] Could not read ai_scan_monthly_limit setting: #{e.message}"
        end

        # Platform admins get unlimited scans
        if current_user&.role == 'platform_admin'
          limit = [limit, 999].max
        end

        {
          used: scans_this_month,
          limit: limit,
          remaining: [limit - scans_this_month, 0].max,
          resets_at: month_end.strftime('%B %d, %Y'),
          month: Time.current.strftime('%B %Y'),
        }
      end

      # Made from forms picked together (Agreements::CombineForms).
      def combined_forms?
        Array(params.dig(:agreement, :metadata, :template_ids)).any?
      end

      def attach_template(agreement, template_id)
        return if template_id.blank?

        template = AgreementTemplate.available_for_company(@company).find_by(id: template_id)
        return unless template

        agreement.agreement_template = template
        agreement.sensitive = true if template.sensitive
      end

      def require_credit_application_access
        return if CreditApplications::Access.open?(current_user, @agreement)

        render json: { error: 'Opening a credit application takes the Credit Applications permission. Ask a company admin.',
                       credit_application_locked: true }, status: :forbidden
      end

      def shareable!
        return true if Agreements::Share.shareable?(@agreement)

        if @agreement.sensitive? && @agreement.status == Agreement::STATUS_COMPLETED && !@agreement.share_window_open?
          render json: { error: "Sharing ended on #{@agreement.share_open_until&.strftime('%B %-d, %Y')}. " \
                                'A company admin can allow 30 more days.',
                         share_closed: true, can_renew: current_user.effective_admin? },
                 status: :unprocessable_entity
          return false
        end

        render json: { error: 'Only a completed agreement with its signed document can be shared.' }, status: :unprocessable_entity
        false
      end

      def set_agreement
        # The nested signer and attachment routes name it :agreement_id; reading only
        # :id made every one of them answer "Agreement not found".
        @agreement = @company.agreements.active.find(params[:agreement_id] || params[:id])
      rescue ActiveRecord::RecordNotFound
        render json: { error: 'Agreement not found' }, status: :not_found
      end

      def agreement_params
        permitted = params.require(:agreement).permit(
          :title, :description, :category, :document_url, :content,
          :content_type, :expires_at, :reminder_frequency_days, :location_id,
          :contact_id, :account_id, :deal_id,
          :delivery_method, :signing_order, :message_to_signers, :sensitive
        )

        # Handle JSONB fields - must use permit!/to_unsafe_h for arbitrary nested structures
        # Rails 8 raises ActionController::UnfilteredParameters without this
        raw = params[:agreement].to_unsafe_h

        permitted[:field_placements] = raw[:field_placements] if raw[:field_placements].present?
        permitted[:merge_field_values] = raw[:merge_field_values] if raw[:merge_field_values].present?
        permitted[:merge_field_placements] = raw[:merge_field_placements] if raw[:merge_field_placements].present?
        if raw[:metadata].present?
          # What the server records about the Deal Sheet (its stamp, the
          # package, a change order, an unlock) decides locking and sending,
          # so a client never writes it: incoming values are dropped and the
          # agreement's own are kept.
          incoming = raw[:metadata].to_h.deep_stringify_keys.except(*Agreement::SERVER_METADATA_KEYS)
          kept = @agreement ? @agreement.metadata.to_h.slice(*Agreement::SERVER_METADATA_KEYS) : {}
          base = @agreement ? @agreement.metadata.to_h : {}
          permitted[:metadata] = base.merge(incoming).merge(kept)
        end
        permitted[:document_urls] = raw[:document_urls] if raw[:document_urls].present?
        permitted[:custom_field_values] = raw[:custom_field_values] if raw[:custom_field_values].present?
        permitted[:custom_field_definitions] = raw[:custom_field_definitions] if raw[:custom_field_definitions].present?
        permitted[:optional_equipment_snapshot] = raw[:optional_equipment_snapshot] if raw[:optional_equipment_snapshot].present?

        permitted
      end

      # Standard merge field keys that are valid in formula references
      # These are the dotted keys from AgreementMergeFieldsController
      def standard_merge_field_keys
        %w[
          vehicle.price deal.amount deal.probability
          invoice.total invoice.amount_due
          vehicle.bedrooms vehicle.bathrooms vehicle.length vehicle.width vehicle.year
        ]
      end

      # Merge field values the builder resolved (deal.*, vehicle.*, line items),
      # so formulas can read deal data directly. Plain scalars only.
      def formula_merge_values
        raw = params[:merge_values]
        raw = raw.to_unsafe_h if raw.respond_to?(:to_unsafe_h)
        return {} unless raw.is_a?(Hash)

        raw.each_with_object({}) do |(k, v), out|
          out[k.to_s] = v.to_s if FormulaEngine.merge_reference?(k) && (v.is_a?(String) || v.is_a?(Numeric))
        end
      end

      def agreement_custom_field_params
        raw = params[:custom_field] || params[:custom_field_definition] || {}
        raw = raw.respond_to?(:to_unsafe_h) ? raw.to_unsafe_h : raw.to_h
        raw.stringify_keys.slice(
          'key', 'label', 'type', 'group', 'page', 'required', 'position',
          'formula', 'options', 'format_as', 'placeholder', 'filled_by', 'merge_from', 'options_from'
        )
      end

      def signer_params
        params.require(:signer).permit(:name, :email, :phone, :role, :signing_order, :signable_type, :signable_id)
      end

      # Sync signers from the frontend payload
      # While editable (a draft, or sent and unsigned): the payload is the whole
      # list (kept, changed, added, removed). Out for signature, anyone added is
      # sent their invite.
      # Otherwise preserves existing signers that have already been sent/signed
      def sync_signers(agreement)
        signers_data = params[:agreement][:signers]
        return if signers_data.blank?

        if agreement.can_edit?
          out_for_signature = agreement.status != Agreement::STATUS_DRAFT
          invite = []
          # Draft: the payload replaces the list, all or nothing: a signer that
          # won't save must not cost the agreement the signers it already had.
          #
          # A signer the editor sends back (same name and email; it sends no ids)
          # keeps their row, so their id and signing link stay the same. Deleting
          # and recreating them on every save gave them new ids, and any other
          # window still open on the agreement then asked for a signer that no
          # longer existed: "Signer not found" on Sign in person (prod agreement
          # 109, 2026-12-10, saved by one window while another handed over).
          Agreement.transaction do
            key = ->(name, email) { [name.to_s.strip.downcase, email.to_s.strip.downcase] }
            existing = agreement.agreement_signers.order(:id).to_a.group_by { |s| key.call(s.name, s.email) }
            kept = []

            signers_data.each do |sd|
              sd = sd.to_unsafe_h if sd.respond_to?(:to_unsafe_h)
              was = existing[key.call(sd['name'], sd['email'])]&.shift

              # Determine signable (polymorphic link to Contact). The editor sends
              # names and emails only, so a signer it sends back keeps the person
              # they were linked to.
              signable_type = sd['signable_type'] || (sd['contact_id'].present? ? 'Contact' : nil)
              signable_id = sd['signable_id'] || sd['contact_id']
              if signable_type.blank? && was
                signable_type = was.signable_type
                signable_id = was.signable_id
              end

              attrs = {
                name: sd['name'],
                email: sd['email'].to_s,
                phone: sd['phone'],
                role: sd['role'] || 'signer',
                signing_order: sd['signing_order'] || 1,
                signable_type: signable_type,
                signable_id: signable_id
              }

              if was
                # A texted code belongs to the number it went to.
                if was.phone.to_s != sd['phone'].to_s
                  attrs.merge!(phone_code_digest: nil, phone_code_sent_at: nil, phone_code_attempts: 0, phone_verified_at: nil)
                end
                was.update!(attrs)
                kept << was.id
              else
                added = agreement.agreement_signers.create!(attrs)
                kept << added.id
                invite << added
              end
            end

            agreement.agreement_signers.where.not(id: kept).destroy_all
          end

          if out_for_signature
            invite.each do |s|
              AgreementAuditLog.log!(agreement, AgreementAuditLog::ACTION_SIGNER_ADDED, agreement_signer: s,
                                                                                         performed_by: current_user, metadata: { 'signer_name' => s.name })
              SendAgreementJob.perform_later(agreement.id, s.id) unless s.is_cc?
            end
          end
        else
          # Non-draft: only add NEW signers (don't touch existing)
          existing_emails = agreement.agreement_signers.pluck(:email).map(&:downcase)

          signers_data.each do |sd|
            sd = sd.to_unsafe_h if sd.respond_to?(:to_unsafe_h)
            next if existing_emails.include?(sd['email']&.downcase)

            agreement.agreement_signers.create!(
              name: sd['name'],
              email: sd['email'],
              phone: sd['phone'],
              role: sd['role'] || 'signer',
              signing_order: sd['signing_order'] || 1
            )
          end
        end
      end

      # Snapshots the deal's line items for a newly-created agreement. Delegates to
      # Agreements::DealLineItemsResolver so this path stays in sync with
      # Agreement#snapshot_deal_equipment! (called on refresh/refetch).
      def build_equipment_snapshot(deal_id)
        deal = @company.deals.find_by(id: deal_id)
        return [] unless deal

        Agreements::DealLineItemsResolver.call(deal)
      rescue => e
        Rails.logger.error("Failed to snapshot deal equipment: #{e.message}")
        []
      end

      # Who saved last, as the other window will read it. Proxied in, it names both.
      def last_edited_by_stamp
        name = current_user&.name.presence || current_user&.email
        name = "#{original_user.name.presence || original_user.email} (as #{name})" if impersonating? && original_user && original_user != current_user
        { 'name' => name, 'user_id' => current_user&.id, 'at' => Time.current.iso8601 }
      end

      def edited_elsewhere_message(by)
        who = by['name'].presence || 'Someone'
        at = by['at'].present? ? " at #{Time.zone.parse(by['at']).in_time_zone(@company&.time_zone || 'America/Denver').strftime('%-l:%M %p')}" : ''
        "#{who} saved this agreement in another window#{at}. Reload to see their changes before you make more."
      end

      def agreement_json(agreement, detailed: false)
        data = {
          id: agreement.id,
          agreement_number: agreement.agreement_number,
          title: agreement.title,
          description: agreement.description,
          status: agreement.status,
          category: agreement.category,
          content_type: agreement.content_type,
          signing_progress: agreement.signing_progress,
          has_unsigned_preparer_fields: agreement.has_unsigned_preparer_fields?,
          expires_at: agreement.expires_at,
          sent_at: agreement.sent_at,
          completed_at: agreement.completed_at,
          prepared_by_id: agreement.prepared_by_id,
          prepared_by_name: agreement.prepared_by&.name,
          location_id: agreement.location_id,
          location_name: agreement.location&.name,
          contact_id: agreement.contact_id,
          account_id: agreement.account_id,
          deal_id: agreement.deal_id,
          contact_name: agreement.contact&.respond_to?(:name) ? agreement.contact.name : [agreement.contact&.first_name, agreement.contact&.last_name].compact.join(' '),
          account_name: agreement.account&.name,
          deal_name: agreement.deal&.respond_to?(:title) ? agreement.deal.title : agreement.deal&.name,
          delivery_method: agreement.delivery_method,
          signing_order: agreement.signing_order,
          message_to_signers: agreement.message_to_signers,
          signers_count: agreement.agreement_signers.size,
          signer_names: agreement.agreement_signers
            .select { |s| s.role == 'signer' }
            .sort_by(&:signing_order)
            .map(&:name),
          custom_field_values: agreement.custom_field_values,
          sensitive: agreement.sensitive,
          # Opens step by step at the desk (Sign in Person).
          credit_application: agreement.credit_application?,
          template_sensitive: agreement.agreement_template&.sensitive || false,
          share_until: agreement.share_open_until,
          optional_equipment_snapshot: agreement.optional_equipment_snapshot,
          # The Deal Sheet version it was made from, and whether the LIVE one has moved on.
          deal_sheet: agreement.deal_sheet_status,
          created_at: agreement.created_at,
          updated_at: agreement.updated_at,
          edit_version: agreement.edit_version
        }

        data[:credit_application] = agreement.credit_application?
        # A website application whose code could not be texted: Send again (Tom, 2026-12-08).
        data[:code_not_sent] = agreement.metadata.to_h['code_not_sent'] == true
        data[:can_open_credit_application] = CreditApplications::Access.open?(current_user, agreement)

        if detailed
          data.merge!(
            # Whether a signer can be handed this screen now. Detailed only: it queries
            # the signers, and the list endpoint renders this for every row.
            can_sign_in_person: agreement.can_sign_in_person?,
          # Editable until someone signs (Agreement#can_edit?).
          can_edit: agreement.can_edit?,
            content: agreement.content,
            document_url: agreement.status == Agreement::STATUS_COMPLETED && agreement.sealed_document_url.present? ?
              agreement.sealed_document_url_link : agreement.document_url_link,
            sealed_document_url: agreement.sealed_document_url_link,
            original_document_url: agreement.document_url_link,
            document_urls: agreement.document_urls_links,
            custom_field_definitions: agreement.custom_field_definitions,
            template_id: agreement.agreement_template_id,
            template_name: agreement.agreement_template&.name,
            field_placements: agreement.field_placements,
            merge_field_values: agreement.merge_field_values,
            merge_field_placements: agreement.merge_field_placements,
            metadata: agreement.metadata,
            voided_at: agreement.voided_at,
            void_reason: agreement.void_reason,
            declined_at: agreement.declined_at,
            reminder_frequency_days: agreement.reminder_frequency_days,
            version: agreement.version,
            parent_agreement_id: agreement.parent_agreement_id,
            signers: agreement.agreement_signers.order(:signing_order).map { |s|
              {
                id: s.id,
                name: s.name,
                email: s.email,
                phone: s.phone,
                role: s.role,
                status: s.status,
                signing_order: s.signing_order,
                signed_at: s.signed_at,
                viewed_at: s.viewed_at,
                declined_at: s.declined_at,
                signature_method: s.signature_method,
                signed_in_person: s.signed_in_person,
                hosted_by_name: s.hosted_by&.name,
                signing_url: s.signing_url,
                signable_type: s.signable_type,
                signable_id: s.signable_id,
                delivery_error: s.delivery_error,
                delivery_error_at: s.delivery_error_at
              }
            },
            attachments: agreement.agreement_attachments.map { |a|
              {
                id: a.id,
                filename: a.filename,
                file_url: a.file_url_link,
                content_type: a.file_content_type,
                file_size: a.byte_size,
                byte_size: a.byte_size,
                attachable_type: a.attachable_type,
                attachable_id: a.attachable_id,
                uploaded_by_name: a.attached_by&.name,
                created_at: a.created_at
              }
            },
            recent_audit_logs: agreement.agreement_audit_logs.order(created_at: :desc).limit(20).map { |l|
              {
                id: l.id,
                action: l.action,
                ip_address: l.ip_address,
                signer_name: l.agreement_signer&.name,
                metadata: l.metadata,
                created_at: l.created_at
              }
            }
          )
        end

        # Without the permission a credit application shows that it exists, who
        # it is from and how far along it is, never its document or answers.
        if detailed && agreement.credit_application? && !data[:can_open_credit_application]
          data.merge!(document_url: nil, sealed_document_url: nil, original_document_url: nil, document_urls: [],
                      merge_field_values: {}, custom_field_values: {})
        end

        data
      end
    end
  end
end
