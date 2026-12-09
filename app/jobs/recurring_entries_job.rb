# frozen_string_literal: true

# Posts every recurring journal entry and recurring bill that is due, each
# morning in the company's own time zone. Neither ran on its own before
# 2026-12-09: the Recurring page said "post on a schedule" but only Generate
# now ever posted one.
#
# Scheduled hourly (config/recurring.yml). A company is worked on the first
# run at or after RUN_FROM_HOUR on its own clock (Company#today, the
# operational timezone), and catches up every occurrence missed up to its
# today, never one after it. Later runs that day find nothing due, because each
# posted occurrence moves the template's next date on.
#
# Only templates with Auto-post on run here: the form calls Auto-post "no
# manual review", so the others wait for someone to press Generate now and
# show as overdue on the Accounting Dashboard until they do.
#
# One template that fails is recorded on that template (last_run_error, shown
# on the Recurring page) and the rest still run.
class RecurringEntriesJob < ApplicationJob
  queue_as :default

  RUN_FROM_HOUR = 6
  ACCOUNTING_MODULE = 'finance.accounting'
  RUNNING_STATUSES = [nil, 'active', 'trial'].freeze

  def perform
    # Widest today anywhere is UTC's plus one day; each company is then held
    # to its own today below.
    horizon = Time.now.utc.to_date + 1
    company_ids = RecurringJournalEntry.active.where(auto_post: true).where('next_run_date <= ?', horizon)
                                       .distinct.pluck(:company_id) |
                  RecurringBill.active.where(auto_post: true).where('next_due_date <= ?', horizon)
                               .distinct.pluck(:company_id)
    return if company_ids.empty?

    Company.where(id: company_ids, status: RUNNING_STATUSES).find_each do |company|
      run_company(company)
    rescue StandardError => e
      Rails.logger.error("[RecurringEntries] Company #{company.id} failed: #{e.class}: #{e.message}")
    end
  end

  private

  def run_company(company)
    return unless morning?(company)
    return unless company.has_module?(ACCOUNTING_MODULE) && company.chart_of_accounts.exists?

    today = company.today
    posted = 0
    templates = [
      company.recurring_journal_entries.active.where(auto_post: true).where('next_run_date <= ?', today),
      company.recurring_bills.active.where(auto_post: true).where('next_due_date <= ?', today)
    ]
    templates.each do |scope|
      scope.find_each do |template|
        posted += template.run_due!.size
        if (err = template.last_error) && !RecurringSchedule::QUIET_CODES.include?(err[:code])
          Rails.logger.warn("[RecurringEntries] #{template.class.name} #{template.id} (company #{company.id}) " \
                            "did not post: #{err[:message]}")
        end
      rescue StandardError => e
        Rails.logger.error("[RecurringEntries] #{template.class.name} #{template.id} (company #{company.id}) " \
                           "failed: #{e.class}: #{e.message}")
        template.record_run_problem!(code: 'error', message: "The run failed: #{e.message.to_s.first(300)}")
      end
    end
    Rails.logger.info("[RecurringEntries] Company #{company.id}: #{posted} posted") if posted.positive?
  end

  def morning?(company)
    zone = ActiveSupport::TimeZone[company.time_zone] || Time.zone
    Time.current.in_time_zone(zone).hour >= RUN_FROM_HOUR
  end
end
