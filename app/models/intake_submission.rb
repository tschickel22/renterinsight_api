class IntakeSubmission < ApplicationRecord
  belongs_to :intake_form
  belongs_to :lead, optional: true
  
  # 'data' column is already JSON type, no need to serialize
  # Just use accessor methods for compatibility
  
  # Alias for compatibility
  def payload
    data
  end
  
  def payload=(value)
    self.data = value
  end
  
  # Whoever this submission turned out to be — a newly created lead, an
  # existing lead it was absorbed into, or an existing contact/account it was
  # attached to. Set at each of create_lead_from_submission's three exits so
  # landing-page attribution below does not have to re-derive it.
  attr_accessor :resolved_entity

  before_create :set_submitted_at
  after_create :create_lead_from_submission
  after_create :identify_landing_page_visitor
  after_create :increment_form_count
  # After commit, so an inquiry rolled back never reaches an outside inbox, and
  # declared last so the lead (or the existing record it matched) is known.
  after_create_commit :forward_to_outside_inboxes
  
  scope :recent, -> { order(submitted_at: :desc) }
  scope :with_leads, -> { where(lead_created: true) }
  scope :without_leads, -> { where(lead_created: false) }
  
  def create_lead_from_submission
    return if lead_created? || lead.present?
    
    form = intake_form
    return unless form.auto_create_lead  # Skip if auto-create is disabled
    
    submission_data = data || {}
    
    # Use explicit field mappings if available
    field_mappings = form.field_mappings || {}
    
    # Lead source resolution now lives in SourceResolverService — the exact
    # same 4-tier chain (explicit id → name/utm with fuzzy match → default →
    # "Web Form" fallback) is used here and on the partner API webhook path,
    # so a Zapier lead and an intake form lead attribute the same way.
    explicit_source_id = submission_data['source_id'] || submission_data['sourceId']
    utm_source_raw     = submission_data['utm_source'] || submission_data['utmSource']
    source_name        = utm_source_raw.present? ? utm_source_raw.to_s.tr('_', ' ').split.map(&:capitalize).join(' ') : nil

    resolved_source = SourceResolverService.resolve(
      company: Company.find_by(id: form.company_id),
      source_id: explicit_source_id,
      source_name: source_name,
      default_source_id: form.source_id
    )
    source_id = resolved_source&.id
    Rails.logger.info "[IntakeSubmission] Resolved source_id=#{source_id} (#{resolved_source&.name})" if resolved_source
    
    lead_data = {
      company_id: form.company_id,
      source_id: source_id,
      status: 'new'
    }

    # Carry campaign attribution through from the landing URL. Without this a
    # lead from a paid-ad intake form is indistinguishable from a walk-in, and
    # AdCampaign#matched_leads_scope (utm_campaign / utm_content) can never
    # attribute it — the ad reports 0 leads and -100% ROI forever.
    %w[utm_source utm_medium utm_campaign utm_content utm_term].each do |utm|
      camel = utm.camelize(:lower)
      value = submission_data[utm].presence || submission_data[camel].presence
      lead_data[utm.to_sym] = value if value.present?
    end

    # Resolve location so a lead is NEVER orphaned (location-null leads are
    # invisible to location-scoped users). Priority:
    #   1. explicit location_id from the form's location picker
    #   2. location bound to the form itself (one-form-per-location setups)
    #   3. vehicle_location_id from an inventory embed
    #   4. company default location (safety net) so the lead stays visible
    # A posted location counts only if it is one of the form's company's
    # (any location id used to be taken as given, 2026-11-27).
    posted_location = submission_data['location_id'].presence &&
                      Location.find_by(id: submission_data['location_id'].to_i, company_id: intake_form.company_id)
    if posted_location
      lead_data[:location_id] = posted_location.id
      Rails.logger.info "[IntakeSubmission] Assigning location_id from form picker: #{lead_data[:location_id]}"
    elsif form.respond_to?(:location_id) && form.location_id.present?
      lead_data[:location_id] = form.location_id
      Rails.logger.info "[IntakeSubmission] Assigning location_id from form binding: #{lead_data[:location_id]}"
    elsif submission_data['vehicle_location_id'].present?
      lead_data[:location_id] = submission_data['vehicle_location_id'].to_i
      Rails.logger.info "[IntakeSubmission] Assigning location_id from vehicle: #{lead_data[:location_id]}"
    else
      fallback_location_id = company_default_location_id(form.company_id)
      if fallback_location_id.present?
        lead_data[:location_id] = fallback_location_id
        Rails.logger.info "[IntakeSubmission] No location resolved; using company default: #{fallback_location_id}"
      else
        Rails.logger.warn "[IntakeSubmission] No location resolved and no company default available; lead will be company-scoped only"
      end
    end
    
    # The home the enquiry is about, so it lands in the lead's own "home
    # interested in" field rather than only in a note.
    #
    # An inventory embed already sends vehicle_title, vehicle_vin and the rest,
    # and build_notes_with_vehicle has always written those into the note. The
    # id was never carried, so a salesperson opening the lead saw the home
    # described in free text and an empty dropdown beside it, with nothing
    # linking the two. Both now happen: the note stays, because a note is what
    # gets read first.
    #
    # Scoped to the form's company, or a submission could point a lead at
    # another tenant's stock.
    vehicle_id = submission_data['vehicle_id'] || submission_data['vehicleId']
    if vehicle_id.present?
      owned = Vehicle.where(id: vehicle_id.to_i, company_id: form.company_id).exists?
      if owned
        lead_data[:vehicle_id] = vehicle_id.to_i
        Rails.logger.info "[IntakeSubmission] Linked vehicle #{vehicle_id} to the lead"
      else
        Rails.logger.warn "[IntakeSubmission] Ignoring vehicle #{vehicle_id}: not owned by company #{form.company_id}"
      end
    end

    # Only set owner_id if notified_user exists. A form that rotates picks its
    # rep just before the lead is created, so an enquiry that lands on an
    # existing record does not use up someone's turn.
    if form.notified_user_id.present? && !form.rotates?
      lead_data[:owner_id] = form.notified_user_id
    end
    
    unmapped_data = {}
    # Answers mapped to one of the company's lead custom fields. These are
    # collected separately and folded into custom_field_values at the end,
    # because assigning them onto lead_data would be an attribute writer that
    # doesn't exist and would take the whole lead down with it.
    custom_values = {}

    Rails.logger.info "[IntakeSubmission] Form fields: #{form.fields.inspect}"
    Rails.logger.info "[IntakeSubmission] Submission data: #{submission_data.inspect}"
    
    # Map fields using explicit mappings
    form.fields.each do |field|
      field_name = field['name'] || field[:name]
      field_type = field['type'] || field[:type]
      lead_field = field['leadField'] || field[:leadField]
      lead_field_map = field['leadFieldMap'] || field[:leadFieldMap] || {}
      value = submission_data[field_name] || submission_data[field_name.to_sym]

      Rails.logger.info "[IntakeSubmission] Processing field: #{field_name}, type: #{field_type}, leadField: #{lead_field}, value: #{value.inspect}"

      # Address block: one form field, up to five sub-values, each mapped to
      # its own CRM Lead attribute. Sub-values that aren't mapped fall into
      # unmapped_data so they still show up in the lead's notes.
      if field_type == 'address' && value.is_a?(Hash)
        sub_values = value.transform_keys(&:to_s)
        lead_field_map.to_h.each do |sub_key, mapped_lead_field|
          next if mapped_lead_field.blank?
          sub_value = sub_values[sub_key.to_s]
          if sub_value.present?
            assign_mapped_value(lead_data, custom_values, mapped_lead_field, sub_value)
            Rails.logger.info "[IntakeSubmission] Mapped #{field_name}.#{sub_key} -> #{mapped_lead_field} = #{sub_value}"
          end
        end
        # Any unmapped sub-values ride along in unmapped_data under a
        # namespaced key so they don't collide with other fields.
        sub_values.each do |sub_key, sub_value|
          next if sub_value.blank?
          next if lead_field_map[sub_key].present? || lead_field_map[sub_key.to_sym].present?
          unmapped_data["#{field_name}_#{sub_key}"] = sub_value
        end
      elsif lead_field.present? && value.present?
        assign_mapped_value(lead_data, custom_values, lead_field, value)
        Rails.logger.info "[IntakeSubmission] Mapped #{field_name} -> #{lead_field} = #{value}"
      elsif value.present?
        unmapped_data[field_name] = value
      end
    end

    # String keys throughout: a JSONB column round-trips as strings, and symbol
    # keys written on the way in produce a hash that never matches on the way
    # out (see the metadata rule in CLAUDE.md).
    if custom_values.any?
      lead_data[:custom_field_values] = custom_values.deep_stringify_keys
      Rails.logger.info "[IntakeSubmission] Custom field values: #{lead_data[:custom_field_values].inspect}"
    end
    
    # Smart field detection: If no explicit mappings found contact info,
    # try to auto-detect from common field naming patterns
    if lead_data[:email].blank? && lead_data[:phone].blank? && lead_data[:first_name].blank?
      Rails.logger.info "[IntakeSubmission] No contact info from mappings, trying smart detection..."
      
      submission_data.each do |key, value|
        next if value.blank?
        key_lower = key.to_s.downcase
        
        # Email detection
        if lead_data[:email].blank? && (key_lower.include?('email') || value.to_s.match?(/\A[\w+\-.]+@[a-z\d\-.]+\.[a-z]+\z/i))
          lead_data[:email] = value
          Rails.logger.info "[IntakeSubmission] Auto-detected email: #{value}"
        end
        
        # Phone detection
        if lead_data[:phone].blank? && (key_lower.include?('phone') || key_lower.include?('mobile') || key_lower.include?('cell'))
          lead_data[:phone] = value
          Rails.logger.info "[IntakeSubmission] Auto-detected phone: #{value}"
        end
        
        # First name detection
        if lead_data[:first_name].blank? && (key_lower == 'first_name' || key_lower == 'firstname' || key_lower == 'first')
          lead_data[:first_name] = value
          Rails.logger.info "[IntakeSubmission] Auto-detected first_name: #{value}"
        end
        
        # Last name detection
        if lead_data[:last_name].blank? && (key_lower == 'last_name' || key_lower == 'lastname' || key_lower == 'last')
          lead_data[:last_name] = value
          Rails.logger.info "[IntakeSubmission] Auto-detected last_name: #{value}"
        end
        
        # Full name detection (split into first/last)
        if lead_data[:first_name].blank? && (key_lower == 'name' || key_lower == 'full_name' || key_lower == 'fullname')
          parts = value.to_s.split(' ', 2)
          lead_data[:first_name] = parts[0] if parts[0].present?
          lead_data[:last_name] = parts[1] if parts[1].present?
          Rails.logger.info "[IntakeSubmission] Auto-detected name: first=#{parts[0]}, last=#{parts[1]}"
        end
      end
    end
    
    Rails.logger.info "[IntakeSubmission] Final lead_data before validation: #{lead_data.inspect}"
    
    # Skip if no contact info
    unless lead_data[:email].present? || lead_data[:phone].present? || lead_data[:first_name].present?
      Rails.logger.warn "[IntakeSubmission] Skipping lead creation - no contact info found"
      return
    end

    # ── Duplicate resolution ─────────────────────────────────────────
    # Before creating a brand-new lead, check whether this person already
    # exists in the company across leads / contacts / accounts. We never drop
    # the inquiry — we either absorb it into the existing lead, or attach it as
    # a note to the existing contact/account/converted-lead and notify.
    company_obj = Company.find_by(id: form.company_id)
    resolver_match = nil
    if company_obj
      resolver_match = IdentityResolver.new(
        company_obj,
        email: lead_data[:email],
        phone: lead_data[:phone]
      ).resolve
    end

    if resolver_match
      Rails.logger.info "[IntakeSubmission] Identity match: #{resolver_match.type} ##{resolver_match.record.id} (converted=#{resolver_match.converted}, matched=#{resolver_match.matched})"

      # Whichever branch runs, this is the person. Recorded here rather than in
      # each branch so a future fourth case cannot forget it.
      self.resolved_entity = resolver_match.record

      if resolver_match.type == :lead && resolver_match.converted == false
        # CASE A: absorb into the existing (non-converted) lead.
        return absorb_into_existing_lead(resolver_match.record, lead_data, submission_data, unmapped_data, form)
      else
        # CASE B: existing contact / account / converted lead. Do NOT create a
        # new lead. Attach a note to that record and notify as an existing
        # customer inquiry.
        return attach_inquiry_to_existing(resolver_match, lead_data, submission_data, unmapped_data, form)
      end
    end
    
    Rails.logger.info "[IntakeSubmission] Creating lead with data: #{lead_data.inspect}"
    lead_data[:owner_id] = form.next_owner_id if form.rotates?
    new_lead = Lead.create!(lead_data.merge(origin: Lead::ORIGIN_INTAKE_FORM))
    Rails.logger.info "[IntakeSubmission] Lead created successfully: #{new_lead.id}"

    self.resolved_entity = new_lead
    @made_new_lead = true # absorbing into an existing lead also sets lead_created
    update_columns(lead_id: new_lead.id, lead_created: true)
    record_marketing_consent!(new_lead)
    record_sms_consent!(new_lead)
    
    Rails.logger.info "Created lead #{new_lead.id} from intake submission #{id}"
    
    # Create note with vehicle information (if from inventory embed) and unmapped fields
    begin
      # Get notes from form field mapping (if any field was mapped to 'notes')
      form_mapped_notes = lead_data[:notes]
      
      # Build note content with vehicle info and/or unmapped data
      note_content = build_notes_with_vehicle(submission_data, unmapped_data, form, form_mapped_notes)
      
      if note_content.present?
        Note.create!(
          entity_type: 'lead',
          entity_id: new_lead.id,
          content: note_content,
          created_by_name: 'System (Intake Form)'
        )
        Rails.logger.info "Created note for lead #{new_lead.id} with form submission details"
      end
    rescue => note_error
      Rails.logger.error "Failed to create note for lead #{new_lead.id}: #{note_error.message}"
      # Don't fail the entire lead creation if note creation fails
    end
    
    # Create activity and send notification if enabled
    create_activity_and_notify(new_lead, form) if form.auto_create_activity
    
    new_lead
  rescue => e
    Rails.logger.error "Failed to create lead from submission #{id}: #{e.message}"
    Rails.logger.error e.backtrace.join("\n")
    nil
  end
  
  # CASE A: A non-converted lead already exists for this person. Absorb the
  # new submission into it instead of creating a duplicate. Fill only empty
  # fields (never overwrite good data), log the full submission as a note
  # (including any conflicting values), link this submission to that lead, and
  # notify the designated user that an EXISTING lead was updated.
  # Route one mapped answer to the right place. A target namespaced with
  # `custom:` is one of the company's lead custom fields and belongs in the
  # custom_field_values JSONB; anything else is a Lead column.
  #
  # Without the split, mapping a form field to a custom field raised
  # UnknownAttributeError on Lead.create! and lost the entire submission, not
  # just the one answer — which is why the mapping list only ever offered the
  # eleven standard columns.
  def assign_mapped_value(lead_data, custom_values, target, value)
    target = target.to_s
    if target.start_with?(IntakeForm::CUSTOM_FIELD_PREFIX)
      custom_values[target.delete_prefix(IntakeForm::CUSTOM_FIELD_PREFIX)] = value
    else
      lead_data[target.to_sym] = value
    end
  end

  def absorb_into_existing_lead(existing_lead, lead_data, submission_data, unmapped_data, form)
    Rails.logger.info "[IntakeSubmission] Absorbing into existing lead ##{existing_lead.id} (fill-empty merge)"

    # Only consider real lead attributes for the merge; drop control keys.
    mergeable = lead_data.except(:company_id, :source_id, :status, :location_id, :owner_id)
    merge_result = MergeHelper.fill_empty(existing_lead, mergeable)
    existing_lead.save! if merge_result[:applied].any?

    # Point this submission at the existing lead. lead_created stays semantically
    # true (a lead exists for this submission), but we did not create a new one.
    update_columns(lead_id: existing_lead.id, lead_created: true)
    record_marketing_consent!(existing_lead)
    record_sms_consent!(existing_lead)

    # Build the note: standard submission detail + any fill-empty conflicts.
    begin
      form_mapped_notes = lead_data[:notes]
      base_note = build_notes_with_vehicle(submission_data, unmapped_data, form, form_mapped_notes)
      conflict_block = MergeHelper.conflicts_note(merge_result[:conflicts])
      applied_block =
        if merge_result[:applied].any?
          "✅ FILLED EMPTY FIELDS FROM THIS SUBMISSION: " +
            merge_result[:applied].keys.map { |k| k.to_s.humanize }.join(', ')
        end

      note_content = [
        "🔁 REPEAT INQUIRY — absorbed into existing lead ##{existing_lead.id}",
        applied_block,
        conflict_block,
        base_note
      ].compact.join("\n\n")

      Note.create!(
        entity_type: 'lead',
        entity_id: existing_lead.id,
        content: note_content,
        created_by_name: 'System (Intake Form)'
      )
    rescue => note_error
      Rails.logger.error "[IntakeSubmission] Failed to write absorb note for lead #{existing_lead.id}: #{note_error.message}"
    end

    # Notify the designated user — as an UPDATE to an existing lead.
    create_activity_and_notify(existing_lead, form, mode: :existing_lead) if form.auto_create_activity

    existing_lead
  rescue => e
    Rails.logger.error "[IntakeSubmission] absorb_into_existing_lead failed: #{e.message}"
    Rails.logger.error e.backtrace.first(5).join("\n")
    nil
  end

  # CASE B: The person already exists as a contact, account, or converted lead.
  # Do NOT create a new lead. Attach a note to that existing record capturing
  # the inquiry, and notify the designated user that an existing customer
  # reached out (wording differs from a brand-new lead).
  def attach_inquiry_to_existing(match, lead_data, submission_data, unmapped_data, form)
    record = match.record
    entity_label = case match.type
                   when :account then 'Account'
                   when :contact then 'Contact'
                   when :lead    then 'converted Lead'
                   end
    Rails.logger.info "[IntakeSubmission] Attaching inquiry to existing #{entity_label} ##{record.id}"

    # Note entity_type convention differs by record type in this app:
    #   leads  -> 'lead'   (lowercase, as used elsewhere here)
    #   others -> 'Contact' / 'Account' (capitalized, as used in their controllers)
    note_entity_type = case match.type
                       when :lead    then 'lead'
                       when :contact then 'Contact'
                       when :account then 'Account'
                       end

    # Fill-empty merge: enrich the matched record with any submission fields
    # it doesn't already have (never overwrite existing data). MergeHelper
    # only touches columns that actually exist on the record, so this is
    # safe across Contact/Account/Lead. Conflicts are captured for the note.
    mergeable = lead_data.except(:company_id, :source_id, :status, :location_id, :owner_id)
    merge_result = { applied: {}, conflicts: [] }
    begin
      merge_result = MergeHelper.fill_empty(record, mergeable)
      record.save! if merge_result[:applied].any?
    rescue => merge_error
      Rails.logger.error "[IntakeSubmission] Fill-empty merge failed on #{entity_label} #{record.id}: #{merge_error.message}"
    end

    begin
      form_mapped_notes = lead_data[:notes]
      base_note = build_notes_with_vehicle(submission_data, unmapped_data, form, form_mapped_notes)
      header = "👤 EXISTING CUSTOMER INQUIRY — already in system as #{entity_label} ##{record.id}. " \
               "New intake submission received; no new lead created."
      applied_block =
        if merge_result[:applied].any?
          "✅ FILLED EMPTY FIELDS FROM THIS SUBMISSION: " +
            merge_result[:applied].keys.map { |k| k.to_s.humanize }.join(', ')
        end
      conflict_block = MergeHelper.conflicts_note(merge_result[:conflicts])
      note_content = [header, applied_block, conflict_block, base_note].compact.join("\n\n")

      Note.create!(
        entity_type: note_entity_type,
        entity_id: record.id,
        content: note_content,
        created_by_name: 'System (Intake Form)'
      )
    rescue => note_error
      Rails.logger.error "[IntakeSubmission] Failed to write inquiry note for #{entity_label} #{record.id}: #{note_error.message}"
    end

    # This submission did not create a lead. Leave lead_id nil; mark handled.
    update_columns(lead_created: false)

    # Notify designated user that an EXISTING customer submitted the form.
    notify_existing_customer_inquiry(match, form) if form.auto_create_activity

    record
  rescue => e
    Rails.logger.error "[IntakeSubmission] attach_inquiry_to_existing failed: #{e.message}"
    Rails.logger.error e.backtrace.first(5).join("\n")
    nil
  end

  # Notification for CASE B (existing contact/account/converted lead). Sends a
  # bell/email to the designated user, worded as an existing-customer inquiry
  # rather than a new lead. Links to the matched record's detail page.
  def notify_existing_customer_inquiry(match, form)
    record = match.record
    # Recipient priority: record.owner (the assigned rep) wins, then the form's
    # configured notified_user. This matches the product rule that inquiries
    # about an existing customer go to that customer's owner, not to whoever
    # happened to be listed on the form.
    notified_user =
      (record.respond_to?(:owner) ? record.owner : nil) ||
      (form.notified_user_id.present? ? User.find_by(id: form.notified_user_id) : nil)
    return unless notified_user

    person_name = match.name.presence || 'Existing customer'
    entity_label = case match.type
                   when :account then 'Account'
                   when :contact then 'Contact'
                   else 'Customer'
                   end

    # Bell/popup activity is attached to a lead in this system; for non-lead
    # records we skip the LeadActivity row and send the email notification,
    # which is the channel that must always fire per product requirement.
    begin
      send_existing_customer_email(match, form, notified_user, person_name, entity_label)
    rescue => e
      Rails.logger.error "[IntakeSubmission] existing-customer notify failed: #{e.message}"
    end
  end

  # Email variant for CASE B — "existing customer submitted your form".
  def send_existing_customer_email(match, form, user, person_name, entity_label)
    return unless user.email.present?

    company = Company.find_by(id: form.company_id)
    record = match.record
    frontend_url = ENV['FRONTEND_URL'] || Brand.app_url
    detail_path = case match.type
                  when :account then "/accounts/#{record.id}"
                  when :contact then "/contacts/#{record.id}"
                  when :lead    then "/crm/leads/#{record.id}"
                  else "/"
                  end

    if form.starts_credit_application?
      return send_credit_application_started_email(record, form, user, company, frontend_url, true, path: detail_path,
                                                                                                    label: entity_label)
    end

    subject = "Existing customer inquiry: #{person_name} - #{form.name}"
    body = <<~HTML
      <h2>Existing Customer Submitted Your Intake Form</h2>
      <p><strong>#{person_name}</strong> submitted your intake form <strong>"#{form.name}"</strong>.</p>
      <p>This person is <strong>already in your system</strong> as a #{entity_label} (##{record.id}), so no new lead was created. The inquiry has been logged as a note on their record.</p>

      <h3>Contact Information</h3>
      <p>
        <strong>Name:</strong> #{person_name}<br>
        <strong>Email:</strong> #{record.try(:email) || 'Not provided'}<br>
        <strong>Phone:</strong> #{record.try(:phone) || 'Not provided'}
      </p>

      <p><a href="#{frontend_url}#{detail_path}" style="background-color: #3b82f6; color: white; padding: 12px 24px; text-decoration: none; border-radius: 5px; display: inline-block;">View #{entity_label} in CRM</a></p>

      <hr>
      <p style="color: #6b7280; font-size: 12px;">#{company&.name || 'RenterInsight'} - Automated Notification</p>
    HTML

    # Attach the Communication row to the recipient rep, not to the customer
    # record. This is a system-to-rep ping ("hey, look at this incoming"), not
    # part of the customer's conversation — putting it on the customer's
    # timeline was confusing (looked like a failed email TO the customer).
    #
    # Deliberately does NOT pass `user:`. This is a platform-generated
    # notification TO a rep, not correspondence FROM one, so the sender must
    # resolve Location → Company → Platform. Passing the recipient here made
    # the user tier fire, which meant the From address swung around based on
    # whether that rep happened to have a personal mailbox connected — and
    # when they didn't, it fell to whichever individual's mailbox was wired
    # into the company config. See send_intake_lead_email for the same rule.
    CommunicationService.send_email(
      communicable: user,
      to: user.email,
      subject: subject,
      body: body,
      category: 'system',
      content_type: 'text/html',
      skip_preference_check: true,
      metadata: {
        source: 'intake_form_existing_customer',
        form_id: form.id,
        form_name: form.name,
        matched_entity_type: match.type.to_s,
        matched_entity_id: record.id
      }
    )
    Rails.logger.info "[IntakeSubmission] ✅ Sent existing-customer inquiry email to #{user.email} (company/platform sender)"
  end

  def create_activity_and_notify(lead, form, mode: :new_lead)
    Rails.logger.info "[IntakeSubmission] >>> create_activity_and_notify called for lead #{lead.id}, form #{form.id}"
    # A rotating form tells the rep the lead went to; otherwise the form's one person.
    recipient_id = (form.rotates? && lead.owner_id.presence) || form.notified_user_id
    return unless recipient_id.present?

    notified_user = User.find_by(id: recipient_id, company_id: form.company_id)
    Rails.logger.info "[IntakeSubmission] Notified user: #{notified_user&.email || 'NOT FOUND'} (ID: #{recipient_id})"
    return unless notified_user

    is_update = (mode == :existing_lead)
    # A financing form is an application, not an inquiry (Tom, 2026-12-07): never
    # "Repeat Inquiry", whether or not the buyer was already a lead.
    credit = form.starts_credit_application?
    subject_prefix = if credit then 'Credit Application Started'
                     elsif is_update then 'Repeat Inquiry on Existing Lead'
                     else 'New Lead from Intake Form'
                     end
    description_prefix = if credit then 'Started a credit application from'
                         elsif is_update then 'Existing lead re-submitted intake form'
                         else 'Lead captured via intake form'
                         end

    # Create activity for the notified user
    activity = LeadActivity.create!(
      lead_id: lead.id,
      user_id: notified_user.id,
      assigned_to_id: notified_user.id,
      activity_type: 'reminder',
      subject: "#{subject_prefix}: #{credit ? applicant_name(lead) : "#{lead.first_name} #{lead.last_name}"}",
      description: "#{description_prefix} '#{form.name}'. Contact: #{lead.email || lead.phone || 'N/A'}",
      priority: 'high',
      status: 'pending',
      reminder_time: Time.current,
      reminder_sent: false
    )

    # Creating the activity IS the bell notice and pop-up. LeadActivity's
    # after_create :schedule_reminders sees a reminder_time of now and calls
    # ActivityReminderService.send_reminder at once, so calling it again here
    # gave the rep two identical bell items and two pop-ups for every lead.

    # ALWAYS send email for intake form leads, regardless of user notification
    # preferences. This is a direct lead notification the dealer configured.
    send_intake_lead_email(lead, form, notified_user, is_update: is_update)

    # Followers of an existing lead hear about the new submission too
    # (backlog E86): a bell notice and the same email, no task of their own.
    lead.followers.select(&:active?).each do |follower|
      next if follower.id == notified_user.id

      NotificationService.create(
        recipient: follower,
        notification_type: :followed_record_activity,
        notifiable: lead,
        message: (form.starts_credit_application? ? "#{applicant_name(lead)} started a credit application" : "#{lead.first_name} #{lead.last_name} submitted '#{form.name}' again").squish,
        deliver_now: true,
        company_id: form.company_id,
        location_id: lead.location_id
      )
      send_intake_lead_email(lead, form, follower, is_update: is_update)
    end

    Rails.logger.info "Created activity #{activity.id} and sent full notification for lead #{lead.id} to user #{notified_user.email}"
  rescue => e
    Rails.logger.error "Failed to create activity/notification for lead #{lead.id}: #{e.message}"
    Rails.logger.error e.backtrace.join("\n")
  end
  
  def send_intake_lead_email(lead, form, user, is_update: false)
    return unless user.email.present?
    
    company = Company.find_by(id: form.company_id)
    submission_data = data || {}
    
    # Build vehicle info if from inventory embed
    vehicle_info = ""
    if submission_data['vehicle_title'].present?
      vehicle_info = "<br><br><strong>Home of Interest:</strong> #{submission_data['vehicle_title']}"
      vehicle_info += "<br>Price: $#{submission_data['vehicle_price']}" if submission_data['vehicle_price'].present?
      vehicle_info += "<br>Stock #: #{submission_data['vehicle_stock_number']}" if submission_data['vehicle_stock_number'].present?
      vehicle_info += "<br><a href='#{submission_data['vehicle_url']}'>View Listing</a>" if submission_data['vehicle_url'].present?
    end
    
    frontend_url = ENV['FRONTEND_URL'] || Brand.app_url

    return send_credit_application_started_email(lead, form, user, company, frontend_url, is_update) if form.starts_credit_application?

    heading = is_update ? 'Repeat Inquiry on Existing Lead' : 'New Lead from Intake Form'
    subject = if is_update
                "Repeat Inquiry: #{lead.first_name} #{lead.last_name} - #{form.name}"
              else
                "New Lead: #{lead.first_name} #{lead.last_name} - #{form.name}"
              end
    intro = if is_update
              "An <strong>existing lead</strong> re-submitted your intake form <strong>\"#{form.name}\"</strong>. We filled in any missing details and logged the new submission as a note — no duplicate lead was created."
            else
              "A new lead has been captured via your intake form <strong>\"#{form.name}\"</strong>."
            end

    body = <<~HTML
      <h2>#{heading}</h2>
      <p>#{intro}</p>
      
      <h3>Contact Information</h3>
      <p>
        <strong>Name:</strong> #{lead.first_name} #{lead.last_name}<br>
        <strong>Email:</strong> #{lead.email || 'Not provided'}<br>
        <strong>Phone:</strong> #{lead.phone || 'Not provided'}
        #{vehicle_info}
      </p>
      
      <p><a href="#{frontend_url}/crm/leads/#{lead.id}" style="background-color: #3b82f6; color: white; padding: 12px 24px; text-decoration: none; border-radius: 5px; display: inline-block;">View Lead in CRM</a></p>
      
      <hr>
      <p style="color: #6b7280; font-size: 12px;">#{company&.name || 'RenterInsight'} - Automated Lead Notification</p>
    HTML
    
    begin
      # Deliberately does NOT pass `user:`. Sender resolves Location \u2192 Company
      # \u2192 Platform only; the assigned rep decides WHO gets told about the lead,
      # never who the mail comes FROM. Routing this through the user tier meant
      # the From address depended on whether the assigned rep had a personal
      # mailbox connected, and when they didn't it fell through to whatever
      # individual mailbox was wired into the company config \u2014 so reps received
      # lead alerts that appeared to be sent by a coworker.
      CommunicationService.send_email(
        communicable: lead,
        to: user.email,
        subject: subject,
        body: body,
        category: 'system',
        content_type: 'text/html',
        skip_preference_check: true,
        metadata: {
          source: 'intake_form',
          form_id: form.id,
          form_name: form.name,
          existing_lead_update: is_update
        }
      )
      Rails.logger.info "[IntakeSubmission] \u2705 Sent intake lead email via CommunicationService to #{user.email}"
    rescue => e
      Rails.logger.error "[IntakeSubmission] \u274c Failed to send intake lead email: #{e.class} - #{e.message}"
      Rails.logger.error e.backtrace.first(5).join("\n")
    end
  end
  
  # The name the buyer typed on a financing form. The form may have matched an
  # existing record by phone or email whose name is someone else's.
  def applicant_name(record = nil)
    d = (data || {}).to_h.transform_keys(&:to_s)
    typed = [d['first_name'] || d['First Name'], d['last_name'] || d['Last Name']].compact.join(' ').strip
    typed.presence || [record.try(:first_name), record.try(:last_name)].compact.join(' ').strip.presence || 'A buyer'
  end

  # The dealer's notice that a buyer started a credit application from the
  # website. Name only: the answers stay in DealerTide behind the Credit
  # Applications permission, and a second email comes when it is signed.
  def send_credit_application_started_email(record, form, user, company, frontend_url, existing, path: nil, label: 'lead')
    return unless user.email.present?

    esc = ->(t) { ERB::Util.html_escape(t.to_s) }
    name = applicant_name(record)
    path ||= "/crm/leads/#{record.id}"
    matched = if existing
                "<p>They were already in DealerTide, so this was added to the existing #{esc.call(label)} " \
                "(#{esc.call([record.try(:first_name), record.try(:last_name)].compact.join(' '))}).</p>"
              else
                ''
              end
    body = <<~HTML
      <h2>Credit Application Started</h2>
      <p><strong>#{esc.call(name)}</strong> started a credit application from your form <strong>"#{esc.call(form.name)}"</strong>.</p>
      #{matched}
      <p>You will get another email when they sign it. Their answers are kept in DealerTide and are never emailed.</p>
      <p><a href="#{frontend_url}#{path}" style="background-color: #3b82f6; color: white; padding: 12px 24px; text-decoration: none; border-radius: 5px; display: inline-block;">View in DealerTide</a></p>
      <hr>
      <p style="color: #6b7280; font-size: 12px;">#{esc.call(company&.name)} - Automated Notification</p>
    HTML

    CommunicationService.send_email(
      communicable: record, to: user.email, subject: "Credit application started: #{name} - #{form.name}",
      body: body, category: 'system', content_type: 'text/html', skip_preference_check: true,
      metadata: { source: 'intake_form', form_id: form.id, form_name: form.name, credit_application: true }
    )
  rescue => e
    Rails.logger.error "[IntakeSubmission] credit application notice failed: #{e.class} - #{e.message}"
  end

  # Every inquiry, in full, to the form's outside inboxes (IntakeForm#forward_to_emails).
  #
  # For people who never sign in: The James reads its inquiries in Gmail. So
  # this runs whatever else the form is set to do (no notified user, no lead
  # created, an existing customer matched), carries every answer rather than a
  # link into a CRM the reader cannot open, and sets Reply-To to the person who
  # asked so answering them is one click.
  #
  # A forwarding failure is logged and swallowed. The inquiry is already saved;
  # losing the email must never cost the submission.
  def forward_to_outside_inboxes
    form = intake_form
    recipients = Array(form&.forward_to_emails).map { |e| e.to_s.strip.downcase }.reject(&:blank?).uniq
    return if recipients.empty?

    # The rep the CRM already emails gets that one, not a second copy.
    already_told = forward_already_notified_email(form)
    recipients -= [already_told] if already_told

    recipients.each { |address| send_forwarded_inquiry(form, address) }
  rescue StandardError => e
    Rails.logger.error "[IntakeSubmission] forward_to_outside_inboxes failed for submission #{id}: #{e.class} #{e.message}"
  end

  # Keys a visitor never typed: spam checks, consent flags, attribution and the
  # embed's own bookkeeping. The unit of interest is shown on its own line.
  FORWARD_INTERNAL_KEY = /\A(captcha|cf[-_]turnstile|turnstile|marketing_?consent|sms_?consent|utm_?|source|source_?id|location_?id|vehicle_?location_?id|visitor_?token|_visitor_?token|landing_?page|page_?id|website_?id|form_?id|public_?id|session|referrer|page_?url|vehicle_?)/i

  def forwarded_inquiry_subject(contact, repeat)
    who = contact[:name].presence || contact[:email].presence || contact[:phone].presence || 'someone'
    "#{repeat ? 'Repeat inquiry' : 'New inquiry'} from #{who}"
  end

  private

  def send_forwarded_inquiry(form, address)
    submission_data = (data || {}).to_h.stringify_keys
    contact = forwarded_contact(form, submission_data)
    repeat = forwarded_repeat?
    company = form.company
    zone = ActiveSupport::TimeZone[company&.time_zone.to_s] || Time.zone
    sent_at = (submitted_at || created_at || Time.current).in_time_zone(zone)
    h = ->(value) { ERB::Util.html_escape(value.to_s) }

    contact_lines = []
    contact_lines << "<strong>Name:</strong> #{h.(contact[:name])}" if contact[:name].present?
    if contact[:email].present?
      contact_lines << "<strong>Email:</strong> <a href=\"mailto:#{h.(contact[:email])}\">#{h.(contact[:email])}</a>"
    end
    if contact[:phone].present?
      digits = contact[:phone].to_s.gsub(/[^\d+]/, '')
      contact_lines << "<strong>Phone:</strong> <a href=\"tel:#{h.(digits)}\">#{h.(contact[:phone])}</a>"
    end

    unit = submission_data['vehicle_title'].presence
    answer_rows = forwarded_answers(form, submission_data).map do |label, value|
      "<tr><td style=\"padding:6px 12px 6px 0;vertical-align:top;color:#6b7280;white-space:nowrap\">#{h.(label)}</td>" \
        "<td style=\"padding:6px 0;vertical-align:top\">#{h.(value).gsub("\n", '<br>')}</td></tr>"
    end

    consent = []
    consent << (marketing_consent? ? 'Agreed to receive marketing emails and texts.' : 'Did not agree to marketing emails or texts.') if form.marketing_consent?
    consent << (sms_consent? ? 'Agreed to texts about this inquiry.' : 'Did not agree to texts about this inquiry.') if form.sms_consent?

    intro = repeat ? 'This person has written to you before. Here is their new inquiry.' : 'Someone sent an inquiry from your website.'
    reply_hint = contact[:email].present? ? "Reply to this email to answer #{h.(contact[:name].presence || contact[:email])} directly." : 'They left no email address, so call or text them back.'

    body = <<~HTML
      <div style="font-family:Arial,Helvetica,sans-serif;font-size:15px;line-height:1.5;color:#111827;max-width:640px">
        <h2 style="margin:0 0 8px">#{repeat ? 'Repeat inquiry' : 'New inquiry'}</h2>
        <p style="margin:0 0 16px">#{intro} #{reply_hint}</p>
        #{contact_lines.any? ? "<p style=\"margin:0 0 16px\">#{contact_lines.join('<br>')}</p>" : ''}
        #{unit ? "<p style=\"margin:0 0 16px\"><strong>Asking about:</strong> #{h.(unit)}</p>" : ''}
        #{answer_rows.any? ? "<table style=\"border-collapse:collapse;margin:0 0 16px\">#{answer_rows.join}</table>" : ''}
        <p style="margin:0 0 4px;color:#6b7280;font-size:13px">Sent #{h.(sent_at.strftime('%B %-d, %Y at %-l:%M %p %Z'))} from the form "#{h.(form.name)}"#{referrer.present? ? " on #{h.(referrer)}" : ''}.</p>
        #{consent.any? ? "<p style=\"margin:0;color:#6b7280;font-size:13px\">#{h.(consent.join(' '))}</p>" : ''}
      </div>
    HTML

    CommunicationService.send_email(
      # On the form, not the customer: a copy to the dealer's inbox on the
      # customer's timeline reads as a failed email TO the customer (the same
      # lesson as send_existing_customer_email). The form carries the company
      # and location the sender resolves from.
      communicable: form,
      to: address,
      subject: forwarded_inquiry_subject(contact, repeat),
      body: body,
      category: 'system',
      content_type: 'text/html',
      skip_preference_check: true,
      reply_to: contact[:email].presence,
      metadata: {
        source: 'intake_form_forward',
        form_id: form.id,
        form_name: form.name,
        submission_id: id,
        repeat_inquiry: repeat
      }
    )
  rescue StandardError => e
    Rails.logger.error "[IntakeSubmission] forwarding submission #{id} to #{address} failed: #{e.class} #{e.message}"
  end

  # Repeat when it landed on someone already on file (absorbed into their lead
  # or attached to their contact or account). A new lead, or no lead at all
  # (auto-create off), reads as new.
  def forwarded_repeat?
    return false if @made_new_lead

    resolved_entity.present?
  end

  # The address create_activity_and_notify / notify_existing_customer_inquiry
  # already mails, when they will run at all.
  def forward_already_notified_email(form)
    return nil unless form.auto_create_activity

    user_id = (form.rotates? && lead&.owner_id.presence) || form.notified_user_id
    owner = resolved_entity.try(:owner) if forwarded_repeat? && !resolved_entity.is_a?(Lead)
    email = (owner || (user_id && User.find_by(id: user_id, company_id: form.company_id)))&.email
    email.to_s.strip.downcase.presence
  end

  # Name, email and phone as the person typed them: the form's own mappings
  # first, then the usual field names.
  def forwarded_contact(form, submission_data)
    mapped = {}
    form.fields.each do |field|
      field = field.to_h.stringify_keys
      target = field['leadField'].to_s
      next if target.blank?

      value = submission_data[field['name'].to_s]
      mapped[target] ||= value if value.present? && !value.is_a?(Hash)
    end
    pick = lambda do |*keys|
      keys.each do |key|
        found = submission_data.find { |k, v| k.to_s.downcase == key && v.present? && !v.is_a?(Hash) }
        return found[1].to_s if found
      end
      nil
    end

    first = mapped['first_name'].presence || pick.('first_name', 'firstname', 'first', 'first name')
    last = mapped['last_name'].presence || pick.('last_name', 'lastname', 'last', 'last name')
    full = [first, last].compact.join(' ').strip.presence || pick.('name', 'full_name', 'fullname', 'full name')
    email = mapped['email'].presence || pick.('email', 'email_address', 'email address') ||
            submission_data.values.find { |v| v.is_a?(String) && v.match?(/\A[^@\s]+@[^@\s]+\.[a-z]{2,}\z/i) }
    phone = mapped['phone'].presence || pick.('phone', 'phone_number', 'mobile', 'cell', 'phone number')

    { name: full.to_s, email: email.to_s.strip, phone: phone.to_s.strip }
  end

  # Every answer, labelled as the form labels it, in the form's order; then
  # anything sent that the form does not define, minus internal keys.
  def forwarded_answers(form, submission_data)
    rows = []
    seen = []
    fields = form.fields.map { |f| f.to_h.stringify_keys }.sort_by { |f| f['order'].to_i }
    fields.each do |field|
      name = field['name'].to_s
      next if name.blank?

      seen << name
      next if %w[heading paragraph divider consent].include?(field['type'].to_s)

      value = forwarded_value(submission_data[name])
      rows << [field['label'].presence || name.humanize, value] if value.present?
    end
    submission_data.each do |key, raw|
      next if seen.include?(key.to_s) || key.to_s.match?(FORWARD_INTERNAL_KEY)

      value = forwarded_value(raw)
      rows << [key.to_s.humanize, value] if value.present?
    end
    rows
  end

  def forwarded_value(raw)
    case raw
    when Hash then raw.values.map(&:to_s).reject(&:blank?).join(', ')
    when Array then raw.map(&:to_s).reject(&:blank?).join(', ')
    when true then 'Yes'
    when false then 'No'
    else raw.to_s.strip
    end
  end

  # Deterministic fallback location for a company so intake leads are never
  # orphaned (a null location_id hides the lead from location-scoped users).
  # It used to prefer the Corporate location, which is usually an
  # administrative shell no rep works: the lead was placed, and nobody saw it.
  # See Company#inbound_lead_location.
  def company_default_location_id(company_id)
    company = Company.find_by(id: company_id)
    return nil unless company

    company.inbound_lead_location&.id
  rescue => e
    Rails.logger.error "[IntakeSubmission] company_default_location_id failed: #{e.message}"
    nil
  end
  
  # NOTE: broadcast_new_lead_notification was removed. It fanned every intake
  # lead out to a hardcoded "lead_notifications_1" stream plus a company-wide
  # stream, which would have shown one dealer's lead to every user at that
  # company. It was never wired to a caller, so it never fired in production.
  # Intake notification targeting is single-recipient by design: the form's
  # notified_user gets the LeadActivity, the bell/popup (via
  # ActivityReminderService, which resolves activity.assigned_to) and the
  # email. Do not reintroduce a broadcast here.

  def extract_field(data, possible_keys)
    possible_keys.each do |key|
      value = data[key] || data[key.to_s]
      return value if value.present?
    end
    nil
  end
  
  def build_notes_with_vehicle(submission_data, unmapped_data, form, form_mapped_notes = nil)
    notes = []
    
    # Check if this submission includes vehicle information (from inventory embed)
    vehicle_keys = %w[vehicle_id vehicle_title vehicle_year vehicle_make vehicle_model vehicle_vin vehicle_stock_number vehicle_price vehicle_url]
    has_vehicle_data = vehicle_keys.any? { |key| submission_data[key].present? }
    
    if has_vehicle_data
      notes << "🚗 VEHICLE OF INTEREST"
      notes << "=" * 50
      
      if submission_data['vehicle_title'].present?
        notes << "Vehicle: #{submission_data['vehicle_title']}"
      elsif submission_data['vehicle_year'].present? || submission_data['vehicle_make'].present? || submission_data['vehicle_model'].present?
        vehicle_desc = [submission_data['vehicle_year'], submission_data['vehicle_make'], submission_data['vehicle_model']].compact.join(' ')
        notes << "Vehicle: #{vehicle_desc}"
      end
      
      notes << "Stock #: #{submission_data['vehicle_stock_number']}" if submission_data['vehicle_stock_number'].present?
      notes << "VIN: #{submission_data['vehicle_vin']}" if submission_data['vehicle_vin'].present?
      notes << "Price: $#{submission_data['vehicle_price']}" if submission_data['vehicle_price'].present?
      notes << "Listing URL: #{submission_data['vehicle_url']}" if submission_data['vehicle_url'].present?
      notes << ""
    end
    
    # Add form submission details
    notes << "📋 FORM SUBMISSION"
    notes << "=" * 50
    notes << "Form: #{form.name}"
    notes << "Submitted: #{submitted_at || Time.current}"
    notes << ""
    
    # Add notes from form field mapping (if a field was mapped to 'notes')
    if form_mapped_notes.present?
      notes << "Customer Notes:"
      notes << form_mapped_notes
      notes << ""
    end
    
    # Add unmapped form data (if any)
    if unmapped_data.present?
      notes << "Additional Information:"
      unmapped_data.each do |key, value|
        next if value.blank?
        # Skip vehicle fields (already shown above)
        next if vehicle_keys.include?(key.to_s)
        # Skip internal/metadata fields
        next if %w[location_id source source_id sourceId utm_source utmSource vehicle_location_id].include?(key.to_s)
        # Skip notes field (already shown above)
        next if key.to_s.downcase == 'notes' || key.to_s.downcase == 'comments' || key.to_s.downcase == 'message'
        
        formatted_key = key.to_s.humanize
        notes << "  #{formatted_key}: #{value}"
      end
    end
    
    notes.any? ? notes.join("\n") : nil
  end
  
  def build_notes(submission_data, form)
    notes = ["Submitted via intake form: #{form.name}"]
    notes << "Form ID: #{form.id}"
    notes << "Submission Time: #{submitted_at || Time.current}"
    notes << ""
    notes << "Form Data:"
    
    # Add all form fields to notes
    submission_data.each do |key, value|
      next if value.blank?
      # Format the key nicely
      formatted_key = key.to_s.humanize
      notes << "#{formatted_key}: #{value}"
    end
    
    notes.join("\n")
  end
  
  # Attribute this visitor's whole session, not just the page they converted on.
  #
  # The landing page's form posts the visitor token it minted client-side. By
  # the time this runs, IdentityResolver has already decided who the submitter
  # is, so every earlier anonymous visit from the same browser can be claimed.
  #
  # Wrapped because attribution is enrichment: a lead captured but not
  # attributed is a reporting gap, while an exception here would cost the lead.
  def identify_landing_page_visitor
    token = extract_field(payload, %w[visitor_token visitorToken _visitor_token])
    return if token.blank?

    entity = resolved_entity || lead
    return if entity.nil?

    company = Company.find_by(id: intake_form&.company_id)
    return if company.nil?

    Marketing::IdentifyVisitor.new(
      company: company, visitor_token: token, entity: entity
    ).call
  rescue StandardError => e
    Rails.logger.warn("[IntakeSubmission] visitor attribution failed: #{e.message}")
  end

  def set_submitted_at
    self.submitted_at ||= Time.current
  end
  
  def increment_form_count
    intake_form&.increment_submission_count!
  end

  # Write the consent this submitter gave onto the contact, where campaign
  # audience building can see it.
  #
  # Only ever writes a consent, never revokes one. A returning visitor who
  # leaves the box unchecked on their second enquiry has not withdrawn the
  # consent they gave on their first: withdrawing is what unsubscribe is for,
  # and treating silence as withdrawal would quietly empty every audience.
  #
  # Never let this fail the submission. A lead that reaches the dealer without
  # a consent row is recoverable; a form that 500s because of bookkeeping loses
  # the enquiry outright.
  def record_marketing_consent!(contact)
    return if contact.nil?

    # A form can carry consent two ways: the marketing consent checkbox, or a
    # field the dealer mapped to opt_in_sms in the form builder. The second one
    # predates the first and plenty of live forms use it. Without this, such a
    # form sets the column, passes the audience filter, and is then skipped at
    # send time for having no preference — a smaller send with no reason given.
    if !marketing_consent? && contact.respond_to?(:opt_in_sms) && contact.opt_in_sms
      CommunicationPreferenceService.opt_in(
        recipient: contact, channel: 'sms', category: 'marketing',
        ip_address: ip_address, user_agent: user_agent
      )
    end

    return unless marketing_consent?

    # Both channels, because the consent text says "email and text me". Writing
    # only email would leave SMS campaigns gated on a record that the wording
    # promised to create, which reads as a bug to the dealer and as a missing
    # consent to a reviewer. The sms preference also sets opt_in_sms on the
    # record, which is what the audience filter selects on.
    #
    # Unless the form asked about texting separately. A form carrying both the
    # general consent box and its own SMS checkbox is asking two questions, and
    # the specific answer wins: somebody who ticked "email and text me" but left
    # the SMS box clear has said something about texting, and a general consent
    # must not overwrite it into a yes.
    channels = asks_about_sms_separately? && !contact.try(:opt_in_sms) ? %w[email] : %w[email sms]

    channels.each do |channel|
      preference = CommunicationPreferenceService.opt_in(
        recipient: contact,
        channel: channel,
        category: 'marketing',
        ip_address: ip_address,
        user_agent: user_agent
      )

      # Provenance: what they were shown, where, and when. This is the record a
      # reviewer asks to see, so it is stored beside the opt-in rather than
      # inferred later by joining back through the submission.
      preference.update!(
        compliance_metadata: (preference.compliance_metadata || {}).merge(
          'source' => 'intake_form',
          'intake_form_id' => intake_form_id,
          'intake_submission_id' => id,
          'consent_text' => marketing_consent_text,
          'consent_version' => intake_form&.marketing_consent_version,
          'page_url' => referrer,
          'consented_at' => marketing_consent_at&.iso8601
        )
      )
    end
  rescue StandardError => e
    Rails.logger.error("[IntakeSubmission##{id}] could not record marketing consent: #{e.class}: #{e.message}")
  end

  # The separate "text me about my inquiry" box. Marks the lead so the Lead
  # Assistant and the lead response play may text them about this inquiry,
  # and keeps the record a reviewer asks for (wording, page, time, IP) on a
  # transactional SMS preference. Never touches opt_in_sms or any marketing
  # preference: this consent is not marketing consent (Twilio 30913).
  # Like marketing consent, only ever written, never revoked here, and never
  # allowed to fail the submission.
  def record_sms_consent!(lead)
    return unless sms_consent? && lead.is_a?(Lead)

    at = sms_consent_at || Time.current
    lead.update_columns(sms_inquiry_consent: true, sms_inquiry_consent_at: at) unless lead.sms_inquiry_consent

    preference = CommunicationPreferenceService.opt_in(
      recipient: lead, channel: 'sms', category: 'transactional',
      ip_address: ip_address, user_agent: user_agent
    )
    preference.update!(
      compliance_metadata: (preference.compliance_metadata || {}).merge(
        'source' => 'intake_form',
        'kind' => 'inquiry_texts',
        'intake_form_id' => intake_form_id,
        'intake_submission_id' => id,
        'consent_text' => sms_consent_text,
        'consent_version' => intake_form&.sms_consent_version,
        'page_url' => referrer,
        'consented_at' => at.iso8601
      )
    )
  rescue StandardError => e
    Rails.logger.error("[IntakeSubmission##{id}] could not record inquiry text consent: #{e.class}: #{e.message}")
  end

  # True when this form has its own SMS opt-in field, i.e. it asked about
  # texting as a separate question rather than folding it into the consent text.
  def asks_about_sms_separately?
    Array(intake_form&.fields).any? do |field|
      (field['leadField'] || field[:leadField]).to_s == 'opt_in_sms'
    end
  rescue StandardError
    false
  end
end
