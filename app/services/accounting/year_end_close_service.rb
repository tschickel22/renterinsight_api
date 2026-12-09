# frozen_string_literal: true

module Accounting
  class YearEndCloseService
    def initialize(company)
      @company = company
    end

    # The live (not voided) closing entry for a fiscal year, or nil. A year is
    # closed exactly when it has one: the entry is what moves the year's
    # profit to Retained Earnings, and voiding it is how a close is undone.
    def closing_entry(fiscal_year)
      _, fy_end = year_bounds(fiscal_year)
      @company.journal_entries.where(is_closing: true, is_void: false, entry_date: fy_end).order(:id).last
    end

    def preview(fiscal_year)
      settings = AccountingSettings.for_company(@company)
      re_account = settings&.retained_earnings_account

      if (closed = closing_entry(fiscal_year))
        return closed_summary(fiscal_year, closed, re_account)
      end

      return { error: 'No Retained Earnings account configured. Go to Accounting Settings to set one.' } unless re_account

      balance_service = AccountBalanceService.new(@company)

      fy_start, fy_end = year_bounds(fiscal_year)

      period_balances = balance_service.period_balances(start_date: fy_start, end_date: fy_end)

      accounts = @company.chart_of_accounts.reportable.ordered
      lines = []

      accounts.each do |account|
        next unless account.account_type.in?(%w[revenue expense])
        bal = period_balances[account.id]
        next unless bal

        net = if account.normal_balance == 'debit'
                bal[:total_debits] - bal[:total_credits]
              else
                bal[:total_credits] - bal[:total_debits]
              end

        next if net.zero?

        debit, credit = closing_sides(account, net)
        lines << {
          accountId: account.id,
          accountNumber: account.account_number,
          accountName: account.name,
          accountType: account.account_type,
          # The account's balance for the year on its normal side: what the
          # closing line takes back to zero.
          balance: net,
          debitAmount: debit,
          creditAmount: credit,
        }
      end

      return { error: 'No revenue or expense activity to close for this fiscal year' } if lines.empty?

      # Closing debits revenue and credits expenses, so profit is debits - credits.
      net_income = lines.sum { |l| (l[:debitAmount] || 0) - (l[:creditAmount] || 0) }

      {
        fiscalYear: fiscal_year,
        isClosed: false,
        periodStart: fy_start,
        periodEnd: fy_end,
        netIncome: net_income,
        retainedEarningsAccount: {
          id: re_account.id,
          accountNumber: re_account.account_number,
          name: re_account.name,
        },
        closingEntries: lines,
        totalAccountsClosed: lines.count,
      }
    end

    def close_year!(fiscal_year, user:)
      # Locks the company row so two Close Year clicks cannot both pass the
      # already-closed check and post two closing entries.
      @company.with_lock { close_year_locked!(fiscal_year, user: user) }
    end

    private

    def close_year_locked!(fiscal_year, user:)
      if (closed = closing_entry(fiscal_year))
        return { error: "Fiscal year #{fiscal_year} is already closed (#{closed.entry_number}). " \
                        'Void that entry first to close the year again.' }
      end

      settings = AccountingSettings.for_company(@company)
      re_account = settings&.retained_earnings_account
      return { error: 'No Retained Earnings account configured' } unless re_account

      balance_service = AccountBalanceService.new(@company)

      fy_start, fy_end = year_bounds(fiscal_year)

      # The closing entry is dated the last day of the year, and nothing may
      # post into a closed month, so say which month is in the way instead of
      # failing with "Failed to create closing entries".
      last_period = @company.fiscal_periods.where(status: %w[closed locked])
                            .where('start_date <= ? AND end_date >= ?', fy_end, fy_end).first
      if last_period
        return { error: "Period #{last_period.period_number} of #{last_period.fiscal_year} is closed, " \
                        "and the closing entry is dated #{fy_end.strftime('%b %-d, %Y')}. " \
                        'Reopen that period, then close the year.' }
      end

      period_balances = balance_service.period_balances(start_date: fy_start, end_date: fy_end)

      accounts = @company.chart_of_accounts.reportable.ordered
      lines = []

      accounts.each do |account|
        next unless account.account_type.in?(%w[revenue expense])
        bal = period_balances[account.id]
        next unless bal

        net = if account.normal_balance == 'debit'
                bal[:total_debits] - bal[:total_credits]
              else
                bal[:total_credits] - bal[:total_debits]
              end

        next if net.zero?

        debit, credit = closing_sides(account, net)
        lines << { chart_of_account_id: account.id, debit_amount: debit, credit_amount: credit,
                   memo: "Year-end close FY#{fiscal_year}" }
      end

      return { error: 'No revenue or expense activity to close' } if lines.empty?

      # Closing debits revenue and credits expenses, so profit is debits -
      # credits. This was credits - debits, which sent a profit to the debit
      # side of Retained Earnings; the entry then failed to balance and every
      # profitable year failed to close with "Failed to create closing entries".
      net_income = lines.sum { |l| (l[:debit_amount] || 0) - (l[:credit_amount] || 0) }

      if net_income > 0
        lines << { chart_of_account_id: re_account.id, debit_amount: 0, credit_amount: net_income,
                   memo: "Net income to Retained Earnings FY#{fiscal_year}" }
      elsif net_income < 0
        lines << { chart_of_account_id: re_account.id, debit_amount: net_income.abs, credit_amount: 0,
                   memo: "Net loss to Retained Earnings FY#{fiscal_year}" }
      end

      posting_service = ManualPostingService.new(@company)
      je = posting_service.post_complex!(
        lines: lines,
        memo: "Year-end closing entries: FY#{fiscal_year}",
        entry_date: fy_end,
        posted_by: user
      )

      if je
        je.update!(is_closing: true)
        @company.fiscal_periods.for_year(fiscal_year).open_periods.each { |fp| fp.close!(user) }
        { success: true, journal_entry: je, net_income: net_income, accounts_closed: lines.count - 1,
          isClosed: true, closedAt: je.created_at,
          closingJournalEntry: { id: je.id, entryNumber: je.entry_number } }
      else
        { error: 'Failed to create closing entries' }
      end
    end

    def year_bounds(fiscal_year)
      start_month = AccountingSettings.for_company(@company)&.fiscal_year_start_month || 1
      fy_start = Date.new(fiscal_year, start_month, 1)
      [fy_start, fy_start + 1.year - 1.day]
    end

    def closed_summary(fiscal_year, je, re_account)
      {
        fiscalYear: fiscal_year,
        isClosed: true,
        closedAt: je.created_at,
        closingJournalEntry: { id: je.id, entryNumber: je.entry_number },
        retainedEarningsAccount: re_account && {
          id: re_account.id,
          accountNumber: re_account.account_number,
          name: re_account.name,
        },
      }
    end

    # [debit, credit] for the line that zeroes an account's balance for the
    # year: a debit balance is cleared with a credit and a credit balance with
    # a debit. Keyed off the balance, not the account type, so contra accounts
    # (Sales Returns under revenue) and balances on the unusual side close
    # correctly without ever producing a negative line.
    def closing_sides(account, net)
      debit_balance = account.normal_balance == 'debit' ? net : -net
      debit_balance.positive? ? [0, debit_balance] : [debit_balance.abs, 0]
    end
  end
end
