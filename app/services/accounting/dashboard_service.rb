# frozen_string_literal: true

module Accounting
  class DashboardService
    def initialize(company, location_id: nil)
      @company = company
      @location_id = location_id
    end

    def widgets
      {
        cash_position: cash_position,
        ar_ap_summary: ar_ap_summary,
        monthly_pnl_trend: monthly_pnl_trend,
        recent_journal_entries: recent_entries,
        upcoming_recurring: upcoming_recurring
      }
    end

    private

    def cash_position
      balance_service = AccountBalanceService.new(@company)
      cash_accounts = @company.chart_of_accounts.where(sub_type: 'bank', is_active: true)
      accounts = cash_accounts.map do |account|
        { name: account.name, balance: balance_service.balance_as_of(account, Date.current, location_id: @location_id) }
      end
      { accounts: accounts, total: accounts.sum { |a| a[:balance] } }
    end

    def ar_ap_summary
      ar_report = Reports::ArAgingReportService.new(@company).generate(location_id: @location_id)
      # No rescue: a failed AP report used to show Total AP as 0, a figure the
      # books never said (outline issue 3). A failure now shows the page's
      # error, as a failed AR report already did.
      ap_report = Reports::ApAgingReportService.new(@company).generate(location_id: @location_id)
      {
        total_ar: ar_report[:grand_total],
        total_ap: ap_report[:grand_total],
        net: ar_report[:grand_total] - ap_report[:grand_total]
      }
    end

    def monthly_pnl_trend
      pnl_service = Reports::ProfitAndLossReportService.new(@company)
      basis = report_basis
      (0..5).map do |months_ago|
        start_d = (Date.current - months_ago.months).beginning_of_month
        end_d = start_d.end_of_month
        pnl = pnl_service.generate(start_date: start_d, end_date: end_d, location_id: @location_id, basis: basis)
        {
          month: start_d.strftime('%b %Y'),
          revenue: pnl[:total_revenue],
          expenses: pnl[:total_expenses] + pnl[:total_cogs],
          net_income: pnl[:net_income]
        }
      end.reverse
    end

    def recent_entries
      # Entries made by hand, as the Journal Entries tab opens on, with no voided
      # entry or reversal (Tom, 2026-12-08: the dashboard showed the switch's
      # void and every system entry).
      entries = @company.journal_entries.without_voids.manual.order(entry_date: :desc, created_at: :desc)

      if @location_id
        entry_ids = JournalEntryLine
          .joins(:journal_entry)
          .where(journal_entries: { company_id: @company.id })
          .where(location_id: @location_id)
          .select(:journal_entry_id)
          .distinct
        entries = entries.where(id: entry_ids)
      end

      entries.limit(10).map do |je|
        {
          id: je.id,
          entry_number: je.entry_number,
          date: je.entry_date,
          memo: je.memo,
          amount: je.total_debits,
          source_type: je.source_type
        }
      end
    end

    # The company's Accounting Method (Settings), as the P&L report uses when
    # no basis is asked for. The trend used to be accrual whatever the setting
    # (outline issue 6). find_by: a dashboard read should not create the row.
    def report_basis
      AccountingSettings.find_by(company_id: @company.id)&.accounting_method.presence || 'accrual'
    end

    # Templates with Auto-post on post themselves each morning
    # (RecurringEntriesJob); the rest wait for someone to press Generate now.
    # A run dated before the company's today has not happened, so it stays on
    # the list, first, marked overdue (outline issue 8), with the reason when
    # a run tried and could not post (a closed month, a missing account).
    def upcoming_recurring
      bills = @company.try(:recurring_bills)&.active&.order(:next_due_date)&.limit(5) || []
      rjes = @company.recurring_journal_entries.active.order(:next_run_date).limit(5)

      upcoming = []
      bills.each { |b| upcoming << recurring_row('bill', b, b.next_due_date, amount: b.amount) }
      rjes.each { |r| upcoming << recurring_row('recurring_je', r, r.next_run_date) }
      upcoming.sort_by { |u| u[:due_date] || Date.new(9999, 1, 1) }.first(10)
    end

    def recurring_row(type, record, due_date, amount: nil)
      @today ||= @company.today
      row = { type: type, id: record.id, name: record.name, due_date: due_date,
              overdue: due_date.present? && due_date < @today,
              auto_post: !!record.auto_post,
              problem: record.last_run_error.is_a?(Hash) ? record.last_run_error['message'] : nil }
      row[:amount] = amount if type == 'bill'
      row
    end
  end
end
