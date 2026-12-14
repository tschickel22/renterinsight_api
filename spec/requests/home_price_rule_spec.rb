# frozen_string_literal: true

require 'rails_helper'

# Tom 2026-12-14: the price book sets a home's price and every home of the
# model follows it, unless one home has a price of its own. A storewide sale
# always shows, on the website and in TrueBuild.
RSpec.describe 'One rule for a home\'s price', type: :request do
  let(:company) do
    Company.create!(name: "Co-#{SecureRandom.hex(4)}").tap do |c|
      c.update!(public_inventory_token: SecureRandom.hex(8),
                public_inventory_settings: { 'public_inventory_enabled' => true, 'public_statuses' => %w[available available_to_order] })
      c.tenant_module_overrides.create!(module_key: 'sales.configurator', is_enabled: true)
    end
  end
  let(:location) { company.locations.create!(name: 'Lot') }
  let(:site) { company.websites.create!(location_id: location.id, name: 'One', slug: "one-#{SecureRandom.hex(4)}") }
  let(:user) do
    User.create!(email: "u-#{SecureRandom.hex(4)}@example.com", first_name: 'T', last_name: 'U', password: 'Pass1234!',
                 company_id: company.id, role: 'company_admin')
  end
  let(:headers) { { 'Authorization' => "Bearer #{JsonWebToken.encode(user_id: user.id, company_id: company.id)}", 'Content-Type' => 'application/json' } }

  let(:mfr) { Manufacturer.create!(name: "Champion #{SecureRandom.hex(3)}", industry_type: 'manufactured_home') }
  let(:factory) { mfr.factories.create!(name: 'Topeka', code: "TOP#{SecureRandom.hex(2)}") }
  let(:plan) { CatalogPlan.create!(manufacturer: mfr, factory: factory, series: 'Aspire', name: 'Belvidere') }
  let(:variant) { CatalogPlanVariant.create!(catalog_plan: plan, manufacturer: mfr, model_number: '2856H32392', width_ft: 28, length_ft: 56, building_code: 'HUD') }
  let(:book) { CatalogPriceBook.create!(manufacturer: mfr, factory: factory, name: 'Topeka 2026', status: 'published', published_at: 1.day.ago) }
  let(:group) { CatalogOptionGroup.create!(manufacturer: mfr, factory: factory, key: 'kitchen', name: 'Kitchen', position: 1) }
  let(:fridge) do
    CatalogOption.create!(manufacturer: mfr, group: group, key: "fridge-#{SecureRandom.hex(2)}", name: 'Stainless Fridge', kind: 'upgrade').tap do |o|
      CatalogOptionPrice.create!(price_book: book, option: o, dealer_cost: 1_000)
    end
  end

  before do
    CatalogVariantPrice.create!(price_book: book, variant: variant, net_base_price: 80_000)
    factory.update!(truebuild_released_at: Time.current)
    company.dealer_factories.create!(factory: factory)
    company.dealer_markup_rules.create!(scope_type: 'all', markup_type: 'percent', value: 25) # 100,000
    allow(Truebuild::ModelList).to receive(:trueview_ready).and_wrap_original { |_, ids| ids.to_set }
  end

  def home(attrs = {})
    Vehicle.create!({ company: company, year: 2026, make: 'Champion', model: 'Belvidere', vin: "VIN#{SecureRandom.hex(6).upcase}",
                      status: 'available_to_order', is_deleted: false, listing_type: 'manufactured_home', bedrooms: 3, bathrooms: 2,
                      catalog_plan_variant_id: variant.id }.merge(attrs))
  end

  def sale!(attrs = {})
    put '/api/v1/storewide_sale', headers: headers, params: { storewide_sale: { active: true, discount_type: '% of Home Price', discount_value: 10,
                                                                                label: 'Holiday Sale' }.merge(attrs) }.to_json
    expect(response).to have_http_status(:ok)
    company.reload
  end

  def price!(vehicle, **body)
    put "/api/v1/vehicles/#{vehicle.id}/asking_price", params: body.to_json, headers: headers
    JSON.parse(response.body)
  end

  def row(vehicle)
    get "/api/v1/websites/#{site.id}/inventory_homes", headers: headers
    JSON.parse(response.body)['items'].find { |i| i['id'] == vehicle.id }
  end

  def public_home(vehicle)
    get '/public/inventory', params: { token: company.public_inventory_token, website_id: site.id }
    JSON.parse(response.body)['items'].find { |i| i['id'] == vehicle.id }
  end

  def public_get(path, **params)
    get "/public/truebuild/#{path}", params: { token: company.public_inventory_token, website_id: site.id, **params }
    expect(response).to have_http_status(:ok)
    JSON.parse(response.body)
  end

  describe 'changing a price' do
    it 'typed for the model goes to the price book and to every home that follows it' do
      one = home
      two = home
      own = home(msrp: 125_000)
      expect(row(one)['pricing']).to include('amount' => 100_000.0, 'follows_book' => true, 'edit' => 'model', 'homes' => 2)

      body = price!(one, scope: 'model', amount: '110,000')
      expect(body).to include('price' => 110_000.0, 'follows_book' => true, 'homes_following' => 2, 'homes_overriding' => 1)
      expect(one.reload.msrp).to be_nil
      expect(row(two)['pricing']).to include('amount' => 110_000.0, 'follows_book' => true)
      expect(row(own)['pricing']).to include('amount' => 125_000.0, 'follows_book' => false, 'book_price' => 110_000.0, 'edit' => 'home')
    end

    it 'typed for one home overrides the price book, and syncing drops the override' do
      unit = home
      other = home
      expect(price!(unit, scope: 'home', amount: 95_000)).to include('price' => 95_000.0, 'follows_book' => false)
      expect(row(other)['pricing']['amount']).to eq(100_000.0)

      expect(price!(unit, scope: 'price_book')).to include('price' => 100_000.0, 'follows_book' => true)
      expect(unit.reload.msrp).to be_nil
    end

    it 'setting an overridden home as the model price leaves that home following' do
      unit = home(msrp: 97_000, sale_price: 97_000)
      expect(price!(unit, scope: 'model', amount: 97_000)).to include('price' => 97_000.0, 'follows_book' => true)
      expect(unit.reload).to have_attributes(msrp: nil, sale_price: nil)
    end

    it 'the price book price typed on a home is no override' do
      expect(price!(home, scope: 'home', amount: 100_000)).to include('follows_book' => true)
    end

    it 'a home with no price book just takes the price' do
      unit = home(catalog_plan_variant_id: nil)
      expect(row(unit)['pricing']).to include('amount' => nil, 'follows_book' => false, 'edit' => 'home')
      expect(price!(unit, scope: 'home', amount: 88_000)).to include('price' => 88_000.0, 'follows_book' => false)
      price!(unit, scope: 'model', amount: 1)
      expect(response).to have_http_status(:unprocessable_entity)
    end

    it 'shows the sale price of an old home that has no asking price' do
      unit = home(catalog_plan_variant_id: nil)
      unit.update_columns(sale_price: 61_561, special_discount_enabled: true, discount_type: '% of Home Price', discount_value: 3)
      expect(row(unit)['pricing']).to include('amount' => 61_561.0, 'edit' => 'home')
    end

    it 'needs price list permission for the model, and refuses another company\'s home' do
      allow_any_instance_of(Api::V1::VehiclesController).to receive(:authorize_action!).and_wrap_original do |m, res, action|
        next true unless res.to_s == 'company_settings'

        m.receiver.render(json: { error: 'Permission denied' }, status: :forbidden)
        false
      end
      price!(home, scope: 'model', amount: 1)
      expect(response).to have_http_status(:forbidden)
      expect(company.dealer_markup_rules.where(markup_type: 'manual')).to be_empty

      stranger = Vehicle.create!(company: Company.create!(name: 'Other'), year: 2024, make: 'X', model: 'Y', vin: "V#{SecureRandom.hex(6)}", status: 'available')
      price!(stranger, scope: 'home', amount: 1)
      expect(response).to have_http_status(:not_found)
    end

    it 'add-ons on a home with no asking price do not stand in for its price' do
      unit = home
      unit.inventory_packages.create!(name: 'Skirting', price: 5_000, include_in_total: true)
      expect(Truebuild::InventoryPricing.new(company).list_price(unit.reload)).to include(amount: 100_000.0, source: 'book')
    end
  end

  describe 'a storewide sale and "Show asking prices"' do
    before { site.update!(inventory_settings: { 'show_prices' => false, 'price_list_held' => true, 'featured_price_held' => true }) }

    it 'shows prices while it runs and goes back to the dealer\'s setting after' do
      unit = home
      expect(public_home(unit)['price']).to be_nil
      sale!
      expect(public_home(unit)).to include('price' => 90_000.0, 'price_before_sale' => 100_000.0)
      get "/api/v1/websites/#{site.id}/inventory_settings", headers: headers
      expect(JSON.parse(response.body)['settings']).to include('show_prices' => true, 'on_for_sale' => true, 'own_show_prices' => false,
                                                               'price_list_held' => false, 'featured_price_held' => false)

      # Saving something else during the sale must not turn the setting on for good.
      put "/api/v1/websites/#{site.id}/inventory_settings", headers: headers, params: { inventory_settings: { hide_serial_numbers: true } }.to_json
      expect(JSON.parse(response.body)['price_display_changed']).to be_nil
      expect(site.reload.inventory_settings).to include('show_prices' => false, 'price_list_held' => true, 'featured_price_held' => true)

      sale!(active: false)
      expect(public_home(unit)['price']).to be_nil
    end

    it 'shows nothing before the day it starts' do
      unit = home
      sale!(starts_on: 5.days.from_now.to_date.iso8601)
      expect(public_home(unit)['price']).to be_nil
    end
  end

  describe 'TrueBuild' do
    it 'shows the sale price beside the price before it, with options at full price, as the deal sheet does' do
      unit = home
      sale!
      expect(public_get("homes/#{unit.id}")).to include('base_price' => 90_000.0, 'regular_price' => 100_000.0,
                                                        'sale' => { 'label' => 'Holiday Sale', 'ends_on' => nil })
      expect(public_get("homes/#{unit.id}").keys).not_to include('home_retail', 'starting_retail')
      expect(public_get("models/#{variant.id}")).to include('base_price' => 90_000.0, 'regular_price' => 100_000.0)

      priced = Truebuild::BuyerCatalog.new(company, variant, vehicle: unit.reload).price([fridge.id])
      expect(priced).to include(total: 91_250.0, regular_total: 101_250.0)
      expect(priced[:lines].sum { |l| l[:retail] }).to eq(91_250.0)

      expect(Truebuild::DealBuild.starting_discounts(company, variant, unit)).to include('sale_pct' => 10.0)
    end

    it 'starts a deal sheet at the price typed on a home still to order' do
      unit = home(msrp: 120_000)
      deal = company.deals.create!(name: 'D', account: company.accounts.create!(name: 'Buyer'), vehicle: unit)
      Truebuild::DealBuild.start(deal: deal, variant: variant, vehicle: unit)
      line = deal.home_builds.first.lines.find { |l| l.kind == 'base' }
      expect(line.unit_retail.to_f).to eq(120_000.0)
    end

    it 'lists models at the sale price, and as before once it ends' do
      company.dealer_catalog_terms.create!(price_display: 'full')
      model = -> { public_get('models')['models'].first }
      expect(model.call).to include('starting_price' => 100_000.0, 'regular_price' => nil)
      sale!
      expect(model.call).to include('starting_price' => 90_000.0, 'regular_price' => 100_000.0)
      expect(model.call).not_to have_key('cheapest')
      sale!(active: false)
      expect(model.call).to include('starting_price' => 100_000.0, 'regular_price' => nil)
    end

    it 'uses a home\'s own price and own sale, and leaves out a home taken off the sale' do
      company.dealer_catalog_terms.create!(price_display: 'full')
      site.update!(inventory_settings: { 'show_prices' => true })
      sale!
      own = home(msrp: 120_000, special_discount_enabled: true, discount_type: '$ Flat Amount', discount_value: 5_000)
      expect(public_get("homes/#{own.id}")).to include('base_price' => 115_000.0, 'regular_price' => 120_000.0)
      off = home
      off.update!(special_discount_enabled: false)
      expect(off.reload.special_discount_source).to eq('excluded')
      expect(public_get("homes/#{off.id}")).to include('base_price' => 100_000.0, 'regular_price' => nil)
    end

    it 'puts the sale on a quote as the home\'s discount' do
      unit = home
      sale!
      price = Truebuild::BuyerCatalog.new(company, variant, vehicle: unit.reload).price([fridge.id])
      account = company.accounts.create!(name: 'Buyer')
      contact = company.contacts.create!(first_name: 'B', last_name: 'C', account: account)
      design = company.truebuild_designs.create!(variant: variant, vehicle: unit, option_ids: [fridge.id], name: 'Belvidere', contact: contact, account: account,
                                                 buyer_email: 'b@example.com', price_book: book,
                                                 price_snapshot: { 'show_prices' => true, 'total' => price[:total], 'lines' => price[:lines] }.deep_stringify_keys)
      post "/api/v1/truebuild_designs/#{design.id}/quote", headers: headers
      expect(response).to have_http_status(:created)
      quote = company.quotes.last
      expect(quote.items.size).to eq(2)
      expect(quote.items.first).to include('unit_price' => '100000.0', 'discount' => 10_000.0, 'discount_type' => 'fixed')
      expect(quote.total.to_f).to eq(91_250.0)
    end
  end
end
