# frozen_string_literal: true

require 'rails_helper'

# E119: the Deliver to block's endpoints. Edit Deal saves the homesite and
# its county without a Deal Sheet; quotes and stand-alone invoices preview
# the tax from their own Deliver to; an invoice posts state and county tax
# to their own accounts.
RSpec.describe 'Deliver to on deals, quotes and invoices', type: :request do
  let(:company) { Company.create!(name: "Co-#{SecureRandom.hex(4)}", industry: 'manufactured_housing') }
  let(:headers) do
    user = User.create!(email: "u-#{SecureRandom.hex(4)}@example.com", first_name: 'T', last_name: 'S', password: 'Pass1234!',
                        company_id: company.id, role: 'company_admin')
    { 'Authorization' => "Bearer #{JsonWebToken.encode(user_id: user.id, company_id: company.id)}", 'Content-Type' => 'application/json' }
  end
  let(:buyer) { company.contacts.create!(first_name: 'Pat', last_name: 'Smith', email: "p#{SecureRandom.hex(2)}@example.com") }
  let(:lot) { company.locations.create!(name: 'Lot', state: 'FL') }
  def body = JSON.parse(response.body)

  before do
    AccountingSettings.for_company(company).update!(sales_tax_enabled: true, tax_rates_by_state: { 'FL' => { 'state' => '3', 'rules' => {
      'county_from' => 'homesite',
      'county_rates' => [{ 'county' => 'Hernando', 'rate' => 0.5, 'cap' => 5000 }, { 'county' => 'Citrus', 'rate' => 1, 'cap' => 5000 }] } } })
  end

  it 'Edit Deal saves the homesite and a picked county, and the tax follows with no Deal Sheet' do
    deal = company.deals.create!(name: 'Sale', contact_id: buyer.id)
    deal.deal_products.create!(product_name: 'Home', product_sku: 'CUSTOM-h', unit_price: 55_000, quantity: 1, notes: 'category:home')

    put "/api/crm/deals/#{deal.id}", headers: headers,
                                      params: { deal: { delivery_point: 'deliver', delivery_state: 'FL', delivery_zip: '34601' } }.to_json
    expect(response).to have_http_status(:ok)
    get "/api/crm/deals/#{deal.id}/sales_tax", headers: headers
    expect(body['deliver_to']).to include('delivery_zip' => '34601', 'delivery_point' => 'deliver')
    expect(body.dig('deliver_to', 'site_county')).to include('county' => 'Hernando', 'source' => 'zip')
    expect(body.dig('tax', 'collected')).to eq(1675.0)

    put "/api/crm/deals/#{deal.id}", headers: headers, params: { deal: { site_county: 'Citrus' } }.to_json
    get "/api/crm/deals/#{deal.id}/sales_tax", headers: headers
    expect(body.dig('deliver_to', 'site_county')).to include('county' => 'Citrus', 'source' => 'picked')
    expect(body.dig('tax', 'collected')).to eq(1700.0)
    expect(deal.reload.total_tax_amount).to eq(1700)

    put "/api/crm/deals/#{deal.id}", headers: headers, params: { deal: { site_county: 'Nowhere' } }.to_json
    expect(response).to have_http_status(:unprocessable_entity)
  end

  it 'previews a quote from its own Deliver to' do
    post '/api/v1/quotes/tax_preview', headers: headers, params: { quote: {
      items: [{ description: 'Home', quantity: 1, unit_price: 55_000, category: 'home', taxable: true }],
      deliveryPoint: 'deliver', deliveryState: 'FL', deliveryZip: '34601', siteCounty: 'Citrus'
    } }.to_json
    expect(body.dig('deliver_to', 'site_county')).to include('county' => 'Citrus', 'source' => 'picked', 'zip_county' => 'Hernando')
    expect(body.dig('tax', 'collected')).to eq(1700.0)
  end

  it "previews a stand-alone invoice, saves it, and posts state and county tax to their own accounts" do
    post '/api/v1/invoices/tax_preview', headers: headers, params: { invoice: {
      contact_id: buyer.id, location_id: lot.id, delivery_state: 'FL', delivery_zip: '34601',
      items: [{ description: 'Home', quantity: 1, rate: 55_000, category: 'home', taxable: true }]
    } }.to_json
    expect(body).to include('home_sale' => true, 'state' => 'FL')
    expect(body.dig('tax', 'collected')).to eq(1675.0)
    expect(body.dig('deliver_to', 'site_county', 'county')).to eq('Hernando')

    post '/api/v1/invoices/tax_preview', headers: headers, params: { invoice: {
      items: [{ description: 'Part', quantity: 1, rate: 100, category: 'product' }]
    } }.to_json
    expect(body['home_sale']).to be(false)

    post '/api/v1/invoices', headers: headers, params: { invoice: {
      contact_id: buyer.id, location_id: lot.id, invoice_date: Date.current, due_date: Date.current + 30,
      delivery_point: 'deliver', delivery_state: 'FL', delivery_zip: '34601', site_county: 'Citrus',
      invoice_items_attributes: [{ description: 'Home', quantity: 1, rate: 55_000, amount: 55_000, category: 'home', taxable: true }]
    } }.to_json
    expect(response).to have_http_status(:created)
    inv = company.invoices.find(body['id'])
    expect([inv.site_county, inv.tax_amount]).to eq(['Citrus', 1700])

    buckets = Accounting::InvoicePostingService.new(inv).send(:tax_credit_buckets, default_account: nil)
    expect(buckets.values.sum { |b| b[:amount] }).to eq(1700)
  end

  it "says which state a stand-alone or deal invoice's flat rate comes from" do
    part = [{ description: 'Part', quantity: 1, rate: 100, category: 'product' }]
    co_buyer = company.contacts.create!(first_name: 'Lee', last_name: 'Jones', email: "l#{SecureRandom.hex(2)}@example.com", state: 'CO')

    post '/api/v1/invoices/tax_preview', headers: headers, params: { invoice: { contact_id: co_buyer.id, delivery_state: 'GA', items: part } }.to_json
    expect(body['rate_state']).to eq('state' => 'GA', 'from' => 'delivery')

    post '/api/v1/invoices/tax_preview', headers: headers, params: { invoice: { contact_id: co_buyer.id, items: part } }.to_json
    expect(body['rate_state']).to eq('state' => 'CO', 'from' => 'contact')

    post '/api/v1/invoices/tax_preview', headers: headers,
                                          params: { invoice: { location_id: lot.id, delivery_point: 'lot', delivery_state: 'GA', items: part } }.to_json
    expect(body['rate_state']).to eq('state' => 'FL', 'from' => 'lot')

    deal = company.deals.create!(name: 'Sale', contact_id: co_buyer.id, delivery_state: 'FL', delivery_zip: '34601')
    post '/api/v1/invoices/tax_preview', headers: headers, params: { invoice: { deal_id: deal.id, contact_id: co_buyer.id, items: part } }.to_json
    expect(body['rate_state']).to eq('state' => 'FL', 'from' => 'deal')
    expect(body.dig('deliver_to', 'delivery_zip')).to eq('34601')
  end
end
