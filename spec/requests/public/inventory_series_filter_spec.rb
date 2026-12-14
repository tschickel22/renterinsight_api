# frozen_string_literal: true

require 'rails_helper'

# Northern Mobile Homes (2026-12-14) shows Clayton Lewistown's Gem and
# Independence series side by side, and buyers had no way to pick one. A
# home's series is its feed's series name, else its catalog model's.
RSpec.describe 'Public inventory series filter', type: :request do
  let(:company) do
    create(:company).tap do |c|
      c.update!(public_inventory_token: SecureRandom.hex(8),
                public_inventory_settings: { 'public_inventory_enabled' => true })
    end
  end
  let(:manufacturer) { Manufacturer.create!(name: "Clayton #{SecureRandom.hex(3)}", industry_type: 'manufactured_home') }

  def variant(series, number)
    plan = CatalogPlan.create!(manufacturer: manufacturer, series: series, name: number, slug: number.parameterize, status: 'active')
    CatalogPlanVariant.create!(manufacturer: manufacturer, catalog_plan: plan, series: series, model_number: number, building_code: 'HUD', status: 'active')
  end

  def home(attrs = {})
    Vehicle.create!({ company: company, year: 2026, make: 'Clayton', model: 'Home', vin: "VIN#{SecureRandom.hex(6).upcase}",
                      status: 'available', is_deleted: false }.merge(attrs))
  end

  let(:auth) { { token: company.public_inventory_token, company_id: company.id } }

  before do
    home(model: 'Jasper', catalog_plan_variant: variant('Gem Series', '56GEM28442AH'))
    home(model: 'Penn', catalog_plan_variant: variant('Independence Series', '56IND28403AH'))
    home(model: 'Lake Manor', make: 'Skyline Homes', champion_series_name: 'gem series')
    home(model: 'No Series')
  end

  it 'offers each series once and finds its homes, from the feed or the catalog model' do
    get '/public/inventory/filters', params: auth
    expect(JSON.parse(response.body)['series']).to eq(['Gem Series', 'Independence Series'])

    get '/public/inventory', params: auth.merge(series: 'Gem Series', per_page: 50)
    expect(JSON.parse(response.body)['items'].map { |i| i['model'] }).to contain_exactly('Jasper', 'Lake Manor')
    get '/public/inventory', params: auth.merge(series: 'independence series', per_page: 50)
    expect(JSON.parse(response.body)['items'].map { |i| i['model'] }).to eq(['Penn'])
  end
end
