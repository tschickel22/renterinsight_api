# frozen_string_literal: true

class RecurringBill < ApplicationRecord
  belongs_to :company
  belongs_to :supplier, optional: true
  # Parallel association to the unified vendors table. New callers should use :vendor.
  belongs_to :vendor, optional: true
  belongs_to :contact, optional: true
  belongs_to :expense_account, class_name: 'ChartOfAccount'
  belongs_to :payment_account, class_name: 'ChartOfAccount', optional: true
  belongs_to :location, optional: true

  FREQUENCIES = %w[monthly quarterly yearly].freeze
  POSTING_TYPES = %w[ap direct].freeze

  validates :name, presence: true
  validates :amount, presence: true, numericality: { greater_than: 0 }
  validates :frequency, presence: true, inclusion: { in: FREQUENCIES }
  validates :next_due_date, presence: true
  validates :posting_type, inclusion: { in: POSTING_TYPES }

  scope :active, -> { where(is_active: true) }
  scope :due, -> { where('next_due_date <= ?', Date.current) }
  scope :ordered, -> { order(:next_due_date) }

  include RecurringSchedule
  SCHEDULE_COLUMN = :next_due_date

  # Generate now and the morning job both run through generate_entry!
  # (RecurringSchedule): locking, the due check, closed months, the
  # occurrence key and moving the next date on all live there.

  private

  def generation_refusal
    nil
  end

  def post_occurrence(entry_date)
    credit_account =
      if posting_type == 'ap'
        payment_account || AccountingSettings.for_company(company).default_ap_account ||
          (return false_with_reason(:no_ap_account, 'No AP account configured'))
      else
        company.chart_of_accounts.where(sub_type: 'bank', is_active: true).order(:account_number).first ||
          (return false_with_reason(:no_bank_account, 'No bank account configured'))
      end

    posting_service = Accounting::ManualPostingService.new(company)
    je = posting_service.post_simple!(
      debit_account: expense_account,
      credit_account: credit_account,
      amount: amount,
      memo: memo.presence || "Recurring: #{name}",
      entry_date: entry_date,
      source_entity: self,
      location_id: location_id,
      department: department,
      contact_id: contact_id
    )
    je || false_with_reason(:posting_failed, posting_service.last_error_message || 'Failed to generate entry')
  end

  # next_due_date cannot be blank, so an ended bill keeps its last date and
  # stops being active. (It used to blank the date, which failed and rolled
  # back the final run.)
  def finish_schedule!(next_date)
    update!(is_active: false, next_due_date: next_date)
  end

  def stamp_generated!
    update!(last_generated_at: Time.current, generated_count: (generated_count || 0) + 1)
  end
end
