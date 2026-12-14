# frozen_string_literal: true

require 'rails_helper'

# A sale over the whole lot (Northern Mobile Homes, 2026-12-14). Inventory,
# Featured Homes and the website must all read one sale on each home, whichever
# screen it was set from.
RSpec.describe 'Storewide sale', type: :request do
  let(:company) do
    Company.create!(name: "Co-#{SecureRandom.hex(4)}").tap do |c|
      c.update!(public_inventory_token: SecureRandom.hex(8), public_inventory_settings: { 'public_inventory_enabled' => true })
    end
  end
  let(:location) { company.locations.create!(name: 'Rochester') }
  let(:user) do
    User.create!(email: "u-#{SecureRandom.hex(4)}@example.com", first_name: 'T', last_name: 'U',
                 password: 'Pass1234!', company_id: company.id, role: 'platform_admin')
  end
  let(:auth_headers) do
    { 'Authorization' => "Bearer #{JsonWebToken.encode(user_id: user.id, company_id: company.id)}", 'Content-Type' => 'application/json' }
  end
  let(:website) do
    company.websites.create!(location_id: location.id, name: 'Northern', slug: "s-#{SecureRandom.hex(4)}",
                             inventory_settings: { 'show_prices' => true })
  end
  let(:body) { JSON.parse(response.body) }

  def home(attrs = {})
    Vehicle.create!({ company: company, year: 2026, make: 'Clayton', model: 'Spinel', vin: "VIN#{SecureRandom.hex(6).upcase}",
                      status: 'available', is_deleted: false, msrp: 141_900 }.merge(attrs))
  end

  def put_sale(attrs = {})
    put '/api/v1/storewide_sale', headers: auth_headers,
                                  params: { storewide_sale: { active: true, discount_type: '% of Home Price', discount_value: 10 }.merge(attrs) }.to_json
  end

  def public_home(vehicle)
    get '/public/inventory/featured', params: { token: company.public_inventory_token, website_id: website.id, statuses: 'available,available_to_order' }
    JSON.parse(response.body)['items'].find { |i| i['id'] == vehicle.id }
  end

  def linked_model(price: 80_000)
    maker = Manufacturer.create!(name: "Clayton Homes #{SecureRandom.hex(3)}", code: "CL#{SecureRandom.hex(3)}", industry_type: 'manufactured_housing')
    plan = CatalogPlan.create!(manufacturer: maker, series: 'Studio', name: 'Onyx', slug: "onyx-#{SecureRandom.hex(4)}")
    variant = CatalogPlanVariant.create!(manufacturer: maker, catalog_plan: plan, model_number: "M#{SecureRandom.hex(3)}", home_type: 'single', building_code: 'HUD')
    allow_any_instance_of(Truebuild::InventoryPricing).to receive(:summary) do |_, v|
      { retail: price.to_f, before_surcharge: false } if v.catalog_plan_variant_id == variant.id
    end
    variant
  end

  it 'puts every home for sale on sale, and taking it off puts prices back' do
    lot = home
    order = home(status: 'available_to_order', msrp: 59_900)
    sold = home(status: 'sold')

    put_sale
    expect(response).to have_http_status(:ok)
    expect(body['homes_changed']).to eq(2)
    expect(body['counts']).to include('total' => 2, 'on_sale' => 2, 'own_sale' => 0)
    expect(lot.reload).to have_attributes(sale_price: 127_710, special_discount_source: 'storewide')
    expect(order.reload.sale_price.to_f).to eq(53_910.0)
    expect(sold.reload.special_discount_enabled).to be_falsey

    put_sale(active: false)
    expect(lot.reload).to have_attributes(special_discount_enabled: false, special_discount_source: nil, sale_price: 141_900, msrp: 141_900)
  end

  it 'changes the amount on homes it covers and leaves a home with its own sale alone' do
    covered = home
    own = home(msrp: 100_000, special_discount_enabled: true, discount_type: '$ Flat Amount', discount_value: 3_000)
    put_sale
    put_sale(discount_value: 15)

    expect(covered.reload).to have_attributes(sale_price: 120_615, special_discount_source: 'storewide')
    expect(own.reload).to have_attributes(sale_price: 97_000, special_discount_source: 'home')
    expect(body['counts']).to include('on_sale' => 1, 'own_sale' => 1)
  end

  it 'counts only homes with a price, and takes in one switched on with no amount' do
    home(msrp: nil)
    blank = home(msrp: 100_000)
    blank.update_columns(special_discount_enabled: true, special_discount_source: nil)
    put_sale
    expect(body['counts']).to include('on_sale' => 1, 'own_sale' => 0, 'no_price' => 1)
    expect(blank.reload.sale_price.to_f).to eq(90_000.0)
  end

  it 'covers only the builders chosen' do
    clayton = home
    other = home(make: 'Commodore')
    put_sale(makes: ['clayton'])
    expect(clayton.reload.special_discount_enabled).to be(true)
    expect(other.reload.special_discount_enabled).to be_falsey

    other.update!(make: 'Clayton')
    expect(other.reload.special_discount_source).to eq('storewide')
    other.update!(make: 'Commodore')
    expect(other.reload).to have_attributes(special_discount_enabled: false, sale_price: 141_900)
  end

  it 'skips a home the dollars off would give away, and takes a new home in' do
    cheap = home(msrp: 4_000)
    put_sale(discount_type: '$ Flat Amount', discount_value: 5_000)
    expect(cheap.reload.special_discount_enabled).to be_falsey
    company.reload
    expect(home(msrp: 50_000).reload.sale_price.to_f).to eq(45_000.0)
  end

  it 'moves with the asking price' do
    v = home
    put_sale
    v.reload.update!(msrp: 150_000)
    expect(v.reload).to have_attributes(sale_price: 135_000, special_discount_source: 'storewide')
  end

  it 'keeps the asking price of an older home priced by sale price alone' do
    v = home(msrp: nil, sale_price: 90_000)
    put_sale
    expect(v.reload).to have_attributes(msrp: 90_000, sale_price: 81_000)
    put_sale(active: false)
    expect(v.reload).to have_attributes(msrp: 90_000, sale_price: 90_000)
  end

  describe 'one home changed by hand' do
    let!(:v) { home(msrp: 100_000) }

    before { put_sale }

    it 'becomes its own sale, and goes back when asked' do
      v.reload.update!(discount_value: 20)
      expect(v.reload).to have_attributes(sale_price: 80_000, special_discount_source: 'home')
      put_sale(discount_value: 12)
      expect(v.reload.sale_price.to_f).to eq(80_000.0)

      put "/api/v1/vehicles/#{v.id}", headers: auth_headers, params: { vehicle: { use_storewide_sale: true } }.to_json
      expect(response).to have_http_status(:ok)
      expect(body.dig('vehicle', 'specialDiscountSource') || body['specialDiscountSource']).to eq('storewide')
      expect(v.reload.sale_price.to_f).to eq(88_000.0)
    end

    it 'stays off sale when someone takes it off, even when the sale changes' do
      v.reload.update!(special_discount_enabled: false)
      v.update!(discount_type: nil)
      v.update!(discount_value: nil)
      put_sale(discount_value: 12)
      expect(v.reload).to have_attributes(special_discount_enabled: false, special_discount_source: 'excluded', sale_price: 100_000)
      expect(body['counts']['excluded']).to eq(1)
    end

    it 'keeps its price while a deal has it, and catches up when it is for sale again' do
      v.reload.update!(status: 'reserved')
      put_sale(active: false)
      expect(v.reload.sale_price.to_f).to eq(90_000.0)
      v.update!(status: 'available')
      expect(v.reload).to have_attributes(special_discount_enabled: false, sale_price: 100_000)
    end

    it 'is not marked as its own sale by an edit to something else' do
      v.reload.update!(description: 'New windows')
      expect(v.reload.special_discount_source).to eq('storewide')
    end
  end

  it 'starts and ends on its days' do
    v = home(msrp: 100_000)
    put_sale(starts_on: (Date.current + 5).iso8601, ends_on: (Date.current + 10).iso8601)
    expect(body['sale']).to include('active' => true, 'running' => false)
    expect(v.reload.special_discount_enabled).to be_falsey

    travel_to(6.days.from_now) { ExpireSalePricesJob.perform_now }
    expect(v.reload.sale_price.to_f).to eq(90_000.0)
    travel_to(13.days.from_now) { ExpireSalePricesJob.perform_now }
    expect(v.reload).to have_attributes(special_discount_enabled: false, special_discount_source: nil, sale_price: 100_000)
  end

  it "puts a home back in the storewide sale when its own sale's end date passes" do
    v = home(msrp: 100_000, special_discount_enabled: true, discount_type: '% of Home Price', discount_value: 25,
             special_discount_ends_on: Date.current + 2)
    put_sale
    expect(v.reload.sale_price.to_f).to eq(75_000.0)
    travel_to(4.days.from_now) { ExpireSalePricesJob.perform_now }
    expect(v.reload).to have_attributes(sale_price: 90_000, special_discount_source: 'storewide')
  end

  it 'refuses a sale with no amount, over 100 percent, or ending before it starts' do
    [{ discount_value: nil }, { discount_value: 100 }, { starts_on: '2026-12-20', ends_on: '2026-12-10' }].each do |bad|
      put_sale(bad)
      expect(response).to have_http_status(:unprocessable_entity)
    end
    expect(StorewideSale.where(company_id: company.id)).to be_empty
  end

  it "never touches another dealer's homes" do
    other = Company.create!(name: "Other-#{SecureRandom.hex(4)}")
    theirs = home(company: other)
    put_sale
    expect(theirs.reload.special_discount_enabled).to be_falsey
  end

  describe 'Featured Homes and inventory show the same sale' do
    let!(:v) { home(msrp: 100_000) }

    def save_picks(rows)
      put "/api/v1/websites/#{website.id}/featured_homes", params: { featured_homes: rows }.to_json, headers: auth_headers
    end

    it 'shows the dealer the sale a home already has before it is picked' do
      v.update!(special_discount_enabled: true, discount_type: '$ Flat Amount', discount_value: 5_000)
      get "/api/v1/websites/#{website.id}/featured_homes/candidate", params: { vehicle_id: v.id }, headers: auth_headers
      expect(body.dig('vehicle', 'pricing')).to include('special_discount_enabled' => true, 'discounted_price' => 95_000.0, 'special_discount_source' => 'home')
      expect(body.dig('vehicle', 'sale_now')).to include('was' => 100_000.0, 'now' => 95_000.0)
    end

    it 'follows a sale set in inventory, and writes one set in Featured Homes back' do
      save_picks([{ vehicle_id: v.id, show_sale: true }])
      put_sale(label: 'Holiday Sale')
      expect(public_home(v)['featured_sale']).to include('was' => 100_000.0, 'now' => 90_000.0, 'callout' => 'Holiday Sale')

      save_picks([{ vehicle_id: v.id, show_sale: true, pricing: { discount_value: 20 } }])
      expect(v.reload).to have_attributes(sale_price: 80_000, special_discount_source: 'home')
      get "/api/v1/vehicles/#{v.id}", headers: auth_headers
      json = body['vehicle'] || body
      expect(json).to include('specialDiscountSource' => 'home', 'salePrice' => 80_000.0)
      expect(json['featuredOn']).to eq([{ 'website_id' => website.id, 'name' => 'Northern', 'show_sale' => true }])

      save_picks([{ vehicle_id: v.id, show_sale: true, pricing: { use_storewide_sale: true } }])
      expect(v.reload.sale_price.to_f).to eq(90_000.0)
    end
  end

  it 'takes the sale off the price book price of a home with no asking price' do
    v = home(msrp: nil, status: 'available_to_order')
    v.update_columns(catalog_plan_variant_id: linked_model.id)
    website.featured_homes.create!(vehicle: v, position: 0, show_sale: true)
    put_sale

    expect(v.reload).to have_attributes(special_discount_source: 'storewide', sale_price: nil, msrp: nil)
    expect(public_home(v)).to include('price' => 72_000.0, 'price_before_sale' => 80_000.0, 'on_sale' => true, 'price_type' => 'sale')
    expect(public_home(v)['featured_sale']).to include('was' => 80_000.0, 'now' => 72_000.0)
    expect(Truebuild::InventoryPricing.new(company).list_price(v)).to include(amount: 72_000.0, source: 'book')
    expect(body['items'].size).to eq(1)

    # "Show asking prices" off: the sale still shows, and nothing once it ends.
    website.update!(inventory_settings: { 'show_prices' => false })
    expect(public_home(v)).to include('price' => 72_000.0, 'price_before_sale' => 80_000.0)
    put_sale(active: false)
    expect(public_home(v)).to include('price' => nil, 'price_before_sale' => nil)
  end

  it 'opens a deal sheet at the storewide sale' do
    variant = linked_model
    put_sale(makes: ['Clayton'])
    company.reload
    expect(Truebuild::DealBuild.starting_discounts(company, variant, nil)['sale_pct']).to eq(0.0)

    v = home(msrp: nil, status: 'available_to_order')
    v.update_columns(catalog_plan_variant_id: variant.id)
    expect(Truebuild::DealBuild.starting_discounts(company, variant, nil)['sale_pct']).to eq(10.0)
    expect(Truebuild::DealBuild.starting_discounts(company, variant, v)['sale_pct']).to eq(10.0)
    v.update!(special_discount_enabled: false)
    expect(Truebuild::DealBuild.starting_discounts(company, variant, v)['sale_pct']).to eq(0.0)
  end
end
