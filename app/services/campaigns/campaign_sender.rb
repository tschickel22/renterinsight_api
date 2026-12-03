module Campaigns
  class CampaignSender
    class SendError < StandardError; end

    HARD_BOUNCE_PATTERNS = [
      /address.*rejected/i, /no such user/i, /user unknown/i,
      /mailbox unavailable/i, /recipient address rejected/i,
      /domain not found/i, /does not exist/i, /no such mailbox/i
    ].freeze
    SOFT_BOUNCE_PATTERNS = [
      /rate.?limit/i, /temporarily/i, /try again/i, /too many requests/i,
      /quota exceeded/i, /timeout/i, /timed out/i
    ].freeze

    SMS_HARD_TWILIO_CODES = %w[21610 30005 30007 21614 21408].freeze
    SMS_SOFT_TWILIO_CODES = %w[30008 20429].freeze

    # Why this sender declined to send, when deliver_current_step returns false.
    #
    # Most of the reasons are recorded on the enrollment or the CampaignSend, but every one
    # of those writes is skipped for test sends, and the guards that fire before a
    # CampaignSend exists leave no record at all. That left the test-send endpoint with a
    # bare false and nothing to report but a guess, which is how "outside the send window"
    # reached an admin as "check email connection".
    attr_reader :last_skip_reason

    def initialize(enrollment:, base_url: nil)
      @enrollment = enrollment
      @campaign = enrollment.campaign
      @company = @campaign.company
      @last_skip_reason = nil
      # Must point to the Rails API server for tracked links, unsubscribe links, and pixel URLs
      @base_url = base_url || Messaging::TrackingUrl.base
    end

    def deliver_current_step
      step = current_step
      return mark_completed unless step

      # Two paths now dispatch a send: AudienceEnroller hands imminent slots
      # straight to ProcessCampaignSendJob so a zero-wait first step goes out in
      # seconds, and CampaignSchedulerJob sweeps everything due every five
      # minutes. They can overlap at the boundary, and the scheduler could
      # already double-dispatch on its own if a job outlived a tick. Nothing
      # stopped the second one delivering a duplicate, because a CampaignSend is
      # created fresh on every call.
      #
      # A test send is excluded: an admin pressing Send Test twice means it.
      return mark_skipped('already_sent_for_step') if !test_send? && already_sent?(step)
      # Reached after its day was over (joined late, or held past midnight by
      # the send window): skip rather than send a day-of message a day late.
      return mark_skipped('send_date_passed') if !test_send? && step.send_day_passed?

      if contact_value.blank?
        # In a mixed campaign someone with an email but no phone still gets the
        # emails; only the step they cannot receive is skipped.
        return @campaign.mixed_channel? ? mark_skipped("no_#{step.effective_channel}_address") : mark_failed('contact_value_missing')
      end
      return mark_unsubscribed if suppressed?
      return mark_skipped('no_marketing_consent') unless marketing_consent_ok?(step)
      return mark_skipped('no_sms_opt_in') if step.sms_channel? && !sms_opt_in_ok?

      # The send window protects the recipients of an automated campaign from being mailed at
      # 3am. A test send goes to the admin who just pressed the button, so there is nothing
      # to protect and applying it only stops them working. It was worse than a delay:
      # reschedule_to is a no-op for test sends, so a test outside the window was not
      # deferred, it silently failed, and every test after 6pm reported itself to the admin
      # as a broken email connection.
      unless test_send?
        window = Messaging::SendWindowCalculator.new(
          send_window: @campaign.send_window, channel: step.effective_channel,
          recipient: recipient, company: @company
        ).evaluate
        return reschedule_to(window, reason: 'outside_send_window') if window.is_a?(Time)
      end

      step_channel = step.effective_channel
      connection_key = nil
      if step_channel == 'email'
        # test_platform_send lets an admin dry-run an Owner-mode campaign
        # without binding to a real Lead/Contact/Account: the test routes
        # through platform SES so it doesn't need any specific owner's
        # OAuth connection to exist. Skips this preflight only for that path.
        unless test_platform_send?
          # A sender that cannot send is the campaign's problem, not this
          # recipient's: pause the campaign and leave the enrollment where it is.
          # See Campaigns::SenderHealth. A test send still reports the reason to
          # the admin who pressed the button instead.
          unless test_send?
            problem = Campaigns::SenderHealth.problem_for(@campaign)
            return pause_for_sender(problem) if problem
          end

          # Owner mode resolves per-recipient — pass the enrollment's
          # recipient so we look up THIS recipient's owner's connection,
          # not a global campaign-wide one.
          conn_preflight = @campaign.resolve_email_connection_for_step(recipient: recipient)
          if conn_preflight
            connection_key = Campaign.connection_key_for(conn_preflight)
          elsif @campaign.email_waterfall?
            connection_key = waterfall_connection_key
          else
            return mark_failed('no_valid_email_connection')
          end
        end
      else
        return mark_failed('no_valid_sms_sender') if @campaign.resolve_sms_sender_for_step.nil?
      end

      # Runs AFTER connection resolution now. Rate limits are counted per mailbox,
      # so the check needs to know which mailbox this send would use; when it ran
      # first it could only see the campaign, which is exactly why two campaigns
      # sharing a mailbox could each spend a full daily budget against it.
      remember_connection_key(connection_key)
      throttle = Messaging::ThrottleChecker.new(campaign: @campaign, connection_key: connection_key).check
      return reschedule_to(throttle.retry_at, reason: 'rate_limited') if throttle.throttled?

      # Monthly volume ceiling, separate from the per-mailbox rate check above. Rate is a
      # deliverability limit; this is a billing limit.
      #
      # Over cap the enrollment is pushed to the start of next month rather than failed.
      # Failing it would permanently kill every queued recipient the moment a company hit
      # its allowance, and retrying in minutes would churn for weeks without ever
      # succeeding. Pushing to the reset matches what the cap notification tells the tenant:
      # automated sends are paused, not cancelled.
      if step_channel == 'email' && !test_send?
        begin
          EmailCapService.check!(company: @company, source: 'campaign')
        rescue EmailCapService::CapExceededError => e
          Rails.logger.warn "[CampaignSender] #{e.message} (campaign #{@campaign.id})"
          return reschedule_to(Time.current.next_month.beginning_of_month)
        end
      end

      send_record = CampaignSend.create!(
        company_id: @company.id, campaign_id: @campaign.id,
        campaign_step_id: step.id, campaign_enrollment_id: @enrollment.id,
        sending_connection_key: connection_key
      )

      result = step_channel == 'email' ? deliver_email(step, send_record) : deliver_sms(step, send_record)

      if result[:success]
        send_record.update!(sent_at: Time.current, communication_id: result[:communication_id])
        advance_unless_test
        true
      else
        send_record.update!(metadata: send_record.metadata.merge('error' => result[:error]))
        handle_failure(result, send_record)
        false
      end
    end

    private

    def test_send?
      @enrollment.metadata.is_a?(Hash) && @enrollment.metadata['test_send'].to_s == 'true'
    end

    # This step already went out for this enrollment. Only a send that actually
    # left counts: a CampaignSend with no sent_at is a row from an attempt that
    # failed, and that must stay retryable.
    #
    # A recurring campaign sends the same step again every cycle, so only this
    # cycle's sends are duplicates.
    def already_sent?(step)
      sends = @enrollment.campaign_sends
                         .where(campaign_step_id: step.id)
                         .where.not(sent_at: nil)
      if @campaign.recurring? && @campaign.cycle_started_at
        sends = sends.where('sent_at >= ?', @campaign.cycle_started_at)
      end
      sends.exists?
    end

    # Duplicate dispatch is not a failure of the enrollment, so it must not mark
    # one. Advance instead: reaching here means the send landed but the advance
    # that follows it did not, which would otherwise leave the enrollment pinned
    # to a step it has already delivered and re-dispatched on every tick forever.
    def mark_skipped(reason)
      @last_skip_reason = reason
      Rails.logger.info(
        "[CampaignSender] enrollment #{@enrollment.id} skipping step " \
        "#{@enrollment.current_step_index} — #{reason}"
      )
      record_skip_event(reason)
      advance_unless_test
      false
    end

    # A skip used to leave nothing behind but a log line, so a campaign that
    # quietly reached half its audience looked exactly like one that reached all
    # of it. Anyone asking "why did this person not get it" had no answer short
    # of grepping production logs.
    #
    # Written for every skip reason, not just consent: the same blindness
    # applied to all of them.
    def record_skip_event(reason)
      CampaignEvent.create!(
        company_id: @company.id,
        campaign_id: @campaign.id,
        campaign_enrollment_id: @enrollment.id,
        event_type: 'step_skipped',
        occurred_at: Time.current,
        payload: { reason: reason, step_index: @enrollment.current_step_index }
      )
    rescue StandardError => e
      # Never turn a skip into a failure. The send was not going to happen
      # either way; losing the breadcrumb is the smaller loss.
      Rails.logger.warn("[CampaignSender] could not record skip event: #{e.message}")
    end

    # True when the controller flagged this enrollment as an Owner-mode
    # test send that should bypass per-recipient owner resolution and go
    # out via platform SES instead. See CampaignsController#test_send.
    def test_platform_send?
      @enrollment.metadata.is_a?(Hash) && @enrollment.metadata['test_platform_send'].to_s == 'true'
    end

    def advance_unless_test
      return if test_send?
      @enrollment.advance_to_next_step
    end

    def current_step
      @campaign.campaign_steps.active.ordered.offset(@enrollment.current_step_index).first
    end

    def recipient
      @enrollment.recipient
    end

    def contact_value
      step = current_step
      if step&.effective_channel == 'sms'
        @enrollment.sms_phone_snapshot
      else
        @enrollment.email_address_snapshot
      end
    end

    def suppressed?
      CampaignSuppression.suppressed?(@company.id, contact_value)
    end

    def deliver_email(step, send_record)
      # test_platform_send skips per-recipient owner resolution and sends
      # via platform SES so an Owner-mode campaign can be smoke-tested
      # without any owner's OAuth connection being wired up. The rendered
      # content is unchanged so the test still reflects the real campaign.
      conn = test_platform_send? ? nil : @campaign.resolve_email_connection_for_step(recipient: recipient)
      # No mailbox for this recipient (no rep, or a rep who never connected one):
      # a waterfall campaign sends the way every other email does. With no from or
      # provider given, CommunicationService takes both from the recipient's
      # location settings, then the company's, then the platform's.
      waterfall = conn.nil? && !test_platform_send? && @campaign.email_waterfall?
      rendered = Messaging::EmailRenderer.new(
        step: step, recipient: recipient, campaign: @campaign,
        campaign_send: send_record, company: @company, base_url: @base_url
      ).render

      return { success: false, error: 'inventory_empty_abort' } if rendered[:error] == 'inventory_empty_abort'

      inline_uploads        = Array(rendered[:inline_attachments])
      tracked_link_records  = Array(rendered[:tracked_link_records])
      attachment_metadata   = Array(rendered[:attachment_metadata])

      from_address = waterfall ? nil : (formatted_from_for(conn) || platform_test_from_address)
      # The name beside the From address. Passed separately because every provider
      # builds the header as "name <address>" from its settings, which ignored the
      # campaign's Display name entirely.
      from_name = @campaign.sender_display_name(recipient: test_send? ? nil : recipient, connection: conn)
      # Was hardcoded to mail.renterinsight.com behind ENV['INBOUND_EMAIL_DOMAIN'], a name
      # nothing else in the app sets or reads (the real variable is INBOUND_MAIL_DOMAIN),
      # so every campaign reply-to fell through to the literal regardless of configuration.
      # A DealerTide campaign then carried a Renter Insight reply address.
      reply_to = ReplyToAddressService.campaign_address(send_record, company: @company)

      provider_sym = if waterfall
                       nil
                     elsif test_platform_send?
                       :aws_ses
                     else
                       case conn.try(:provider).to_s
                       when 'oauth_gmail'   then :oauth_google
                       when 'oauth_outlook' then :oauth_microsoft
                       # A verified tenant sending domain. Still the tenant's own identity
                       # and DKIM, not the shared platform one.
                       when 'aws_ses'       then :aws_ses
                       else :smtp
                       end
                     end

      metadata_hash = {
        campaign_id: @campaign.id,
        campaign_send_id: send_record.id,
        campaign_step_id: step.id,
        source: 'campaign',
        attachments: attachment_metadata.map { |a| { 'filename' => a['filename'], 'delivery_mode' => a['delivery_mode'] } }
      }

      result = CommunicationService.send_email(
        communicable: recipient,
        to: contact_value,
        from: from_address,
        subject: rendered[:subject],
        body: rendered[:html_body],
        reply_to: reply_to,
        provider: provider_sym,
        category: 'campaign',
        attachments: inline_uploads.presence,
        metadata: metadata_hash.deep_stringify_keys,
        skip_preference_check: true,
        # RFC 8058 one-click unsubscribe. Gmail has required this of bulk senders
        # since 2024, and it puts their own unsubscribe control next to the
        # sender name instead of making the recipient hunt for the footer link.
        # Same URL the footer uses, so both routes hit the same signed token.
        extra_headers: unsubscribe_headers(rendered[:unsubscribe_url]),
        # A waterfall send still belongs to the recipient's rep, so replies reach them.
        sender_user_id: conn.try(:user_id) || (waterfall ? recipient.try(:owner_id) : nil),
        user: conn.try(:user),
        from_name: from_name
      )

      if result.is_a?(Hash) && result[:success]
        comm = result[:communication]
        # No pixel injection here. CommunicationService injects it *before* the
        # provider reads the body, so it reaches the recipient. Re-injecting
        # afterwards only rewrote the stored copy, which made the DB look
        # instrumented while the delivered mail carried a different (dead) URL.
        comm.update_column(:campaign_send_id, send_record.id) if Communication.column_names.include?('campaign_send_id')

        tracked_link_records.each do |tl|
          tl.update_columns(communication_id: comm.id) rescue nil
        end

        { success: true, communication_id: comm.id }
      else
        err = result.is_a?(Hash) ? (result[:error] || 'send_failed') : 'send_failed'
        # Flag the mailbox this campaign actually resolved for this recipient,
        # not the owner's default. An owner can have more than one connected
        # account, and blaming the wrong one sends them to reconnect a mailbox
        # that was never involved.
        EmailConnectionHealth.flag!(conn, err)
        { success: false, error: err.to_s[0, 200] }
      end
    rescue => e
      Rails.logger.error "[CampaignSender#deliver_email] #{e.class}: #{e.message}"
      EmailConnectionHealth.flag!(conn, e)
      { success: false, error: e.message.to_s[0, 200] }
    ensure
      Array(inline_uploads).each do |u|
        tmp = u.respond_to?(:tempfile) ? u.tempfile : nil
        begin
          tmp&.close
          tmp&.unlink
        rescue StandardError
          nil
        end
      end
    end

    def deliver_sms(step, send_record)
      twilio_acct = @campaign.resolve_sms_sender_for_step
      return { success: false, error: 'no_valid_sms_sender' } unless twilio_acct

      rendered = Messaging::SmsRenderer.new(
        step: step, recipient: recipient, campaign: @campaign,
        campaign_send: send_record, company: @company, base_url: @base_url
      ).render

      # Our master account, or the dealer's own account for their own number.
      twilio_result = twilio_acct.send_sms(to: contact_value, body: rendered[:body])

      if twilio_result[:success]
        comm = Communication.create!(
          communicable: recipient, company_id: @company.id,
          channel: 'sms', direction: 'outbound',
          provider: 'twilio', status: 'sent',
          from_address: twilio_acct.phone_number, to_address: contact_value,
          body: rendered[:body], sent_at: Time.current,
          external_id: twilio_result[:message_sid],
          metadata: { 'campaign_id' => @campaign.id, 'campaign_send_id' => send_record.id, 'source' => 'campaign' }
        )
        comm.update_column(:campaign_send_id, send_record.id) if Communication.column_names.include?('campaign_send_id')

        SmsUsageLog.log!(company: @company, direction: 'outbound', source: 'campaign', communication_id: comm.id)

        { success: true, communication_id: comm.id }
      else
        { success: false, error: twilio_result[:error] || 'twilio_send_failed', twilio_code: twilio_result[:twilio_code] }
      end
    rescue => e
      Rails.logger.error "[CampaignSender#deliver_sms] #{e.class}: #{e.message}"
      { success: false, error: e.message.to_s[0, 200] }
    end

    # Marketing goes only to people who agreed to receive it.
    #
    # Suppression above answers "did they opt out"; this answers "did they ever
    # opt in", which is the question Google actually asked and the one an
    # opt-out-only system cannot answer. Consent is written by the public lead
    # forms (see IntakeSubmission#record_marketing_consent!) and carries the
    # timestamp, IP, user agent and the exact wording shown.
    #
    # A test send is exempt: it goes to the admin who just pressed the button.
    #
    # The gate is per tenant because turning it on retires every contact
    # captured before consent was recorded. A dealer mid-migration can run
    # without it while they gather consent; the setting is what makes that an
    # explicit, auditable choice rather than a silent default.
    def marketing_consent_ok?(step)
      return true if test_send?
      return true unless marketing_consent_required?

      CommunicationPreference.marketing_consent?(
        recipient: recipient,
        channel: step.effective_channel == 'sms' ? 'sms' : 'email'
      )
    end

    # Texts go only to recipients who opted in to SMS, unless someone
    # acknowledged written consent for this audience. An SMS campaign already
    # filters its audience this way; a mixed campaign cannot, because the same
    # people still get its emails, so its SMS steps are checked here instead.
    # Mirrors CampaignAudience#scope_for_sms_compliance.
    def sms_opt_in_ok?
      return true if test_send?
      return true if @campaign.campaign_audience&.sms_compliance_override?
      return false if recipient.class.name == 'Account'

      col = %w[opt_in_sms sms_opt_in].find { |c| recipient.class.column_names.include?(c) }
      col ? recipient.public_send(col) == true : true
    end

    def marketing_consent_required?
      return @marketing_consent_required if defined?(@marketing_consent_required)

      setting = Setting.get('Company', @company.id, 'require_marketing_consent')
      # Absent means required. A tenant opts OUT of the gate deliberately; they
      # never fall out of it by having no row.
      @marketing_consent_required = setting.nil? ? true : ActiveModel::Type::Boolean.new.cast(setting) != false
    end

    # List-Unsubscribe needs an actionable URL. A preview render has no signed
    # token, so it gets no header rather than one pointing at /u/preview.
    def unsubscribe_headers(url)
      return {} if url.blank? || url.to_s.end_with?('/u/preview')

      {
        'List-Unsubscribe' => "<#{url}>",
        'List-Unsubscribe-Post' => 'List-Unsubscribe=One-Click'
      }
    end

    # Rate limits are counted per sending mailbox. A waterfall send goes out
    # through the recipient's location settings when it has a location, else the
    # company's, so it is paced against those.
    def waterfall_connection_key
      location_id = recipient.try(:location_id)
      location_id ? "EmailWaterfall:location:#{location_id}" : "EmailWaterfall:company:#{@company.id}"
    end

    def formatted_from_for(conn)
      return nil unless conn
      conn.try(:email_address) || conn.try(:from_email_address) || conn.try(:email)
    end

    # From-address for test_platform_send: a platform-verified inbox, from the
    # brand kernel unless PLATFORM_TEST_FROM overrides it.
    def platform_test_from_address
      # Bare address: the name travels as from_name, and the provider wraps the two.
      # Embedding the name here as well produced "Name <Name <address>>".
      ENV['PLATFORM_TEST_FROM'].presence || Brand.from_email
    end

    def handle_failure(result, send_record)
      err = result[:error].to_s
      step_channel = send_record.campaign_step&.effective_channel || @campaign.channel
      if step_channel == 'email'
        if HARD_BOUNCE_PATTERNS.any? { |p| err.match?(p) }
          handle_hard_email_bounce(send_record, err)
        elsif SOFT_BOUNCE_PATTERNS.any? { |p| err.match?(p) }
          handle_soft_bounce(send_record, err)
        elsif pausable_sender_failure?(err)
          pause_for_sender(Campaigns::SenderHealth.problem_for(@campaign) ||
                           Campaigns::SenderHealth.problem_from_error(@campaign, err))
        else
          mark_failed(err[0, 200])
        end
      else
        code = result[:twilio_code].to_s
        if SMS_HARD_TWILIO_CODES.include?(code)
          handle_hard_sms_bounce(send_record, code, err)
        elsif SMS_SOFT_TWILIO_CODES.include?(code)
          handle_soft_bounce(send_record, err)
        else
          mark_failed(err[0, 200])
        end
      end
    end

    def handle_hard_email_bounce(send_record, err)
      send_record.update!(bounced_at: Time.current, bounce_type: 'hard')
      CampaignSuppression.find_or_create_by(company_id: @company.id, email_address: contact_value.to_s.downcase.strip) do |s|
        s.reason = 'bounce_hard'
        s.source_campaign_id = @campaign.id
      end
      if recipient.respond_to?(:email_invalid) && recipient.respond_to?(:email_invalid=)
        begin
          recipient.update_column(:email_invalid, true)
        rescue
        end
      end
      @enrollment.update!(status: 'bounced', bounced_at: Time.current, failure_reason: err[0, 200])
      WebhookService.fire(company_id: @company.id, event: 'campaign.bounced', payload: {
        campaign_id: @campaign.id, enrollment_id: @enrollment.id, send_id: send_record.id,
        bounce_type: 'hard', error: err[0, 200]
      }) if defined?(WebhookService)
    end

    def handle_hard_sms_bounce(send_record, code, err)
      send_record.update!(bounced_at: Time.current, bounce_type: 'hard')
      if code == '21610' # STOP
        CampaignSuppression.find_or_create_by(company_id: @company.id, phone_number: CampaignSuppression.normalize_phone_static(contact_value)) do |s|
          s.reason = 'sms_stop'
          s.source_campaign_id = @campaign.id
        end
        @enrollment.update!(status: 'unsubscribed', unsubscribed_at: Time.current, failure_reason: "twilio_#{code}")
      else
        CampaignSuppression.find_or_create_by(company_id: @company.id, phone_number: CampaignSuppression.normalize_phone_static(contact_value)) do |s|
          s.reason = 'bounce_hard'
          s.source_campaign_id = @campaign.id
        end
        @enrollment.update!(status: 'bounced', bounced_at: Time.current, failure_reason: "twilio_#{code}")
      end
      WebhookService.fire(company_id: @company.id, event: 'campaign.bounced', payload: {
        campaign_id: @campaign.id, enrollment_id: @enrollment.id, send_id: send_record.id,
        bounce_type: 'hard', twilio_code: code, error: err[0, 200]
      }) if defined?(WebhookService)
    end

    def handle_soft_bounce(send_record, err)
      meta = (@enrollment.metadata || {}).dup
      meta['retry_count'] = (meta['retry_count'].to_i + 1)
      meta['last_soft_error'] = err[0, 200]
      send_record.update!(bounce_type: 'soft', bounced_at: Time.current, metadata: send_record.metadata.merge('soft_error' => err[0, 200]))
      if meta['retry_count'].to_i >= 3
        @enrollment.update!(status: 'failed', failure_reason: "soft_bounce_exhausted: #{err[0, 100]}", metadata: meta)
      else
        @enrollment.update!(next_send_at: 1.hour.from_now, metadata: meta)
      end
    end

    def reschedule_to(time, reason: 'rescheduled')
      @last_skip_reason = reason
      @enrollment.update!(next_send_at: time) unless test_send?
      false
    end

    # Persist the resolved mailbox on the enrollment so SendPacer can see what a
    # mailbox already has queued when allocating future slots. Matters most for
    # Owner-mode campaigns (the mailbox is only known per recipient) and for
    # enrollments created before pacing existed.
    def remember_connection_key(key)
      return if key.blank? || test_send?
      return if @enrollment.sending_connection_key == key
      @enrollment.update_column(:sending_connection_key, key)
    end

    # Pauses the campaign for a sender problem and leaves this enrollment
    # untouched, at its current step and still due, so resuming sends it.
    def pause_for_sender(problem)
      @last_skip_reason = "sender_paused:#{problem.code}"
      Campaigns::SenderHealth.pause!(@campaign, problem)
      false
    end

    # The provider refused the send because of the sender (a dead grant, an
    # unverified SES identity), or flagging the mailbox already paused the
    # campaign. Only for a real send from a single fixed sender: a test send
    # reports the error, and Owner or waterfall campaigns keep failing just the
    # one recipient.
    def pausable_sender_failure?(err)
      return false if test_send? || @campaign.owner_identity? || @campaign.email_waterfall?

      Campaigns::SenderHealth.sender_error?(err) || Campaign.where(id: @campaign.id, status: 'paused').exists?
    end

    def mark_failed(reason)
      @last_skip_reason = reason.to_s
      @enrollment.update!(status: 'failed', failure_reason: reason.to_s[0, 200]) unless test_send?
      CampaignEvent.create!(
        company_id: @company.id, campaign_id: @campaign.id, campaign_enrollment_id: @enrollment.id,
        event_type: 'failed', occurred_at: Time.current, payload: { reason: reason.to_s[0, 200] }
      ) unless test_send?
      false
    end

    def mark_unsubscribed
      @last_skip_reason = 'recipient_unsubscribed'
      @enrollment.update!(status: 'unsubscribed', unsubscribed_at: Time.current) unless test_send?
      false
    end

    def mark_completed
      return true if test_send?
      @enrollment.update!(status: 'completed', last_sent_at: Time.current) unless @enrollment.status == 'completed'
      true
    end
  end
end
