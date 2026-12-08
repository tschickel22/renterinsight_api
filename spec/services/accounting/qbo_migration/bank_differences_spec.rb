# frozen_string_literal: true

require 'rails_helper'
require Rails.root.join('spec/support/qbo_migration_helpers')

# Easy Homesource's company card was 485.33 off at the cutover (2026-12-08)
# and finding why meant reading the bank and QuickBooks side by side. The
# switch now compares the bank's own lines with QuickBooks around the cutover
# (Accounting::QboMigration::BankDifferences).
RSpec.describe 'QuickBooks switch: what the bank and QuickBooks disagree on at the cutover' do
  include QboMigrationHelpers

  let(:company) { Company.create!(name: "Prairie-#{SecureRandom.hex(4)}", industry: 'manufactured_housing') }
  let(:user) do
    User.create!(email: "u-#{SecureRandom.hex(4)}@example.com", first_name: 'Bo', last_name: 'Keeper',
                 password: 'Pass1234!', company_id: company.id, role: 'admin')
  end
  let!(:books) { build_dealer_books(company) }
  let(:cutover) { QboMigrationHelpers::CUTOVER }

  around { |ex| with_qbo_fixture { ex.run } }
  before { stub_claude(company) }

  def line(id, amount, transacted, posted, description)
    { id: id, description: description, amount: BigDecimal(amount.to_s), transacted_on: transacted, posted_on: posted,
      status: posted ? 'posted' : 'pending' }
  end

  def qbo(id, date, amount, payee, kind)
    { external_id: id, date: date.iso8601, kind: kind, payee: payee, reference: nil, amount: BigDecimal(amount.to_s) }
  end

  let(:stripe) do
    lines = [
      line('fc_late', -250, cutover - 1, cutover + 2, 'SHELL OIL'),       # QuickBooks has it 9/29: uncleared
      line('fc_fee', -80, cutover - 10, cutover - 9, 'SERVICE FEE'),      # QuickBooks has nothing: missing
      line('fc_both', -100, cutover - 5, cutover - 5, 'LOWES'),           # both before: fine
      line('fc_dated_late', 500, cutover - 2, cutover - 2, 'DEPOSIT'),    # QuickBooks dated it 10/1: missing
      line('fc_december', -40, cutover + 3, cutover + 3, 'AFTER')         # after the cutover: the feed's
    ]
    double('stripe', transactions_between: lines)
  end

  def ready_wizard
    import = Accounting::QboMigration::Wizard.start!(company: company, user: user, cutover_date: cutover)
    wizard = Accounting::QboMigration::Wizard.new(import)
    books[:banks][:chase].update!(stripe_fc_account_id: 'fca_chase', stripe_fc_status: 'active')
    wizard.update_banks!([{ qbo_account_id: '1', bank_account_id: books[:banks][:chase].id }])
    chase = wizard.account_rows.find { |r| r['qbo_account_id'] == '1' }['qbo_name']
    allow(wizard.adapter).to receive(:fetch_bank_transactions).and_return(
      chase => [qbo('q1', cutover - 1, 250, 'Shell', 'check'), qbo('q2', cutover - 5, 100, 'Lowes', 'check'),
                qbo('q3', cutover + 1, 500, 'Customer deposit', 'deposit')]
    )
    wizard.update_uncleared!([{ qbo_account_id: '1', statement_balance: '1000.00', items: [] }])
    wizard
  end

  it 'finds what to add as uncleared and what QuickBooks is missing, with what each does to the difference' do
    wizard = ready_wizard
    bank = wizard.bank_differences(stripe: stripe).json[:banks].find { |b| b[:qbo_account_id] == '1' }

    expect(bank[:status]).to eq('ready')
    expect(bank[:uncleared].map { |u| u[:bank_line_id] }).to eq(['fc_late'])
    expect(bank[:uncleared].first).to include(kind: 'check', date: (cutover - 1).iso8601, qbo_txn_id: 'q1', amount: 250.0)
    expect(bank[:missing].map { |m| m[:bank_line_id] }).to eq(%w[fc_fee fc_dated_late])
    expect(bank[:missing].last[:quickbooks_date]).to eq((cutover + 1).iso8601)

    # An uncleared check closes a bank's difference by its amount; entering
    # the missing fee (-80) and deposit (+500) in QuickBooks moves it 420.
    expect(bank[:difference_after_adding] - bank[:difference]).to eq(250.0)
    expect(bank[:difference_after_both] - bank[:difference_after_adding]).to eq(420.0)
  end

  it 'adds the picked bank lines as uncleared items, once' do
    wizard = ready_wizard
    expect(wizard.add_uncleared_from_bank!('1', %w[fc_late fc_fee], stripe: stripe)).to eq(1)
    wizard = Accounting::QboMigration::Wizard.new(wizard.import.reload)
    items = wizard.config.dig('uncleared', '1', 'items').select { |i| i['bank_line_id'] }
    expect(items).to contain_exactly(include('id' => 'b-fc_late', 'kind' => 'check', 'amount' => '250.0', 'qbo_txn_id' => 'q1'))

    allow(wizard.adapter).to receive(:fetch_bank_transactions)
      .and_return(wizard.account_rows.find { |r| r['qbo_account_id'] == '1' }['qbo_name'] => [qbo('q1', cutover - 1, 250, 'Shell', 'check')])
    again = wizard.bank_differences(stripe: stripe).json[:banks].first
    expect(again[:uncleared]).to eq([])
    expect { wizard.add_uncleared_from_bank!('1', %w[fc_late], stripe: stripe) }
      .to raise_error(Accounting::QboMigration::Error, /no longer uncleared/)
  end

  it 'says so when a bank has no feed to compare with' do
    import = Accounting::QboMigration::Wizard.start!(company: company, user: user, cutover_date: cutover)
    wizard = Accounting::QboMigration::Wizard.new(import)
    wizard.update_banks!([{ qbo_account_id: '14', bank_account_id: books[:banks][:amex].id }])
    bank = wizard.bank_differences(stripe: stripe).json[:banks].find { |b| b[:qbo_account_id] == '14' }
    expect(bank[:status]).to eq('no_feed')
  end

  # Easy Homesource could not see a QuickBooks fix or a newly posted bank line
  # without leaving the step (2026-12-08): Refresh pulls both in.
  it 'refreshes the bank feeds and reads QuickBooks again, keeping what was entered' do
    wizard = ready_wizard
    allow(stripe).to receive(:sync_transactions).and_return({ imported: 2, skipped: 0 })
    expect(wizard).to receive(:refresh!).with(date_changed: false).and_call_original

    result = wizard.refresh_feeds_and_quickbooks!(stripe: stripe)

    expect(result).to eq(feeds: 1, imported: 2, failed: [])
    expect(stripe).to have_received(:sync_transactions).with(books[:banks][:chase], refresh: true)
    expect(wizard.config.dig('uncleared', '1', 'statement_balance')).to eq('1000.0')
  end
end
