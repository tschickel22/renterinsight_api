# frozen_string_literal: true

require 'rails_helper'
require Rails.root.join('spec/support/qbo_migration_helpers')

# E123: Easy Homesource went live on 2026-12-08 with New Home Sales as one
# 11/30 line. Bringing the year over replaces the cutover entry with an
# opening at 12/31 and one entry per QuickBooks transaction, and must leave
# every balance at the cutover exactly where the switch put it.
RSpec.describe Accounting::QboMigration::History do
  include QboMigrationHelpers

  let(:company) { Company.create!(name: "Prairie-#{SecureRandom.hex(4)}", industry: 'manufactured_housing') }
  let(:user) do
    User.create!(email: "u-#{SecureRandom.hex(4)}@example.com", first_name: 'Bo', last_name: 'Keeper',
                 password: 'Pass1234!', company_id: company.id, role: 'admin')
  end
  let!(:books) { build_dealer_books(company) }

  around { |ex| with_qbo_fixture { ex.run } }
  before { stub_claude(company) }

  FakeYear = Struct.new(:tb_rows, :journal) do
    def fiscal_year_start(_date) = Date.new(2026, 1, 1)
    def fetch_trial_balance(_date) = { rows: tb_rows }
    def fetch_journal(_from, _to) = journal
  end

  def posted_wizard
    import = Accounting::QboMigration::Wizard.start!(company: company, user: user, cutover_date: QboMigrationHelpers::CUTOVER)
    wizard = drive_to_ready(Accounting::QboMigration::Wizard.new(import), books)
    Accounting::QboMigration::Poster.new(wizard, user).post!
    Accounting::QboMigration::Wizard.new(import.reload)
  end

  def cutover_tb
    tb = JSON.parse(File.read(Rails.root.join('spec/fixtures/quickbooks/migration/report_TrialBalance.json')))
    Accounting::Adapters::QuickbooksOnlineAdapter.parse_trial_balance(tb)[:rows]
  end

  def txn(id, date, type, lines)
    { key: "#{type}:#{id}", type: type, id: id.to_s, date: date, num: nil, name: nil, memo: "#{type} #{id}",
      lines: lines.map do |(acct, net)|
        { account_id: acct.to_s, account: "QB #{acct}", debit: net.positive? ? net : BigDecimal('0'),
          credit: net.negative? ? -net : BigDecimal('0'), memo: nil, name: nil }
      end }
  end

  # A year that leads exactly to the fixture's 9/30 trial balance: every
  # income and expense balance as one transaction against Chase, each
  # uncleared item as its own transaction against Undeposited Funds, and an
  # opening of whatever is left, with last year's results in Retained Earnings.
  def year_for(wizard, extra: [])
    types = wizard.account_rows.to_h { |r| [r['qbo_account_id'], r['qbo_type']] }
    pl = ->(id) { described_class::PL_TYPES.include?(types[id]) }
    journal = []
    cutover_tb.each_with_index do |r, i|
      next unless pl.call(r[:external_id])

      journal << txn(1000 + i, Date.new(2026, 3, 1) + i, 'Expense', [[r[:external_id], r[:balance]], ['1', -r[:balance]]])
    end
    bank_ids = { '1' => '1', '14' => '14' }
    bank_ids.each_key do |qbo_id|
      Array(wizard.config.dig('uncleared', qbo_id, 'items')).each do |item|
        flow = wizard.item_flow(item)
        next if flow.zero?

        id = item['qbo_txn_id'].presence || "u#{item['id']}"
        item['qbo_txn_id'] = id
        journal << txn(id, Date.new(2026, 9, 20), 'Check', [[qbo_id, flow], ['5', -flow]])
      end
    end
    wizard.save!
    journal.concat(extra)

    effect = Hash.new(BigDecimal('0'))
    journal.each { |t| t[:lines].each { |l| effect[l[:account_id]] += l[:debit] - l[:credit] } }
    re_id = wizard.account_rows.find { |r| r['qbo_name'] == 'Retained Earnings' }['qbo_account_id']
    opening = cutover_tb.reject { |r| pl.call(r[:external_id]) }.map do |r|
      { external_id: r[:external_id], name: r[:name], balance: r[:balance] - effect[r[:external_id]] }
    end
    # Last year's results: 100 of sales and 80 of costs, closed into RE.
    opening << { external_id: '25', name: 'New Home Sales', balance: BigDecimal('-100') }
    opening << { external_id: '31', name: 'Cost of New Homes Sold', balance: BigDecimal('80') }
    opening.find { |r| r[:external_id] == re_id }[:balance] += 20
    FakeYear.new(opening, journal)
  end

  def gl_by_account
    JournalEntryLine.joins(:journal_entry).merge(JournalEntry.in_ledger).where(journal_entries: { company_id: company.id })
                    .group(:chart_of_account_id).sum('debit_amount - credit_amount').reject { |_k, v| v.zero? }
  end

  it 'replaces the cutover entry with an opening and the year, leaving every balance at the cutover the same' do
    wizard = posted_wizard
    adapter = year_for(wizard)
    wizard = Accounting::QboMigration::Wizard.new(wizard.import.reload)
    before = gl_by_account
    recs_before = company.bank_reconciliations.where(accounting_import_id: wizard.import.id)
                         .to_h { |r| [r.id, r.bank_reconciliation_items.where(cleared: false).sum(:amount)] }

    history = described_class.new(wizard, adapter: adapter)
    check = history.check!
    expect(check).to include('differences' => [], 'unmapped' => [], 'unbalanced' => [], 'problems' => [], 'can_post' => true)
    expect(check['reconciliations'].map { |r| r['difference'] }).to all(eq('0.0'))

    history.post!(user)

    expect(gl_by_account).to eq(before)
    cutover_entry = company.journal_entries.find(wizard.config.dig('posted', 'journal_entry_id'))
    expect(cutover_entry.reload).to be_is_void
    expect(cutover_entry.reversed_by.entry_date).to eq(cutover_entry.entry_date)

    opening = company.journal_entries.find(history.state.dig('posted', 'opening_entry_id'))
    expect(opening.entry_date).to eq(Date.new(2025, 12, 31))
    sales = company.chart_of_accounts.find_by!(qbo_account_id: '25')
    expect(opening.journal_entry_lines.where(chart_of_account_id: sales.id)).to be_empty
    expect(history.state.dig('posted', 'entry_ids').size).to eq(adapter.journal.size)
    expect(company.journal_entries.where(id: history.state.dig('posted', 'entry_ids')).minimum(:entry_date)).to eq(adapter.journal.map { |t| t[:date] }.min)

    company.bank_reconciliations.where(accounting_import_id: wizard.import.id).each do |rec|
      expect(rec.status).to eq('completed')
      expect(rec.difference).to eq(0)
      expect(rec.bank_reconciliation_items.where(cleared: false).sum(:amount)).to eq(recs_before[rec.id])
      expect(rec.bank_reconciliation_items.joins(:journal_entry_line)
                .where(journal_entry_lines: { journal_entry_id: cutover_entry.id })).to be_empty
    end

    history.undo!(user)

    expect(gl_by_account).to eq(before)
    expect(cutover_entry.reload).not_to be_is_void
    expect(company.journal_entries.where(id: history.state.dig('posted', 'entry_ids').to_a)).to be_empty
    expect(history.state['status']).to eq('undone')
    company.bank_reconciliations.where(accounting_import_id: wizard.import.id).each do |rec|
      expect(rec.status).to eq('completed')
      expect(rec.bank_reconciliation_items.joins(:journal_entry_line)
                .where(journal_entry_lines: { journal_entry_id: cutover_entry.id }).count).to eq(rec.bank_reconciliation_items.count)
    end
  end

  it 'rolls the year back out when the switch itself is rolled back' do
    wizard = posted_wizard
    adapter = year_for(wizard)
    wizard = Accounting::QboMigration::Wizard.new(wizard.import.reload)
    history = described_class.new(wizard, adapter: adapter)
    history.post!(user)
    ids = history.state.dig('posted', 'entry_ids')

    Accounting::QboMigration::Rollback.new(Accounting::QboMigration::Wizard.new(wizard.import.reload)).run!(user)

    expect(company.journal_entries.where(id: ids)).to be_empty
    expect(wizard.import.reload.import_config.dig('history', 'status')).to eq('undone')
    expect(gl_by_account).to eq({})
  end

  def year_with_account_999(name, second_net: BigDecimal('-500'))
    wizard = posted_wizard
    extra = [txn(9001, Date.new(2026, 3, 9), 'Journal Entry', [['999', BigDecimal('500')], ['5', BigDecimal('-500')]]),
             txn(9002, Date.new(2026, 4, 16), 'Journal Entry', [['999', second_net], ['5', -second_net]])]
    extra.each { |t| t[:lines].first[:account] = name }
    adapter = year_for(wizard, extra: extra)
    [Accounting::QboMigration::Wizard.new(wizard.import.reload), adapter]
  end

  # Easy Homesource's QuickBooks had three test accounts, entered against
  # Opening Balance Equity in March and reversed by QuickBooks on 4/16 when
  # they were deleted. Tom: we are not bringing them over, so their
  # transactions are left out and they are never asked about.
  it 'leaves out a deleted test account whose entries cancel out' do
    wizard, adapter = year_with_account_999('(test) Vehicles + Machinery (deleted):(test) Semitruck #1 (deleted)')
    history = described_class.new(wizard, adapter: adapter)

    check = history.check!
    expect(check['unmapped']).to eq([])
    expect(check['left_out']).to contain_exactly(include('qbo_account_id' => '999', 'transactions' => 2))
    expect(check['can_post']).to be(true)

    history.post!(user)
    expect(JournalEntryLine.joins(:journal_entry).where(journal_entries: { company_id: company.id })
                           .where('journal_entry_lines.memo IN (?)', ['Journal Entry 9001', 'Journal Entry 9002'])).to be_empty
    expect(described_class.new(Accounting::QboMigration::Wizard.new(wizard.import.reload), adapter: adapter).send(:posted?)).to be(true)
  end

  it 'still asks about a deleted account whose entries do not cancel out' do
    wizard, adapter = year_with_account_999('Old Truck (deleted)', second_net: BigDecimal('-400'))
    check = described_class.new(wizard, adapter: adapter).check!
    expect(check['left_out']).to eq([])
    expect(check['unmapped']).to contain_exactly(include('qbo_account_id' => '999', 'deleted' => true))
  end

  # An account the switch never mapped that QuickBooks still has: nothing
  # posts until it has a DealerTide account.
  it 'lists accounts the switch never mapped and posts once they are answered' do
    wizard, adapter = year_with_account_999('Semitruck #1')
    history = described_class.new(wizard, adapter: adapter)

    check = history.check!
    expect(check['can_post']).to be(false)
    expect(check['unmapped']).to contain_exactly(include('qbo_account_id' => '999', 'lines' => 2, 'total' => '0.0', 'deleted' => false))
    expect { history.post!(user) }.to raise_error(Accounting::QboMigration::Error)
    expect(company.journal_entries.where(is_void: true)).to be_empty

    history.update_map!('999' => books[:chart]['1010'].id)
    history = described_class.new(Accounting::QboMigration::Wizard.new(wizard.import.reload), adapter: adapter)
    expect(history.check!['can_post']).to be(true)
  end

  it 'reads QuickBooks Journal report rows into transactions' do
    report = {
      'Columns' => { 'Column' => %w[Date Transaction\ Type Num Name Memo/Description Account\ # Account Debit Credit]
        .map { |t| { 'ColTitle' => t } } },
      'Rows' => { 'Row' => [
        { 'ColData' => [{ 'value' => '2026-11-03' }, { 'value' => 'Expense', 'id' => '1224' }, { 'value' => '' },
                        { 'value' => '', 'id' => '' }, { 'value' => 'ANTHROPIC* CLAUDE SUB' }, { 'value' => '' },
                        { 'value' => 'CORP CC 1849:Payton EHS 2108', 'id' => '1150040008' }, { 'value' => '' }, { 'value' => '20.00' }] },
        { 'ColData' => [{ 'value' => '0-00-00' }, { 'value' => '', 'id' => '1224' }, { 'value' => '' },
                        { 'value' => '', 'id' => '' }, { 'value' => 'ANTHROPIC* CLAUDE SUB' }, { 'value' => '' },
                        { 'value' => 'Office Supplies', 'id' => '1150040021' }, { 'value' => '20.00' }, { 'value' => '' }] },
        { 'Summary' => { 'ColData' => [{ 'value' => '' }] } }
      ] }
    }
    txns = Accounting::Adapters::QuickbooksOnlineAdapter.parse_journal(report)
    expect(txns.size).to eq(1)
    expect(txns.first).to include(type: 'Expense', id: '1224', date: Date.new(2026, 11, 3), memo: 'ANTHROPIC* CLAUDE SUB')
    expect(txns.first[:lines].map { |l| [l[:account_id], l[:debit], l[:credit]] })
      .to eq([['1150040008', 0, 20], ['1150040021', 20, 0]])
  end
end
