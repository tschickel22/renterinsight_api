# frozen_string_literal: true

class JournalEntry < ApplicationRecord
  # Confidential files: stored as references, served as expiring links (PrivateFiles).
  include PrivateFileColumns
  private_file_attachments :attachments, %w[url]

  include Reportable

  belongs_to :company
  belongs_to :posted_by, class_name: 'User', optional: true
  belongs_to :voided_by, class_name: 'User', optional: true
  belongs_to :reversed_by, class_name: 'JournalEntry', optional: true
  belongs_to :source_entity, polymorphic: true, optional: true

  has_many :journal_entry_lines, dependent: :destroy
  accepts_nested_attributes_for :journal_entry_lines, allow_destroy: true

  validates :entry_date, presence: true
  validate :lines_balance
  validate :at_least_two_lines
  validate :no_edits_if_locked
  validate :no_edits_if_voided
  validate :period_is_open, if: -> { (new_record? || will_save_change_to_entry_date?) && !allow_closed_period }

  # Set only when recording something the closed period already reported,
  # e.g. converting an opening balance that reports were adding at report
  # time (script/post_opening_balances.rb). Never for new activity.
  attr_accessor :allow_closed_period
  # Set by the screens where a person types the entry (Journal Entries,
  # Record Expense / Income). Their new lines may not use an inactive
  # account. Automatic postings, voids and reversals do not set it.
  attr_accessor :hand_entered
  # Record Expense (E87): who was paid and for which phase, so the project's
  # cost line names the vendor and takes their type instead of only the memo.
  attr_accessor :job_cost_vendor, :job_cost_phase_id, :job_cost_description
  # A cost line typed on the project as already paid (E109): the entry takes
  # that line instead of making its own.
  attr_accessor :job_cost_item

  before_create :assign_entry_number
  before_save :set_fiscal_period
  # E68: expense on a project from Record Expense or a manual entry is job
  # cost. Bills keep their own cost lines and reversals are 'auto', so only
  # these two sources are counted here.
  JOB_COST_SOURCES = %w[manual quick_entry recurring].freeze
  after_save :sync_project_job_cost, if: :job_cost_entry?
  before_destroy :drop_project_job_cost

  scope :posted, -> { where(is_void: false) }
  # Entries that count toward balances. Voiding keeps the original in its own
  # period and adds a reversal on the void date, so both must be counted and
  # net to zero. Filtering on is_void alone dropped the original but kept the
  # reversal, so every void showed up as the negative of the entry, and a
  # void in a closed year rewrote that year's profit.
  scope :in_ledger, -> { where(is_void: false).or(where(is_void: true).where.not(reversed_by_id: nil)) }
  # Live entries minus void pairs: what bank reconciliation and matching
  # should see, since a voided entry and its reversal never touched the bank.
  scope :excluding_void_pairs, lambda {
    where(is_void: false).where.not(id: unscoped.where(is_void: true).where.not(reversed_by_id: nil).select(:reversed_by_id))
  }
  scope :voided, -> { where(is_void: true) }
  # What a list shows by default: no voided entry and no reversal of one
  # (Tom, 2026-12-08: Easy Homesource's books should look clean). Balances
  # still count both halves through in_ledger.
  scope :without_voids, lambda {
    where(is_void: false).where.not(id: unscoped.where(is_void: true).where.not(reversed_by_id: nil).select(:reversed_by_id))
  }
  # Everything but Year-End Close: the closing entries and the reversal of
  # any that was voided. A closing entry is dated the year's last day and
  # zeroes its revenue and expense into Retained Earnings, so a Profit and
  # Loss that counted it showed a closed year (and its last month) as zero.
  # The Balance Sheet still counts them, through in_ledger.
  scope :excluding_closing, lambda {
    where(is_closing: [false, nil])
      .where.not(id: unscoped.where(is_closing: true).where.not(reversed_by_id: nil).select(:reversed_by_id))
  }
  scope :manual, -> { where(source_type: 'manual') }
  scope :for_period, ->(year, period) { where(fiscal_year: year, fiscal_period: period) }
  scope :for_date_range, ->(start_date, end_date) { where(entry_date: start_date..end_date) }

  # Brought in by the QuickBooks switch (its opening entries and the year's
  # transactions). The books tie to QuickBooks through them, so they are not
  # edited, voided or deleted one by one: rolling the switch back removes them.
  def imported_from_quickbooks
    source_entity_type == 'AccountingImport'
  end
  alias imported_from_quickbooks? imported_from_quickbooks

  # Closing a period only locked the entries already in it; new or backdated
  # entries still landed there, so a closed year's profit changed after its
  # Year-End Close had moved it into Retained Earnings.
  def period_is_open
    return if entry_date.blank? || company_id.blank?

    closed = FiscalPeriod.where(company_id: company_id, status: %w[closed locked])
                         .where('start_date <= ? AND end_date >= ?', entry_date, entry_date)
                         .first
    return unless closed

    errors.add(:entry_date, "#{entry_date} is in a closed period (FY#{closed.fiscal_year} period #{closed.period_number}). " \
                            'Reopen the period or date the entry in an open one.')
  end

  # Only entries a person made can be deleted: a manual entry, Record Expense
  # or Income, or one run of a recurring template. Postings from deals,
  # bills, payments and the bank feed belong to those records (void or undo
  # them there), a reversal is the other half of a void, and nothing in a
  # closed period may change. Voided entries are kept with their reversal.
  DELETABLE_SOURCES = %w[manual quick_entry recurring].freeze

  # nil when the entry may be deleted, otherwise why not. closed_periods: the
  # company's closed and locked FiscalPeriods, loaded once by a list that
  # asks this of every row; looked up when not given.
  def deletion_refusal(closed_periods: nil)
    # A voided entry and its reversal are the record that the void happened.
    # Deleting the voided entry used to take its reversal with it, so the
    # books lost all trace of both (Tom, 2026-12-09).
    if is_void?
      return 'This entry is voided. A voided entry and its reversal are kept as the record of the void and cannot be deleted.'
    end
    if locked?
      return 'This entry is locked: it is a void reversal or its period is closed. It cannot be deleted.'
    end
    unless DELETABLE_SOURCES.include?(source_type)
      return 'This entry was posted automatically. Void it, or undo the deal, bill, payment or bank line that posted it.'
    end

    if (period = closed_period(closed_periods))
      return "#{entry_date} is in a closed period (FY#{period.fiscal_year} period #{period.period_number}). " \
             'Reopen the period to delete this entry.'
    end
    nil
  end

  def deletable?(closed_periods: nil)
    !imported_from_quickbooks? && deletion_refusal(closed_periods: closed_periods).nil?
  end

  def closed_period(closed_periods = nil)
    return if entry_date.blank? || company_id.blank?
    return closed_periods.find { |p| p.start_date <= entry_date && p.end_date >= entry_date } if closed_periods

    FiscalPeriod.where(company_id: company_id, status: %w[closed locked])
                .where('start_date <= ? AND end_date >= ?', entry_date, entry_date)
                .first
  end

  def lines_balance
    return if journal_entry_lines.empty?

    total_debits = journal_entry_lines.reject(&:marked_for_destruction?).sum(&:debit_amount)
    total_credits = journal_entry_lines.reject(&:marked_for_destruction?).sum(&:credit_amount)

    unless total_debits == total_credits
      errors.add(:base, "Debit and Credit amounts must be equal (debits: #{total_debits}, credits: #{total_credits})")
    end
  end

  def at_least_two_lines
    active_lines = journal_entry_lines.reject(&:marked_for_destruction?)
    if active_lines.length < 2
      errors.add(:base, "Journal entry must have at least two lines")
    end
  end

  def no_edits_if_locked
    if locked && changed? && !new_record? && !is_void_changed?
      errors.add(:base, "Cannot edit a locked journal entry (period is closed)")
    end
  end

  def no_edits_if_voided
    if is_void && changed? && !is_void_changed?
      errors.add(:base, "Cannot edit a voided journal entry")
    end
  end

  # Advisory-lock namespace, distinct from Invoice#INVOICE_NUMBER_LOCK_NAMESPACE
  # so the two number-generators don't share a lock slot.
  ENTRY_NUMBER_LOCK_NAMESPACE = 0x1_2E_00_4E.freeze

  def assign_entry_number
    return if entry_number.present?
    return unless company_id

    # Serialize entry-number generation per company for the enclosing
    # transaction so concurrent journal saves can't both compute the same
    # max and race the unique index.
    self.class.connection.execute(
      self.class.sanitize_sql_array(['SELECT pg_advisory_xact_lock(?, ?)', ENTRY_NUMBER_LOCK_NAMESPACE, company_id])
    )

    # Only consider numeric entry numbers when computing the next sequence
    # value; entries with prefixed/labelled numbers (e.g., from seed data
    # or future imports) must not shadow the running counter.
    max = company.journal_entries
                 .where("entry_number ~ '^[0-9]+$'")
                 .maximum("entry_number::int") || 0
    # Defence-in-depth against numbers inserted via a path that bypasses
    # this generator (e.g. raw SQL import). Under the advisory lock this
    # normally exits on the first iteration.
    loop do
      candidate = (max + 1).to_s.rjust(6, '0')
      unless company.journal_entries.exists?(entry_number: candidate)
        self.entry_number = candidate
        break
      end
      max += 1
    end
  end

  def set_fiscal_period
    return unless entry_date.present?
    settings = company.accounting_settings
    start_month = settings&.fiscal_year_start_month || 1

    if entry_date.month >= start_month
      self.fiscal_year = entry_date.year
      self.fiscal_period = entry_date.month - start_month + 1
    else
      self.fiscal_year = entry_date.year - 1
      self.fiscal_period = 12 - start_month + entry_date.month + 1
    end
  end

  # entry_date: when the reversal lands, today by default. A Year-End Close
  # entry is reversed on its own date, the year's last day: reversed today,
  # the closed year's revenue and expense stayed zeroed in that year and the
  # profit came back in the current one, so the year could never be closed
  # again with its real numbers. That day is in a closed month, which the
  # reversal may post into because it only undoes the close. Undoing a QuickBooks
  # switch passes the opening entry's own date, so the books as of the cutover
  # and the month after it are left as if it never posted.
  # "Today" is the dealer's calendar day: the server runs on UTC, so a check
  # voided on the evening of Dec 8 in Denver was reversed on Dec 9, and on
  # the last evening of a month the reversal landed in the next month.
  def void!(user, entry_date: nil)
    return if is_void?

    entry_date ||= is_closing? ? self.entry_date : (company&.today || Date.current)

    transaction do
      reversing = company.journal_entries.build(
        entry_date: entry_date,
        memo: "VOID: #{memo}",
        source_type: 'auto',
        source_entity: source_entity,
        posted_by: user,
        locked: true  # Reversing entries can't be edited or voided
      )
      reversing.allow_closed_period = true if is_closing? && entry_date == self.entry_date

      journal_entry_lines.each do |line|
        reversing.journal_entry_lines.build(
          chart_of_account_id: line.chart_of_account_id,
          debit_amount: line.credit_amount,
          credit_amount: line.debit_amount,
          memo: "VOID: #{line.memo}",
          location_id: line.location_id,
          department: line.department,
          contact_id: line.contact_id,
          deal_id: line.deal_id,
          vehicle_id: line.vehicle_id,
          project_id: line.project_id
        )
      end

      reversing.save!

      update!(
        is_void: true,
        voided_at: Time.current,
        voided_by: user,
        reversed_by: reversing
      )
    end
  end

  # One cost line per project for the expense this entry puts on it: paid when
  # it came out of the bank through Record Expense, otherwise on the books
  # (billed). A void or a removed tag takes the cost line away.
  def sync_project_job_cost
    linked = ProjectCostItem.not_deleted.where(company_id: company_id, journal_entry_id: id).to_a
    wanted = if is_void?
               {}
             else
               journal_entry_lines.reload.joins(:chart_of_account)
                                  .where(chart_of_accounts: { account_type: 'expense' })
                                  .where.not(project_id: nil)
                                  .group(:project_id)
                                  .sum('journal_entry_lines.debit_amount - journal_entry_lines.credit_amount')
                                  .transform_values(&:to_d)
             end

    status = paid_from_bank? ? 'paid' : 'approved'
    description = (job_cost_description.presence || memo.presence || "Journal entry #{entry_number}").truncate(250)
    vendor_attrs = job_cost_vendor ? { vendor_id: job_cost_vendor.id, vendor_name: job_cost_vendor.name } : {}
    linked.each do |item|
      amount = wanted.delete(item.project_id)
      if amount&.positive?
        attrs = { amount: amount, date: entry_date, description: description }.merge(vendor_attrs)
        attrs[:project_phase_id] = job_cost_phase_id if job_cost_phase_id && phase_on?(item.project_id)
        item.update!(attrs) if attrs.any? { |k, v| item[k] != v }
      else
        item.update!(is_deleted: true)
      end
    end

    wanted.each do |project_id, amount|
      next unless amount.positive?

      if job_cost_item && job_cost_item.project_id == project_id && job_cost_item.journal_entry_id.nil?
        job_cost_item.update!(journal_entry_id: id, amount: amount, status: status,
                              paid_at: status == 'paid' ? (job_cost_item.paid_at || Time.current) : nil,
                              metadata: job_cost_item.metadata.to_h.merge('source' => source_type))
        next
      end

      ProjectCostItem.create!(
        company_id: company_id, project_id: project_id, journal_entry_id: id,
        cost_type: ProjectCostItem.cost_type_for_vendor(job_cost_vendor), description: description, amount: amount, date: entry_date,
        status: status, paid_at: status == 'paid' ? Time.current : nil,
        project_phase_id: job_cost_phase_id && phase_on?(project_id) ? job_cost_phase_id : nil,
        metadata: { 'source' => source_type },
        **vendor_attrs
      )
    end
  end

  # E99: a bank feed line categorized to an expense on a project is job cost
  # too, paid, like Record Expense. Other auto entries (bills, receipts,
  # reversals) keep their own cost lines or have none.
  def job_cost_entry?
    return false if imported_from_quickbooks? # QuickBooks' year, not a project's cost

    JOB_COST_SOURCES.include?(source_type) || bank_feed_entry?
  end

  def bank_feed_entry?
    source_type == 'auto' && source_entity_type == 'BankTransaction'
  end

  # Paid: the money came out of a bank or card account in this same entry
  # (Record Expense, a bank feed line, or a manual or recurring entry that
  # credits one). Otherwise the cost is on the books but still owed.
  def paid_from_bank?
    return true if source_type == 'quick_entry' || bank_feed_entry?

    bank_gl_ids = BankAccount.where(company_id: company_id).where.not(chart_of_account_id: nil).pluck(:chart_of_account_id)
    bank_gl_ids.any? && journal_entry_lines.any? { |l| bank_gl_ids.include?(l.chart_of_account_id) && l.credit_amount.to_d.positive? }
  end

  def phase_on?(project_id)
    ProjectPhase.where(id: job_cost_phase_id, project_id: project_id).exists?
  end

  def drop_project_job_cost
    ProjectCostItem.not_deleted.where(company_id: company_id, journal_entry_id: id).find_each { |item| item.update!(is_deleted: true) }
  end

  def total_debits
    journal_entry_lines.sum(:debit_amount)
  end

  def total_credits
    journal_entry_lines.sum(:credit_amount)
  end

  def self.reportable_config
    {
      label: 'Journal Entries',
      fields: [
        { key: 'id',             label: 'ID',             type: 'number',  filterable: true,  sortable: true },
        { key: 'entry_number',   label: 'Entry #',        type: 'string',  filterable: true,  sortable: true },
        { key: 'entry_date',     label: 'Date',           type: 'date',    filterable: true,  sortable: true },
        { key: 'memo',           label: 'Memo',           type: 'string',  filterable: true,  sortable: false },
        { key: 'source_type',    label: 'Source',         type: 'string',  filterable: true,  sortable: true },
        { key: 'is_void',        label: 'Voided',         type: 'boolean', filterable: true,  sortable: true },
        { key: 'fiscal_year',    label: 'Fiscal Year',    type: 'number',  filterable: true,  sortable: true },
        { key: 'fiscal_period',  label: 'Fiscal Period',  type: 'number',  filterable: true,  sortable: true },
        { key: 'created_at',     label: 'Created',        type: 'date',    filterable: true,  sortable: true },
      ]
    }
  end
end
