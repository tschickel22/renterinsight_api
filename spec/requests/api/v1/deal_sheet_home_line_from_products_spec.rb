# frozen_string_literal: true

require 'rails_helper'

# Coastal Breeze, 2026-12-10 (prod deal 2648): a Live Oak Elevation typed in
# by hand, with no price, so its Deal Sheet came in at no price, and the deal's home line
# could not be priced or renamed on Edit Deal (only on the sheet). The home
# line's price and name now go both ways: typed on the deal, they reach the
# sheet; set on the sheet, they reach the deal.
RSpec.describe 'Deal Sheet home line edited on the deal', type: :request do
  let(:company) do
    Company.create!(name: "Coastal #{SecureRandom.hex(3)}").tap do |c|
      c.tenant_module_overrides.create!(module_key: 'sales.configurator', is_enabled: true)
      c.dealer_catalog_terms.create!(price_update_policy: 'auto_all')
      c.dealer_markup_rules.create!(scope_type: 'all', markup_type: 'percent', value: 25)
    end
  end
  let(:mfr) { Manufacturer.create!(name: "Live Oak #{SecureRandom.hex(3)}", industry_type: 'manufactured_home') }
  let(:factory) { mfr.factories.create!(name: 'Plant', code: "LO#{SecureRandom.hex(2)}") }
  let(:book) { CatalogPriceBook.create!(manufacturer: mfr, factory: factory, name: 'Book 2026', status: 'published', published_at: 1.day.ago) }
  let(:plan) { CatalogPlan.create!(manufacturer: mfr, factory: factory, series: 'Elevation', name: 'Elevation') }
  let(:variant) { CatalogPlanVariant.create!(catalog_plan: plan, manufacturer: mfr, model_number: '3268H32P01', width_ft: 32, length_ft: 68) }
  let(:headers) do
    user = User.create!(email: "u-#{SecureRandom.hex(4)}@example.com", first_name: 'T', last_name: 'S', password: 'Pass1234!',
                        company_id: company.id, role: 'company_admin')
    { 'Authorization' => "Bearer #{JsonWebToken.encode(user_id: user.id, company_id: company.id)}", 'Content-Type' => 'application/json' }
  end

  before do
    factory.update!(truebuild_released_at: Time.current)
    company.dealer_factories.create!(factory: factory)
  end

  # typed: the home typed in by hand on the sheet, with no price (how deal 2648 began).
  def sheet_deal(typed: false)
    contact = company.contacts.create!(first_name: 'Pat', last_name: 'Lee', email: "pat-#{SecureRandom.hex(3)}@example.com")
    deal = company.deals.create!(name: 'Lee Home', contact_id: contact.id)
    post "/api/v1/deals/#{deal.id}/home_build", headers: headers, params: (typed ? { manual_home: { description: '2026 Live Oak Elevation', maker: 'Live Oak', building_code: 'HUD' } } : { variant_id: variant.id }).to_json
    expect(response).to have_http_status(:created)
    deal
  end

  def home_line(deal) = deal.deal_products.reload.find { |dp| dp.notes.to_s.include?('deal_sheet:home') }
  def base(deal) = deal.home_build.lines.reload.find_by(kind: 'base')

  # What the Products form does: save the line, then the sheet takes it.
  def save_home(deal, **attrs)
    home_line(deal).update!(attrs)
    Truebuild::DealBuild.new(deal.reload.home_build).take_products!
  end

  it 'prices a home typed in with no price from the deal, and the price stays through a reprice' do
    deal = sheet_deal(typed: true)
    expect(home_line(deal).unit_price.to_d).to eq(0)
    expect(base(deal).retail).to be_nil

    save_home(deal, unit_price: 129_900)

    expect(base(deal).unit_retail.to_d).to eq(129_900)
    expect(base(deal).metadata['set_retail']).to be(true)
    expect(home_line(deal).unit_price.to_d).to eq(129_900)

    Truebuild::DealBuild.new(deal.reload.home_build).reprice!
    expect(home_line(deal).unit_price.to_d).to eq(129_900)
  end

  it 'moves a priced home by what changed, leaving the book price behind as a set price' do
    CatalogVariantPrice.create!(price_book: book, variant: variant, net_base_price: 50_000)
    deal = sheet_deal
    before_price = home_line(deal).unit_price.to_d
    before_base = base(deal).retail.to_d
    expect(before_price).to be_positive

    save_home(deal, unit_price: before_price + 4_000)

    expect(base(deal).retail.to_d).to eq(before_base + 4_000)
    expect(home_line(deal).unit_price.to_d).to eq(before_price + 4_000)
  end

  it 'changes nothing on the sheet when the home line is saved as it was' do
    CatalogVariantPrice.create!(price_book: book, variant: variant, net_base_price: 50_000)
    deal = sheet_deal
    save_home(deal, unit_price: home_line(deal).unit_price)
    expect(base(deal).metadata['set_retail']).to be_nil
  end

  it 'takes the payoff owed on a trade off the allowance, as the Form 500 does' do
    deal = sheet_deal(typed: true)
    save_home(deal, unit_price: 165_000)
    deal.update!(trade_allowance: 20_000, trade_payoff: 5_000)
    build = deal.reload.home_build
    expect(Truebuild::DealBuild.stale?(build)).to be(true) # the payoff moved
    Truebuild::DealBuild.new(build).reprice!
    t = build.reload.totals
    expect(t['contract_total'].to_d).to eq(165_000 - 20_000 + 5_000 + t.dig('tax', 'collected').to_d)
  end

  it 'renames the home from the deal and from the sheet; the factory PO keeps the factory name' do
    CatalogVariantPrice.create!(price_book: book, variant: variant, net_base_price: 50_000)
    deal = sheet_deal
    factory_name = Truebuild::FactoryOrder.home_name(deal.home_build)

    save_home(deal, product_name: 'The Lee Family Home')
    expect(base(deal).metadata['deal_name']).to eq('The Lee Family Home')
    expect(home_line(deal).product_name).to eq('The Lee Family Home')
    expect(Truebuild::DealBuild.home_name(deal.home_build)).to eq('The Lee Family Home')
    expect(Truebuild::FactoryOrder.home_name(deal.home_build)).to eq(factory_name)

    # On the sheet: a new name, then blank goes back to the factory's.
    patch "/api/v1/deals/#{deal.id}/home_build/lines/#{base(deal).id}", headers: headers, params: { label: 'Lee Residence' }.to_json
    expect(response).to have_http_status(:ok)
    expect(home_line(deal).product_name).to eq('Lee Residence')

    patch "/api/v1/deals/#{deal.id}/home_build/lines/#{base(deal).id}", headers: headers, params: { label: '' }.to_json
    expect(response).to have_http_status(:ok)
    expect(home_line(deal).product_name).to eq(factory_name)
  end
end
