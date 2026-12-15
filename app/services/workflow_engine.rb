module WorkflowEngine
  module_function

  def emit(event_type, entity, payload = {})
    return if entity.nil?

    # Loop guard: if a workflow step is currently executing and its side
    # effects are what caused this event, don't fan out another dispatch —
    # otherwise rules that trigger on lead.updated with an is_set condition
    # form an infinite loop against their own writes.
    if defined?(Current) && Current.suppress_workflow_events
      Rails.logger.debug "[WorkflowEngine.emit] suppressed #{event_type} for #{entity.class.name}##{entity.id} (inside workflow step)"
      return nil
    end

    # A record saved with skip_workflows (bulk imports) starts nothing. The
    # flag sits on every model but nothing read it, so a CSV of leads ran
    # every new-lead workflow once per row.
    if entity.respond_to?(:skip_workflows) && entity.skip_workflows
      Rails.logger.debug "[WorkflowEngine.emit] suppressed #{event_type} for #{entity.class.name}##{entity.id} (skip_workflows)"
      return nil
    end

    company_id = entity.respond_to?(:company_id) ? entity.company_id : nil
    return if company_id.nil?

    event = WorkflowEvent.create!(
      company_id: company_id,
      event_type: event_type,
      entity_type: entity.class.name,
      entity_id: entity.id,
      payload: payload
    )
    DispatchWorkflowEventsJob.perform_later
    event
  rescue => e
    Rails.logger.error "[WorkflowEngine.emit] #{event_type} failed: #{e.message}"
    nil
  end

  def start_run(rule:, entity:, event: nil)
    run = WorkflowRun.create!(
      company_id: rule.company_id,
      workflow_rule_id: rule.id,
      entity_type: entity.class.name,
      entity_id: entity.id,
      status: 'pending',
      current_step_id: rule_entry_step_id(rule),
      variables: build_initial_variables(entity, event).merge('params' => rule.parameters || {}),
      rule_snapshot: rule.snapshot_steps,
      started_at: Time.current
    )
    Rails.logger.info "[WorkflowEngine] Started run #{run.id} for rule #{rule.id} entity=#{entity.class.name}##{entity.id}"
    ProcessWorkflowStepJob.perform_later(run.id)
    run
  end

  def resume(run, additional_variables: {})
    return unless run.status == 'waiting'
    run.update!(
      status: 'running',
      wait_until: nil,
      wait_reason: nil,
      variables: run.variables.deep_merge(additional_variables)
    )
    Rails.logger.info "[WorkflowEngine] Resuming run #{run.id}"
    ProcessWorkflowStepJob.perform_later(run.id)
  end

  def handle_inbound_reply(workflow_run_id:, inbound_communication:)
    run = WorkflowRun.find_by(id: workflow_run_id)
    return unless run
    reply_company_id = inbound_communication.communicable&.try(:company_id)
    return unless run.company_id == reply_company_id

    reply_vars = {
      'channel' => inbound_communication.channel,
      'body' => inbound_communication.body,
      'subject' => inbound_communication.subject,
      'received_at' => (inbound_communication.created_at || Time.current).iso8601
    }

    if run.status == 'waiting' && run.wait_reason == 'reply_pause'
      resume(run, additional_variables: { 'reply' => reply_vars })
      return
    end

    return unless %w[running waiting pending].include?(run.status)
    rule = run.workflow_rule
    case rule.halt_mode
    when 'true'
      cancel(run, reason: 'halted_on_reply')
    when 'branch'
      run.update!(variables: run.variables.merge('reply_received' => true, 'reply' => reply_vars))
    end
  rescue => e
    Rails.logger.error "[WorkflowEngine.handle_inbound_reply] failed: #{e.message}"
  end

  def cancel(run, reason: 'manual')
    return if %w[completed failed cancelled].include?(run.status)
    run.update!(status: 'cancelled', completed_at: Time.current, error_details: { reason: reason })
    Rails.logger.info "[WorkflowEngine] Cancelled run #{run.id} reason=#{reason}"
  end

  # Called from Branch and other executors that need a fresh, denormalized
  # snapshot of an entity outside of the initial run.variables. Delegates to
  # the private helper so we don't duplicate the denormalization logic.
  # Who an email step sends as: the user chosen in "Send from" (from_user_id),
  # else the record's owner. Their connected mailbox sends it, so replies
  # reach them. A chosen user who left the company falls back to the owner.
  def self.email_sender(config, record)
    chosen = config.to_h['from_user_id'].presence
    company = record.try(:company)
    user = company.users.find_by(id: chosen) if chosen && company
    user = nil if user && user.respond_to?(:status) && user.status.present? && user.status != 'active'
    user || record.try(:owner)
  end

  def self.entity_hash(entity)
    return {} if entity.nil?
    entity_as_hash_with_denormalized(entity)
  end

  # The merge fields a run on this record would start with, in the shape the run
  # stores them (jsonb), so a preview or a test send reads exactly as a real one.
  def self.variables_for(entity, parameters: {})
    build_initial_variables(entity, nil).merge('params' => parameters || {}).as_json
  end

  class << self
    private

    def rule_entry_step_id(rule)
      (rule.steps['nodes'] || []).first&.dig('id')
    end

    RELATED_ENTITY_ASSOCIATIONS = {
      'Lead'          => { 'home' => :vehicle, 'account' => :converted_account },
      'Deal'          => { 'account' => :account, 'contact' => :contact, 'home' => :vehicle },
      'Contact'       => { 'account' => :account },
      # ServiceTicket carries its own location, so expose it as {{location.*}}
      # for templates that want to route by shop/branch.
      'ServiceTicket' => { 'contact' => :contact, 'account' => :account, 'home' => :vehicle, 'deal' => :deal, 'location' => :location },
      'Listing'       => { 'home' => :vehicle },
      'Account'       => {},
      'Vehicle'       => {}
    }.freeze

    def build_initial_variables(entity, event)
      vars = {
        'entity' => entity_as_hash_with_denormalized(entity),
        'trigger' => event&.payload || {},
        'started_at' => Time.current.iso8601,
        'frontend_url' => ENV['FRONTEND_URL'].presence || 'https://localhost:5173'
      }
      # Activity-scoped triggers (e.g. lead_activity.created) carry the child
      # record inside the event payload. Hoist it to a top-level {{activity.*}}
      # so templates and update_field steps can reference it directly.
      if (activity_payload = event&.payload&.dig('activity')).is_a?(Hash)
        vars['activity'] = activity_payload
      end
      # Same merge tag campaign emails use, so a dealer who types
      # {{rep_booking_link}} gets the owning rep's link here too.
      vars['rep_booking_link'] = vars['entity']['owner_booking_url']
      vars.merge!(related_entity_snapshots(entity))
      vars
    end

    def entity_as_hash_with_denormalized(entity)
      hash = (entity.respond_to?(:as_json) ? entity.as_json : {}) || {}

      if entity.respond_to?(:first_name)
        hash['full_name'] ||= full_name_for(entity)
      end

      if entity.respond_to?(:owner) && (owner = entity.try(:owner))
        hash['owner_email'] ||= owner.try(:email)
        hash['owner_phone'] ||= owner.try(:customer_facing_phone)
        hash['owner_name']  ||= full_name_for(owner) || owner.try(:email)
        # The record owner's own booking link, so one rule sends each prospect
        # their rep's calendar rather than whoever wrote the rule.
        hash['owner_booking_url'] ||= owner.try(:booking_url).presence
        # The owning rep's contact card, so "save my number" saves the right rep.
        hash['owner_contact_card_url'] ||= ContactCard.url_for(owner) if owner.is_a?(User)
      end

      account = entity.try(:account) || entity.try(:converted_account)
      hash['account_name'] ||= account.try(:name) if account

      if (contact = entity.try(:contact))
        hash['contact_email']      ||= contact.try(:email)
        hash['contact_first_name'] ||= contact.try(:first_name)
        hash['contact_last_name']  ||= contact.try(:last_name)
      end

      if (assignee = entity.try(:assigned_to_user) || entity.try(:assigned_to))
        hash['assigned_to_name'] ||= full_name_for(assignee) || assignee.try(:email)
      end

      # Deals keep their amount in `value`. Templates (the seeded "Deal Closed
      # Notification" among them) say {{entity.amount}}, which was always blank.
      if entity.is_a?(Deal) && entity.value.present?
        hash['amount'] ||= ActiveSupport::NumberHelper.number_to_currency(entity.value, precision: entity.value.to_d.frac.zero? ? 0 : 2)
      end

      if entity.is_a?(Listing) && (vehicle = entity.try(:vehicle))
        hash['url']     ||= vehicle.try(:listing_url)
        hash['address'] ||= vehicle.try(:address1)
      end

      hash
    end

    def related_entity_snapshots(entity)
      mappings = RELATED_ENTITY_ASSOCIATIONS[entity.class.name] || {}
      mappings.each_with_object({}) do |(key, assoc), acc|
        record = entity.try(assoc)
        next unless record
        acc[key] = entity_as_hash_with_denormalized(record)
        acc[key].merge!(home_links(record)) if key == 'home'
      end
    end

    # {{home.url}}: the home's page on the dealer's published website, for an
    # email or a text (a phone shows the page's photo as the link preview).
    # {{home.photo}}: its first photo, linked to that page, for an email; empty
    # when there is no photo, so a message never shows a broken image. Both
    # empty when the dealer has no live site or the site would not show the
    # home (sold, or not for sale), since that page answers "not found".
    def home_links(vehicle)
      return {} unless vehicle.is_a?(Vehicle)

      url = (Websites::HomeUrl::SERVABLE_STATUSES.include?(vehicle.status.to_s) &&
             Assistant::Media.home_url(vehicle.company, vehicle)).presence
      photo = Assistant::Media.photos(vehicle).first
      img = photo && %(<img src="#{ERB::Util.html_escape(photo)}" alt="#{ERB::Util.html_escape(vehicle_title(vehicle))}" ) +
                     %(style="display:block;width:100%;max-width:600px;height:auto;border:0;border-radius:6px;">)
      img = %(<a href="#{ERB::Util.html_escape(url)}">#{img}</a>) if img && url
      { 'url' => url, 'photo' => img }
    rescue StandardError => e
      Rails.logger.warn "[WorkflowEngine] home links for vehicle #{vehicle.try(:id)} failed: #{e.class}: #{e.message}"
      {}
    end

    def vehicle_title(vehicle)
      [vehicle.year, vehicle.make, vehicle.model].compact_blank.join(' ').presence || 'Home'
    end

    def full_name_for(record)
      return nil unless record
      first = record.try(:first_name)
      last  = record.try(:last_name)
      [first, last].compact.reject(&:blank?).join(' ').presence
    end
  end
end
