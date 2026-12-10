class Agreement < ApplicationRecord
  # Confidential files: stored as references, served as expiring links (PrivateFiles).
  include PrivateFileColumns
  private_file_columns :document_url, :sealed_document_url
  private_file_lists :document_urls

  include ActivityTrackable

  belongs_to :company
  belongs_to :agreement_template, optional: true
  belongs_to :location, optional: true
  belongs_to :prepared_by, class_name: 'User', optional: true
  belongs_to :voided_by, class_name: 'User', optional: true
  belongs_to :parent_agreement, class_name: 'Agreement', optional: true
  belongs_to :contact, optional: true
  belongs_to :account, optional: true
  belongs_to :deal, optional: true
  # A credit application a lead started (website or Agreements page); moves to
  # the contact when the finished application converts the lead.
  belongs_to :lead, optional: true

  has_many :versions, class_name: 'Agreement', foreign_key: :parent_agreement_id, dependent: :nullify
  has_many :agreement_signers, dependent: :destroy
  has_many :agreement_attachments, dependent: :destroy
  has_many :agreement_audit_logs, dependent: :destroy
  has_many :agreement_reminders, dependent: :destroy

  # ── Sensitive agreements (credit applications) ──────────────────────────
  # A template marked sensitive makes its agreements sensitive. Signer answers
  # (SSN, birth date, income) then live only in sensitive_values, encrypted, and
  # only until the signed PDF exists: sealing stamps them and clears them, so the
  # PDF in the private bucket is the one copy. Signers never receive each other's
  # answers, and sharing is a password-locked PDF for a limited window.
  encrypts :sensitive_values
  SENSITIVE_SHARE_DAYS = 30

  # A rep can mark any agreement sensitive; one made from a sensitive template
  # always is, whatever the builder sends.
  before_validation { self.sensitive = true if agreement_template&.sensitive? }

  # A credit application: sensitive, or started from a website form (whose
  # dealer may have switched the template's sensitive flag off). Opening one
  # takes the credit_applications permission (CreditApplications::Access).
  def credit_application?
    sensitive? || metadata.to_h['credit_application'] == true
  end

  # The same test as credit_application?, for lists (the Applications filter).
  scope :credit_applications, -> { where("agreements.sensitive = TRUE OR agreements.metadata->>'credit_application' = 'true'") }
  scope :not_credit_applications, lambda {
    where("COALESCE(agreements.sensitive, FALSE) = FALSE AND COALESCE(agreements.metadata->>'credit_application', '') <> 'true'")
  }

  # Started from a website: the signer proves the phone with a texted code
  # before the signing page shows or takes anything (CreditApplications::PhoneCheck).
  def phone_check_required?
    metadata.to_h['verify_phone'] == true
  end

  def sensitive_answers
    sensitive_values.present? ? JSON.parse(sensitive_values) : {}
  rescue JSON::ParserError
    {}
  end

  def add_sensitive_answers!(values)
    update!(sensitive_values: sensitive_answers.merge(values.to_h.stringify_keys).to_json)
  end

  # Sharing is open for SENSITIVE_SHARE_DAYS after completion; a company or
  # platform admin can open it again for the same length (renew_sharing!).
  def share_open_until
    return nil unless sensitive?

    share_until || completed_at&.+(SENSITIVE_SHARE_DAYS.days)
  end

  def share_window_open?
    !sensitive? || (share_open_until.present? && share_open_until.future?)
  end

  def renew_sharing!
    update!(share_until: SENSITIVE_SHARE_DAYS.days.from_now)
  end

  # Validations
  validates :title, presence: true
  validate :linked_records_in_company

  # Metadata the server writes (the Deal Sheet, and which save of the draft this is);
  # clients never set it.
  SERVER_METADATA_KEYS = %w[deal_sheet packet buyer_change_order deal_sheet_unlocked deal_sheet_not_applied
                            edit_version last_edited_by].freeze

  # How many times the builder has saved this draft. A window that saves with an older
  # number is holding a stale copy: it would put back what someone else changed.
  def edit_version
    metadata.to_h['edit_version'].to_i
  end
  validates :agreement_number, uniqueness: { scope: :company_id }, allow_nil: true
  before_validation :generate_agreement_number, on: :create
  before_validation :normalize_content_type
  validates :status, presence: true, inclusion: {
    in: %w[draft sent viewed partially_signed completed expired voided declined]
  }
  validates :delivery_method, inclusion: { in: %w[email sms both] }, allow_nil: true
  validates :signing_order, inclusion: { in: %w[parallel sequential counter_sign] }, allow_nil: true

  # Scopes
  scope :active, -> { where(is_deleted: [false, nil]) }
  scope :by_status, ->(status) { where(status: status) if status.present? }
  scope :by_category, ->(category) { where(category: category) if category.present? }
  scope :for_current_location, -> {
    Current.location_filtered? ? where(location_id: Current.location_id) : all
  }
  scope :for_entity, ->(type, id) {
    case type.to_s.capitalize
    when 'Contact' then where(contact_id: id)
    when 'Account'
      # Rollup: include agreements directly on the account OR on any of the account's contacts
      contact_ids = Contact.where(account_id: id, is_deleted: [false, nil]).select(:id)
      where(account_id: id).or(where(contact_id: contact_ids))
    when 'Deal' then where(deal_id: id)
    when 'Lead' then where(lead_id: id)
    else none
    end
  }
  scope :for_contact, ->(id) { where(contact_id: id) }
  scope :for_account, ->(id) { where(account_id: id) }
  scope :for_deal, ->(id) { where(deal_id: id) }
  scope :expiring_soon, ->(days = 7) {
    where(status: %w[sent viewed partially_signed])
      .where('expires_at IS NOT NULL AND expires_at <= ?', days.days.from_now)
  }
  scope :expired_unprocessed, -> {
    where(status: %w[sent viewed partially_signed])
      .where('expires_at IS NOT NULL AND expires_at < ?', Time.current)
  }

  # Status constants
  STATUS_DRAFT = 'draft'
  STATUS_SENT = 'sent'
  STATUS_VIEWED = 'viewed'
  STATUS_PARTIALLY_SIGNED = 'partially_signed'
  STATUS_COMPLETED = 'completed'
  STATUS_EXPIRED = 'expired'
  STATUS_VOIDED = 'voided'
  STATUS_DECLINED = 'declined'

  # Out for signature: someone still has to sign.
  ACTIVE_STATUSES = [STATUS_SENT, STATUS_VIEWED, STATUS_PARTIALLY_SIGNED].freeze

  # Callbacks
  after_save :trigger_webhooks, if: -> { previously_new_record? || saved_change_to_status? }
  after_create :log_creation

  # === Status Transitions ===

  def send_to_signers!(user = nil)
    return false unless status == STATUS_DRAFT
    return false if agreement_signers.where(role: [AgreementSigner::ROLE_SIGNER, AgreementSigner::ROLE_COUNTER_SIGNER]).empty?

    # Clear any stale sealed document from previous signing rounds
    update!(status: STATUS_SENT, sent_at: Time.current, sealed_document_url: nil)
    AgreementAuditLog.log!(self, AgreementAuditLog::ACTION_SENT, performed_by: user)
    true
  end

  # Signed at the desk on the dealer's own screen. The same transition as sending,
  # without the invitation: nothing is emailed or texted, and an agreement already
  # out for signature simply carries on from where it is.
  def start_in_person!(user = nil)
    return true if ACTIVE_STATUSES.include?(status)
    return false unless status == STATUS_DRAFT
    return false if agreement_signers.required_signers.empty?

    update!(status: STATUS_SENT, sent_at: Time.current, sealed_document_url: nil,
            metadata: metadata.to_h.merge(IN_PERSON_ONLY_KEY => true).deep_stringify_keys)
    AgreementAuditLog.log!(self, AgreementAuditLog::ACTION_IN_PERSON_STARTED, performed_by: user)
    true
  end

  # Out for signature only at the dealer's desk: Sign in person took it out of
  # draft and no signer has been sent a link. Its status reads "sent", so the
  # app labels it "Signing in person" instead, and automatic reminders leave it
  # alone: a reminder would ask the buyer to sign something they were never sent
  # (prod agreement 109, 2026-12-10). Staff sending a signer a link (Remind, or
  # a corrected address) makes it an ordinary sent agreement.
  IN_PERSON_ONLY_KEY = 'in_person_only'

  def in_person_only?
    metadata.to_h[IN_PERSON_ONLY_KEY] == true
  end

  def link_sent!
    return unless in_person_only?

    update_columns(metadata: metadata.to_h.except(IN_PERSON_ONLY_KEY).deep_stringify_keys)
  end

  def mark_viewed!(signer = nil)
    if status == STATUS_SENT
      update!(status: STATUS_VIEWED)
    end
  end

  def mark_partially_signed!
    if %w[sent viewed].include?(status)
      update!(status: STATUS_PARTIALLY_SIGNED)
    end
  end

  def complete!
    return false unless all_signed?

    update!(status: STATUS_COMPLETED, completed_at: Time.current)
    AgreementAuditLog.log!(self, AgreementAuditLog::ACTION_COMPLETED)
    deal_sheet_completed
    convert_lead_when_finished

    # Seal the signed PDF: async in production/staging, sync in dev/test
    if Rails.env.production? || Rails.env.staging?
      SealAgreementJob.perform_later(id)
    else
      SealAgreementJob.perform_now(id)
    end
    true
  end

  # A lead who finishes a credit application becomes a customer (Tom,
  # 2026-12-08). In a job: the buyer's signature must not wait on it or fail
  # with it.
  def convert_lead_when_finished
    return unless lead_id && credit_application?

    if Rails.env.production? || Rails.env.staging?
      CreditApplicationConvertLeadJob.perform_later(id)
    else
      CreditApplicationConvertLeadJob.perform_now(id)
    end
  rescue StandardError => e
    Rails.logger.error("[Agreement #{id}] lead conversion not started: #{e.class}: #{e.message}")
  end

  def void!(user, reason = nil)
    return false unless can_void?

    update!(
      status: STATUS_VOIDED,
      voided_at: Time.current,
      voided_by: user,
      void_reason: reason
    )
    AgreementAuditLog.log!(self, AgreementAuditLog::ACTION_VOIDED, performed_by: user, metadata: { reason: reason })
    true
  end

  # Signed: the Deal Sheet version it was made from locks, or a change order
  # becomes the LIVE version (Agreements::DealSheetLock). A failure here must
  # not fail the buyer's signature, so it is logged and reported instead.
  def deal_sheet_completed
    return unless deal_id

    Agreements::DealSheetLock.completed(self)
  rescue StandardError => e
    Rails.logger.error("[Agreement #{id}] Deal Sheet lock failed: #{e.class}: #{e.message}")
    Sentry.capture_exception(e) if defined?(Sentry)
    # The buyers signed and the deal did not change: someone has to see that.
    update_columns(metadata: metadata.to_h.merge(
      'deal_sheet_not_applied' => { 'at' => Time.current.iso8601, 'reason' => "Signed, but the Deal Sheet was not changed: #{e.message}." }
    ))
    nil
  end

  def expire!
    return false unless %w[sent viewed partially_signed].include?(status)

    update!(status: STATUS_EXPIRED)
    AgreementAuditLog.log!(self, AgreementAuditLog::ACTION_EXPIRED)
    true
  end

  def decline!(signer)
    update!(status: STATUS_DECLINED, declined_at: Time.current)
    AgreementAuditLog.log!(self, AgreementAuditLog::ACTION_DECLINED, agreement_signer: signer)
  end

  # === Query Methods ===

  def can_void?
    %w[draft sent viewed partially_signed].include?(status)
  end

  def can_edit?
    status == STATUS_DRAFT
  end

  def can_send?
    status == STATUS_DRAFT &&
      agreement_signers.where(role: [AgreementSigner::ROLE_SIGNER, AgreementSigner::ROLE_COUNTER_SIGNER]).any? &&
      signers_without_email.empty? &&
      !has_unsigned_preparer_fields?
  end

  # Handing the buyer the screen at the desk. Unlike can_send?, an address is not
  # needed: this is how a walk-in with no email signs electronically instead of on
  # paper. The preparer's own fields still have to be signed first.
  def can_sign_in_person?
    (status == STATUS_DRAFT || ACTIVE_STATUSES.include?(status)) &&
      pending_signers.any? &&
      !has_unsigned_preparer_fields?
  end

  # A buyer with no email signs on paper, or in person: the signed copy is uploaded
  # instead of sent.
  def signers_without_email
    agreement_signers.where(email: '').pluck(:name)
  end

  def has_unsigned_preparer_fields?
    placements = (merge_field_placements || field_placements || []).map(&:stringify_keys)
    preparer_sig_fields = placements.select do |p|
      p['isCustomField'] == true &&
        !p['isSignerField'] &&
        %w[signature initials].include?((p['fieldType'] || p['field_type']).to_s.downcase)
    end
    return false if preparer_sig_fields.empty?

    values = (custom_field_values || {}).stringify_keys
    preparer_sig_fields.any? do |p|
      key = p['fieldKey'] || p['field_key']
      stripped_key = key&.sub(/^custom\./, '')
      val = values[key] || values[stripped_key]
      val.blank? || !val.to_s.start_with?('data:image/')
    end
  end

  def all_signed?
    required_signers = agreement_signers.where(role: [AgreementSigner::ROLE_SIGNER, AgreementSigner::ROLE_COUNTER_SIGNER])
    required_signers.any? && required_signers.all? { |s| s.status == AgreementSigner::STATUS_SIGNED }
  end

  def pending_signers
    agreement_signers.where(role: [AgreementSigner::ROLE_SIGNER, AgreementSigner::ROLE_COUNTER_SIGNER])
                     .where.not(status: AgreementSigner::STATUS_SIGNED)
  end

  def signing_progress
    required = agreement_signers.where(role: [AgreementSigner::ROLE_SIGNER, AgreementSigner::ROLE_COUNTER_SIGNER])
    return { total: 0, signed: 0, percentage: 0 } if required.empty?

    signed = required.where(status: AgreementSigner::STATUS_SIGNED).count
    { total: required.count, signed: signed, percentage: ((signed.to_f / required.count) * 100).round }
  end

  def expired?
    expires_at.present? && expires_at < Time.current && %w[sent viewed partially_signed].include?(status)
  end

  def duplicate!(user = nil)
    new_agreement = dup
    new_agreement.agreement_number = nil # Will be auto-generated
    new_agreement.status = STATUS_DRAFT
    new_agreement.version = (parent_agreement || self).versions.maximum(:version).to_i + 1
    new_agreement.parent_agreement = parent_agreement || self
    new_agreement.prepared_by = user
    new_agreement.sent_at = nil
    new_agreement.completed_at = nil
    new_agreement.voided_at = nil
    new_agreement.declined_at = nil
    new_agreement.sealed_document_url = nil
    new_agreement.last_reminder_sent_at = nil
    new_agreement.expires_at = 30.days.from_now if expires_at.present?
    new_agreement.save!

    # Copy signers (without signatures)
    agreement_signers.each do |signer|
      new_signer = signer.dup
      new_signer.agreement = new_agreement
      new_signer.status = AgreementSigner::STATUS_PENDING
      new_signer.access_token = nil # Will be auto-generated
      new_signer.signed_at = nil
      new_signer.viewed_at = nil
      new_signer.declined_at = nil
      new_signer.signature_url = nil
      new_signer.initials_url = nil
      new_signer.typed_signature = nil
      new_signer.typed_initials = nil
      new_signer.ip_address = nil
      new_signer.user_agent = nil
      new_signer.signature_hash = nil
      new_signer.save!
    end

    AgreementAuditLog.log!(new_agreement, AgreementAuditLog::ACTION_CREATED, performed_by: user, metadata: { source: 'duplicate', original_id: id })
    new_agreement
  end

  # Snapshots the deal's line items onto this agreement so they're preserved even if
  # the underlying deal changes later. Reads from the selected deal_desk_scenario's
  # line_items JSONB (falling back to deal_products for legacy deals). See
  # Agreements::DealLineItemsResolver for the priority order and shape.
  def snapshot_deal_equipment!
    return unless deal_id.present?

    deal = company.deals.find_by(id: deal_id)
    return unless deal

    snapshot = Agreements::DealLineItemsResolver.call(deal)

    update_column(:optional_equipment_snapshot, snapshot)
    snapshot
  end

  def merge_custom_field_values!(new_values)
    return if new_values.blank?

    existing = custom_field_values || {}
    merged = existing.merge(new_values.stringify_keys)
    update_column(:custom_field_values, merged)
    merged
  end

  # Copy field definitions from the linked template (if not already set)
  # The Deal Sheet version an agreement was made from (the LIVE one then), as
  # a fingerprint of its lines and contract total, so the agreement can say
  # when the LIVE sheet has moved on since. Repricing that changes nothing
  # does not count.
  def self.deal_sheet_stamp(build)
    return nil unless build

    lines = build.lines.map { |l| [l.kind, l.label, l.quantity.to_s, l.retail.to_s, l.tbd, l.no_charge] }
    { 'build_id' => build.id, 'version_number' => build.version_number, 'version_name' => build.version_name,
      'contract_total' => build.totals.to_h['contract_total'], 'digest' => Digest::SHA256.hexdigest([lines, build.totals.to_h['contract_total']].to_json)[0, 16] }
  end

  def stamp_deal_sheet!
    return unless deal

    stamp = self.class.deal_sheet_stamp(deal.home_build)
    self.metadata = metadata.to_h.merge('deal_sheet' => stamp) if stamp
  end

  # => { version_name, live, changed, live_version_name } or nil
  def deal_sheet_status
    stamp = metadata.to_h['deal_sheet']
    return nil unless stamp

    live = deal&.home_build
    current = self.class.deal_sheet_stamp(live)
    { version_name: stamp['version_name'], version_number: stamp['version_number'],
      live: live.present? && live.id == stamp['build_id'],
      changed: current.present? && (current['build_id'] != stamp['build_id'] || current['digest'] != stamp['digest']),
      live_version_name: live&.version_name,
      # Signed, but the sheet had moved, so it was not locked or applied.
      not_applied: metadata.to_h.dig('deal_sheet_not_applied', 'reason') }
  end

  def initialize_field_definitions_from_template!
    return unless agreement_template_id.present?
    return if custom_field_definitions.present?

    template = agreement_template
    return unless template&.custom_field_definitions.present?

    update_column(:custom_field_definitions, template.custom_field_definitions)
  end

  # ActivityTrackable overrides
  def activity_display_name
    title || agreement_number || 'Agreement'
  end

  def activity_module_name
    'finance'
  end

  def activity_account_id
    account_id || deal&.try(:account_id) || contact&.try(:account_id)
  end

  # Used by the status changes above and by AgreementSigner (agreement.signed)
  # and SendAgreementReminderJob (agreement.reminder_sent), which add the signer.
  def fire_agreement_webhook(event, signer: nil)
    payload = as_json(
      only: [:id, :title, :agreement_number, :status, :category, :sent_at, :completed_at, :expires_at],
      include: {
        agreement_signers: { only: [:id, :name, :email, :role, :status, :signed_at] }
      }
    )
    payload['signer'] = signer.as_json(only: [:id, :name, :email, :role, :status, :signed_at]) if signer

    WebhookService.fire(
      company_id: company_id,
      event: event,
      payload: payload,
      location_id: location_id
    )
  rescue => e
    Rails.logger.error("[Agreement] Webhook #{event} failed: #{e.message}")
  end

  private

  # An agreement is pdf_upload or rich_text; a template's words are upload
  # and editor, and copying those across made the builder open a PDF
  # agreement in the text editor, whose autosave then turned it into text.
  # upload means a PDF when there is one (the column defaults to it).
  def normalize_content_type
    return if content_type == 'pdf_upload'

    # rich_text with no text but a PDF is a PDF agreement the builder's
    # editor autosaved: it stays a PDF.
    pdf = read_attribute(:document_url).present? || Array(read_attribute(:document_urls)).any?
    self.content_type = if pdf && content.blank? then 'pdf_upload'
                        elsif %w[rich_text editor html].include?(content_type) || content.present? then 'rich_text'
                        elsif pdf then 'pdf_upload'
                        else agreement_template&.agreement_content_type || 'pdf_upload'
                        end
  end

  def generate_agreement_number
    return if agreement_number.present?

    year = Time.current.year
    prefix = "AGR-#{year}-"

    last_number = company.agreements
      .where("agreement_number LIKE ?", "#{prefix}%")
      .order(agreement_number: :desc)
      .limit(1)
      .pluck(:agreement_number)
      .first

    if last_number
      sequence = last_number.gsub(prefix, '').to_i + 1
    else
      sequence = 1
    end

    self.agreement_number = "#{prefix}#{sequence.to_s.rjust(5, '0')}"
  end

  # agreement.created when the record is first saved, then one event per
  # status it moves to. partially_signed has no event of its own: each signature
  # fires agreement.signed from AgreementSigner#sign!.
  def trigger_webhooks
    return unless company.present?

    fire_agreement_webhook('agreement.created') if previously_new_record?
    return unless saved_change_to_status?

    event = case status
    when STATUS_SENT then 'agreement.sent'
    when STATUS_VIEWED then 'agreement.viewed'
    when STATUS_COMPLETED then 'agreement.completed'
    when STATUS_VOIDED then 'agreement.voided'
    when STATUS_EXPIRED then 'agreement.expired'
    when STATUS_DECLINED then 'agreement.declined'
    end

    fire_agreement_webhook(event) if event
  end

  def log_creation
    AgreementAuditLog.log!(self, AgreementAuditLog::ACTION_CREATED, performed_by: prepared_by)
  end

  # The deal, contact, account and location an agreement names must be this
  # company's: an id from another company would show its names here and read
  # its Deal Sheet.
  def linked_records_in_company
    { deal: :deal_id, contact: :contact_id, account: :account_id, location: :location_id }.each do |assoc, column|
      next if self[column].blank? || !(new_record? || will_save_change_to_attribute?(column))

      record = public_send(assoc)
      errors.add(column, 'is not one of this company\'s records') unless record && record.company_id == company_id
    end
  end
end
