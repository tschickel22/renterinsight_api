# frozen_string_literal: true

require 'rails_helper'

# Quick Deal's trade-in and sales tax (Tom, 2026-12-14): the rep sees the tax
# before saving, and it is the tax the deal saves with.
RSpec.describe 'Quick Deal trade-in and sales tax', type: :request do
  let(:company) { Company.create!(name: "Co-#{SecureRandom.hex(4)}", industry: 'manufactured_housing') }
  let(:user) do
    User.create!(email: "u-#{SecureRandom.hex(4)}@example.com", first_name: 'T', last_name: 'S',
                 password: 'Pass1234!', company_id: company.id, role: 'company_admin')
  end
  let(:headers) do
    { 'Authorization' => "Bearer #{JsonWebToken.encode(user_id: user.id, company_id: company.id)}", 'Content-Type' => 'application/json' }
  end
  let(:home) { company.vehicles.create!(vehicle_attrs) }
  let(:vehicle_attrs) do
    { make: 'Clayton', model: 'Pioneer', year: 2026, status: 'available', condition: 'new', sale_price: 90_000, dealer_cost: 61_234,
      serial_number: "SN#{SecureRandom.hex(4)}", inventory_id: "I-#{SecureRandom.hex(3)}", listing_type: 'manufactured_home', bedrooms: 3, bathrooms: 2 }
  end
  let(:rates) { { 'IN' => { 'state' => 7, 'rules' => { 'taxable_pct' => 100, 'trade_reduces' => true } } } }

  before { AccountingSettings.for_company(company).update!(sales_tax_enabled: true, tax_rates_by_state: rates) }

  def json = response.parsed_body

  def tax_for(deal: {}, lines: [], buyer: {})
    post '/api/crm/deals/quick_start_tax', headers: headers, params: { buyer: buyer, deal: deal, lines: lines }.to_json
    json
  end

  def save(deal: {}, lines: [], buyer: {})
    post '/api/crm/deals/quick_start', headers: headers,
                                       params: { buyer: { first_name: 'Pat', last_name: 'Smith' }.merge(buyer), deal: deal, lines: lines }.to_json
    expect(response).to have_http_status(:created), response.body
    company.deals.find(json['dealId'])
  end

  # What the form shows, then what is saved.
  def shown_and_saved(**form)
    shown = tax_for(**form)
    deal = save(**form)
    expect(shown.values_at('tax', 'total')).to eq([deal.deal_products.sum(:tax).to_f, deal.total_amount.to_f])
    [shown, deal]
  end

  it 'saves the trade-in on the deal, off the taxed price where the state says so' do
    shown, deal = shown_and_saved(deal: { vehicle_id: home.id, value: '100000', delivery_state: 'IN', trade_allowance: '20,000', trade_payoff: 5000 })

    expect(deal).to have_attributes(trade_allowance: 20_000, trade_payoff: 5000, tax_amount: 5600)
    expect(deal.total_amount).to eq(100_000 + 5600 - 15_000)
    expect(shown).to include('enabled' => true, 'state' => 'IN', 'stateFrom' => 'shipping', 'subtotal' => 100_000.0, 'tradeCredit' => 15_000.0)
  end

  it 'refuses a trade-in that is not a number, or is below 0' do
    { 'lots' => 'Enter a number for the trade-in allowance.', '-5' => 'Trade-in allowance cannot be less than 0.' }.each do |typed, message|
      expect(tax_for(deal: { trade_allowance: typed })['error']).to eq(message)
    end
    expect do
      post '/api/crm/deals/quick_start', headers: headers,
                                         params: { buyer: { first_name: 'Pat', last_name: 'Smith' }, deal: { trade_payoff: 'x' } }.to_json
    end.not_to change(company.contacts, :count)
    expect(response).to have_http_status(:unprocessable_entity)
  end

  it 'taxes the items too, and names the ones that are not taxed' do
    lines = [{ name: 'Delivery', price: 4000, taxable: true }, { name: 'Permit', price: 500, quantity: 2, taxable: false }]
    shown, = shown_and_saved(deal: { vehicle_id: home.id, value: 100_000, delivery_state: 'IN' }, lines: lines)
    expect(shown).to include('tax' => 7280.0, 'subtotal' => 105_000.0, 'untaxed' => ['Permit'], 'untaxedByList' => [])
  end

  context 'with the state saved at 0% (Summit Park, 2026-12-14)' do
    let(:rates) { { 'IN' => { 'state' => 0, 'county' => 0, 'city' => 0 } } }

    it 'charges the standard rate instead of marking the home not taxable for good' do
      shown, deal = shown_and_saved(deal: { vehicle_id: home.id, value: 100_000, delivery_state: 'IN' })
      expect(shown['tax']).to eq(4550.0)
      expect(shown['explain']).to include("Using IN's 7% state rate")
      expect(deal.home_line_item.notes).not_to include('taxable:no')
    end

    it 'taxes the home once its state is corrected' do
      deal = save(deal: { vehicle_id: home.id, value: 100_000, delivery_state: 'OH' })
      expect(deal.tax_amount.to_f).to eq(0)
      patch "/api/crm/deals/#{deal.id}", headers: headers, params: { deal: { delivery_state: 'IN' } }.to_json
      expect(deal.reload.tax_amount).to eq(4550)
    end
  end

  context 'with county rates' do
    let(:rates) { { 'FL' => { 'state' => 3, 'rules' => { 'county_rates' => [{ 'county' => 'Pasco', 'rate' => 1 }], 'no_tax_items' => ['Porch'] } } } }

    before do
      allow(ZipCounties).to receive(:for).and_call_original
      allow(ZipCounties).to receive(:for).with('34610').and_return([{ state: 'FL', county: 'Pasco' }])
    end

    it 'finds the county from the ZIP, and follows the not-taxed list' do
      shown, deal = shown_and_saved(buyer: { state: 'FL', zip: '34610' }, deal: { vehicle_id: home.id, value: 100_000, delivery_state: 'FL' },
                                    lines: [{ name: 'Front Porch', price: 3000, taxable: true }])
      expect(shown).to include('tax' => 3050.0, 'untaxed' => ['Front Porch'], 'untaxedByList' => ['Front Porch'])
      expect(deal.tax_county).to eq('Pasco')
    end
  end

  it 'uses the mailing address state, then the lot, and says when there is none' do
    lot = company.locations.create!(name: 'Lot', state: 'IN', timezone: 'America/Denver')
    allow_any_instance_of(User).to receive(:uses_rbac?).and_return(false)
    form = { vehicle_id: home.id, value: 100_000 }
    expect(tax_for(deal: form)).to include('stateFrom' => nil, 'tax' => 0.0)
    expect(tax_for(deal: form, buyer: { state: 'Indiana' })).to include('stateFrom' => 'mailing', 'state' => 'IN', 'tax' => 7000.0)
    shown = Deals::QuickStartTax.new(company: company, location_id: lot.id).call(deal: form)
    expect(shown).to include(stateFrom: 'lot', state: 'IN', tax: 7000.0)
  end

  it 'says when sales tax is off, and when the dealer does not collect it' do
    expect(tax_for(deal: { vehicle_id: home.id, value: 100_000, delivery_state: 'MI' })).to include('tax' => 0.0, 'payer' => 'buyer_at_titling')
    AccountingSettings.for_company(company).update!(sales_tax_enabled: false, tax_rates_by_state: {})
    shown, deal = shown_and_saved(deal: { vehicle_id: home.id, value: 100_000, delivery_state: 'IN' })
    expect(shown).to include('enabled' => false, 'tax' => 0.0)
    expect(deal.home_line_item.notes).to include('taxable:no')
  end

  it 'saves nothing, shows no dealer cost, and uses only this company\'s homes' do
    other = Company.create!(name: "Other-#{SecureRandom.hex(4)}")
    theirs = other.vehicles.create!(vehicle_attrs.merge(serial_number: 'SNX', inventory_id: 'I-x'))
    user
    home
    expect { tax_for(deal: { vehicle_id: home.id, value: 100_000, delivery_state: 'OH' }) }
      .not_to(change { [Deal.count, DealProduct.count, Contact.count, Account.count] })
    expect(response.body).not_to match(/61234|4439/) # the cost, and the use tax on it
    expect(tax_for(deal: { vehicle_id: theirs.id, value: 100_000, delivery_state: 'IN' })).to include('subtotal' => 0.0, 'tax' => 0.0)
  end

  it 'needs permission to make a deal' do
    allow_any_instance_of(Api::Crm::DealsController).to receive(:can?).with('deals', 'create', any_args).and_return(false)
    tax_for
    expect(response).to have_http_status(:forbidden)
  end
end
