# frozen_string_literal: true

# One run of a recurring template (RecurringJournalEntry, RecurringBill).
# Generate now and the morning job (RecurringEntriesJob) both come through
# generate_entry!, so there is one way an occurrence gets posted.
#
# Safe to run twice: the template row is locked while one occurrence posts,
# the due check is made again under the lock, and an occurrence that already
# has a live entry from this template on its date only moves the next date on.
#
# The including model supplies:
#   SCHEDULE_COLUMN           :next_run_date or :next_due_date
#   post_occurrence(date)     builds and saves the entry; returns it, or nil
#                             through false_with_reason
#   generation_refusal        [code, message] when the template cannot run
#   finish_schedule!(date)    what happens when the next date passes end_date
#   stamp_generated!          last run bookkeeping
module RecurringSchedule
  extend ActiveSupport::Concern

  # Most occurrences one run posts for one template. A daily template left
  # alone for a year would otherwise post 365 entries in one go; the rest
  # follow on the next runs.
  MAX_CATCH_UP = 60

  # Outcomes that are not problems with the template, so nothing is recorded.
  QUIET_CODES = %w[not_due inactive ended already_generated].freeze

  FREQUENCY_STEPS = {
    'daily' => 1.day, 'weekly' => 1.week, 'monthly' => 1.month,
    'quarterly' => 3.months, 'yearly' => 1.year
  }.freeze

  included do
    attr_reader :last_error
  end

  def schedule_date
    self[self.class::SCHEDULE_COLUMN]
  end

  # `force: true` is Generate now: it runs a template that is not due yet,
  # dated today. The job never forces.
  def generate_entry!(force: false)
    @last_error = nil
    result = with_lock { generate_locked(force) }
    remember_run_outcome(result)
    result
  end

  # Every occurrence due up to the company's today, oldest first, stopping
  # at the first one that cannot post (it stays due, with its reason).
  def run_due!(limit: MAX_CATCH_UP)
    posted = []
    limit.times do
      break unless is_active? && schedule_date.present? && schedule_date <= company.today

      je = generate_entry!
      if je
        posted << je
      elsif last_error&.dig(:code) != 'already_generated'
        break
      end
    end
    posted
  end

  def record_run_problem!(error)
    update_columns(last_run_error: error.to_h.merge(at: Time.current.iso8601).deep_stringify_keys)
  end

  private

  def generate_locked(force)
    today = company.today
    return false_with_reason(:inactive, 'Template is inactive') unless is_active?
    return false_with_reason(:no_date, 'No next date is set') if schedule_date.blank?

    if (refusal = generation_refusal)
      return false_with_reason(*refusal)
    end

    unless force || schedule_date <= today
      return false_with_reason(:not_due, "Not due until #{schedule_date.strftime('%b %-d, %Y')}",
                               self.class::SCHEDULE_COLUMN => schedule_date)
    end

    if end_date.present? && schedule_date > end_date
      update!(is_active: false)
      return false_with_reason(:ended, "This schedule ended on #{end_date.strftime('%b %-d, %Y')}")
    end

    entry_date = force && schedule_date > today ? today : schedule_date

    if (period = closed_period_on(entry_date))
      return false_with_reason(:closed_period,
        "#{entry_date.strftime('%b %-d, %Y')} is in a closed month (FY#{period.fiscal_year} period " \
        "#{period.period_number}), so it was not posted. Reopen that month, or move the next date past it.",
        date: entry_date)
    end

    if entry_date == schedule_date && already_posted_on?(entry_date)
      advance_schedule!
      return false_with_reason(:already_generated,
        "Already posted for #{entry_date.strftime('%b %-d, %Y')}")
    end

    je = post_occurrence(entry_date)
    return nil unless je

    advance_schedule!
    stamp_generated!
    je
  end

  def closed_period_on(date)
    company.fiscal_periods.where(status: %w[closed locked])
           .where('start_date <= ? AND end_date >= ?', date, date).first
  end

  # The occurrence key: one live entry from this template per date.
  def already_posted_on?(date)
    company.journal_entries.where(source_entity: self, entry_date: date, is_void: [false, nil]).exists?
  end

  def advance_schedule!
    new_date = schedule_date + FREQUENCY_STEPS.fetch(frequency)
    if end_date.present? && new_date > end_date
      finish_schedule!(new_date)
    else
      update!(self.class::SCHEDULE_COLUMN => new_date)
    end
  end

  # Kept on the template so the Recurring page and the Dashboard can say why
  # a run did not post; the next run that posts clears it.
  def remember_run_outcome(result)
    code = last_error&.dig(:code)
    if result || code == 'already_generated'
      update_columns(last_run_error: nil) if last_run_error.present?
    elsif last_error && !QUIET_CODES.include?(code)
      record_run_problem!(last_error)
    end
  end

  def false_with_reason(code, message, **extra)
    @last_error = { code: code.to_s, message: message, **extra }
    nil
  end
end
