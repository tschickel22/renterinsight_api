# frozen_string_literal: true

class PrintedCheck < ApplicationRecord
  belongs_to :company
  belongs_to :bank_account
  belongs_to :journal_entry, optional: true
  belongs_to :contact, optional: true
  belongs_to :vendor, optional: true
  belongs_to :bill, optional: true
  belongs_to :bill_payment, optional: true
  # The account a check written by hand (Write Check) pays for. A check queued
  # from a bill has none: its bill payment posts when the check prints.
  belongs_to :expense_account, class_name: 'ChartOfAccount', optional: true

  STATUS_QUEUED = 'queued'
  STATUS_PRINTED = 'printed'
  STATUS_VOIDED = 'voided'

  validates :paid_to, presence: true
  validates :amount, presence: true, numericality: { greater_than: 0 }
  validates :check_number, presence: true, if: :printed?
  validate :check_number_unique, if: :check_number_changed?

  scope :queued, -> { where(status: STATUS_QUEUED) }
  scope :printed, -> { where(status: STATUS_PRINTED) }
  scope :ordered, -> { order(created_at: :desc) }

  def printed?
    status == STATUS_PRINTED
  end

  def queued?
    status == STATUS_QUEUED
  end

  # The next number nobody has printed on this account. The account's
  # check_number holds the last one printed (print! writes it), or the
  # starting number someone typed in Settings before anything printed.
  def self.next_number_for(bank_account)
    used = where(bank_account_id: bank_account.id).where("check_number ~ '^[0-9]+$'").maximum(Arel.sql('check_number::bigint'))
    set = bank_account.check_number.to_i
    return (set.positive? ? set : 1001) unless used

    [used + 1, set].max
  end

  # Numbers in start...start+count already printed on this account.
  def self.taken_numbers(bank_account, start, count)
    where(bank_account_id: bank_account.id, check_number: (start...(start + count)).map(&:to_s)).pluck(:check_number).sort
  end

  def print!(check_number)
    transaction do
      update!(
        status: STATUS_PRINTED,
        check_number: check_number,
        # The dealer's calendar day: the server runs on UTC, so an evening
        # print in Denver was dated the next day.
        printed_on: company.today
      )
      post_written_check!
      post_bill_payment!
    end

    if bank_account.check_number.to_i < check_number.to_i
      bank_account.update_column(:check_number, check_number.to_i)
    end
  end

  def void!
    voider = Current.user

    transaction do
      update!(status: STATUS_VOIDED)
      journal_entry&.void!(voider) if journal_entry && !journal_entry.is_void?

      # Cascade-void the linked bill payment (if this check was queued from a
      # bill). One still waiting to print posted nothing, so the bill simply
      # stays unpaid.
      if bill_payment.present? && !bill_payment.voided?
        bill_payment.update!(voided: true, voided_at: Time.current, awaiting_print: false)
        bp_je = bill_payment.journal_entry
        bp_je.void!(voider) if bp_je && !bp_je.is_void?
        bill_payment.bill&.recalculate_balance!
      end
    end
  end

  private

  # Write Check says the check posts to the books when it prints: debit the
  # expense account picked on the check, credit the bank's ledger account.
  # Checks queued from a bill never post here (the bill payment did), and a
  # check with no expense account or a bank with no ledger account cannot.
  def post_written_check!
    return if journal_entry_id.present? || bill_payment_id.present? || bill_id.present?
    return unless expense_account

    bank_gl = bank_account.chart_of_account
    return unless bank_gl

    label = "Check #{check_number} to #{paid_to}"
    je = company.journal_entries.create!(
      entry_date: printed_on,
      memo: [label, memo.presence].compact.join(': '),
      source_type: 'auto',
      source_entity: self,
      posted_by: Current.user,
      journal_entry_lines_attributes: [
        {
          chart_of_account_id: expense_account.id,
          debit_amount: amount,
          credit_amount: 0,
          memo: label,
          location_id: bank_account.location_id
        },
        {
          chart_of_account_id: bank_gl.id,
          debit_amount: 0,
          credit_amount: amount,
          memo: label,
          location_id: bank_account.location_id
        }
      ]
    )
    update!(journal_entry: je)
  end

  # A bill paid by a queued check is paid when the check prints: the payment
  # takes the check's number and date, posts (debit AP, credit the bank), and
  # the bill counts it. A payment from before this rule already posted when it
  # was queued, so it is left alone.
  def post_bill_payment!
    return unless bill_payment&.awaiting_print? && !bill_payment.voided?

    bill_payment.update!(awaiting_print: false, check_number: check_number.to_s, payment_date: printed_on)
    payment_bill = bill_payment.bill
    return unless payment_bill

    payment_bill.post_payment!(bill_payment)
    payment_bill.refresh_payment_status!
  end

  def check_number_unique
    return unless check_number.present?

    exists = PrintedCheck.where(bank_account_id: bank_account_id, check_number: check_number)
    exists = exists.where.not(id: id) if persisted?

    errors.add(:check_number, 'has already been used') if exists.exists?
  end
end
