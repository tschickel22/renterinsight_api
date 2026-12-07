class AgreementSigner < ApplicationRecord
  # Confidential files: stored as references, served as expiring links (PrivateFiles).
  include PrivateFileColumns
  private_file_columns :signature_url, :initials_url

  belongs_to :agreement
  belongs_to :signable, polymorphic: true, optional: true
  # The employee who handed their screen over for an in-person signature.
  belongs_to :hosted_by, class_name: 'User', foreign_key: :hosted_by_user_id, optional: true

  has_many :agreement_audit_logs, dependent: :nullify

  # Answers a buyer saved part-way through a credit application (finish later).
  # Encrypted, only ever returned to this signer after the phone code, and
  # cleared the moment they sign.
  encrypts :draft_values

  def draft_answers
    draft_values.present? ? JSON.parse(draft_values) : {}
  rescue JSON::ParserError
    {}
  end

  def save_draft!(values)
    update!(draft_values: draft_answers.merge(values.to_h.stringify_keys).to_json)
  end
  has_many :agreement_reminders, dependent: :destroy

  # Validations
  validates :name, presence: true
  # A buyer with no email signs on paper; everyone else needs one.
  validates :email, presence: true, unless: -> { signable_type == 'Contact' }
  validates :email, format: { with: URI::MailTo::EMAIL_REGEXP }, allow_blank: true
  validates :role, presence: true, inclusion: { in: %w[signer counter_signer preparer cc] }
  validates :status, presence: true, inclusion: { in: %w[pending viewed signed declined] }
  validates :access_token, presence: true, uniqueness: true

  # Role constants
  ROLE_SIGNER = 'signer'
  ROLE_COUNTER_SIGNER = 'counter_signer'
  ROLE_PREPARER = 'preparer'
  ROLE_CC = 'cc'

  # Status constants
  STATUS_PENDING = 'pending'
  STATUS_VIEWED = 'viewed'
  STATUS_SIGNED = 'signed'
  STATUS_DECLINED = 'declined'

  # Callbacks
  before_validation :generate_access_token, on: :create

  # Scopes
  scope :required_signers, -> { where(role: [ROLE_SIGNER, ROLE_COUNTER_SIGNER]) }
  scope :pending, -> { where(status: [STATUS_PENDING, STATUS_VIEWED]) }
  scope :signed, -> { where(status: STATUS_SIGNED) }
  scope :cc_recipients, -> { where(role: ROLE_CC) }

  def view!(ip_address = nil, user_agent = nil)
    return if status == STATUS_SIGNED || status == STATUS_DECLINED

    update!(
      status: STATUS_VIEWED,
      viewed_at: Time.current,
      ip_address: ip_address,
      user_agent: user_agent
    )

    AgreementAuditLog.log!(
      agreement, AgreementAuditLog::ACTION_VIEWED,
      agreement_signer: self,
      ip_address: ip_address,
      user_agent: user_agent,
      performed_by: self
    )

    agreement.mark_viewed!(self)
  end

  def sign!(params = {})
    return false if status == STATUS_SIGNED || status == STATUS_DECLINED

    # Signed at the desk on the dealer's own screen: Sign Now opened a short window
    # on this signer and recorded who handed it over. The public signing endpoint has
    # no session, so the window is what says this was in person, not the browser.
    in_person = in_person_until.present? && in_person_until.future?

    sig_data = {
      signature_url: params[:signature_url],
      signature_method: params[:signature_method],
      initials_url: params[:initials_url],
      initials_method: params[:initials_method],
      typed_signature: params[:typed_signature],
      typed_initials: params[:typed_initials],
      signature_font: params[:signature_font],
      ip_address: params[:ip_address],
      user_agent: params[:user_agent],
      signed_at: Time.current,
      status: STATUS_SIGNED,
      signature_hash: generate_signature_hash(params)
    }
    sig_data[:signed_in_person] = true if in_person
    # Spent, either way: a later signature on this signer is not this handoff.
    sig_data[:in_person_until] = nil if in_person_until.present?

    update!(sig_data)

    AgreementAuditLog.log!(
      agreement, AgreementAuditLog::ACTION_SIGNED,
      agreement_signer: self,
      ip_address: params[:ip_address],
      user_agent: params[:user_agent],
      performed_by: self,
      metadata: { method: params[:signature_method], in_person: in_person,
                  hosted_by: (in_person ? hosted_by&.name : nil) }.compact.deep_stringify_keys
    )

    agreement.fire_agreement_webhook('agreement.signed', signer: self)

    # Check if all required signers have signed
    if agreement.all_signed?
      agreement.complete!
    else
      agreement.mark_partially_signed!
    end

    true
  end

  def decline!(reason = nil, ip_address = nil, user_agent = nil)
    return false if status == STATUS_SIGNED

    update!(
      status: STATUS_DECLINED,
      declined_at: Time.current,
      decline_reason: reason,
      ip_address: ip_address,
      user_agent: user_agent
    )

    AgreementAuditLog.log!(
      agreement, AgreementAuditLog::ACTION_DECLINED,
      agreement_signer: self,
      ip_address: ip_address,
      user_agent: user_agent,
      performed_by: self,
      metadata: { reason: reason }
    )

    agreement.decline!(self)
    true
  end

  def signing_url
    "/sign/#{access_token}"
  end

  # The invite and reminder jobs report each signer's send here. failures is
  # { 'email' => 'reason', ... } for every channel that did not go out. A failure
  # stays on the signer (and in the audit log) until a later send gets through on
  # every channel it tried.
  def record_delivery!(failures, kind:)
    if failures.empty?
      update_columns(delivery_error: nil, delivery_error_at: nil) if delivery_error.present?
      return
    end

    message = failures.map { |channel, reason| "#{channel == 'sms' ? 'Text' : channel.capitalize}: #{reason}" }.join(' | ')
    update_columns(delivery_error: message, delivery_error_at: Time.current)
    AgreementAuditLog.log!(
      agreement, AgreementAuditLog::ACTION_DELIVERY_FAILED,
      agreement_signer: self,
      metadata: { kind: kind, failures: failures }.deep_stringify_keys
    )
  end

  # Moving the invite to a new address or number retires the old link, since it
  # went to wherever the old one points. Only an unsigned signer can be changed.
  def rotate_access_token!
    update!(access_token: SecureRandom.urlsafe_base64(32))
  end

  # The screen is being handed to this person now. The window is short so that a
  # handoff nobody completed cannot label a signature made days later from home.
  IN_PERSON_WINDOW = 30.minutes

  def start_in_person!(user)
    update!(in_person_until: IN_PERSON_WINDOW.from_now, hosted_by: user)
  end

  def requires_signature?
    [ROLE_SIGNER, ROLE_COUNTER_SIGNER, ROLE_PREPARER].include?(role)
  end

  def is_cc?
    role == ROLE_CC
  end

  private

  def generate_access_token
    self.access_token ||= SecureRandom.urlsafe_base64(32)
  end

  def generate_signature_hash(params)
    data = "#{id}|#{params[:signature_url]}|#{params[:ip_address]}|#{Time.current.to_i}"
    Digest::SHA256.hexdigest(data)
  end
end
