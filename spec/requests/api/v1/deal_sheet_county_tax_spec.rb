# frozen_string_literal: true

require 'rails_helper'

# E119: on the Deal Sheet, a line can be marked No tax with one click, a line
# the state's list names starts that way, and the buyer's county adds the
# county surtax as its own figure.
RSpec.describe 'Deal sheet county tax and No tax lines', type: :request do
  let(:company) do
    Company.create!(name: "Co-#{SecureRandom.hex(4)}", industry: 'manufactured_housing')
           .tap { |c| c.tenant_module_overrides.create!(module_key: 'sales.configurator', is_enabled: true) }
  end
  let(:mfr) { Manufacturer.create!(name: "Champion #{SecureRandom.hex(3)}", industry_type: 'manufactured_home') }
  let(:factory) { mfr.factories.create!(name: 'Decatur', code: "DEC#{SecureRandom.hex(2)}") }
  let(:book) { CatalogPriceBook.create!(manufacturer: mfr, factory: factory, name: 'Decatur 2026', status: 'published', published_at: 1.day.ago) }
  let(:plan) { CatalogPlan.create!(manufacturer: mfr, factory: factory, series: 'Prime', name: 'Apex') }
  let(:variant) { CatalogPlanVariant.create!(catalog_plan: plan, manufacturer: mfr, model_number: '2856H32P01', width_ft: 28, length_ft: 56) }
  let(:headers) do
    user = User.create!(email: "u-#{SecureRandom.hex(4)}@example.com", first_name: 'T', last_name: 'S', password: 'Pass1234!',
                        company_id: company.id, role: 'company_admin')
    { 'Authorization' => "Bearer #{JsonWebToken.encode(user_id: user.id, company_id: company.id)}", 'Content-Type' => 'application/json' }
  end
  let(:buyer) { company.contacts.create!(first_name: 'Pat', last_name: 'Smith', email: 'pat@example.com') }
  let(:deal) { company.deals.create!(name: 'Smith Apex', contact_id: buyer.id, delivery_state: 'FL') }
  let(:path) { "/api/v1/deals/#{deal.id}/home_build" }
  let(:porch) { company.fee_templates.create!(name: 'Front Porch', fee_type: 'other', default_amount: 3000) }
  let(:setup) { company.fee_templates.create!(name: 'Set-up', fee_type: 'other', default_amount: 2000) }

  before do
    AccountingSettings.for_company(company).update!(tax_rates_by_state: { 'FL' => { 'state' => '3', 'rules' => {
      'county_rates' => [{ 'county' => 'Pasco', 'rate' => 1 }], 'no_tax_items' => ['porch'] } } })
    CatalogVariantPrice.create!(price_book: book, variant: variant, net_base_price: 40_000)
    company.dealer_catalog_terms.create!(price_update_policy: 'auto_all', doc_fee: 0)
    company.dealer_markup_rules.create!(scope_type: 'all', markup_type: 'percent', value: 25)
    post path, headers: headers, params: { variant_id: variant.id }.to_json
    post "#{path}/lines", headers: headers, params: { kind: 'template', template_type: 'FeeTemplate', template_id: porch.id }.to_json
    post "#{path}/lines", headers: headers, params: { kind: 'template', template_type: 'FeeTemplate', template_id: setup.id }.to_json
    # No freight in this test: its price needs miles.
    freight = deal.home_build.lines.find_by(kind: 'freight')
    delete "#{path}/lines/#{freight.id}", headers: headers if freight
  end

  def build = JSON.parse(response.body)['build']
  def line(label) = build['lines'].find { |l| l['label'] == label }
  def tax = build.dig('totals', 'tax')

  it "starts a line the state's list names as No tax, and leaves it out of the taxed price" do
    get path, headers: headers
    expect(line('Front Porch')).to include('no_tax' => true)
    expect(line('Set-up')).to include('no_tax' => false)
    retail = build.dig('totals', 'retail')
    expect(tax['base']).to eq(retail - 3000)
    porch_line = deal.deal_products.reload.find { |dp| dp.product_name == 'Front Porch' }
    expect(porch_line.notes).to include('taxable:no')
    expect(porch_line.tax).to eq(0)
  end

  it 'takes a one-click No tax mark either way, and Products shows it' do
    get path, headers: headers
    id = line('Set-up')['id']
    patch "#{path}/lines/#{id}", headers: headers, params: { no_tax: true }.to_json
    expect(line('Set-up')['no_tax']).to be(true)
    expect(deal.deal_products.reload.find { |dp| dp.product_name == 'Set-up' }.notes).to include('taxable:no')

    patch "#{path}/lines/#{id}", headers: headers, params: { no_tax: false }.to_json
    expect(line('Set-up')['no_tax']).to be(false)
    expect(tax['base']).to eq(build.dig('totals', 'retail') - 3000)
    expect(deal.deal_products.reload.find { |dp| dp.product_name == 'Set-up' }.notes).not_to include('taxable:no')
  end

  it "adds the county surtax once the buyer's county is chosen" do
    get path, headers: headers
    expect(build['warnings']).to include(a_string_including("Choose the buyer's county"))
    patch path, headers: headers, params: { deal: { tax_county: 'Pasco' } }.to_json
    expect(build.dig('deal_terms', 'tax_county')).to eq('Pasco')
    expect(tax['county']).to include('name' => 'Pasco', 'amount' => 50.0)
    expect(tax['slots']['county']).to eq(50.0)
    expect(deal.reload.total_tax_amount.to_f).to eq(tax['collected'])
  end
end
