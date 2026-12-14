# frozen_string_literal: true

require 'rails_helper'

# The DMS Homes list (2026-12-14): Clayton Lewistown's Gem and Independence
# series sit side by side and the list had no way to show one. A home's series
# is its feed's series name, else its catalog model's.
RSpec.describe 'Vehicles series filter', type: :request do
  let(:mfr) { Manufacturer.create!(name: "Clayton #{SecureRandom.hex(3)}", industry_type: 'manufactured_home') }
  let(:company) { Company.create!(name: "Dealer #{SecureRandom.hex(3)}") }
  let(:admin) do
    User.create!(email: "a-#{SecureRandom.hex(4)}@ex.com", first_name: 'A', last_name: 'D', password: 'Pass1234!',
                 company_id: company.id, role: 'company_admin')
  end
  let(:headers) { { 'Authorization' => "Bearer #{JsonWebToken.encode(user_id: admin.id, company_id: company.id)}" } }

  def variant(series, number)
    plan = CatalogPlan.create!(manufacturer: mfr, series: series, name: number, slug: number.parameterize, status: 'active')
    CatalogPlanVariant.create!(manufacturer: mfr, catalog_plan: plan, series: series, model_number: number, building_code: 'HUD', status: 'active')
  end

  def home(attrs = {})
    Vehicle.create!({ company: company, year: 2026, make: 'Clayton', model: 'Home', vin: "VIN#{SecureRandom.hex(6).upcase}",
                      status: 'available', is_deleted: false, listing_type: 'manufactured_home', bedrooms: 3, bathrooms: 2 }.merge(attrs))
  end

  before do
    home(model: 'Jasper', catalog_plan_variant: variant('Gem Series', '56GEM28442AH'))
    home(model: 'Penn', catalog_plan_variant: variant('Independence Series', '56IND28403AH'))
    home(model: 'Fleetwood', champion_series_name: 'Gem Series')
    home(model: 'Plain')
  end

  it 'offers the series as a filter and lists only that series' do
    get '/api/v1/vehicles/facets', headers: headers
    expect(JSON.parse(response.body)['series']).to eq(['Gem Series', 'Independence Series'])

    get '/api/v1/vehicles', params: { series: 'Gem Series', per_page: 50 }, headers: headers
    body = JSON.parse(response.body)
    items = body['vehicles'] || body['items'] || body['data'] || body
    expect(items.map { |v| v['model'] }).to contain_exactly('Jasper', 'Fleetwood')
  end
end
