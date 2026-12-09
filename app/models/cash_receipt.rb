# frozen_string_literal: true

class CashReceipt < ApplicationRecord
  PAYMENT_METHODS = %w[check ach wire cash credit_card other].freeze
  STATUS_POSTED = 'posted'
  STATUS_VOIDED = 'voided'

  belongs_to :company
  belongs_to :account, optional: true
  belongs_to :contact, optional: true
  belongs_to :bank_account, optional: true
  belongs_to :journal_entry, optional: true
  belongs_to :location, optional: true
  belongs_to :created_by, class_name: 'User', optional: true
  # The deal (and its project) the money was taken for. A deposit taken before
  # the deal has an invoice stays unapplied, in the deposits account, until
  # the deal's invoice is made and it is applied (apply_deposit_to!).
  belongs_to :deal, optional: true
  belongs_to :project, optional: true

  has_many :cash_receipt_applications, dependent: :destroy
  has_many :invoices, through: :cash_receipt_applications

  validates :receipt_date, presence: true
  validates :amount, presence: true, numericality: { greater_than: 0 }
  validates :receipt_number, uniqueness: { scope: :company_id }, allow_blank: true
  validate :deal_and_project_belong_to_company
  validate :customer_and_location_belong_to_company, on: :create

  before_validation :project_from_deal

  scope :posted, -> { where(status: STATUS_POSTED) }
  scope :voided, -> { where(status: STATUS_VOIDED) }
  scope :not_deleted, -> { where(is_deleted: [false, nil]) }
  scope :for_current_location, -> {
    Current.location_filtered? ? where(location_id: Current.location_id) : all
  }

  before_create :generate_receipt_number
  after_create :post_journal_entry
  after_create :apply_to_invoices_and_update

  def apply_to_invoices_and_update
    recalculate_applied_amounts!
    update_invoice_balances!
  end

  def recalculate_applied_amounts!
    applied = cash_receipt_applications.sum(:amount_applied)
    update_columns(
      amount_applied: applied,
      amount_unapplied: amount - applied
    )
  end

  # Invoice#update_status_based_on_payments is the one place an invoice's
  # paid/due/status is worked out (payments, credit memos and receipts).
  def update_invoice_balances!
    cash_receipt_applications.includes(:invoice).each do |app|
      next unless app.invoice

      app.invoice.update_status_based_on_payments
      DealInvoiceService.refresh_draws!(app.invoice)
    end
  end

  # Applies held (unapplied) money to an invoice: a deposit taken before the
  # deal had one. The deposit sat in a liability account, so applying it moves
  # that amount to receivables (Dr deposits, Cr AR). A receipt whose remainder
  # was credited to AR itself needs no entry.
  def apply_deposit_to!(invoice, amount, user: nil, entry_date: Date.current)
    amount = [amount.to_d, amount_unapplied.to_d, invoice.amount_due.to_d].min.round(2)
    return nil unless amount.positive?

    transaction do
      application = cash_receipt_applications.create!(invoice: invoice, amount_applied: amount)
      held_in = held_deposit_account_id
      ar_account = resolve_ar_account
      if held_in && ar_account && held_in != ar_account.id
        je = company.journal_entries.create!(
          entry_date: entry_date,
          memo: "Deposit #{receipt_number} applied to #{invoice.invoice_number}: #{display_customer}",
          source_type: 'auto',
          source_entity: self,
          posted_by_id: user&.id || created_by_id,
          journal_entry_lines_attributes: [
            { chart_of_account_id: held_in, debit_amount: amount, credit_amount: 0, location_id: location_id,
              memo: "Deposit applied: #{display_customer}", deal_id: deal_id, project_id: project_id, contact_id: contact_id },
            # The receivable sits where the invoice booked it (its location
            # and contact, Accounting::InvoicePostingService), so it is
            # cleared there.
            { chart_of_account_id: ar_account.id, debit_amount: 0, credit_amount: amount,
              location_id: invoice.location_id || location_id,
              memo: "Deposit applied to #{invoice.invoice_number}: #{display_customer}",
              contact_id: invoice.contact_id || contact_id }
          ]
        )
        application.update_column(:journal_entry_id, je.id)
      end
      recalculate_applied_amounts!
      invoice.update_status_based_on_payments
      DealInvoiceService.refresh_draws!(invoice)
      application
    end
  end

  class ApplyError < StandardError; end

  # Apply to invoice on the Cash Receipts list: the person picks an open
  # invoice and an amount. Unlike apply_deposit_to! (deal approval applies
  # all it can), an amount over what is available is refused, not trimmed.
  # The entry itself is apply_deposit_to!'s.
  def apply_unapplied_to!(invoice, amount, user: nil)
    amount = amount.to_d.round(2)
    raise ApplyError, 'That invoice is not one of yours.' unless invoice && invoice.company_id == company_id

    with_lock do
      raise ApplyError, 'This receipt is voided.' unless status == STATUS_POSTED && !is_deleted
      raise ApplyError, 'Enter an amount greater than zero.' unless amount.positive?
      raise ApplyError, 'That invoice is not open.' unless invoice.amount_due.to_d.positive? && %w[sent viewed partial overdue].include?(invoice.status)
      raise ApplyError, 'That is a loan payment. Record it on the loan.' if invoice.loan_id.present?
      raise ApplyError, 'That invoice awaits accounting approval of its deal. Approving the deal applies its deposits.' if invoice.awaiting_deal_approval?
      if cash_receipt_applications.exists?(invoice_id: invoice.id)
        raise ApplyError, "This receipt is already applied to #{invoice.invoice_number}. Undo that application first, then apply the new amount."
      end

      available = [amount_unapplied.to_d, invoice.amount_due.to_d].min
      if amount > available
        raise ApplyError, "Only #{format('%.2f', available)} can be applied: the receipt has #{format('%.2f', amount_unapplied.to_d)} unapplied " \
                          "and #{invoice.invoice_number} has #{format('%.2f', invoice.amount_due.to_d)} due."
      end

      apply_deposit_to!(invoice, amount, user: user, entry_date: company.today)
    end
  rescue ActiveRecord::RecordInvalid => e
    raise ApplyError, e.record.errors.full_messages.to_sentence
  end

  # Takes an application back off its invoice: the Dr deposits / Cr AR entry
  # is voided, the invoice owes the amount again and the money is unapplied
  # on the receipt, held where it was before.
  def unapply!(application, user: nil)
    raise ApplyError, 'That application is not on this receipt.' unless application && application.cash_receipt_id == id

    with_lock do
      raise ApplyError, 'This receipt is voided.' unless status == STATUS_POSTED && !is_deleted
      unless unappliable?(application)
        raise ApplyError, 'That amount was applied when the receipt was recorded, so its entry is the receipt\'s own. ' \
                          'Void the receipt and record it again to change it.'
      end

      invoice = application.invoice
      je = company.journal_entries.find_by(id: application.journal_entry_id) if application.journal_entry_id
      je.void!(user || Current.user) if je && !je.is_void?
      application.destroy!
      recalculate_applied_amounts!
      if invoice
        invoice.update_status_based_on_payments
        DealInvoiceService.refresh_draws!(invoice)
      end
      true
    end
  rescue ActiveRecord::RecordInvalid => e
    raise ApplyError, e.record.errors.full_messages.to_sentence
  end

  # An application with its own entry (applied later, from held money) can
  # be undone by voiding it. One without can only be undone when unapplied
  # money is held in AR itself (no deposits account), since then nothing on
  # the books moves. An amount applied as the receipt was recorded, with a
  # deposits account set, is in the receipt's own entry.
  def unappliable?(application)
    return true if application.journal_entry_id.present?

    ar = resolve_ar_account
    held = resolve_unapplied_deposits_account
    ar.present? && (held.nil? || held.id == ar.id)
  end

  def void!
    transaction do
      update!(status: STATUS_VOIDED, voided_at: Time.current)

      if journal_entry.present? && !journal_entry.is_void?
        journal_entry.void!(Current.user)
      end
      cash_receipt_applications.where.not(journal_entry_id: nil).each do |app|
        je = company.journal_entries.find_by(id: app.journal_entry_id)
        je.void!(Current.user) if je && !je.is_void?
      end

      update_invoice_balances!
    end
  end

  # A receipt taken on a deal carries the deal's typed customer name, and the
  # deal shows that name first (Deal#customer_display_name), so the receipt
  # and its journal entry do too. Other receipts keep the account first.
  def display_customer
    return customer_name if deal_id.present? && customer_name.present?

    account&.name || contact&.full_name || customer_name || 'Unknown'
  end

  private

  def generate_receipt_number
    return if receipt_number.present?
    max_num = company.cash_receipts.maximum(:receipt_number)
    num = max_num.present? ? max_num.scan(/\d+/).last.to_i + 1 : 1
    self.receipt_number = "CR-#{num.to_s.rjust(5, '0')}"
  end

  # A receipt is money in the books, so it saves only with its journal entry.
  # It used to log any failure and save anyway (a closed period, a bank with
  # no ledger account, no AR account), leaving a receipt the books never saw.
  # Raising RecordInvalid here rolls the whole save back: save returns false
  # with the reason in errors, save! raises it.
  def post_journal_entry
    bank_gl = bank_account&.chart_of_account
    ar_account = resolve_ar_account
    fail_posting!('the bank account is not linked to a ledger account') unless bank_gl
    fail_posting!('no Accounts Receivable account is set in Accounting Settings') unless ar_account

    lines_attrs = []

    lines_attrs << {
      chart_of_account_id: bank_gl.id,
      debit_amount: amount,
      credit_amount: 0,
      memo: "Cash receipt #{receipt_number} — #{display_customer}",
      location_id: location_id
    }

    if amount_applied.to_d > 0
      lines_attrs << {
        chart_of_account_id: ar_account.id,
        debit_amount: 0,
        credit_amount: amount_applied,
        memo: "Applied to invoices — #{display_customer}",
        location_id: location_id
      }
    end

    if amount_unapplied.to_d > 0
      unapplied_account = resolve_unapplied_deposits_account || ar_account
      lines_attrs << {
        chart_of_account_id: unapplied_account.id,
        debit_amount: 0,
        credit_amount: amount_unapplied,
        memo: "#{deal_id ? 'Deposit' : 'Unapplied deposit'}: #{display_customer}",
        location_id: location_id,
        # Only the deposits line names the deal: AR lines never do (deal
        # receivables are read from the deal's invoice, Reports::DealFunding).
        deal_id: unapplied_account.id == ar_account.id ? nil : deal_id,
        project_id: unapplied_account.id == ar_account.id ? nil : project_id,
        contact_id: contact_id
      }
    end

    if lines_attrs.size == 1
      lines_attrs << {
        chart_of_account_id: ar_account.id,
        debit_amount: 0,
        credit_amount: amount,
        memo: "Cash receipt — #{display_customer}",
        location_id: location_id
      }
    end

    je = company.journal_entries.create!(
      entry_date: receipt_date,
      memo: "Cash Receipt #{receipt_number} — #{display_customer}",
      source_type: 'auto',
      source_entity: self,
      posted_by_id: created_by_id,
      journal_entry_lines_attributes: lines_attrs
    )

    update_column(:journal_entry_id, je.id)
  rescue ActiveRecord::RecordInvalid => e
    raise if e.record.equal?(self)

    fail_posting!(e.record.errors.full_messages.to_sentence)
  rescue StandardError => e
    Rails.logger.error("[CashReceipt] JE post failed for #{id}: #{e.message}")
    fail_posting!(e.message)
  end

  def fail_posting!(why)
    errors.add(:base, "The receipt could not be posted to the books: #{why}")
    raise ActiveRecord::RecordInvalid, self
  end

  def resolve_ar_account
    settings = company.accounting_settings
    settings&.default_ar_account || company.chart_of_accounts.find_by(sub_type: 'accounts_receivable')
  end

  # It looked for a 'Customer Deposits' account of a sub type no chart uses, so
  # every unapplied remainder was credited to AR.
  def resolve_unapplied_deposits_account
    AccountingSettings.for_company(company).deposits_account
  end

  # The account this receipt's unapplied remainder was credited to when it
  # posted (nil when it never posted).
  def held_deposit_account_id
    return nil unless journal_entry

    bank_id = bank_account&.chart_of_account_id
    journal_entry.journal_entry_lines.where('credit_amount > 0').where.not(chart_of_account_id: bank_id)
                 .order(:id).last&.chart_of_account_id
  end

  def project_from_deal
    return unless deal_id_changed? && deal

    self.project_id ||= company.projects.not_deleted.where(deal_id: deal_id).pick(:id)
  end

  # The ids come from the request, so a receipt must not name another
  # company's customer or location.
  def customer_and_location_belong_to_company
    errors.add(:account_id, 'must be one of your accounts') if account_id.present? && company.accounts.with_merged.where(id: account_id).none?
    errors.add(:contact_id, 'must be one of your contacts') if contact_id.present? && company.contacts.unscope(where: :merged_into_id).where(id: contact_id).none?
    errors.add(:location_id, 'must be one of your locations') if location_id.present? && company.locations.where(id: location_id).none?
  end

  def deal_and_project_belong_to_company
    errors.add(:deal_id, 'must be one of your deals') if deal_id.present? && company.deals.where(id: deal_id).none?
    errors.add(:project_id, 'must be one of your projects') if project_id.present? && company.projects.where(id: project_id).none?
  end
end
