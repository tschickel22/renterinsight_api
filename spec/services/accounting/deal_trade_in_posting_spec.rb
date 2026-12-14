# frozen_string_literal: true

require 'rails_helper'

# Tom, 2026-12-14: a $100,000 home with a $20,000 trade and $5,000 owed on it was
# an $85,000 contract, but the books and the invoice asked the buyer for $100,000.
RSpec.describe Accounting::DealAccountingService, 'trade-ins' do
  let(:company) { Company.create!(name: "Dealer #{SecureRandom.hex(3)}", industry: 'manufactured_housing') }
  let(:lot) { company.locations.create!(name: 'Lot', state: 'IN') }
  let(:rep) do
    User.create!(email: "u-#{SecureRandom.hex(4)}@example.com", first_name: 'T', last_name: 'S', password: 'Pass1234!',
                 company_id: company.id, role: 'company_admin')
  end
  let(:settings) { AccountingSettings.for_company(company) }

  def account(number) = company.chart_of_accounts.find_by(account_number: number)

  def home(**attrs)
    company.vehicles.create!(make: 'Clayton', model: 'Pioneer', year: 2026, status: 'available', condition: 'new', dealer_cost: 60_000,
                             sale_price: 100_000, serial_number: SecureRandom.hex(4), inventory_id: SecureRandom.hex(4),
                             listing_type: 'manufactured_home', bedrooms: 3, bathrooms: 2, **attrs)
  end

  def won_deal(allowance: 20_000, payoff: 5_000, vehicle: home)
    result = Deals::QuickStart.new(company: company, user: rep, location_id: lot.id).call(
      buyer: { first_name: 'Pat', last_name: 'Smith' },
      deal: { vehicle_id: vehicle.id, value: 100_000, delivery_state: 'IN', trade_allowance: allowance, trade_payoff: payoff }
    )
    result.deal.update!(stage: company.won_stage_keys.first)
    result.deal.reload
  end

  def post!(deal)
    result = described_class.new(deal).post_closing_entries!(user: rep)
    expect(result[:success]).to be(true), result.inspect
    deal.reload
  end

  def entries(deal) = JournalEntryLine.where(journal_entry_id: company.journal_entries.where(source_entity: deal).select(:id))

  # Debits less credits on an account, over everything the deal posted.
  def net(deal, number) = entries(deal).where(chart_of_account_id: account(number).id).sum('debit_amount - credit_amount').to_d

  it 'takes the trade off what the buyer owes, and bills them the contract' do
    deal = post!(won_deal)
    invoice = DealInvoiceService.new(deal, user: rep).create_invoice!

    expect(deal.total_amount).to eq(85_000)
    expect([net(deal, '1110'), invoice.total.to_d]).to all(eq(85_000))
    expect(net(deal, '1220')).to eq(20_000)   # the trade, at its allowance
    expect(net(deal, '2030')).to eq(-5_000)   # owed to their lender
    expect(net(deal, '4010')).to eq(-100_000) # the sale is still the full price
    expect(net(deal, '1210')).to eq(-60_000)
    expect(entries(deal).sum('debit_amount - credit_amount')).to eq(0)
    expect(invoice.invoice_items.sole.description)
      .to eq('2026 Clayton Pioneer: total price $100,000.00, less your trade-in $20,000.00, plus the payoff on your trade-in $5,000.00')
  end

  it 'keeps tax, books, invoice and contract together, taxed after the trade' do
    settings.update!(sales_tax_enabled: true, tax_rates_by_state: { 'IN' => { 'state' => 7, 'rules' => { 'taxable_pct' => 100, 'trade_reduces' => true } } })
    deal = won_deal
    draft = DealInvoiceService.new(deal).pending_invoice || DealInvoiceService.new(deal).create_pending_invoice!
    expect(DealInvoiceService.new(deal).total_parts).to eq(base: 100_000.0, fees: 0.0, tax: 5_600.0, trade: -15_000.0)
    post!(deal)
    invoice = DealInvoiceService.new(deal, user: rep).create_invoice!

    expect([draft.total.to_d, net(deal, '1110'), invoice.total.to_d, deal.total_amount.to_d]).to all(eq(90_600))
  end

  it 'adds what they still owe when the loan is more than the trade' do
    deal = post!(won_deal(allowance: 10_000, payoff: 14_000))
    expect([net(deal, '1110'), deal.total_amount.to_d, DealInvoiceService.new(deal).deal_total]).to all(eq(104_000))
  end

  it 'bills nothing when the trade is worth more, and the books owe the buyer the rest' do
    deal = post!(won_deal(allowance: 120_000, payoff: 0))
    expect(DealInvoiceService.new(deal, user: rep).create_invoice!.total).to eq(0)
    expect(net(deal, '1110')).to eq(-20_000)
  end

  it 'takes a used home sold out of the account its trade went into' do
    deal = post!(won_deal(allowance: 0, payoff: 0, vehicle: home(condition: 'used')))
    expect(net(deal, '1220')).to eq(-60_000)
    expect(net(deal, '1210')).to eq(0)
  end

  it 'uses the inventory account the dealer chose, for all of it' do
    settings.update!(default_vehicle_inventory_account: account('1250'))
    deal = post!(won_deal)
    expect(net(deal, '1250')).to eq(20_000 - 60_000)
  end

  it 'never puts the home in parts, when the dealer uses 1220 for that' do
    account('1220').update!(name: 'Inventory - Parts & Supplies')
    deal = post!(won_deal)
    expect([net(deal, '1220'), net(deal, '1210')]).to eq([0, 20_000 - 60_000])
  end

  it 'owes the payoff from accounts payable on a chart without its own account' do
    account('2030').destroy!
    deal = post!(won_deal)
    expect(net(deal, '2010')).to eq(-5_000)
  end

  it 'will not post a payoff with no account to owe it from' do
    account('2030').destroy!
    settings.update!(default_ap_account: nil)
    service = described_class.new(won_deal)
    expect(service.post_closing_entries!(user: rep)).to include(code: 'trade_account_missing')
    expect(service.posting_problem).to include('Accounting settings')
  end

  it 'posts only the difference when the trade changes after approval' do
    deal = post!(won_deal)
    invoice = DealInvoiceService.new(deal, user: rep).create_invoice!
    before = described_class.new(deal).posting_lines
    deal.update!(trade_allowance: 22_000)
    described_class.new(deal.reload).post_change_adjustment!(before: before, memo: 'Deal changed after approval', user: rep)
    DealInvoiceService.new(deal.reload, user: rep).sync_invoice!(invoice)

    expect([net(deal, '1110'), invoice.reload.total.to_d]).to all(eq(83_000))
    expect(net(deal, '1220')).to eq(22_000)
  end

  it 'changes nothing on a deal with no trade' do
    deal = post!(won_deal(allowance: 0, payoff: 0))
    invoice = DealInvoiceService.new(deal, user: rep).create_invoice!
    expect([net(deal, '1110'), invoice.total.to_d]).to all(eq(100_000))
    expect([net(deal, '1220'), net(deal, '2030')]).to all(eq(0))
    expect(invoice.invoice_items.sole.description).to eq('2026 Clayton Pioneer')
  end
end
