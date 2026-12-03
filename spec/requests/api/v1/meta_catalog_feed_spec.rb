# frozen_string_literal: true

require 'rails_helper'
require 'csv'

# Commerce Manager takes CSV, TSV, XML (RSS/ATOM) or XLSX, and validates the
# URL before it ever fetches. The feed used to serve JSON, so adding it as a
# data source failed with "URL does not link to supported file".
RSpec.describe 'Api::V1::MetaCatalog feed', type: :request do
  let(:company) do
    Company.create!(name: "Co-#{SecureRandom.hex(4)}", industry: 'manufactured_housing')
  end
  # Meta requires a link and an image on every item, so a home without both is
  # deliberately held back. This one is complete.
  let!(:intake_form) do
    company.intake_forms.create!(name: 'Get Info', is_active: true, schema: {})
  end

  let!(:home) do
    company.vehicles.create!(
      year: 2024, make: 'Clayton', model: 'Ridgeview',
      vin: "VIN#{SecureRandom.hex(6).upcase}",
      photo_url: 'https://example.com/ridgeview.jpg',
      status: 'available', sale_price: 129_900, is_deleted: false
    )
  end

  before do
    company.update!(meta_catalog_token: 'feed-token') if company.meta_catalog_token.blank?
  end

  # A home's own page is only linked when the app has a public origin
  # (APP_URL or FRONTEND_URL). Those came from a developer's gitignored .env,
  # so on a machine without one every link fell back to the enquiry form and
  # the landing specs failed. Pin the origin so the specs test the code.
  around do |example|
    saved = ENV.to_h.slice('APP_URL', 'FRONTEND_URL')
    ENV.delete('APP_URL')
    ENV['FRONTEND_URL'] = 'https://app.example.test'
    example.run
  ensure
    ENV.delete('APP_URL')
    ENV.delete('FRONTEND_URL')
    saved.each { |k, v| ENV[k] = v }
  end

  def feed_get(suffix = '.csv', params = { token: 'feed-token' })
    get "/api/v1/meta/catalog/#{company.id}/feed#{suffix}", params: params
  end

  it 'serves CSV by default, which is what Meta can read' do
    feed_get

    expect(response).to have_http_status(:ok)
    expect(response.media_type).to eq('text/csv')
  end

  it 'leads with Meta\'s column headers' do
    feed_get

    header = CSV.parse(response.body).first
    expect(header.first(8)).to eq(
      %w[id title description availability condition price link image_link]
    )
  end

  it 'emits one row per home, with the values Meta expects' do
    feed_get

    rows = CSV.parse(response.body, headers: true)
    expect(rows.length).to eq(1)
    row = rows.first
    expect(row['id']).to eq("unit-#{home.id}")
    expect(row['availability']).to eq('in stock')
    expect(row['price']).to eq('129900.00 USD')
  end

  it 'keeps a dash out of the product title, which shows in the dealer ads' do
    feed_get

    title = CSV.parse(response.body, headers: true).first['title']
    expect(title).not_to include('—')
    expect(title).not_to include('–')
  end

  it 'still serves JSON when asked, for our own preview' do
    feed_get('.json')

    expect(response.media_type).to eq('application/json')
    expect(JSON.parse(response.body).first['id']).to eq("unit-#{home.id}")
  end

  it 'refuses a request with no token' do
    get "/api/v1/meta/catalog/#{company.id}/feed.csv"

    expect(response).to have_http_status(:unauthorized)
  end

  it 'refuses a request with the wrong token' do
    feed_get('.csv', { token: 'nope' })

    expect(response).to have_http_status(:unauthorized)
  end

  # Meta rejects a whole item for one empty required field and reports it back
  # in the feed's issue log. Sending a row we already know is incomplete only
  # produces an error report, so it is held back and surfaced in settings.
  describe 'incomplete homes' do
    it 'leaves out a home with no price' do
      company.vehicles.create!(
        year: 2026, make: 'Fairmont', model: 'Asdfds',
        vin: "VIN#{SecureRandom.hex(6).upcase}",
        photo_url: 'https://example.com/fairmont.jpg',
        status: 'available', sale_price: nil, is_deleted: false
      )

      feed_get

      ids = CSV.parse(response.body, headers: true).map { |r| r['id'] }
      expect(ids).to eq(["unit-#{home.id}"])
    end

    it 'leaves out a home with no image' do
      no_image = company.vehicles.create!(
        year: 2026, make: 'Skyline', model: 'Prairie Dune',
        vin: "VIN#{SecureRandom.hex(6).upcase}",
        status: 'available', sale_price: 90_000, is_deleted: false
      )

      feed_get

      ids = CSV.parse(response.body, headers: true).map { |r| r['id'] }
      expect(ids).not_to include("unit-#{no_image.id}")
    end

    # Easy Homesource, 2026-12-03: homes priced only by their base asking price
    # (the price their website card shows) were held back as "needs price".
    it 'sends the base asking price when there is no sale price' do
      base_only = company.vehicles.create!(
        year: 2026, make: 'Cavco', model: 'Paxton',
        vin: "VIN#{SecureRandom.hex(6).upcase}",
        photo_url: 'https://example.com/paxton.jpg',
        status: 'available', sale_price: nil, msrp: 180_000, is_deleted: false
      )

      feed_get

      row = CSV.parse(response.body, headers: true).find { |r| r['id'] == "unit-#{base_only.id}" }
      expect(row['price']).to eq('180000.00 USD')
      expect(row['custom_label_2']).to eq('150k_plus')
    end

    it 'never sends a rent price as the price' do
      rent_only = company.vehicles.create!(
        year: 2026, make: 'Cavco', model: 'Rental',
        vin: "VIN#{SecureRandom.hex(6).upcase}",
        photo_url: 'https://example.com/rental.jpg',
        status: 'available', sale_price: nil, rent_price: 1_200, is_deleted: false
      )

      feed_get

      ids = CSV.parse(response.body, headers: true).map { |r| r['id'] }
      expect(ids).not_to include("unit-#{rent_only.id}")
    end

    # Meta fetches the image itself and cannot resolve a bare path.
    it 'sends an uploaded photo saved as a path as a full URL' do
      home.update_columns(photo_url: '/uploads/1/vehicles/a.png', images: ['https://example.com/b.jpg'])

      feed_get

      row = CSV.parse(response.body, headers: true).find { |r| r['id'] == "unit-#{home.id}" }
      expect(row['image_link']).to eq('http://www.example.com/uploads/1/vehicles/a.png')
      expect(row['additional_image_link']).to eq('https://example.com/b.jpg')
    end

    it "uses the catalog model's photos for a home with none of its own" do
      mfr = Manufacturer.create!(name: "Mfr #{SecureRandom.hex(3)}", industry_type: 'manufactured_home')
      factory = mfr.factories.create!(name: 'Plant', code: "PL#{SecureRandom.hex(2)}")
      plan = CatalogPlan.create!(manufacturer: mfr, factory: factory, series: 'Aspire', name: 'Model')
      variant = CatalogPlanVariant.create!(
        catalog_plan: plan, manufacturer: mfr, model_number: '2856H32392',
        media: { 'photos' => [{ 'url' => 'https://cdn.example.com/model.jpg' }] }
      )
      home.update_columns(photo_url: nil, images: [], catalog_plan_variant_id: variant.id)

      feed_get

      row = CSV.parse(response.body, headers: true).find { |r| r['id'] == "unit-#{home.id}" }
      expect(row['image_link']).to eq('https://cdn.example.com/model.jpg')
    end

    # An empty string is truthy in Ruby, so `condition || 'new'` left it blank
    # and Meta rejected the item for a missing required value.
    it 'falls back to new when condition is an empty string' do
      home.update_column(:condition, '')

      feed_get

      row = CSV.parse(response.body, headers: true).find { |r| r['id'] == "unit-#{home.id}" }
      expect(row['condition']).to eq('new')
    end
  end

  # A dealer should know a status will send nothing before ticking it, not
  # after Meta bounces the items. Available to Order homes rarely have a price.
  describe 'GET /api/v1/meta/catalog/info' do
    let(:user) do
      User.create!(email: "u-#{SecureRandom.hex(4)}@example.com", first_name: 'T', last_name: 'U',
                   password: 'Pass1234!', company_id: company.id, role: 'platform_admin')
    end
    let(:auth) do
      { 'Authorization' => "Bearer #{JsonWebToken.encode(user_id: user.id, company_id: company.id)}",
        'Content-Type' => 'application/json' }
    end

    let!(:no_price) do
      company.vehicles.create!(
        year: 2026, make: 'Fairmont', model: 'Asdfds',
        vin: "VIN#{SecureRandom.hex(6).upcase}",
        photo_url: 'https://example.com/f.jpg',
        status: 'available_to_order', sale_price: nil, is_deleted: false
      )
    end

    it 'counts what cannot be sent against the status it belongs to' do
      get '/api/v1/meta/catalog/info', headers: auth

      catalog = JSON.parse(response.body)['catalog']
      expect(catalog['excluded_by_status']['available_to_order']).to eq(1)
      expect(catalog['eligible_by_status']['available_to_order'].to_i).to eq(0)
    end

    # Counted across every status, not just the selected ones, or the warning
    # only appears once the damage is done.
    it 'counts a status the dealer has not selected' do
      get '/api/v1/meta/catalog/info', headers: auth

      catalog = JSON.parse(response.body)['catalog']
      expect(catalog['statuses']).not_to include('available_to_order')
      expect(catalog['excluded_by_status']['available_to_order']).to eq(1)
    end

    it 'counts only selected statuses as active' do
      get '/api/v1/meta/catalog/info', headers: auth

      expect(JSON.parse(response.body)['catalog']['active_count']).to eq(1)
    end

    # Ticking a status used to answer with every home in the chosen statuses,
    # held-back ones included, so the Matching Homes box jumped until reload.
    it 'returns the same active count from saving statuses as info does' do
      patch '/api/v1/meta/catalog/settings', headers: auth,
            params: { statuses: %w[available available_to_order] }.to_json

      saved = JSON.parse(response.body)['catalog']['active_count']
      get '/api/v1/meta/catalog/info', headers: auth
      expect(saved).to eq(1)
      expect(saved).to eq(JSON.parse(response.body)['catalog']['active_count'])
    end

    it 'lists held-back homes only for the selected statuses' do
      get '/api/v1/meta/catalog/info', headers: auth

      ids = JSON.parse(response.body)['catalog']['excluded'].map { |e| e['id'] }
      expect(ids).not_to include("unit-#{no_price.id}")
    end

    # The feed can look perfectly healthy while every ad click 403s, because
    # homes are only viewable publicly while this flag is on. Surfacing it in
    # settings beats discovering it from a shopper hitting an error.
    it 'reports whether public inventory is switched on' do
      get '/api/v1/meta/catalog/info', headers: auth

      expect(JSON.parse(response.body)['catalog']).to have_key('public_inventory_enabled')
    end

    it 'reports it as off when the company has it disabled' do
      company.update!(public_inventory_enabled: false)

      get '/api/v1/meta/catalog/info', headers: auth

      expect(JSON.parse(response.body)['catalog']['public_inventory_enabled']).to be false
    end

    # Preview Feed shows the data Meta reads, which answers nothing about what
    # a shopper lands on. Hand back the real link off a home Meta will accept,
    # rather than letting the frontend rebuild the URL and preview a guess.
    it 'offers a real listing link to preview' do
      get '/api/v1/meta/catalog/info', headers: auth

      sample = JSON.parse(response.body)['catalog']['sample_listing']
      expect(sample['link']).to include("/public/inventory/#{home.id}")
      expect(sample['title']).to be_present
    end

    it 'offers nothing to preview when no home would be sent' do
      home.update!(sale_price: nil)

      get '/api/v1/meta/catalog/info', headers: auth

      expect(JSON.parse(response.body)['catalog']['sample_listing']).to be_nil
    end

    # A home in a status the dealer has not selected is not in the feed, so
    # previewing it would show something no ad will ever link to.
    it 'never samples a home from an unselected status' do
      get '/api/v1/meta/catalog/info', headers: auth

      sample = JSON.parse(response.body)['catalog']['sample_listing']
      expect(sample['link']).not_to include("/public/inventory/#{no_price.id}")
    end

    # Choosing automatically is a fair default and a poor thing to be stuck
    # with: the resolver only reads a form's name, so a form called "Contact Us"
    # that asks for nothing but a first name wins over a well-built one, and the
    # dealer collects leads they cannot reply to.
    describe 'choosing the form' do
      let!(:better_form) do
        company.intake_forms.create!(name: 'Home Inquiry', is_active: true, schema: [])
      end

      it 'lists the active forms to choose from' do
        get '/api/v1/meta/catalog/info', headers: auth

        names = JSON.parse(response.body)['catalog']['lead_forms'].map { |f| f['name'] }
        expect(names).to include('Home Inquiry')
      end

      it 'says when nobody has chosen and the resolver picked' do
        get '/api/v1/meta/catalog/info', headers: auth

        expect(JSON.parse(response.body)['catalog']['lead_form_is_automatic']).to be true
      end

      it 'uses the dealer pick over the resolver' do
        patch '/api/v1/meta/catalog/settings', headers: auth,
              params: { statuses: ['available'], lead_form_id: better_form.id }.to_json

        get '/api/v1/meta/catalog/info', headers: auth
        catalog = JSON.parse(response.body)['catalog']
        expect(catalog['lead_form_id']).to eq(better_form.id)
        expect(catalog['lead_form_is_automatic']).to be false
      end

      it 'puts the chosen form on every link in the feed' do
        patch '/api/v1/meta/catalog/settings', headers: auth,
              params: { statuses: ['available'], lead_form_id: better_form.id }.to_json

        feed_get
        link = CSV.parse(response.body, headers: true).first['link']
        expect(link).to include("lead_form_id=#{better_form.id}")
      end

      it 'clears the pick when sent a blank, handing the choice back' do
        patch '/api/v1/meta/catalog/settings', headers: auth,
              params: { statuses: ['available'], lead_form_id: better_form.id }.to_json
        patch '/api/v1/meta/catalog/settings', headers: auth,
              params: { statuses: ['available'], lead_form_id: '' }.to_json

        get '/api/v1/meta/catalog/info', headers: auth
        expect(JSON.parse(response.body)['catalog']['lead_form_is_automatic']).to be true
      end

      it 'ignores a form belonging to another company' do
        other = Company.create!(name: "Other-#{SecureRandom.hex(3)}")
        theirs = other.intake_forms.create!(name: 'Theirs', is_active: true, schema: [])

        patch '/api/v1/meta/catalog/settings', headers: auth,
              params: { statuses: ['available'], lead_form_id: theirs.id }.to_json

        get '/api/v1/meta/catalog/info', headers: auth
        expect(JSON.parse(response.body)['catalog']['lead_form_id']).not_to eq(theirs.id)
      end

      # A deleted or deactivated pick must not leave every item without a link.
      it 'falls back when the chosen form is deactivated' do
        patch '/api/v1/meta/catalog/settings', headers: auth,
              params: { statuses: ['available'], lead_form_id: better_form.id }.to_json
        better_form.update!(is_active: false)

        feed_get
        expect(CSV.parse(response.body, headers: true).first['link']).to match(/lead_form_id=\d+/)
      end
    end
  end

  # Every home used to point at the same bare enquiry form, so a shopper who
  # clicked a specific home landed somewhere that never mentioned it.
  describe 'where an ad click lands' do
    before { company.update!(public_inventory_enabled: true, public_inventory_token: 'inv-token') }

    def link_for(id = home.id)
      feed_get
      CSV.parse(response.body, headers: true).find { |r| r['id'] == "unit-#{id}" }&.fetch('link')
    end

    it 'points at the home its own public page' do
      expect(link_for).to include("/public/inventory/#{home.id}")
    end

    it 'carries what that page needs to load' do
      link = link_for
      expect(link).to include('token=inv-token')
      expect(link).to include("company_id=#{company.id}")
    end

    it 'attaches a lead form so the page shows it inline' do
      expect(link_for).to match(/lead_form_id=\d+/)
    end

    it 'keeps the campaign UTMs, so attribution is unaffected' do
      link = link_for
      expect(link).to include('utm_source=facebook')
      expect(link).to include('utm_medium=catalog_ad')
    end

    # The page answers 403 with public inventory off, so the click would be
    # wasted. Better a generic form than an error.
    it 'falls back to the enquiry form when public inventory is off' do
      company.update!(public_inventory_enabled: false)

      link = link_for
      expect(link).not_to include('/public/inventory/')
      expect(link).to include('/f/')
    end

    it 'falls back when the company has no inventory token' do
      company.update!(public_inventory_token: nil)

      expect(link_for).not_to include('/public/inventory/')
    end
  end

  # custom_label_3 read location_city, which is populated on almost no home, so
  # the label was empty and a per-location product set had nothing to filter on.
  describe 'the location label' do
    it 'carries the rooftop name so a product set can filter by it' do
      location = company.locations.create!(name: 'Aurora Sales Center',
                                           code: "AUR-#{SecureRandom.hex(2)}", active: true)
      home.update!(location_id: location.id)

      feed_get

      row = CSV.parse(response.body, headers: true).find { |r| r['id'] == "unit-#{home.id}" }
      expect(row['custom_label_3']).to eq('aurora_sales_center')
    end

    it 'is left empty for a home with no rooftop' do
      home.update!(location_id: nil)

      feed_get

      row = CSV.parse(response.body, headers: true).find { |r| r['id'] == "unit-#{home.id}" }
      expect(row['custom_label_3'].to_s).to eq('')
    end
  end

  # A home priced only by the markup, at a dealer who hides prices from
  # buyers (Easy Homesource, 2026-12-03). Meta needs a price, so the dealer
  # chooses whether those prices go to Facebook anyway.
  describe 'marked-up prices the dealer hides from buyers' do
    let(:user) do
      User.create!(email: "u-#{SecureRandom.hex(4)}@example.com", first_name: 'T', last_name: 'U',
                   password: 'Pass1234!', company_id: company.id, role: 'platform_admin')
    end
    let(:auth) do
      { 'Authorization' => "Bearer #{JsonWebToken.encode(user_id: user.id, company_id: company.id)}",
        'Content-Type' => 'application/json' }
    end
    let!(:book_home) do
      mfr = Manufacturer.create!(name: "Mfr #{SecureRandom.hex(3)}", industry_type: 'manufactured_home')
      factory = mfr.factories.create!(name: 'Plant', code: "PL#{SecureRandom.hex(2)}")
      plan = CatalogPlan.create!(manufacturer: mfr, factory: factory, series: 'Aspire', name: 'Model')
      variant = CatalogPlanVariant.create!(catalog_plan: plan, manufacturer: mfr, model_number: '2856H32392')
      company.vehicles.create!(
        year: 2026, make: 'Cavco', model: 'Atmos',
        vin: "VIN#{SecureRandom.hex(6).upcase}",
        photo_url: 'https://example.com/atmos.jpg', catalog_plan_variant_id: variant.id,
        status: 'available', sale_price: nil, is_deleted: false
      )
    end

    before do
      company.dealer_catalog_terms.create!(manufacturer_id: nil, price_display: 'hidden')
      allow_any_instance_of(Truebuild::HomePricing).to receive(:marked_up_amount).and_return(154_321.0)
    end

    def feed_ids
      feed_get
      CSV.parse(response.body, headers: true).map { |r| r['id'] }
    end

    it 'holds the home back while prices are hidden' do
      expect(feed_ids).not_to include("unit-#{book_home.id}")
    end

    it 'tells the card why, and how many homes it would add' do
      get '/api/v1/meta/catalog/info', headers: auth

      catalog = JSON.parse(response.body)['catalog']
      expect(catalog['prices_hidden']).to be(true)
      expect(catalog['prices_hidden_reasons']).to include('truebuild')
      expect(catalog['hidden_price_count']).to eq(1)
      expect(catalog['send_hidden_prices']).to be(false)
      held = catalog['excluded'].find { |h| h['vehicle_id'] == book_home.id }
      expect(held['price_hidden']).to be(true)
    end

    it 'sends the price list price once the dealer says to' do
      patch '/api/v1/meta/catalog/settings', params: { statuses: ['available'], send_hidden_prices: true }.to_json,
                                             headers: auth
      expect(JSON.parse(response.body)['catalog']['send_hidden_prices']).to be(true)

      feed_get
      row = CSV.parse(response.body, headers: true).find { |r| r['id'] == "unit-#{book_home.id}" }
      expect(row['price']).to eq('154321.00 USD')
    end

    it 'keeps the choice when only the statuses are saved' do
      patch '/api/v1/meta/catalog/settings', params: { statuses: ['available'], send_hidden_prices: true }.to_json,
                                             headers: auth
      patch '/api/v1/meta/catalog/settings', params: { statuses: ['available'] }.to_json, headers: auth

      expect(feed_ids).to include("unit-#{book_home.id}")
    end
  end

  # Easy Homesource's Timber Creek homes (2026-12-03): no price typed and no
  # price list, so the Pricing tab shows cost + pack x the All homes sliding
  # scale. The feed sends that same figure.
  describe 'a home priced by the All homes rule' do
    let!(:rule) do
      company.dealer_markup_rules.create!(scope_type: 'all', applies_to: 'base_and_options', markup_type: 'sliding',
                                          sliding_multiplier: 85, sliding_curve: 0.454, minimum_markup: 27_368)
    end
    let!(:costed) do
      company.vehicles.create!(
        year: 2026, make: 'Timber Creek', model: 'The Twin Creek',
        vin: "VIN#{SecureRandom.hex(6).upcase}",
        photo_url: 'https://example.com/twin.jpg',
        status: 'available', sale_price: nil, dealer_cost: 108_565, is_deleted: false
      )
    end

    def row_for(v)
      feed_get
      CSV.parse(response.body, headers: true).find { |r| r['id'] == "unit-#{v.id}" }
    end

    it "sends the Pricing tab's marked-up price, in whole dollars, when the dealer shows prices" do
      company.dealer_catalog_terms.create!(manufacturer_id: nil, price_display: 'full')
      expect(row_for(costed)['price']).to eq('156308.00 USD')
    end

    it 'holds it back while the dealer hides prices, and sends it once they say to' do
      company.dealer_catalog_terms.create!(manufacturer_id: nil, price_display: 'hidden')
      expect(row_for(costed)).to be_nil

      Setting.set('Company', company.id, 'meta_catalog_settings', { 'statuses' => ['available'], 'send_hidden_prices' => true })
      expect(row_for(costed)['price']).to eq('156308.00 USD')
    end

    it 'sends nothing for a home with no cost to mark up' do
      company.dealer_catalog_terms.create!(manufacturer_id: nil, price_display: 'full')
      costed.update_columns(dealer_cost: nil)
      expect(row_for(costed)).to be_nil
    end
  end
end
