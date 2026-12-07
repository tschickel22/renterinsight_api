require 'ostruct'

class Campaign < ApplicationRecord
  STATUSES = %w[draft scheduled running paused completed archived].freeze
  TYPES = %w[blast drip triggered recurring_digest].freeze
  AUDIENCE_MODES = %w[static dynamic].freeze
  # 'Owner' resolves per-recipient at send time — the sender for each
  # enrollment is that recipient's owner (Lead#owner / Contact#owner /
  # Account#owner). Lets a rep author a campaign that other reps can
  # subscribe their own leads/contacts to and the from-address stays
  # authentic. Owner-mode campaigns leave from_identity_id NULL.
  IDENTITY_TYPES = %w[User Location Company Owner].freeze
  CHANNELS = %w[email sms].freeze

  belongs_to :company
  belongs_to :location, optional: true
  belongs_to :created_by, class_name: 'User', foreign_key: :created_by_user_id
  belongs_to :from_identity, polymorphic: true, optional: true
  belongs_to :seeded_from_template, class_name: 'CampaignTemplate', optional: true
  belongs_to :generated_from_ai_generation, class_name: 'CampaignAiGeneration', optional: true

  has_many :campaign_steps, -> { order(:position) }, dependent: :destroy
  has_one :campaign_audience, dependent: :destroy
  has_many :campaign_enrollments, dependent: :destroy
  has_many :campaign_sends, dependent: :destroy
  has_many :campaign_events, dependent: :destroy

  # Landing pages this campaign drives traffic to.
  #
  # nullify, not destroy: a landing page outlives the campaign that created it.
  # Deleting a finished campaign must not take down a page that is still live
  # and still collecting leads, and the visits recorded against it stay
  # meaningful either way.
  has_many :landing_pages,
           -> { where(page_kind: 'landing').where(is_deleted: [false, nil]) },
           class_name: 'WebsitePage',
           dependent: :nullify

  validates :name, :status, :campaign_type, :from_identity_type, :channel, presence: true
  validates :status, inclusion: { in: STATUSES }
  validates :campaign_type, inclusion: { in: TYPES }
  validates :audience_mode, inclusion: { in: AUDIENCE_MODES }
  validates :from_identity_type, inclusion: { in: IDENTITY_TYPES }
  validates :channel, inclusion: { in: CHANNELS }
  validates :throttle_per_day, numericality: { greater_than: 0 }
  # Owner mode has no fixed identity id — the sender is resolved per
  # recipient at send time. Every other identity type requires an id.
  validates :from_identity_id, presence: true, unless: :owner_identity?

  def owner_identity?
    from_identity_type == 'Owner'
  end

  scope :active, -> { where(is_deleted: [false, nil]) }
  scope :running, -> { active.where(status: 'running') }
  scope :for_company, ->(cid) { where(company_id: cid) }
  scope :email_channel, -> { where(channel: 'email') }
  scope :sms_channel, -> { where(channel: 'sms') }

  before_validation :enforce_sms_identity_constraints

  def email_channel? = channel == 'email'
  def sms_channel?   = channel == 'sms'

  # True when this campaign is meant to cycle on a cron cadence (weekly
  # newsletter, monthly digest, etc.) instead of finalizing after one pass.
  # CampaignSchedulerJob keys off this to reset the campaign back to
  # 'scheduled' at each cycle boundary rather than marking it 'completed'.
  def recurring?
    campaign_type == 'recurring_digest' && recurrence_cron.present?
  end

  # Next fire time for the cron expression. Uses Fugit (already in the
  # bundle via sidekiq-cron) so we parse the same 5-field format everyone
  # writes. Returns nil for a blank/invalid expression so callers can
  # decide whether to treat that as "finalize" or "leave running".
  #
  # Evaluated in the company's configured time zone so "9:00 AM MON" means
  # 9 AM in the dealer's local time, not UTC. Falls back to Eastern via
  # Company#time_zone if operational_settings.timezone is unset. Returned
  # value is normalized back to UTC for DB storage.
  def next_recurrence_at(from = Time.current)
    return nil if recurrence_cron.blank?
    parsed = ::Fugit.parse(recurrence_cron.to_s)
    return nil if parsed.nil?
    tz = company&.time_zone.presence || 'America/New_York'
    Time.use_zone(tz) do
      parsed.next_time(from.in_time_zone(tz))&.to_utc_time
    end
  rescue StandardError => e
    Rails.logger.warn "[Campaign##{id}] recurrence_cron parse failed: #{e.class}: #{e.message}"
    nil
  end

  # The figures behind the campaign Overview tab, kept in stats_cache.
  #
  # Rates are per EMAIL, so open and click counts are divided by emails sent,
  # not by every message (texts cannot be opened or clicked). The people_*
  # figures count recipients, matching the Recipients tab, which a multi-step
  # campaign's email counts never can.
  def compute_stats
    sends = campaign_sends.real
    emails = sends.joins(:campaign_step).where(campaign_steps: { channel: 'email' })
    enrollments = campaign_enrollments.real
    {
      'total_sent'     => sends.where.not(sent_at: nil).count,
      'emails_sent'    => emails.where.not(campaign_sends: { sent_at: nil }).count,
      'delivered'      => sends.delivered.count,
      'opened'         => sends.where.not(opened_at: nil).count,
      'clicked'        => sends.where.not(clicked_at: nil).count,
      'replied'        => sends.where.not(replied_at: nil).count,
      'bounced'        => sends.where.not(bounced_at: nil).count,
      'recipients'     => sends.distinct.count(:campaign_enrollment_id),
      'people_opened'  => sends.where.not(opened_at: nil).distinct.count(:campaign_enrollment_id),
      'people_clicked' => sends.where.not(clicked_at: nil).distinct.count(:campaign_enrollment_id),
      'unsubscribed'   => enrollments.where(status: 'unsubscribed').count,
      # Count by goal_met_at, not status: 'track' goals record a conversion while the
      # enrollment stays active, so status alone would undercount them.
      'goals_met'      => enrollments.where.not(goal_met_at: nil).count,
      'failed'         => enrollments.where(status: 'failed').count,
      'updated_at'     => Time.current.iso8601
    }
  end

  # The rollup job refreshes every 15 minutes; a page view refreshes a copy
  # older than a minute, so the Overview tab matches the live Recipients tab.
  def refresh_stats!(max_age: 1.minute)
    updated = stats_cache.is_a?(Hash) && stats_cache['updated_at'].present? && Time.zone.parse(stats_cache['updated_at'])
    return stats_cache if updated && updated > max_age.ago

    update_column(:stats_cache, compute_stats)
    stats_cache
  end

  def mixed_channel?
    step_channels = campaign_steps.pluck(:channel).compact.uniq
    step_channels.length > 1
  end

  # Channels the active steps send on. A mixed campaign keeps channel 'email'
  # and carries its texts as SMS steps, so the campaign channel alone does not
  # say whether it texts anyone.
  def active_step_channels
    chans = campaign_steps.active.pluck(:channel).compact.uniq
    chans.presence || [channel]
  end

  def sends_sms?   = active_step_channels.include?('sms')

  # How the audience decides who can be reached: 'mixed' when the steps both
  # email and text, so a person with only a phone (or only an email) still
  # gets the steps they can receive.
  def audience_channel
    chans = active_step_channels
    chans.include?('email') && chans.include?('sms') ? 'mixed' : channel
  end

  # Dated steps that cannot send as written: a date already past, or one
  # earlier than a dated step before it (steps run in order, so it would be
  # reached late and skipped).
  def step_date_problems(now = Time.current)
    problems = []
    previous = nil
    # Numbered by order, as the Steps tab shows them; position can start at 0.
    campaign_steps.active.ordered.each.with_index(1) do |s, number|
      next unless s.dated?

      problems << "Step #{number} is set to send #{s.send_at_label}, which has passed." if s.send_at < now
      if previous && s.send_at < previous[:step].send_at
        problems << "Step #{number} is dated before step #{previous[:number]}, so it would be reached after its date."
      end
      previous = { step: s, number: number }
    end
    problems
  end
  def sends_email? = active_step_channels.include?('email')

  def can_start?
    return false unless status == 'draft'
    return false if campaign_steps.active.empty?
    return false if campaign_audience.nil?
    return false if step_date_problems.any?

    step_channels = campaign_steps.active.pluck(:channel).compact.uniq
    if step_channels.include?('email') || (step_channels.empty? && email_channel?)
      # Owner mode defers resolution to send time (per-recipient), so we
      # can't preflight a single connection here. Allow start; the sender
      # gates each individual send instead. A waterfall campaign always has a
      # sender: the location, company or platform settings.
      return false unless owner_identity? || email_waterfall? || !resolve_email_connection_for_step.nil?
    end
    if step_channels.include?('sms') || (step_channels.empty? && sms_channel?)
      return false if resolve_sms_sender_for_step.nil?
    end
    true
  end

  # Email connection resolution — NEVER falls back to platform.
  # All lookups MUST be scoped to self.company_id to prevent cross-tenant leaks.
  # The one exception is a platform admin sending as themselves; see #identity_user.
  def resolve_email_connection
    return nil if sms_channel?
    case from_identity_type
    when 'User'
      identity_user_mailbox
    when 'Location'
      LocationEmailConnection.where(company_id: company_id, location_id: from_identity_id, is_active: true).first
    when 'Company'
      CompanyEmailConnection.where(company_id: company_id, is_active: true).first
    end
  end

  # SMS sender resolution — NEVER falls back to master account.
  # Prefers location-specific number when campaign has location_id and a
  # matching TwilioAccount exists; otherwise company-wide; else falls back to
  # the CommunicationSettings waterfall (Location → Company → Platform) for
  # companies whose Twilio is configured via settings rather than a
  # TwilioAccount row. Returns nil if no usable sender is configured anywhere.
  def resolve_sms_sender
    return nil unless sms_channel?

    if location_id.present?
      loc_match = TwilioAccount.sending.where(company_id: company_id, location_id: location_id).order(:id).first
      return loc_match if loc_match
    end

    twilio_acct = TwilioAccount.sending.where(company_id: company_id, location_id: nil).order(:id).first
    return twilio_acct if twilio_acct

    sms_cfg = CommunicationSettingsService.for_company(Company.find(company_id)).sms_config
    if sms_cfg[:enabled] && sms_cfg[:from_number].present?
      OpenStruct.new(phone_number: sms_cfg[:from_number])
    end
  end

  # Step-level email resolver — bypasses campaign-channel guard for mixed-channel
  # drips. Used by CampaignSender#deliver_email when sending an individual step
  # whose channel may differ from the campaign's primary channel.
  # Queries the same company-scoped OAuth connection tables as resolve_email_connection.
  # NEVER falls back to platform-level senders — the caller (CampaignSender)
  # gates on a nil return so campaigns can't leak through platform SES.
  #
  # `recipient` is required for Owner-mode campaigns: the sender resolves to
  # THIS recipient's owner (Lead#owner / Contact#owner / Account#owner) so a
  # shared campaign can send from each recipient's real rep. When Owner mode
  # is set but the recipient has no owner or the owner has no verified email
  # connection, returns nil — the caller marks the send as failed and moves
  # on rather than silently downgrading to a company-scoped or platform sender.
  def resolve_email_connection_for_step(recipient: nil)
    mailbox = resolve_mailbox_connection_for_step(recipient: recipient)
    identity = resolve_ses_sending_identity(mailbox, recipient: recipient)
    return identity if identity

    return nil if google_mailbox?(mailbox)

    mailbox
  end

  # Campaign email never leaves through a connected Google account.
  #
  # Google's Gmail API policy does not permit bulk or marketing mail, and the
  # grant we hold is gmail.send, for the one to one correspondence a rep has
  # with their own contacts. Campaign traffic is neither, so it routes through
  # SES on the tenant's verified sending domain or it does not go.
  #
  # Scope, deliberately narrow:
  #   - One to one email from the CRM is untouched. That is what the Gmail
  #     grant is for and it keeps working exactly as before.
  #   - Microsoft carries no equivalent restriction, so an Outlook mailbox on
  #     the dealer's own domain keeps sending campaigns under the usual
  #     per-mailbox throttle while they get a sending domain verified.
  #   - A verified sending domain already wins above this line, so a dealer on
  #     Google Workspace who has verified their domain is unaffected: the send
  #     goes out as their own address over SES.
  #
  # Returning nil here rather than raising lets every existing caller do what it
  # already does with an unusable sender: SenderHealth pauses the campaign once
  # with a reason, instead of failing recipients one at a time.
  def google_mailbox?(connection)
    return false unless connection.respond_to?(:provider)

    connection.provider.to_s == 'oauth_gmail'
  end

  # The OAuth / SMTP mailbox for this campaign's identity. Unchanged behaviour; kept as its
  # own method so the SES branch above can consult it without duplicating the rules.
  def resolve_mailbox_connection_for_step(recipient: nil)
    case from_identity_type
    when 'User'
      identity_user_mailbox
    when 'Location'
      LocationEmailConnection.where(company_id: company_id, location_id: from_identity_id, is_active: true).first
    when 'Company'
      CompanyEmailConnection.where(company_id: company_id, is_active: true).first
    when 'Owner'
      resolve_owner_email_connection(recipient)
    end
  end

  # When the sender's own address is on a domain this company has verified with SES, send
  # through that domain instead of through their mailbox. The visible From address does not
  # change: the rep still appears as the sender, but delivery carries the tenant's DKIM and
  # no longer risks their real business mailbox.
  #
  # This also lets a rep with no connected mailbox send at all, since the address can come
  # from the identity record rather than from an OAuth connection.
  #
  # Returns nil unless a verified domain covers the address, in which case the caller falls
  # through to the mailbox exactly as before.
  def resolve_ses_sending_identity(mailbox = nil, recipient: nil)
    address = mailbox&.email_address.presence || identity_email_address(recipient)
    return nil if address.blank?

    domain = verified_sending_domain_for(address)
    return nil if domain.nil?

    Ses::SendingIdentity.new(
      company_domain: domain,
      email_address: address,
      display_name: mailbox.try(:display_name).presence || try(:from_display_name),
      user_id: identity_user_id(mailbox, recipient)
    )
  end

  # Who the send is attributed to once it leaves through the domain rather than through a
  # mailbox. Replies are routed back to this person, so an Owner-mode campaign has to
  # resolve the recipient's own owner here rather than a single campaign-wide sender.
  def identity_user_id(mailbox, recipient)
    mailbox.try(:user_id).presence ||
      case from_identity_type
      when 'User'  then from_identity_id
      when 'Owner' then owner_user_for(recipient)&.id
      end
  end

  # The address this campaign's identity would send as, independent of any OAuth mailbox.
  def identity_email_address(recipient = nil)
    case from_identity_type
    when 'User'     then identity_user&.email
    when 'Location' then Location.where(company_id: company_id).find_by(id: from_identity_id)&.email
    when 'Company'  then Company.find_by(id: company_id)&.email
    when 'Owner'    then owner_user_for(recipient)&.email
    end
  end

  # The name recipients see beside the From address.
  #
  # The campaign's own Display name wins whenever it is set; that is what the field
  # promises. Otherwise it is whoever the campaign sends as: the person, the location
  # or the dealership. It used to come from the email settings instead, so every
  # campaign sent through a verified domain showed the settings name ("DealerTide" for
  # Easy Homesource, 2026-12-03) and the Display name did nothing.
  def sender_display_name(recipient: nil, connection: nil)
    chosen = from_display_name.to_s.strip
    return chosen if chosen.present?

    mailbox_name = connection.try(:display_name).to_s.strip
    if mailbox_name.present? && !mailbox_name.casecmp?(connection.try(:email_address).to_s)
      return mailbox_name
    end

    identity_name =
      case from_identity_type
      when 'User'     then person_name(identity_user)
      when 'Owner'    then person_name(owner_user_for(recipient))
      when 'Location' then Location.where(company_id: company_id).find_by(id: from_identity_id)&.name
      end
    identity_name.presence || company&.name
  end

  # The user a User-identity campaign sends as.
  #
  # Normally a member of this campaign's company. A platform admin is the one
  # exception: they work inside every tenant through the company switcher but
  # belong to their own home company, so a campaign they set up to send as
  # themselves resolved to nobody, and every recipient failed with "no valid
  # email connection" (campaign 26, September 2026). Only platform and super
  # admins get this. A tenant user from another company still resolves to nil,
  # and CampaignsController only lets an admin pick themselves, never another
  # admin.
  def identity_user
    return nil unless from_identity_type == 'User' && from_identity_id.present?

    User.where(company_id: company_id).find_by(id: from_identity_id) ||
      User.platform_admins.find_by(id: from_identity_id)
  end

  # The mailbox a User-identity campaign sends through: one connected in this
  # company, as always. A platform admin with none here falls back to their own
  # mailbox from any company.
  def identity_user_mailbox
    return nil unless from_identity_type == 'User' && from_identity_id.present?

    mailboxes = UserEmailConnection.where(user_id: from_identity_id, is_active: true)
    in_company = mailboxes.where(company_id: company_id).first
    return in_company if in_company
    return nil unless User.platform_admins.exists?(id: from_identity_id)

    mailboxes.order(:id).first
  end

  def person_name(user)
    return nil unless user

    "#{user.first_name} #{user.last_name}".strip.presence || user.try(:name)
  end

  # Look up the recipient's owner and their active email connection. Kept
  # in one place so both the send path and the "can this campaign start?"
  # preflight speak the same rule.
  def resolve_owner_email_connection(recipient)
    return nil unless recipient
    owner_id = recipient.try(:owner_id) || recipient.try(:owner)&.id
    return nil if owner_id.blank?
    UserEmailConnection.where(company_id: company_id, user_id: owner_id, is_active: true).first
  end

  # Stable identifier for the mailbox a send goes out through, e.g.
  # "UserEmailConnection:35". Send rate limits are counted against this rather
  # than against the campaign, because two campaigns pointed at one mailbox have
  # to share its budget. Owner-mode campaigns resolve a different mailbox per
  # recipient, which is why this takes the recipient rather than reading the
  # campaign's from_identity_* columns.
  def sending_connection_key(recipient: nil)
    return nil unless email_channel?
    self.class.connection_key_for(resolve_email_connection_for_step(recipient: recipient))
  end

  def self.connection_key_for(connection)
    return nil if connection.nil?
    # Ses::SendingIdentity names its own key so the budget is counted against the verified
    # domain rather than against the wrapper object's class.
    return connection.connection_key if connection.respond_to?(:connection_key)

    "#{connection.class.name}:#{connection.id}"
  end

  # Step-level SMS resolver — bypasses campaign-channel guard for mixed-channel
  # drips. Used by CampaignSender#deliver_sms when sending an individual step.
  # Always queries company-scoped TwilioAccount (SMS identity is always Company-level,
  # enforced by enforce_sms_identity_constraints). NEVER falls back to master account.
  def resolve_sms_sender_for_step
    if location_id.present?
      loc_match = TwilioAccount.sending.where(company_id: company_id, location_id: location_id).order(:id).first
      return loc_match if loc_match
    end

    twilio_acct = TwilioAccount.sending.where(company_id: company_id, location_id: nil).order(:id).first
    return twilio_acct if twilio_acct

    sms_cfg = CommunicationSettingsService.for_company(Company.find(company_id)).sms_config
    if sms_cfg[:enabled] && sms_cfg[:from_number].present?
      OpenStruct.new(phone_number: sms_cfg[:from_number])
    end
  end

  private

  def owner_user_for(recipient)
    return nil unless recipient

    owner_id = recipient.try(:owner_id) || recipient.try(:owner)&.id
    return nil if owner_id.blank?

    User.where(company_id: company_id).find_by(id: owner_id)
  end

  # An SES identity for example.com signs for its subdomains too, so an address at
  # mail.example.com is covered by a verified example.com. Matching only exact hostnames
  # would silently route those addresses back through the mailbox.
  def verified_sending_domain_for(address)
    host = address.to_s.split('@').last.to_s.downcase.strip
    return nil if host.blank?

    CompanyDomain.email_verified.where(company_id: company_id).find do |d|
      host == d.email_domain || host.end_with?(".#{d.email_domain}")
    end
  end

  # SMS campaigns must always send from the company itself —
  # User and Location identity types don't make sense (numbers belong to
  # companies, not people). If channel=sms, force from_identity to Company.
  def enforce_sms_identity_constraints
    return unless sms_channel?
    self.from_identity_type = 'Company'
    self.from_identity_id = company_id
  end
end
