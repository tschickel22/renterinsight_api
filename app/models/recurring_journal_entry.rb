# frozen_string_literal: true

class RecurringJournalEntry < ApplicationRecord
  belongs_to :company

  FREQUENCIES = %w[daily weekly monthly quarterly yearly].freeze

  validates :name, presence: true
  validates :frequency, presence: true, inclusion: { in: FREQUENCIES }
  validates :next_run_date, presence: true, if: :is_active?

  scope :active, -> { where(is_active: true) }
  scope :due, -> { where('next_run_date <= ?', Date.current) }

  include RecurringSchedule
  SCHEDULE_COLUMN = :next_run_date

  # template_lines format:
  # [
  #   { chart_of_account_id: 1, debit_amount: 100.00, credit_amount: 0, memo: "Rent", department: "admin" },
  #   { chart_of_account_id: 2, debit_amount: 0, credit_amount: 100.00, memo: "Rent", department: "admin" }
  # ]

  # Generate now and the morning job both run through generate_entry!
  # (RecurringSchedule): locking, the due check, closed months, the
  # occurrence key and moving the next date on all live there.

  private

  def generation_refusal
    [:no_template_lines, 'Template has no lines'] if (template_lines || []).empty?
  end

  def post_occurrence(entry_date)
    je = company.journal_entries.build(
      entry_date: entry_date,
      memo: memo.presence || "Recurring: #{name}",
      source_type: 'recurring',
      # The occurrence key: which template and date this entry is the run of.
      source_entity: self
    )

    # A line can name a job (E109): each run is job cost on it, with its deal,
    # as long as the project is still open in this company.
    open_jobs = company.projects.where(is_deleted: [false, nil]).where.not(status: 'cancelled')
                       .where(id: template_lines.filter_map { |l| l['project_id'].presence }).pluck(:id, :deal_id).to_h
    template_lines.each do |line|
      project_id = line['project_id'].presence&.to_i
      project_id = nil unless open_jobs.key?(project_id)
      je.journal_entry_lines.build(
        chart_of_account_id: line['chart_of_account_id'],
        debit_amount: line['debit_amount'] || 0,
        credit_amount: line['credit_amount'] || 0,
        memo: line['memo'],
        department: line['department'],
        location_id: line['location_id'],
        project_id: project_id,
        deal_id: project_id && open_jobs[project_id]
      )
    end

    return je if je.save

    Rails.logger.error("[RecurringJE] Failed to generate entry for #{id}: #{je.errors.full_messages}")
    false_with_reason(:invalid, je.errors.full_messages.join(', '))
  end

  def finish_schedule!(_next_date)
    update!(is_active: false, next_run_date: nil)
  end

  def stamp_generated!
    update!(last_run_at: Time.current)
  end
end
