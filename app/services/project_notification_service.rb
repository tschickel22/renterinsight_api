# frozen_string_literal: true

class ProjectNotificationService
  # Called when a project phase status changes
  def self.notify_phase_change(phase, old_status, new_status)
    return if old_status == new_status

    project = phase.project
    company = project.company

    event = case new_status
            when 'in_progress' then 'phase_started'
            when 'completed' then 'phase_completed'
            else return
            end

    prefs = project.notification_preferences.active.for_event(event)
    email_sent_via_prefs = false

    prefs.each do |pref|
      if pref.via_email && pref.effective_email.present?
        send_email_notification(
          company: company,
          project: project,
          phase: phase,
          event: event,
          recipient_email: pref.effective_email,
          recipient_name: recipient_display_name(pref),
          user: find_sending_user(project)
        )
        email_sent_via_prefs = true
      end

      if pref.via_sms && pref.effective_phone.present?
        send_sms_notification(
          company: company,
          project: project,
          phase: phase,
          event: event,
          recipient_phone: pref.effective_phone,
          user: find_sending_user(project)
        )
      end
    end

    # ── Auto-fallback: if no notification_preferences row sent an email,
    # automatically email the project's client when the phase is visible_to_client
    # and we can resolve a client email. This makes "phase complete → client gets
    # notified" work out of the box without requiring per-project preference setup.
    unless email_sent_via_prefs
      send_phase_change_to_client_fallback(project, phase, event)
    end
  end

  # ── Auto-fallback client notification when no notification_preferences exist.
  # Sends a clean HTML email to the project's customer when the phase is
  # visible_to_client. Routes through the company/platform email provider
  # (AWS SES) — no dealer OAuth, no per-project setup required.
  #
  # Only what the dealer chose: the phase's "notify client on start/complete"
  # switch (copied from the project template), a phase and project the client
  # can see, and once per phase. Before 2026-10-02 any phase going in
  # progress emailed the customer, switch or not (checking off a phase's
  # first step does that), and reopening a phase sent it again.
  def self.client_should_hear?(project, phase, event)
    return false unless phase.visible_to_client && project.client_visible

    case event
    when 'phase_started' then phase.notify_client_on_start && !phase.client_notified_start
    when 'phase_completed' then phase.notify_client_on_complete && !phase.client_notified_complete
    else false
    end
  end

  # "There are 6 photos from this stage" when the buyer can see some (E102).
  def self.phase_media_line(project, phase)
    task_ids = phase.project_phase_tasks.pluck(:id)
    scope = project.project_documents.not_deleted
    docs = scope.where(documentable_type: 'ProjectPhase', documentable_id: phase.id)
                .or(scope.where(documentable_type: 'ProjectPhaseTask', documentable_id: task_ids))
                .includes(documentable: :project_phase).to_a
    shown = docs.select { |d| d.media? && d.shown_to_client?(project_setting: project.share_media_with_client) }
    return '' if shown.empty?

    photos = shown.count(&:image?)
    videos = shown.size - photos
    what = [
      (photos.positive? ? "#{photos} #{'photo'.pluralize(photos)}" : nil),
      (videos.positive? ? "#{videos} #{'video'.pluralize(videos)}" : nil)
    ].compact.to_sentence
    "<p>There #{shown.size == 1 ? 'is' : 'are'} #{what} from this stage on your project page.</p>"
  rescue StandardError
    ''
  end

  def self.send_phase_change_to_client_fallback(project, phase, event)
    return unless client_should_hear?(project, phase, event)

    client_email = resolve_client_email(project)
    unless client_email.present?
      Rails.logger.info("[ProjectNotificationService] phase fallback: no client email for project #{project.id}")
      return
    end

    company = project.company
    home_name = project.name || 'Your Home'
    client_name = resolve_client_name(project) || 'there'

    # Recalculate progress live from a fresh DB query rather than reading the
    # stored project.progress_percent column. The stored value can be stale —
    # for example when a dealer manually closes a phase, nothing updates the
    # column before this email fires, so it would report the percentage from
    # BEFORE the just-closed phase. The fresh query inside the same transaction
    # already sees the updated phase.status, so the count is correct.
    total_phases     = ProjectPhase.where(project_id: project.id).count
    completed_phases = ProjectPhase.where(project_id: project.id, status: 'completed').count
    completion = total_phases > 0 ? ((completed_phases.to_f / total_phases) * 100).round : 0

    # Persist the recalculated value so other consumers (project show, dashboard,
    # progress tracker) see the same number. update_columns skips callbacks/timestamps
    # to avoid re-firing the after_save chain.
    project.update_columns(progress_percent: completion) if project.progress_percent != completion

    subject = case event
              when 'phase_started'   then "#{home_name}: #{phase.name} has started"
              when 'phase_completed' then "#{home_name}: #{phase.name} is complete!"
              else                        "#{home_name}: Project Update"
              end

    headline = case event
               when 'phase_started'
                 "<p>Great news! The <strong>#{phase.name}</strong> phase of your project has begun.</p>"
               when 'phase_completed'
                 "<p>The <strong>#{phase.name}</strong> phase of your project is now complete!</p>"
               else
                 "<p>There's an update on the <strong>#{phase.name}</strong> phase of your project.</p>"
               end

    portal_link = if project.client_access_token.present?
      url = "#{frontend_base_url}/project/#{project.client_access_token}"
      <<~CTA
        <div style="text-align: center; margin: 28px 0;">
          <a href="#{url}"
             style="display: inline-block; background-color: #2563eb; color: #ffffff !important;
                    text-decoration: none; font-weight: 600; padding: 12px 28px; border-radius: 6px;
                    font-size: 14px;">
            View Project Progress
          </a>
        </div>
        <p style="font-size: 12px; color: #888; text-align: center; margin-top: 8px;">
          Or copy and paste this URL into your browser:<br>
          <a href="#{url}" style="color: #2563eb;">#{url}</a>
        </p>
      CTA
    else
      ''
    end

    media_line = phase_media_line(project, phase)

    body = <<~HTML
      <p>Hi #{client_name},</p>
      #{headline}
      #{media_line}
      <p><strong>Overall Progress:</strong> #{completion}% complete</p>
      #{portal_link}
      <p>Thank you,<br>#{company.name}</p>
    HTML

    # wrap_html will skip its own CTA because the body already contains the
    # client portal link block above. We pass audience: :client so the wrapper
    # doesn't append a contractor/dealer login button.
    CommunicationService.send_email(
      company: company,
      to: client_email,
      subject: subject,
      body: wrap_html_minimal(body, subject),
      category: 'project_notification',
      communicable: project
    )
    phase.update_column(event == 'phase_started' ? :client_notified_start : :client_notified_complete, true)
    Rails.logger.info("[ProjectNotificationService] phase fallback email sent to client #{client_email} for project #{project.id}")
  rescue => e
    Rails.logger.error("[ProjectNotificationService] phase fallback error: #{e.class}: #{e.message}")
  end

  # The dealer sent new photos to the buyer (E102): "Foundation poured, here
  # it is." docs are files the buyer can already see. Returns
  # { sent: true, to: } or { sent: false, error: }.
  def self.notify_client_media_added(project, docs, sender: nil, note: nil)
    client_email = resolve_client_email(project)
    return { sent: false, error: 'This project has no buyer email to send to.' } if client_email.blank?

    company = project.company
    h = ->(v) { ERB::Util.html_escape(v.to_s) }
    home_name = project.name.presence || 'your home'
    client_name = resolve_client_name(project) || 'there'
    photos = docs.count(&:image?)
    videos = docs.count(&:video?)
    files = docs.size - photos - videos
    what = [
      (photos.positive? ? "#{photos} new #{'photo'.pluralize(photos)}" : nil),
      (videos.positive? ? "#{videos} new #{'video'.pluralize(videos)}" : nil),
      (files.positive? ? "#{files} new #{'file'.pluralize(files)}" : nil)
    ].compact.to_sentence
    phase_names = docs.filter_map { |d| d.phase&.name }.uniq
    where = phase_names.any? ? " from #{phase_names.map { |n| "<strong>#{h.(n)}</strong>" }.to_sentence}" : ''

    subject = "#{home_name}: #{what.sub(/\A./, &:upcase)}"
    portal_link = if project.client_access_token.present?
      url = "#{frontend_base_url}/project/#{project.client_access_token}"
      <<~CTA
        <div style="text-align: center; margin: 28px 0;">
          <a href="#{url}"
             style="display: inline-block; background-color: #2563eb; color: #ffffff !important;
                    text-decoration: none; font-weight: 600; padding: 12px 28px; border-radius: 6px;
                    font-size: 14px;">
            See the photos
          </a>
        </div>
      CTA
    else
      '<p>Sign in to your buyer portal to see them.</p>'
    end

    body = <<~HTML
      <p>Hi #{h.(client_name)},</p>
      <p>There #{docs.size == 1 ? 'is' : 'are'} #{what}#{where} on your project.</p>
      #{note.present? ? "<p style=\"white-space: pre-wrap;\">#{h.(note)}</p>" : ''}
      #{portal_link}
      <p>Thank you,<br>#{h.(sender&.full_name.presence || company.name)}<br>#{h.(company.name)}</p>
    HTML

    result = CommunicationService.send_email(
      company: company,
      to: client_email,
      subject: subject,
      body: wrap_html_minimal(body, subject),
      category: 'project_notification',
      communicable: project
    )
    if result.respond_to?(:status) && result.status.to_s == 'failed'
      return { sent: false, error: 'The email could not be sent. Please try again.' }
    end

    docs.each do |d|
      d.update_columns(metadata: (d.metadata || {}).merge('client_notified_at' => Time.current.iso8601))
    end
    { sent: true, to: client_email }
  rescue StandardError => e
    Rails.logger.error("[ProjectNotificationService] media email error: #{e.class}: #{e.message}")
    { sent: false, error: 'The email could not be sent. Please try again.' }
  end

  # Called when a task is completed
  def self.notify_task_completed(task)
    project = task.project

    prefs = project.notification_preferences.active.for_event('task_completed')

    prefs.each do |pref|
      if pref.via_email && pref.effective_email.present?
        send_email_notification(
          company: task.company,
          project: project,
          phase: task.project_phase,
          task: task,
          event: 'task_completed',
          recipient_email: pref.effective_email,
          recipient_name: recipient_display_name(pref),
          user: find_sending_user(project)
        )
      end
    end
  end

  # Called when a task is assigned
  def self.notify_task_assigned(task, assignee)
    project = task.project

    prefs = project.notification_preferences.active.for_event('task_assigned')
      .where(recipient_type: assignee.class.name, recipient_id: assignee.id)

    prefs.each do |pref|
      if pref.via_email && pref.effective_email.present?
        send_email_notification(
          company: task.company,
          project: project,
          phase: task.project_phase,
          task: task,
          event: 'task_assigned',
          recipient_email: pref.effective_email,
          recipient_name: recipient_display_name(pref),
          user: find_sending_user(project)
        )
      end
    end
  end

  # ── Dispatch pending contractor notifications inline.
  # Called by both ContractorAssignmentNotifierJob (async/debounced) and the
  # flush endpoint (sync/immediate). Always stamps notified_at on the rows it
  # processed, even if the email fails — we don't want infinite retries.
  # @return [Integer] number of assignments processed
  def self.dispatch_pending_assignments_for_contractor(contractor_id)
    contractor = ::Vendor.find_by(id: contractor_id, is_deleted: [false, nil])
    unless contractor
      Rails.logger.info("[ProjectNotificationService] dispatch: contractor #{contractor_id} not found")
      return 0
    end

    pending = ContractorAssignment.where(
      contractor_id: contractor_id,
      notified_at: nil,
      notification_paused_at: nil,
      notification_skipped_at: nil
    ).includes(:company, :assignable).order(:created_at).to_a

    if pending.empty?
      Rails.logger.info("[ProjectNotificationService] dispatch: no pending assignments for contractor #{contractor_id}")
      return 0
    end

    Rails.logger.info("[ProjectNotificationService] dispatch: sending #{pending.size} assignment(s) to contractor #{contractor_id}")

    pending.group_by(&:company_id).each do |company_id, assignments|
      begin
        notify_contractor_assigned_batch(contractor, assignments)
      rescue => e
        Rails.logger.error("[ProjectNotificationService] dispatch: batch error for company #{company_id}: #{e.class}: #{e.message}")
      end
    end

    # Stamp notified_at on ALL processed rows (including ones whose email failed)
    # so the UI clears and we don't retry forever. Failed emails will appear in
    # the Communications log as status=failed and can be manually resent.
    ContractorAssignment.where(id: pending.map(&:id)).update_all(notified_at: Time.current)
    pending.size
  end

  # Why a contractor won't get an emailed notice, or nil when they will:
  # { contractor_id:, name:, reason: }. Texts still go to consenting numbers.
  def self.undeliverable_reason(contractor, company)
    return nil unless contractor

    emails = notice_emails(contractor)
    reason = if emails.empty?
      'has no email address on file'
    elsif (dead = emails.select { |e| CampaignSuppression.unmailable?(company.id, e) }).size == emails.size
      "can't be emailed at #{dead.to_sentence}: an earlier email to it bounced or was marked as spam"
    end
    reason && { contractor_id: contractor.id, name: contractor.name, reason: reason }
  end

  # ── Dispatch pending dealer review notifications inline for a project.
  # @return [Integer] number of reviews processed
  def self.dispatch_pending_reviews_for_project(project_id)
    project = Project.find_by(id: project_id)
    unless project
      Rails.logger.info("[ProjectNotificationService] dispatch: project #{project_id} not found")
      return 0
    end

    pending = ContractorAssignment.joins(
      "INNER JOIN project_phase_tasks ON project_phase_tasks.id = contractor_assignments.assignable_id"
    ).joins(
      "INNER JOIN project_phases ON project_phases.id = project_phase_tasks.project_phase_id"
    ).where(
      contractor_assignments: { assignable_type: 'ProjectPhaseTask', review_status: 'pending_review', review_notified_at: nil },
      project_phases: { project_id: project_id }
    ).includes(:contractor, :assignable).to_a

    if pending.empty?
      Rails.logger.info("[ProjectNotificationService] dispatch: no pending reviews for project #{project_id}")
      return 0
    end

    Rails.logger.info("[ProjectNotificationService] dispatch: sending #{pending.size} review(s) for project #{project_id}")

    begin
      notify_review_submitted_batch(project, pending)
    rescue => e
      Rails.logger.error("[ProjectNotificationService] dispatch: review batch error for project #{project_id}: #{e.class}: #{e.message}")
    end

    ContractorAssignment.where(id: pending.map(&:id)).update_all(review_notified_at: Time.current)
    pending.size
  end

  # The contractor won (E87). Email and text, with the dealer's note. The
  # assignment that follows the award sends its own task email; this one says
  # why the work arrived.
  def self.notify_bid_awarded(bid)
    contractor = bid.vendor
    request = bid.project_bid_request
    company = request.company
    return unless notice_email?(contractor) || notice_phones(contractor).any?

    esc = ->(v) { ERB::Util.html_escape(v.to_s) }
    amount = ActiveSupport::NumberHelper.number_to_currency(bid.amount)
    subject = "You got the job: #{request.bidder_label}"
    sign_in_url, sign_in_note = contractor_sign_in_block(contractor)
    note_html = request.award_note.present? ? "<p><strong>Note from #{esc.(company.name)}:</strong></p><p style=\"white-space: pre-line;\">#{esc.(request.award_note)}</p>" : ''
    if notice_email?(contractor)
      body = <<~HTML
        <p>Hello #{esc.(notice_greeting(contractor))},</p>
        <p>#{esc.(company.name)} has awarded you #{esc.(request.bidder_label)} at your bid of #{esc.(amount)}.</p>
        #{note_html}
        <p>The work is now in your Contractor Portal under My Assignments.</p>
        #{sign_in_note}
        <p>Thank you,<br>#{esc.(company.name)}</p>
      HTML
      notice_emails(contractor).each do |to|
        CommunicationService.send_email(
          company: company, to: to, subject: subject,
          body: wrap_html(body, subject, audience: :contractor, login_url: sign_in_url),
          category: 'project_notification', communicable: bid
        )
      end
    end

    sms = "#{company.name} awarded you #{request.bidder_label} at #{amount}."
    sms += " Note: #{request.award_note.to_s.squish.truncate(200)}" if request.award_note.present?
    notice_phones(contractor).each do |phone|
      CommunicationService.send_sms(
        company: company, location: request.project.deal&.location, to: phone,
        body: "#{sms} #{sign_in_url}", category: 'project_notification', communicable: bid
      )
    rescue => e
      Rails.logger.error("[ProjectNotificationService] award SMS failed for bid #{bid.id}: #{e.message}")
    end
  rescue => e
    Rails.logger.error("[ProjectNotificationService] award notice failed for bid #{bid&.id}: #{e.class}: #{e.message}")
    nil
  end

  # Staff changed a bid the contractor sent (E87): they hear what changed and why.
  def self.notify_bid_changed_by_dealer(bid)
    change = bid.history.last
    contractor = bid.vendor
    return unless change && (notice_email?(contractor) || notice_phones(contractor).any?)

    request = bid.project_bid_request
    company = request.company
    esc = ->(v) { ERB::Util.html_escape(v.to_s) }
    lines = change['to'].keys.map do |k|
      label = { 'amount' => 'Amount', 'can_start_on' => 'Can start', 'duration_days' => 'Days', 'notes' => 'Notes', 'status' => 'Status' }[k] || k
      fmt = ->(v) { k == 'amount' && v.present? ? ActiveSupport::NumberHelper.number_to_currency(v) : (v.presence || 'blank') }
      "#{label}: #{fmt.(change.dig('from', k))} to #{fmt.(change.dig('to', k))}"
    end
    subject = "Your bid was updated: #{request.bidder_label}"
    sign_in_url, sign_in_note = contractor_sign_in_block(contractor)
    if notice_email?(contractor)
      body = <<~HTML
        <p>Hello #{esc.(notice_greeting(contractor))},</p>
        <p>#{esc.(change['by_name'])} at #{esc.(company.name)} updated your bid on #{esc.(request.bidder_label)}.</p>
        <ul>#{lines.map { |l| "<li>#{esc.(l)}</li>" }.join}</ul>
        <p><strong>Reason:</strong> #{esc.(change['reason'])}</p>
        <p>If this isn't right, open Bid requests in the Contractor Portal and send your bid again.</p>
        #{sign_in_note}
        <p>Thank you,<br>#{esc.(company.name)}</p>
      HTML
      notice_emails(contractor).each do |to|
        CommunicationService.send_email(
          company: company, to: to, subject: subject,
          body: wrap_html(body, subject, audience: :contractor, login_url: sign_in_url),
          category: 'project_notification', communicable: bid
        )
      end
    end
    notice_phones(contractor).each do |phone|
      CommunicationService.send_sms(
        company: company, location: request.project.deal&.location, to: phone,
        body: "#{company.name} updated your bid on #{request.bidder_label}. #{lines.first}. Reason: #{change['reason'].to_s.truncate(120)} #{sign_in_url}",
        category: 'project_notification', communicable: bid
      )
    rescue => e
      Rails.logger.error("[ProjectNotificationService] bid change SMS failed for bid #{bid.id}: #{e.message}")
    end
  rescue => e
    Rails.logger.error("[ProjectNotificationService] bid change notice failed for bid #{bid&.id}: #{e.class}: #{e.message}")
    nil
  end

  # ── Contractor given a whole project or phase that has no tasks for them yet
  # (E69). Task assignments email through the batch below; this covers the owner
  # who would otherwise only find the job by opening the portal.
  def self.notify_contractor_owner_assigned(contractor, project, phase: nil)
    return unless notice_email?(contractor)

    company = project.company
    what = phase ? "the #{phase.name} phase of #{project.name}" : project.name
    subject = phase ? "New Assignment: #{phase.name} (#{project.name})" : "New Assignment: #{project.name}"
    sign_in_url, sign_in_note = contractor_sign_in_block(contractor)
    body = <<~HTML
      <p>Hello #{ERB::Util.html_escape(notice_greeting(contractor))},</p>
      <p>#{ERB::Util.html_escape(company.name)} has assigned you #{ERB::Util.html_escape(what)}.</p>
      #{sign_in_note}
      <p>Thank you,<br>#{ERB::Util.html_escape(company.name)}</p>
    HTML

    notice_emails(contractor).each do |to|
      CommunicationService.send_email(
        company: company,
        to: to,
        subject: subject,
        body: wrap_html(body, subject, audience: :contractor, login_url: sign_in_url),
        category: 'project_notification',
        communicable: phase || project
      )
    end
  rescue => e
    Rails.logger.error("[ProjectNotificationService] owner notice failed for contractor #{contractor&.id}: #{e.class}: #{e.message}")
    nil
  end

  # ── BATCHED: Contractor assigned email (called by ContractorAssignmentNotifierJob)
  # Sends ONE email listing all pending assignments for a contractor within a company.
  def self.notify_contractor_assigned_batch(contractor, assignments)
    return if assignments.blank?
    return unless notice_email?(contractor)

    company = assignments.first.company
    count = assignments.size

    subject, body, sign_in_url = assignment_email_parts(contractor, company, assignments)

    # Use the first assignment as the `communicable` for threading
    send_contractor_review_email(contractor, company, subject, body, assignments.first, login_url: sign_in_url)

    send_assigner_copy(contractor, company, assignments)

    # Also text the contractor when they've opted in and have a number on file
    # (email + SMS). Opt-in is set on the Contractor Portal profile page (TCPA).
    # Isolated in its own rescue so an SMS/Twilio failure never blocks the email
    # that already sent, nor the notified_at stamping the caller does next.
    # SMS provider resolves Location -> Company -> Platform (most-specific wins).
    notice_phones(contractor).each do |phone|
      begin
        # Reuses the URL already minted for the email rather than calling
        # contractor_sign_in_block again — a second call would rotate the token
        # and invalidate the link sitting in the message just sent.
        sms_body = if count == 1
          "New assignment from #{company.name}: #{sms_task_label(assignments.first)}. #{sign_in_url}"
        else
          "#{count} new assignments from #{company.name}. #{sign_in_url}"
        end

        CommunicationService.send_sms(
          company: company,
          location: resolve_project(assignments.first)&.deal&.location,
          to: phone,
          body: sms_body,
          category: 'project_notification',
          communicable: assignments.first
        )
        Rails.logger.info("[ProjectNotificationService] Assignment SMS sent to contractor #{contractor.id}")
      rescue => e
        Rails.logger.error("[ProjectNotificationService] Contractor assignment SMS failed: #{e.message}")
      end
    end
  rescue => e
    Rails.logger.error("[ProjectNotificationService] Error notifying contractor batch: #{e.message}")
  end

  # ── Legacy single-item wrapper (preserved for any direct callers)
  def self.notify_contractor_assigned(assignment)
    notify_contractor_assigned_batch(assignment.contractor, [assignment])
  end

  # ── Manual resend of a single assignment notification.
  #
  # Unlike dispatch_pending_assignments_for_contractor, this deliberately IGNORES
  # notified_at — the whole point is to re-send something already marked as sent
  # (contractor says they never got it, it landed in spam, etc). It also does NOT
  # stamp notified_at, so the original send timestamp is preserved as the record
  # of first contact.
  #
  # Returns a per-channel result hash so the caller can tell the user exactly what
  # happened, instead of the fire-and-forget swallow that the batch path uses.
  #
  # @return [Hash] { email: {...}, sms: {...} }
  def self.resend_assignment_notification(assignment, copy_to: nil)
    contractor = assignment.contractor
    company    = assignment.company
    result     = { email: {}, sms: {} }

    unless contractor
      return { email: { attempted: false, ok: false, reason: 'Assignment has no contractor' },
               sms:   { attempted: false, ok: false, reason: 'Assignment has no contractor' } }
    end

    subject, body, sign_in_url = assignment_email_parts(contractor, company, [assignment])

    # ── Email
    emails = notice_emails(contractor)
    if emails.any?
      begin
        comm = send_contractor_review_email(contractor, company, subject, body, assignment, login_url: sign_in_url)
        send_assigner_copy(contractor, company, [assignment], force_to: copy_to)
        result[:email] = {
          attempted: true, ok: true, to: emails.join(', '),
          communication_id: comm.respond_to?(:id) ? comm.id : nil
        }
      rescue => e
        Rails.logger.error("[ProjectNotificationService] resend email failed for assignment #{assignment.id}: #{e.class}: #{e.message}")
        result[:email] = { attempted: true, ok: false, to: emails.join(', '), error: e.message }
      end
    else
      result[:email] = { attempted: false, ok: false,
                         reason: contractor.work_emails_held? ? 'Contractor said no to emails' : 'Contractor has no email address on file' }
    end

    # ── SMS. Gated on TCPA opt-in exactly like the automatic path, so a resend can
    # never text someone who has not consented.
    any_phone = contractor.notice_recipients.map(&:phone).compact_blank
    phones = notice_phones(contractor)
    if any_phone.empty?
      result[:sms] = { attempted: false, ok: false, reason: 'Contractor has no phone number on file' }
    elsif phones.empty?
      result[:sms] = { attempted: false, ok: false, to: any_phone.join(', '),
                       reason: 'Contractor has not opted in to SMS' }
    else
      begin
        comm = nil
        phones.each do |phone|
          comm = CommunicationService.send_sms(
            company: company,
            location: resolve_project(assignment)&.deal&.location,
            to: phone,
            # Same URL the email carries, for the same reason: regenerating here
            # would invalidate the link in the message that just went out.
            body: "New assignment from #{company.name}: #{sms_task_label(assignment)}. #{sign_in_url}",
            category: 'project_notification',
            communicable: assignment
          )
        end
        result[:sms] = {
          attempted: true, ok: true, to: phones.join(', '),
          communication_id: comm.respond_to?(:id) ? comm.id : nil
        }
      rescue => e
        Rails.logger.error("[ProjectNotificationService] resend SMS failed for assignment #{assignment.id}: #{e.class}: #{e.message}")
        result[:sms] = { attempted: true, ok: false, to: phones.join(', '), error: e.message }
      end
    end

    result
  end

  # ── IMMEDIATE (bell + toast only, no email) when contractor submits for review
  # Email is batched via DealerReviewNotifierJob.
  def self.announce_review_submitted(assignment)
    company = assignment.company
    contractor = assignment.contractor
    task_name = resolve_task_name(assignment)
    contractor_name = contractor&.name || contractor&.contact_name || 'Contractor'

    primary_recipient = resolve_primary_recipient(assignment)
    admins = company.users.active.where(role: %w[admin company_admin platform_admin manager super_admin])
    recipients = ([primary_recipient] + admins.to_a).compact.uniq

    recipients.each do |user|
      create_bell_notification(
        recipient: user,
        company: company,
        type: :contractor_review_submitted,
        title: "Review Submitted: #{task_name}",
        message: "#{contractor_name} submitted work for review on #{task_name}",
        notifiable: assignment,
        actor_type: 'Contractor',
        actor_id: contractor&.id
      )

      broadcast_review_toast(user, {
        type: 'contractor_review',
        title: 'Review Submitted',
        description: "#{contractor_name} submitted \"#{task_name}\" for review",
        entityType: 'contractor_review',
        entityId: assignment.id,
        link: '/projects/reviews',
        linkText: 'Review Now'
      })
    end
  rescue => e
    Rails.logger.error("[ProjectNotificationService] Error announcing review: #{e.message}")
  end

  # ── Contractor uploaded an invoice in the portal (E68). It is waiting as a
  # draft bill, so tell the people who approve bills.
  def self.announce_invoice_submitted(bill, contractor, project)
    company = project.company
    recipients = ([project.owner] + company.users.active.where(role: %w[admin company_admin platform_admin manager super_admin]).to_a).compact.uniq
    amount = ActiveSupport::NumberHelper.number_to_currency(bill.total_amount)
    text = "#{contractor.name} submitted an invoice for #{amount} on #{project.name}. It is waiting as draft bill #{bill.bill_number}."
    ProjectNotices.deliver(
      users: recipients, company: company, type: :contractor_invoice_submitted, notifiable: bill,
      title: "Invoice from #{contractor.name}", message: text,
      item: { kind: 'contractor_invoice', subject: bill, title: "Invoice from #{contractor.name}: #{amount}", detail: text,
              from_name: contractor.name, project: project, phase: bill.try(:project_phase),
              assigned_user: project.owner, metadata: { amount: bill.total_amount.to_s } }
    )
  rescue => e
    Rails.logger.error("[ProjectNotificationService] Error announcing invoice: #{e.message}")
  end

  # ── Bids (E68 step 4) ──────────────────────────────────────────────────────

  # A contractor asked to bid. Email with the one-tap sign-in, and a text when
  # they opted in.
  def self.notify_bid_requested(bid)
    contractor = bid.vendor
    request = bid.project_bid_request
    company = request.company
    return unless notice_email?(contractor) || notice_phones(contractor).any?

    esc = ->(v) { ERB::Util.html_escape(v.to_s) }
    project = request.project
    where = [project.delivery_city, project.delivery_state].compact_blank.join(', ')
    details = []
    details << "<li><strong>Location:</strong> #{esc.(where)}</li>" if where.present?
    details << "<li><strong>Bids due:</strong> #{esc.(request.bids_due_on.strftime('%b %-d, %Y'))}</li>" if request.bids_due_on
    details << "<li><strong>Work to start:</strong> #{esc.(request.start_wanted_on.strftime('%b %-d, %Y'))}</li>" if request.start_wanted_on
    scope_html = request.scope.present? ? "<p style=\"white-space: pre-line;\">#{esc.(request.scope)}</p>" : ''

    subject = "Bid request: #{request.bidder_label}"
    sign_in_url, sign_in_note = contractor_sign_in_block(contractor)
    if notice_email?(contractor)
      body = <<~HTML
        <p>Hello #{esc.(notice_greeting(contractor))},</p>
        <p>#{esc.(company.name)} would like your bid on #{esc.(request.bidder_label)}.</p>
        #{details.any? ? "<ul>#{details.join}</ul>" : ''}
        #{scope_html}
        <p>Open Bid requests in the Contractor Portal to send your price or let them know you'll pass.</p>
        #{sign_in_note}
        <p>Thank you,<br>#{esc.(company.name)}</p>
      HTML
      notice_emails(contractor).each do |to|
        CommunicationService.send_email(
          company: company, to: to, subject: subject,
          body: wrap_html(body, subject, audience: :contractor, login_url: sign_in_url),
          category: 'project_notification', communicable: bid
        )
      end
    end

    notice_phones(contractor).each do |phone|
      begin
        CommunicationService.send_sms(
          company: company, location: project.deal&.location, to: phone,
          body: "#{company.name} asks for your bid on #{request.bidder_label}. #{sign_in_url}",
          category: 'project_notification', communicable: bid
        )
      rescue => e
        Rails.logger.error("[ProjectNotificationService] bid request SMS failed for bid #{bid.id}: #{e.message}")
      end
    end
  rescue => e
    Rails.logger.error("[ProjectNotificationService] bid request notice failed for bid #{bid&.id}: #{e.class}: #{e.message}")
    nil
  end

  # A contractor bid, revised or declined in the portal. Rings the bell for the
  # project owner and whoever sent the request.
  def self.announce_bid_submitted(bid, revised: false)
    request = bid.project_bid_request
    project = request.project
    company = request.company
    recipients = [project.owner, company.users.find_by(id: request.created_by_id)].compact.uniq
    name = bid.vendor.name
    title, message = if bid.status == 'declined'
      ["#{name} passed", "#{name} won't bid on #{request.work_label}."]
    else
      amount = ActiveSupport::NumberHelper.number_to_currency(bid.amount)
      [revised ? "Revised bid from #{name}" : "Bid from #{name}",
       "#{name} bid #{amount} on #{request.work_label}."]
    end
    ProjectNotices.deliver(
      users: recipients, company: company, type: :project_bid_submitted, notifiable: bid,
      title: title, message: message
    )
    refresh_bid_review_item(request)
    if bid.status == 'declined'
      ProjectNotices.open!(company: company, kind: 'bid_declined', subject: bid, title: title, detail: message,
                           from_name: name, project: project, phase: request.project_phase,
                           assigned_user: project.owner || recipients.first)
    end
  rescue => e
    Rails.logger.error("[ProjectNotificationService] Error announcing bid: #{e.message}")
  end

  # One Review Updates row per open request with bids in, saying how many and
  # the low one. It closes when the request is awarded or cancelled.
  def self.refresh_bid_review_item(request)
    bids = request.bids.to_a
    submitted = bids.select { |b| b.status == 'submitted' }
    return if submitted.empty? || !request.open?

    low = submitted.min_by(&:amount)
    answered = bids.count(&:answered?)
    money = ->(v) { ActiveSupport::NumberHelper.number_to_currency(v) }
    detail = "#{submitted.size} #{'bid'.pluralize(submitted.size)} in, #{answered} of #{bids.size} answered. " \
             "Low bid #{money.(low.amount)} from #{low.vendor.name}."
    detail += " Bids were due #{request.bids_due_on.strftime('%b %-d')}." if request.bids_due_on
    ProjectNotices.open!(
      company: request.company, kind: 'bid_received', subject: request,
      title: "Bids to award: #{request.work_label}", detail: detail, from_name: low.vendor.name,
      project: request.project, phase: request.project_phase,
      assigned_user: request.project.owner || request.company.users.find_by(id: request.created_by_id),
      link: '/projects/bids', metadata: { bids_in: submitted.size, invited: bids.size, low_bid: low.amount.to_s }
    )
  end

  # The request went to someone else (awarded: true) or was closed.
  def self.notify_bid_closed(bid, awarded:)
    contractor = bid.vendor
    return unless notice_email?(contractor)

    request = bid.project_bid_request
    company = request.company
    esc = ->(v) { ERB::Util.html_escape(v.to_s) }
    subject = "Bid update: #{request.bidder_label}"
    news = if awarded
      "#{esc.(company.name)} has awarded #{esc.(request.bidder_label)} to another contractor."
    else
      "#{esc.(company.name)} has closed the bid request for #{esc.(request.bidder_label)}."
    end
    body = <<~HTML
      <p>Hello #{esc.(notice_greeting(contractor))},</p>
      <p>#{news} Thank you for your time, and we hope to work with you on the next one.</p>
      <p>#{esc.(company.name)}</p>
    HTML
    notice_emails(contractor).each do |to|
      CommunicationService.send_email(
        company: company, to: to, subject: subject,
        body: wrap_html(body, subject, audience: :contractor),
        category: 'project_notification', communicable: bid
      )
    end
  rescue => e
    Rails.logger.error("[ProjectNotificationService] bid closed notice failed for bid #{bid&.id}: #{e.message}")
    nil
  end

  # E107: the dealer confirmed or kept their own dates after the contractor
  # proposed theirs.
  def self.notify_contractor_dates_decided(assignment, confirmed)
    contractor = assignment.contractor
    return unless notice_email?(contractor)

    company = assignment.company
    esc = ->(v) { ERB::Util.html_escape(v.to_s) }
    work = ContractorDates.new(assignment).label
    span = "#{assignment.proposed_start_date&.strftime('%b %-d')} to #{assignment.proposed_end_date&.strftime('%b %-d')}"
    subject = confirmed ? "Dates confirmed: #{work}" : "Keep the scheduled dates: #{work}"
    news = if confirmed
      "#{esc.(company.name)} confirmed your dates for #{esc.(work)}: #{esc.(span)}."
    else
      target = ContractorDates.new(assignment).proposed_target
      kept = "#{target.estimated_start_date&.strftime('%b %-d') || 'not set'} to #{target.estimated_completion_date&.strftime('%b %-d') || 'not set'}"
      "#{esc.(company.name)} is keeping the scheduled dates for #{esc.(work)}: #{esc.(kept)}. Call them if those don't work for you."
    end
    body = <<~HTML
      <p>Hello #{esc.(notice_greeting(contractor))},</p>
      <p>#{news}</p>
      <p>#{esc.(company.name)}</p>
    HTML
    notice_emails(contractor).each do |to|
      CommunicationService.send_email(
        company: company, to: to, subject: subject,
        body: wrap_html(body, subject, audience: :contractor),
        category: 'project_notification', communicable: assignment
      )
    end
  rescue => e
    Rails.logger.error("[ProjectNotificationService] dates decided notice failed for assignment #{assignment&.id}: #{e.message}")
    nil
  end

  # ── BATCHED: Dealer review-submitted email (called by DealerReviewNotifierJob)
  # Sends ONE email listing all pending reviews on a project to the project owner.
  def self.notify_review_submitted_batch(project, assignments)
    return if assignments.blank?

    company = project.company
    # Use the first assignment to resolve the recipient (they should all resolve
    # to the same person since they're on the same project)
    primary_recipient = resolve_primary_recipient(assignments.first)

    unless primary_recipient&.email.present?
      Rails.logger.warn("[ProjectNotificationService] No recipient found for project #{project.id} batched review email")
      return
    end

    count = assignments.size
    rows = assignments.map do |a|
      task_name = resolve_task_name(a)
      contractor_name = a.contractor&.name || a.contractor&.contact_name || 'Contractor'
      summary = a.completion_summary.present? ? "<div style=\"color:#666;font-size:13px;margin-top:2px;\">#{a.completion_summary.to_s.truncate(200)}</div>" : ''
      photo_count = a.completion_photos.is_a?(Array) ? a.completion_photos.length : 0
      photos = photo_count > 0 ? "<div style=\"color:#888;font-size:12px;margin-top:2px;\">#{photo_count} photo(s) attached</div>" : ''
      "<li style=\"margin-bottom:12px;\"><strong>#{task_name}</strong>: #{contractor_name}#{summary}#{photos}</li>"
    end.join

    subject = if count == 1
      a = assignments.first
      contractor_name = a.contractor&.name || 'Contractor'
      "Review Submitted: #{resolve_task_name(a)}: #{contractor_name}"
    else
      "#{count} reviews pending on #{project.name}"
    end

    body = <<~HTML
      <p>Hello #{primary_recipient.full_name},</p>
      <p>#{count == 1 ? 'A contractor has' : "#{count} contractor submissions have"} submitted work for your review on <strong>#{project.name}</strong>:</p>
      <ul style="padding-left: 20px; margin: 14px 0;">
        #{rows}
      </ul>
      <p>Please log in to review and approve, request revisions, or reject.</p>
      <p>Thank you,<br>#{company.name}</p>
    HTML

    send_dealer_review_email(primary_recipient, company, subject, body, assignments.first)
  rescue => e
    Rails.logger.error("[ProjectNotificationService] Error notifying review batch: #{e.message}")
  end

  # ── Legacy single-item wrapper (preserved for any direct callers)
  def self.notify_review_submitted(assignment)
    announce_review_submitted(assignment)
    project = resolve_project(assignment)
    notify_review_submitted_batch(project, [assignment]) if project
  end

  # ── Dealer approves review → notify contractor ────────────────────
  def self.notify_review_approved(assignment, reviewer)
    contractor = assignment.contractor
    return unless notice_email?(contractor)

    company = assignment.company
    task_name = resolve_task_name(assignment)

    subject = "Work Approved: #{task_name}"
    body = <<~HTML
      <p>Hello #{ERB::Util.html_escape(notice_greeting(contractor))},</p>
      <p>Great news! Your work on <strong>#{task_name}</strong> has been approved by #{reviewer&.full_name}.</p>
      #{assignment.review_notes.present? ? "<p><em>Notes:</em> #{assignment.review_notes}</p>" : ''}
      <p>Thank you for your excellent work!</p>
      <p>#{company.name}</p>
    HTML

    send_contractor_review_email(contractor, company, subject, body, assignment)
  rescue => e
    Rails.logger.error("[ProjectNotificationService] Error notifying review approved: #{e.message}")
  end

  # ── Dealer requests revision → notify contractor ──────────────────
  def self.notify_revision_requested(assignment, reviewer)
    contractor = assignment.contractor
    return unless notice_email?(contractor)

    company = assignment.company
    task_name = resolve_task_name(assignment)

    subject = "Revision Requested: #{task_name}"
    body = <<~HTML
      <p>Hello #{ERB::Util.html_escape(notice_greeting(contractor))},</p>
      <p>Your submission for <strong>#{task_name}</strong> needs revision. #{reviewer&.full_name} has requested the following changes:</p>
      <blockquote style="border-left: 3px solid #f59e0b; padding-left: 12px; margin: 12px 0; color: #92400e;">
        #{assignment.revision_notes}
      </blockquote>
      <p>Please log in to the Contractor Portal, make the requested changes, and resubmit for review.</p>
      <p>Thank you,<br>#{company.name}</p>
    HTML

    send_contractor_review_email(contractor, company, subject, body, assignment)
  rescue => e
    Rails.logger.error("[ProjectNotificationService] Error notifying revision requested: #{e.message}")
  end

  # ── Dealer rejects review → notify contractor ─────────────────────
  def self.notify_review_rejected(assignment, reviewer)
    contractor = assignment.contractor
    return unless notice_email?(contractor)

    company = assignment.company
    task_name = resolve_task_name(assignment)

    subject = "Work Rejected: #{task_name}"
    body = <<~HTML
      <p>Hello #{ERB::Util.html_escape(notice_greeting(contractor))},</p>
      <p>Your submission for <strong>#{task_name}</strong> has been rejected by #{reviewer&.full_name}.</p>
      #{assignment.review_notes.present? ? "<p><em>Reason:</em> #{assignment.review_notes}</p>" : ''}
      <p>If you have questions, please contact the dealer directly.</p>
      <p>#{company.name}</p>
    HTML

    send_contractor_review_email(contractor, company, subject, body, assignment)
  rescue => e
    Rails.logger.error("[ProjectNotificationService] Error notifying review rejected: #{e.message}")
  end

  # ── CUSTOMER APPROVAL FLOW (only when company setting require_client_approval is on)
  #
  # Contractor submitted work AND customer approval is required → email the customer
  # asking them to review/approve on the public progress page or logged-in portal.
  def self.notify_client_review_requested(assignment)
    project = resolve_project(assignment)
    return unless project

    client_email = resolve_client_email(project)
    unless client_email.present?
      Rails.logger.info("[ProjectNotificationService] client review requested: no client email for project #{project.id}")
      return
    end

    company = project.company
    task_name = resolve_task_name(assignment)
    client_name = resolve_client_name(project) || 'there'
    summary = assignment.completion_summary.present? ? "<p><em>What was done:</em> #{assignment.completion_summary.to_s.truncate(300)}</p>" : ''

    subject = "#{project.name}: Please review completed work: #{task_name}"

    portal_link = if project.client_access_token.present?
      url = "#{frontend_base_url}/project/#{project.client_access_token}"
      <<~CTA
        <div style="text-align: center; margin: 28px 0;">
          <a href="#{url}"
             style="display: inline-block; background-color: #2563eb; color: #ffffff !important;
                    text-decoration: none; font-weight: 600; padding: 12px 28px; border-radius: 6px;
                    font-size: 14px;">
            Review the Work
          </a>
        </div>
        <p style="font-size: 12px; color: #888; text-align: center; margin-top: 8px;">
          Or copy and paste this URL into your browser:<br>
          <a href="#{url}" style="color: #2563eb;">#{url}</a>
        </p>
      CTA
    else
      ''
    end

    body = <<~HTML
      <p>Hi #{client_name},</p>
      <p>A contractor has completed work on <strong>#{task_name}</strong> for your project, and it's ready for your review.</p>
      #{summary}
      <p>Since you're on-site, please take a look and let us know whether the work is approved or needs attention.</p>
      #{portal_link}
      <p>Thank you,<br>#{company.name}</p>
    HTML

    CommunicationService.send_email(
      company: company,
      to: client_email,
      subject: subject,
      body: wrap_html_minimal(body, subject),
      category: 'project_notification',
      communicable: project
    )

    # And on their phone, if they have the portal app. Work sits blocked until
    # the customer looks at it, so this is worth an interruption.
    PortalPushService.approval_requested(
      project: project,
      assignment: assignment,
      client_email: client_email
    )

    Rails.logger.info("[ProjectNotificationService] client review request email sent to #{client_email} for assignment #{assignment.id}")
  rescue => e
    Rails.logger.error("[ProjectNotificationService] Error notifying client review requested: #{e.message}")
  end

  # Customer approved the work (gate 1) → bell + toast + email to dealer prompting the
  # final confirm that actually closes the task.
  def self.notify_client_approved(assignment)
    company = assignment.company
    project = resolve_project(assignment)
    task_name = resolve_task_name(assignment)
    on_behalf = assignment.acted_on_behalf_by_id.present?
    actor_label = on_behalf ? 'on the customer\'s behalf' : 'by the customer'

    primary_recipient = resolve_primary_recipient(assignment)
    admins = company.users.active.where(role: %w[admin company_admin platform_admin manager super_admin])
    recipients = ([primary_recipient] + admins.to_a).compact.uniq

    recipients.each do |user|
      create_bell_notification(
        recipient: user,
        company: company,
        type: :contractor_review_submitted,
        title: "Customer Approved: #{task_name}",
        message: "#{task_name} was approved #{actor_label}: ready for your final confirmation.",
        notifiable: assignment
      )

      broadcast_review_toast(user, {
        type: 'contractor_review',
        title: 'Customer Approved',
        description: "#{task_name} approved #{actor_label}: confirm to close",
        entityType: 'contractor_review',
        entityId: assignment.id,
        link: '/projects/reviews',
        linkText: 'Confirm Now'
      })
    end

    if primary_recipient&.email.present?
      notes = assignment.client_review_notes.present? ? "<p><em>Customer notes:</em> #{assignment.client_review_notes}</p>" : ''
      subject = "Customer approved #{task_name}: confirm to close"
      body = <<~HTML
        <p>Hello #{primary_recipient.full_name},</p>
        <p>The customer has approved the completed work on <strong>#{task_name}</strong>#{on_behalf ? ' (recorded on their behalf)' : ''} for <strong>#{project&.name}</strong>.</p>
        #{notes}
        <p>Please log in to give the final confirmation, which will close out the task.</p>
        <p>Thank you,<br>#{company.name}</p>
      HTML
      send_dealer_review_email(primary_recipient, company, subject, body, assignment)
    end
  rescue => e
    Rails.logger.error("[ProjectNotificationService] Error notifying client approved: #{e.message}")
  end

  # Customer rejected or requested a revision (gate 1) → notify the contractor to redo
  # the work AND notify the dealer that the customer pushed back.
  def self.notify_client_rejected(assignment)
    company = assignment.company
    contractor = assignment.contractor
    project = resolve_project(assignment)
    task_name = resolve_task_name(assignment)
    rejected = assignment.client_review_status == ContractorAssignment::CLIENT_REVIEW_REJECTED
    on_behalf = assignment.acted_on_behalf_by_id.present?

    # 1) Contractor: redo the work
    if notice_email?(contractor)
      subject = "#{rejected ? 'Work Rejected' : 'Revision Requested'} by Customer: #{task_name}"
      body = <<~HTML
        <p>Hello #{ERB::Util.html_escape(notice_greeting(contractor))},</p>
        <p>The customer has #{rejected ? 'rejected' : 'requested a revision on'} your work for <strong>#{task_name}</strong>.</p>
        #{assignment.client_review_notes.present? ? "<blockquote style=\"border-left: 3px solid #f59e0b; padding-left: 12px; margin: 12px 0; color: #92400e;\">#{assignment.client_review_notes}</blockquote>" : ''}
        <p>Please log in to the Contractor Portal, make the requested changes, and resubmit for review.</p>
        <p>Thank you,<br>#{company.name}</p>
      HTML
      send_contractor_review_email(contractor, company, subject, body, assignment)
    end

    # 2) Dealer: bell + toast for visibility
    primary_recipient = resolve_primary_recipient(assignment)
    admins = company.users.active.where(role: %w[admin company_admin platform_admin manager super_admin])
    recipients = ([primary_recipient] + admins.to_a).compact.uniq

    recipients.each do |user|
      create_bell_notification(
        recipient: user,
        company: company,
        type: :contractor_review_submitted,
        title: "Customer #{rejected ? 'Rejected' : 'Requested Revision'}: #{task_name}",
        message: "The customer #{rejected ? 'rejected' : 'requested a revision on'} #{task_name}#{on_behalf ? ' (recorded on their behalf)' : ''}. The contractor has been asked to redo it.",
        notifiable: assignment
      )

      broadcast_review_toast(user, {
        type: 'contractor_review',
        title: rejected ? 'Customer Rejected Work' : 'Customer Requested Revision',
        description: "#{task_name} sent back to the contractor",
        entityType: 'contractor_review',
        entityId: assignment.id,
        link: '/projects/reviews',
        linkText: 'View'
      })
    end
  rescue => e
    Rails.logger.error("[ProjectNotificationService] Error notifying client rejected: #{e.message}")
  end

  # ── Work log added → bell notification for dealer users ──────────
  def self.notify_work_log_added(work_log, assignment)
    return unless work_log.author_type == 'contractor'

    company = assignment.company
    contractor = assignment.contractor
    task_name = resolve_task_name(assignment)
    contractor_name = contractor&.name || contractor&.contact_name || 'Contractor'

    has_photos = work_log.attachments.is_a?(Array) && work_log.attachments.any?
    return unless work_log.note.present? || has_photos

    primary_recipient = resolve_primary_recipient(assignment)
    admins = company.users.active.where(role: %w[admin company_admin platform_admin manager super_admin])
    recipients = ([primary_recipient] + admins.to_a).compact.uniq

    recipients.each do |user|
      create_bell_notification(
        recipient: user,
        company: company,
        type: :contractor_work_log_added,
        title: "Work Log: #{task_name}",
        message: "#{contractor_name} added a work log entry#{has_photos ? ' with photos' : ''}",
        notifiable: assignment
      )
    end
  rescue => e
    Rails.logger.error("[ProjectNotificationService] Error notifying work log: #{e.message}")
  end

  class << self
    private

    # Waterfall: project.owner → project.deal.owner → project.deal.account.owner → first company admin
    def resolve_primary_recipient(assignment)
      project = resolve_project(assignment)

      if project
        return project.owner if project.owner.present?

        deal = project.deal rescue nil
        if deal
          return deal.owner if deal.respond_to?(:owner) && deal.owner.present?

          account = deal.account rescue nil
          if account
            return account.owner if account.respond_to?(:owner) && account.owner.present?
          end
        end
      end

      # Final fallback: first company admin
      assignment.company.users.active.where(role: %w[admin company_admin platform_admin manager super_admin]).first
    rescue => e
      Rails.logger.warn("[ProjectNotificationService] resolve_primary_recipient error: #{e.message}")
      assignment.company.users.active.where(role: %w[admin company_admin platform_admin manager super_admin]).first
    end

    def resolve_project(assignment)
      return nil unless assignment.assignable_type == 'ProjectPhaseTask'
      assignment.assignable&.project_phase&.project
    rescue
      nil
    end

    def resolve_task_name(assignment)
      assignable = assignment.assignable
      return "Assignment ##{assignment.id}" unless assignable

      case assignment.assignable_type
      when 'ProjectPhaseTask'
        assignable.name || "Task ##{assignable.id}"
      when 'ServiceTicket'
        assignable.try(:title) || assignable.try(:ticket_number) || "##{assignable.id}"
      else
        assignable.respond_to?(:name) ? assignable.name : "Assignment ##{assignment.id}"
      end
    end

    # Subject + HTML body for an assignment notification. Shared by the batched
    # auto-send and the manual resend so the contractor sees identical copy either way.
    # Task name trimmed for SMS. The sign-in link is ~90 characters, so an
    # unbounded title quietly turns one segment into several.
    def sms_task_label(assignment)
      resolve_task_name(assignment).to_s.truncate(48)
    end

    # Sends the assigning user a copy of what the contractor was told, when they
    # asked for one.
    #
    # Deliberately NOT a cc: on the contractor's email. That message carries a
    # one-click sign-in link and a login code, and copying it verbatim would
    # hand the dealer a working credential for the contractor's portal account.
    # This rebuilds the same content without the sign-in block.
    def send_assigner_copy(contractor, company, assignments, force_to: nil)
      recipients =
        if force_to.present?
          # Explicit request (the Resend control): goes to whoever asked, who is
          # not necessarily whoever originally made the assignment.
          [force_to]
        else
          wanted = assignments.select(&:cc_assigner)
          return if wanted.empty?

          wanted.filter_map { |a| a.assigned_by&.email.presence }.uniq
        end
      return if recipients.empty?

      names = assignments.map { |a| resolve_task_name(a) }.compact
      rows = names.map { |n| "<li style=\"margin-bottom:6px;\">#{n}</li>" }.join

      body = <<~HTML
        <p>This is your copy of the notice sent to <strong>#{contractor.name}</strong>
        (#{notice_emails(contractor).join(', ')}).</p>
        <ul style="padding-left: 20px; margin: 14px 0;">
          #{rows}
        </ul>
        <p style="font-size: 13px; color: #666;">
          They also received a sign-in link, which is not repeated here because it
          would let anyone holding this message sign in as them.
        </p>
      HTML

      recipients.each do |to|
        CommunicationService.send_email(
          company: company,
          to: to,
          subject: "Copy: assignment sent to #{contractor.name}",
          body: wrap_html(body, 'Assignment copy', audience: :dealer),
          category: 'project_notification',
          communicable: assignments.first
        )
      end
      Rails.logger.info("[ProjectNotificationService] assigner copy sent to #{recipients.join(', ')}")
    rescue => e
      # Never let the courtesy copy affect the notification that matters.
      Rails.logger.error("[ProjectNotificationService] assigner copy failed: #{e.message}")
    end

    def assignment_email_parts(contractor, company, assignments)
      count = assignments.size

      rows = assignments.map do |a|
        task_name = resolve_task_name(a)
        project = resolve_project(a)
        location = project ? " (#{project.name})" : ''
        note = a.notes.present? ? "<div style=\"color:#666;font-size:13px;margin-top:2px;\">#{a.notes}</div>" : ''
        "<li style=\"margin-bottom:10px;\"><strong>#{task_name}</strong>#{location}#{note}</li>"
      end.join

      subject = if count == 1
        "New Assignment: #{resolve_task_name(assignments.first)}"
      else
        "#{count} new assignments from #{company.name}"
      end

      sign_in_url, sign_in_note = contractor_sign_in_block(contractor)

      body = <<~HTML
        <p>Hello #{ERB::Util.html_escape(notice_greeting(contractor))},</p>
        <p>You have #{count == 1 ? 'been assigned a new task' : "#{count} new assignments"}:</p>
        <ul style="padding-left: 20px; margin: 14px 0;">
          #{rows}
        </ul>
        #{sign_in_note}
        <p>Thank you,<br>#{company.name}</p>
      HTML

      [subject, body, sign_in_url]
    end

    # Everything the contractor needs to actually get in, in the SAME message as
    # the assignment.
    #
    # Onboarding used to need two emails to both survive spam filtering: this
    # notice, and then a second one carrying a code they had to know to request.
    # Production logs showed the request endpoint had never once been hit, so
    # contractors were never getting past the login screen.
    #
    # Contractors who already set a password just get pointed at the login page.
    def contractor_sign_in_block(contractor)
      return [contractor_portal_url, '<p>Log in to the Contractor Portal to accept and get started.</p>'] if contractor.can_login_with_password?

      link_token = contractor.generate_portal_link_token!
      contractor.generate_portal_token!
      code = contractor.portal_access_token
      url = "#{contractor_portal_url}?token=#{link_token}"

      note = <<~HTML
        <p>Tap the button below and you're in \u2014 no password needed.</p>
        <p style="font-size: 13px; color: #555;">
          If the button doesn't work, go to <a href="#{contractor_portal_url}">#{contractor_portal_url}</a>,
          enter <strong>#{contractor.email}</strong>, and use this code:
        </p>
        <p style="font-size: 26px; font-weight: bold; letter-spacing: 6px; margin: 6px 0 2px;">#{code}</p>
        <p style="font-size: 12px; color: #888; margin-top: 0;">The code expires in 30 minutes; the button above works for 7 days.</p>
      HTML

      [url, note]
    rescue StandardError => e
      # Never let token minting stop an assignment notice going out.
      Rails.logger.error("[ProjectNotificationService] sign-in block failed for contractor #{contractor.id}: #{e.message}")
      [contractor_portal_url, '<p>Log in to the Contractor Portal to accept and get started.</p>']
    end

    # One email to each person at the vendor who gets project notices. Returns
    # the first communication for callers that report a single id.
    def send_contractor_review_email(contractor, company, subject, body, assignment, login_url: nil)
      notice_emails(contractor).map do |to|
        comm = CommunicationService.send_email(
          company: company,
          to: to,
          subject: subject,
          body: wrap_html(body, subject, audience: :contractor, login_url: login_url),
          category: 'project_notification',
          communicable: assignment
        )
        Rails.logger.info("[ProjectNotificationService] Email sent to contractor #{contractor.id} at #{to}")
        comm
      end.first
    end

    # Who at the vendor hears about project work: the people ticked "Gets project
    # emails", or the vendor's own email and phone when nobody is ticked.
    def notice_emails(contractor)
      return [] unless contractor

      contractor.notice_recipients.map(&:email).compact_blank.uniq
    end

    def notice_email?(contractor)
      notice_emails(contractor).any?
    end

    # Only people who consented to texts, and only numbers we have.
    def notice_phones(contractor)
      return [] unless contractor

      contractor.notice_recipients.select(&:sms_ok).map(&:phone).compact_blank.uniq
    end

    # One recipient: greet them by name. Several: greet the company, since the
    # same message goes to each of them.
    def notice_greeting(contractor)
      recipients = contractor.notice_recipients
      return recipients.first.name.presence || contractor.name if recipients.one?

      contractor.name
    end

    def send_dealer_review_email(user, company, subject, body, assignment)
      # Intentionally do NOT pass `user:` — that would route through the user's
      # personal OAuth (Gmail/Outlook) connection, which can be expired or revoked.
      # System-generated notifications should use the company/platform email provider
      # (AWS SES via the Location → Company → Platform waterfall).
      CommunicationService.send_email(
        company: company,
        to: user.email,
        subject: subject,
        body: wrap_html(body, subject, audience: :dealer),
        category: 'project_notification',
        communicable: assignment
      )
      Rails.logger.info("[ProjectNotificationService] Email sent to dealer #{user.email} (via company/platform provider)")
    end

    # Wrap the HTML body fragment in a minimal <html><body> so the
    # CommunicationMailer detects it as HTML (it checks for '<html' or '<body').
    # Appends an audience-appropriate login CTA (contractor portal vs dealer app).
    def wrap_html(body, subject = nil, audience: :contractor, login_url: nil)
      return body if body.to_s.include?('<html') || body.to_s.include?('<body')

      login_url, button_text = if audience == :dealer
        [dealer_login_url, "Login to #{Brand.current.name}"]
      elsif login_url.present?
        # One-click sign-in link from the assignment email.
        [login_url, 'Open My Assignments']
      else
        [contractor_portal_url, 'Login to Contractor Portal']
      end

      cta = <<~CTA
        <div style="text-align: center; margin: 28px 0;">
          <a href="#{login_url}"
             style="display: inline-block; background-color: #2563eb; color: #ffffff !important;
                    text-decoration: none; font-weight: 600; padding: 12px 28px; border-radius: 6px;
                    font-size: 14px;">
            #{button_text}
          </a>
        </div>
        <p style="font-size: 12px; color: #888; text-align: center; margin-top: 8px;">
          Or copy and paste this URL into your browser:<br>
          <a href="#{login_url}" style="color: #2563eb;">#{login_url}</a>
        </p>
      CTA

      <<~HTML
        <!DOCTYPE html>
        <html>
          <head>
            <meta charset="UTF-8">
            <title>#{subject}</title>
          </head>
          <body style="font-family: -apple-system, BlinkMacSystemFont, 'Segoe UI', Arial, sans-serif; color: #333; line-height: 1.5; max-width: 600px; margin: 0 auto; padding: 20px;">
            #{body}
            #{cta}
          </body>
        </html>
      HTML
    end

    def contractor_portal_url
      "#{frontend_base_url}/contractor/login"
    end

    # Client email waterfall: project.customer_email → deal.contact.email → deal.account.email
    def resolve_client_email(project)
      return project.customer_email if project.customer_email.present?

      deal = project.deal rescue nil
      if deal
        contact = deal.try(:contact)
        return contact.email if contact&.email.present?

        account = deal.try(:account)
        return account.email if account&.email.present?
      end

      nil
    end

    # Client name waterfall: project.customer_name → deal.contact name → deal.account name
    def resolve_client_name(project)
      return project.customer_name if project.customer_name.present?

      deal = project.deal rescue nil
      if deal
        contact = deal.try(:contact)
        if contact
          full = [contact.try(:first_name), contact.try(:last_name)].compact.reject(&:blank?).join(' ')
          return full if full.present?
          return contact.try(:name) if contact.respond_to?(:name)
        end

        account = deal.try(:account)
        return account.try(:name) if account&.try(:name).present?
      end

      nil
    end

    # Minimal HTML wrapper without an audience-specific CTA button.
    # Used for client emails where the body itself already contains the
    # appropriate portal link.
    def wrap_html_minimal(body, subject = nil)
      return body if body.to_s.include?('<html') || body.to_s.include?('<body')

      <<~HTML
        <!DOCTYPE html>
        <html>
          <head>
            <meta charset="UTF-8">
            <title>#{subject}</title>
          </head>
          <body style="font-family: -apple-system, BlinkMacSystemFont, 'Segoe UI', Arial, sans-serif; color: #333; line-height: 1.5; max-width: 600px; margin: 0 auto; padding: 20px;">
            #{body}
          </body>
        </html>
      HTML
    end

    def dealer_login_url
      "#{frontend_base_url}/login"
    end

    def frontend_base_url
      Brand.app_url.chomp('/')
    end

    def create_bell_notification(recipient:, company:, type:, title:, message:, notifiable: nil, actor_type: nil, actor_id: nil)
      type_config = Notification::TYPES[type] || { category: 'service', priority: 'normal' }

      Notification.create!(
        recipient: recipient,
        company: company,
        notification_type: type.to_s,
        category: type_config[:category],
        priority: type_config[:priority],
        title: title,
        message: message,
        notifiable: notifiable,
        actor_type: actor_type,
        actor_id: actor_id,
        read: false
      )
    rescue => e
      Rails.logger.error("[ProjectNotificationService] Error creating bell notification: #{e.message}")
    end

    def broadcast_review_toast(user, data)
      ActionCable.server.broadcast(
        "user_notifications_#{user.id}",
        {
          type: 'activity_notification',
          activity: {
            id: SecureRandom.hex(8),
            type: data[:type],
            subject: data[:title],
            priority: 'high',
            entityName: data[:description],
            entityType: data[:entityType],
            entityId: data[:entityId]
          },
          settings: { popup: true, sound: false },
          link: data[:link],
          linkText: data[:linkText]
        }
      )
      Rails.logger.info("[ProjectNotificationService] ActionCable toast broadcast to user #{user.id}")
    rescue => e
      Rails.logger.error("[ProjectNotificationService] Error broadcasting toast: #{e.message}")
    end
  end

  class << self
    private

    def send_email_notification(company:, project:, phase:, event:, recipient_email:, recipient_name:, user: nil, task: nil)
      subject = build_subject(project, phase, event, task)
      body = build_body(project, phase, event, recipient_name, task)

      CommunicationService.send_email(
        company: company,
        user: user,
        location: project.deal&.location,
        to: recipient_email,
        subject: subject,
        body: body,
        category: 'project_notification',
        communicable: project
      )
    rescue => e
      Rails.logger.error("[ProjectNotification] Email failed: #{e.message}")
    end

    def send_sms_notification(company:, project:, phase:, event:, recipient_phone:, user: nil)
      message = build_sms_message(project, phase, event)

      CommunicationService.send_sms(
        company: company,
        user: user,
        location: project.deal&.location,
        to: recipient_phone,
        body: message,
        category: 'project_notification',
        communicable: project
      )
    rescue => e
      Rails.logger.error("[ProjectNotification] SMS failed: #{e.message}")
    end

    def find_sending_user(project)
      project.deal&.user || project.company.users.where(status: 'active', role: 'admin').first
    end

    def recipient_display_name(pref)
      case pref.recipient_type
      when 'User'
        u = User.find_by(id: pref.recipient_id)
        u ? u.first_name.to_s : 'there'
      when 'Contact'
        c = Contact.find_by(id: pref.recipient_id)
        c ? c.first_name.to_s : 'there'
      else
        'there'
      end
    end

    def build_subject(project, phase, event, task = nil)
      home_name = project.name || 'Your Home'

      case event
      when 'phase_started'
        "#{home_name}: #{phase.name} has started"
      when 'phase_completed'
        "#{home_name}: #{phase.name} is complete!"
      when 'task_completed'
        "#{home_name}: #{task&.title || 'Task'} completed"
      when 'task_assigned'
        "#{home_name}: New task assigned: #{task&.title}"
      when 'milestone_reached'
        "#{home_name}: Milestone reached: #{phase.name}"
      when 'inspection_passed'
        "#{home_name}: Inspection passed: #{phase.name}"
      when 'inspection_failed'
        "#{home_name}: Inspection needs attention: #{phase.name}"
      when 'payment_due'
        "#{home_name}: Payment milestone reached"
      else
        "#{home_name}: Project Update"
      end
    end

    def build_body(project, phase, event, recipient_name, task = nil)
      completion = project.progress_percent || 0

      <<~HTML
        <p>Hi #{recipient_name},</p>

        #{event_specific_message(event, phase, task)}

        <p><strong>Overall Progress:</strong> #{completion}% complete</p>

        #{public_link_section(project)}

        <p>Thank you,<br/>Your Home Setup Team</p>
      HTML
    end

    def event_specific_message(event, phase, task)
      case event
      when 'phase_started'
        "<p>Great news! The <strong>#{phase.name}</strong> phase of your home project has begun.</p>"
      when 'phase_completed'
        "<p>The <strong>#{phase.name}</strong> phase of your home project is now complete!</p>"
      when 'task_completed'
        "<p>The task <strong>#{task&.title}</strong> in the #{phase.name} phase has been completed.</p>"
      when 'task_assigned'
        "<p>You have been assigned a new task: <strong>#{task&.title}</strong> in the #{phase.name} phase.</p>"
      else
        "<p>There's an update on the #{phase.name} phase of your home project.</p>"
      end
    end

    def public_link_section(project)
      if project.client_access_token.present?
        url = "#{Rails.application.credentials.dig(:app, :frontend_url)}/project/#{project.client_access_token}"
        "<p><a href='#{url}'>View your project progress online</a></p>"
      else
        ""
      end
    end

    def build_sms_message(project, phase, event)
      home_name = project.name || 'Your Home'

      case event
      when 'phase_started'
        "#{home_name}: #{phase.name} has started! #{completion_text(project)}"
      when 'phase_completed'
        "#{home_name}: #{phase.name} is complete! #{completion_text(project)}"
      else
        "#{home_name}: Update on #{phase.name}. #{completion_text(project)}"
      end
    end

    def completion_text(project)
      "Overall: #{project.progress_percent || 0}% done."
    end
  end
end
