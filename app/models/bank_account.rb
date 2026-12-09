# frozen_string_literal: true

class BankAccount < ApplicationRecord
  # Associations
  belongs_to :company
  belongs_to :location, optional: true
  belongs_to :chart_of_account, optional: true

  has_many :bank_transactions, dependent: :destroy
  has_many :bank_reconciliations, dependent: :destroy
  has_many :bank_rules, dependent: :destroy
  
  # Constants
  ACCOUNT_PURPOSE_OPERATING = 'operating'
  ACCOUNT_PURPOSE_DEPOSIT = 'deposit'
  ACCOUNT_PURPOSE_SYNC_ONLY = 'sync_only'
  ACCOUNT_PURPOSES = [ACCOUNT_PURPOSE_OPERATING, ACCOUNT_PURPOSE_DEPOSIT, ACCOUNT_PURPOSE_SYNC_ONLY].freeze

  ACCOUNT_TYPES = %w[checking savings credit_card].freeze

  # Sync-only accounts (Stripe Financial Connections) skip the routing/account/location
  # requirements so a user can connect a bank feed without entering raw banking details.
  def requires_banking_details?
    account_purpose != ACCOUNT_PURPOSE_SYNC_ONLY && account_type != 'credit_card'
  end

  # Validations
  validates :company, presence: true
  validates :location, presence: true, if: :requires_banking_details?
  validates :account_type, presence: true, inclusion: { in: ACCOUNT_TYPES }
  validates :routing_number, presence: true, length: { is: 9 }, if: :requires_banking_details?
  validates :account_number, presence: true, if: :requires_banking_details?
  validates :bank_name, presence: true

  # Make account_purpose optional with default
  validates :account_purpose, inclusion: { in: ACCOUNT_PURPOSES }, allow_nil: true
  before_validation :set_default_account_purpose

  # Only one account per purpose per location (unless deleted). Skipped for sync_only —
  # multiple Stripe-feed accounts can coexist (each tied to a different institution).
  validates :account_purpose,
    uniqueness: {
      scope: [:location_id, :is_deleted],
      conditions: -> { where(is_deleted: [false, nil]) },
      message: "already exists for this location"
    },
    if: -> { account_purpose.present? && account_purpose != ACCOUNT_PURPOSE_SYNC_ONLY }
  
  validates :display_last_four, length: { is: 4 }, allow_blank: true
  validate :ledger_account_not_shared, if: -> { chart_of_account_id.present? && will_save_change_to_chart_of_account_id? }
  
  # Callbacks
  before_validation :normalize_account_numbers
  after_create :set_display_last_four
  
  # Scopes
  scope :active, -> { where(is_active: true, is_deleted: [false, nil]) }
  scope :verified, -> { where(is_verified: true) }
  scope :operating, -> { where(account_purpose: ACCOUNT_PURPOSE_OPERATING) }
  scope :deposit, -> { where(account_purpose: ACCOUNT_PURPOSE_DEPOSIT) }
  scope :for_location, ->(location_id) { where(location_id: location_id) }
  scope :synced_to_zego, -> { where.not(external_id: nil) }
  scope :with_active_feed, -> { where(stripe_fc_status: 'active') }
  scope :stripe_connected, -> { where(stripe_fc_status: 'active').where.not(stripe_fc_account_id: nil) }

  # Instance Methods

  # A card and a checking or savings account on one ledger account merge
  # what is owed on the card into the cash in the bank, and the register
  # names only one of them (film data had Company Credit Card and Operating
  # Checking both on 1000 Cash - Operating). Accounts of the same kind may
  # still share: an employee card posts to its company card's account by
  # design, and a dealer may keep one checking account per location on one
  # cash account. Checked only when the link changes, so accounts already
  # sharing can still be edited.
  def ledger_account_not_shared
    card = account_type == 'credit_card'
    others = BankAccount.where(company_id: company_id, chart_of_account_id: chart_of_account_id, is_deleted: [false, nil])
    others = others.where.not(id: id) if persisted?
    others = card ? others.where.not(account_type: 'credit_card') : others.where(account_type: 'credit_card')
    other = others.order(:id).first
    return unless other

    errors.add(:chart_of_account_id, "is already used by #{other.bank_name}, a #{card ? 'bank account' : 'credit card'}. " \
                                     'A card and a bank account need separate ledger accounts')
  end

  def feed_connected?
    stripe_fc_status == 'active'
  end

  # Alias matching the spec naming used by the bank-feed webhook + sync job.
  # What the bank says the account holds (a card: what is owed), from the
  # feed when it has sent one. current_balance is an older hand-set figure
  # some banks without a feed carry.
  def bank_balance
    feed_balance.nil? ? current_balance : feed_balance
  end

  def bank_balance_as_of
    feed_balance.nil? ? nil : feed_balance_as_of
  end

  # Same semantics as feed_connected? but also requires the FC account ID to
  # be present so callers can rely on stripe_fc_account_id without a nil check.
  def stripe_connected?
    stripe_fc_status == 'active' && stripe_fc_account_id.present?
  end

  def needs_reauth?
    stripe_fc_status.in?(['disconnected', 'requires_reauth'])
  end

  def unconfirmed_transaction_count
    bank_transactions.unmatched.count
  end

  def last_reconciliation
    bank_reconciliations.completed.order(statement_date: :desc).first
  end

  def last_reconciled_balance
    last_reconciliation&.statement_ending_balance
  end
  
  # Display name for UI
  def display_name
    "#{account_purpose.titleize} - #{bank_name} (...#{display_last_four || last_four})"
  end
  
  # Masked account number for display
  def masked_account_number
    return nil unless account_number.present?
    "****#{display_last_four || last_four}"
  end
  
  # Masked routing number for display
  def masked_routing_number
    return nil unless routing_number.present?
    "****#{routing_number[-4..-1]}"
  end
  
  # Last 4 digits of account number
  def last_four
    account_number.present? ? account_number[-4..-1] : nil
  end
  
  # Check if synced to Zego
  def synced_to_zego?
    external_id.present? && is_verified
  end
  
  # Check if locked (synced and cannot be edited)
  def locked?
    locked_at.present?
  end
  
  # Soft delete
  def soft_delete!
    update!(
      is_deleted: true,
      deleted_at: Time.current,
      is_active: false
    )
  end
  
  # Restore from soft delete
  def restore!
    update!(
      is_deleted: false,
      deleted_at: nil,
      is_active: true
    )
  end
  
  # Update display fields only (after Zego has been updated externally)
  # Location Admin and above can do this
  def update_display_info!(last_four:, notes: nil)
    raise "Account must be synced to Zego before updating display" unless synced_to_zego?
    
    update!(
      display_last_four: last_four,
      admin_notes: notes
    )
  end
  
  # Fields that can be updated after Zego sync (display only)
  def editable_display_fields
    %w[display_last_four admin_notes]
  end
  
  # Fields that cannot be changed after Zego sync
  def locked_fields
    %w[routing_number account_number account_type bank_name]
  end
  
  private
  
  def set_default_account_purpose
    # Default to 'operating' if not specified
    self.account_purpose ||= ACCOUNT_PURPOSE_OPERATING
  end
  
  def normalize_account_numbers
    # Strip non-digits from routing and account numbers
    self.routing_number = routing_number.to_s.gsub(/\D/, '') if routing_number.present?
    self.account_number = account_number.to_s.gsub(/\D/, '') if account_number.present?
  end
  
  def set_display_last_four
    # Auto-set display_last_four from account_number on create
    if display_last_four.blank? && account_number.present?
      update_column(:display_last_four, last_four)
    end
  end
end
