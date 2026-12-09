# frozen_string_literal: true

require 'rails_helper'
require_relative '../support/mcp_connector_helpers'

# Commission plans are company-wide (Tom, 2026-12-09). A plan used to be
# stamped with the header location on create and then hidden from the list
# whenever another location was picked, although it paid at every location
# (CommissionPlan.for_salesperson never looked at location). The column stays
# for now; nothing reads or writes it.
RSpec.describe 'Commission plans are company-wide', type: :request do
  let(:company) { Company.create!(name: "Comm-#{SecureRandom.hex(3)}", industry: 'manufactured_housing', use_rbac_system: false) }
  let(:denver) { company.locations.create!(name: 'Denver Showroom') }
  let(:boulder) { company.locations.create!(name: 'Boulder Lot') }
  let(:admin) do
    company.users.create!(email: "a-#{SecureRandom.hex(3)}@example.com", first_name: 'Ada', last_name: 'Admin',
                          password: 'Pass1234!', role: 'admin', status: 'active')
  end
  let(:auth) { { 'Authorization' => "Bearer #{JsonWebToken.generate_access_token(admin)}" } }
  let(:at_boulder) { auth.merge('X-Location-ID' => boulder.id.to_s) }
  let!(:denver_plan) { company.commission_plans.create!(name: 'Stamped Denver', is_active: true, location_id: denver.id) }

  it 'lists a plan stamped with another location while a location is picked' do
    get '/api/v1/commission-plans', headers: at_boulder
    expect(response).to have_http_status(:ok), response.body
    expect(response.parsed_body['plans'].map { |p| p['id'] }).to include(denver_plan.id)
  end

  it 'counts every plan in the stats whatever location is picked' do
    get '/api/v1/commission-plans/stats', headers: at_boulder
    expect(response).to have_http_status(:ok), response.body
    expect(response.parsed_body['total']).to eq(1)
  end

  it 'does not stamp the header location on a new plan, and ignores a location sent in' do
    post '/api/v1/commission-plans', headers: at_boulder, as: :json,
                                     params: { commission_plan: { name: 'New plan', location_id: denver.id } }
    expect(response).to have_http_status(:created), response.body
    expect(company.commission_plans.find(response.parsed_body['id']).location_id).to be_nil
  end

  it "offers the plan on a deal at another location" do
    buyer = company.contacts.create!(first_name: 'Ana', last_name: 'Buyer')
    deal = company.deals.create!(name: 'Sold', stage: 'proposal', owner_id: admin.id, contact_id: buyer.id,
                                 location_id: boulder.id, selling_price: 100_000, unit_cost: 70_000)
    post "/api/crm/deals/#{deal.id}/commissions/preview", headers: auth, as: :json
    expect(response).to have_http_status(:ok), response.body
    expect(response.parsed_body['availablePlans'].map { |p| p['id'] }).to include(denver_plan.id)
  end

  describe 'through the AI connector', :mcp do
    before do
      seed_rbac!
      TenantModuleOverride.create!(company_id: mcp_company.id, module_key: 'management.commissions', is_enabled: true)
    end

    let(:mcp_company) { connector_company }
    let(:north) { mcp_company.locations.create!(name: 'North') }
    let(:south) { mcp_company.locations.create!(name: 'South') }
    let(:grants) { { 'commission_plans' => %w[read create update], 'commission_components' => %w[read create update] } }
    let(:user) { connector_user(mcp_company, grants, location: north) }
    let(:token) { connect!(user)['access_token'] }
    let!(:south_plan) { mcp_company.commission_plans.create!(name: 'Stamped South', is_active: false, location_id: south.id) }

    it 'lists and reads a plan stamped with a location the person is not at' do
      result, error = call_tool(token, 'list_commission_plans')
      expect(error).to be_falsey
      expect(result['items'].map { |i| i['name'] }).to include('Stamped South')
      expect(result['items'].first).not_to have_key('location')

      _, error = call_tool(token, 'get_commission_plan', id: "commission_plan:#{south_plan.id}")
      expect(error).to be_falsey
    end

    it 'saves a new draft without a location' do
      result, error = call_tool(token, 'create_commission_plan_draft',
                                name: 'Draft', location_id: south.id,
                                components: [{ name: 'Front', component_type: 'percent_of_gross', gross_type: 'front',
                                               rate: 20, applies_to_role: 'primary_salesperson' }])
      expect(error).to be_falsey
      plan = mcp_company.commission_plans.find(result['draft']['id'].delete_prefix('commission_plan:').to_i)
      expect(plan.location_id).to be_nil
      expect(plan.commission_components.pluck(:location_id).uniq).to eq([nil])
    end
  end
end
