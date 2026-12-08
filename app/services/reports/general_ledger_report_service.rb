# frozen_string_literal: true

module Reports
  class GeneralLedgerReportService
    def initialize(company)
      @company = company
    end

    def generate(account_id:, start_date:, end_date:, location_id: nil, basis: 'accrual', show_voided: false)
      account = @company.chart_of_accounts.find(account_id)

      lines = JournalEntryLine
        .joins(:journal_entry)
        .includes(journal_entry: :posted_by)
        .merge(JournalEntry.in_ledger)
        .where(
          chart_of_account_id: account.id,
          journal_entries: { company_id: @company.id }
        )
        .where(journal_entries: { entry_date: start_date..end_date })
        .order('journal_entries.entry_date ASC, journal_entries.entry_number ASC')

      lines = lines.where(location_id: location_id) if location_id
      # A void and its reversal both inside the period add to nothing: left
      # out unless asked for, so the ledger reads clean (Tom, 2026-12-08).
      # A pair split across the period's edge stays, it moves the balance.
      unless show_voided
        pairs = @company.journal_entries.where(is_void: true).where.not(reversed_by_id: nil)
                        .where(entry_date: start_date..end_date)
                        .joins('INNER JOIN journal_entries rev ON rev.id = journal_entries.reversed_by_id')
                        .where('rev.entry_date BETWEEN ? AND ?', start_date, end_date)
                        .pluck('journal_entries.id', 'rev.id').flatten
        lines = lines.where.not(journal_entry_id: pairs) if pairs.any?
      end

      balance_service = AccountBalanceService.new(@company)

      if basis.to_s == 'cash'
        cash_je_ids = balance_service.cash_basis_je_ids_in_range(start_date, end_date)
        lines = cash_je_ids.any? ? lines.where(journal_entries: { id: cash_je_ids }) : lines.none
      end

      opening_balance = balance_service.balance_as_of(account, start_date - 1.day, location_id: location_id, basis: basis)

      running_balance = opening_balance
      transactions = lines.map do |line|
        if account.normal_balance == 'debit'
          running_balance += (line.debit_amount - line.credit_amount)
        else
          running_balance += (line.credit_amount - line.debit_amount)
        end

        {
          date: line.journal_entry.entry_date,
          entry_number: line.journal_entry.entry_number,
          memo: line.memo.presence || line.journal_entry.memo,
          source_type: line.journal_entry.source_type,
          debit: line.debit_amount.zero? ? nil : line.debit_amount,
          credit: line.credit_amount.zero? ? nil : line.credit_amount,
          balance: running_balance,
          journal_entry_id: line.journal_entry_id,
          posted_by: line.journal_entry.posted_by&.email
        }
      end

      {
        account: {
          id: account.id,
          account_number: account.account_number,
          name: account.name,
          account_type: account.account_type,
          normal_balance: account.normal_balance
        },
        period: { start_date: start_date, end_date: end_date },
        basis: basis,
        opening_balance: opening_balance,
        closing_balance: running_balance,
        transactions: transactions,
        total_debits: lines.sum(:debit_amount),
        total_credits: lines.sum(:credit_amount)
      }
    end
  end
end
