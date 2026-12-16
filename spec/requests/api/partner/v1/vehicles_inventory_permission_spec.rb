# frozen_string_literal: true

require 'rails_helper'

# Northern Mobile Homes, 2026-12-15: a dealer wanted an inventory feed through
# an API key and the key screen had no Inventory switch. The vehicles endpoint
# checked a "vehicles" permission that no key could ever be saved with, since
# the app calls it "inventory". Every key, Factory Direct's included, got 403.
RSpec.describe 'Api::Partner::V1 vehicles with an inventory key', type: :request do
  let(:company) { Company.create!(name: "Co-#{SecureRandom.hex(4)}", industry: 'manufactured_housing') }
  let(:creator) do
    User.create!(email: "c-#{SecureRandom.hex(4)}@example.com", first_name: 'C', last_name: 'R',
                 password: 'Pass1234!', company_id: company.id, role: 'platform_admin')
  end
  let!(:home) do
    company.vehicles.create!(listing_type: 'manufactured_home', status: 'available', year: 2024,
                             make: 'Fleetwood', model: 'Aspire', serial_number: "SN-#{SecureRandom.hex(4)}", bedrooms: 3, bathrooms: 2.0)
  end

  before do
    %w[inventory crm leads].each do |k|
      Resource.find_or_create_by!(key: k) { |r| r.name = k.titleize; r.active = true }
    end
  end

  def key_with(permissions)
    ApiKey.create!(company: company, name: 'Feed', created_by_user: creator, rate_limit: 1000,
                   permissions: permissions)
  end

  def auth(key)
    { 'Authorization' => "Bearer #{key.key}", 'Content-Type' => 'application/json' }
  end

  it 'lists homes for a key granted inventory read' do
    get '/api/partner/v1/vehicles', headers: auth(key_with('inventory' => ['read']))

    expect(response).to have_http_status(:ok)
    expect(JSON.parse(response.body)['data'].map { |v| v['id'] }).to include(home.id)
  end

  it 'refuses to create a home with read only' do
    post '/api/partner/v1/vehicles', params: { make: 'X' }.to_json,
                                     headers: auth(key_with('inventory' => ['read']))

    expect(response).to have_http_status(:forbidden)
  end

  it 'refuses a key without inventory' do
    get '/api/partner/v1/vehicles', headers: auth(key_with('leads' => %w[read write]))

    expect(response).to have_http_status(:forbidden)
  end

  it 'lets a CRM key read contacts' do
    get '/api/partner/v1/contacts', headers: auth(key_with('crm' => ['read']))

    expect(response).to have_http_status(:ok)
  end
end
