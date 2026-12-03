# frozen_string_literal: true

require 'rails_helper'

# A platform admin starts in the platform's own company after signing in, not in
# the company their user row sits in. Tom's production login sits in company 1,
# a suspended demo, so the switcher used to open on the first tenant A to Z.
RSpec.describe 'Api::Platform tenants home_tenant_id', type: :request do
  let(:demo) { Company.create!(name: "Demo #{SecureRandom.hex(4)}", industry: 'rv', status: 'suspended') }
  let(:platform_admin) do
    User.create!(email: "pa-#{SecureRandom.hex(4)}@example.com", first_name: 'P', last_name: 'A',
                 password: 'Pass1234!', company_id: demo.id, role: 'platform_admin')
  end
  let(:headers) { { 'Authorization' => "Bearer #{JsonWebToken.encode(user_id: platform_admin.id, company_id: demo.id)}" } }

  it 'names the software company carrying the platform brand name' do
    Company.where(industry: 'saas').update_all(industry: 'manufactured_housing')
    Company.create!(name: 'Some Other SaaS', industry: 'saas')
    home = Company.create!(name: " #{Brand.current.name}", industry: 'saas')

    get '/api/platform/tenants', params: { per_page: 1000 }, headers: headers

    expect(response).to have_http_status(:ok)
    expect(JSON.parse(response.body)['home_tenant_id']).to eq(home.id)
  end

  it 'falls back to the oldest live software company' do
    Company.where(industry: 'saas').update_all(industry: 'manufactured_housing')
    first = Company.create!(name: "Internal #{SecureRandom.hex(3)}", industry: 'saas')
    Company.create!(name: "Later #{SecureRandom.hex(3)}", industry: 'saas')

    get '/api/platform/tenants', params: { per_page: 1000 }, headers: headers

    expect(JSON.parse(response.body)['home_tenant_id']).to eq(first.id)
  end
end
