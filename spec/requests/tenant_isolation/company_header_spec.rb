# frozen_string_literal: true

require 'rails_helper'

# The X-Company-ID header picks the company for the platform team only. Three
# controllers read it themselves instead of asking current_company_id, so a
# dealer's own login could name another dealer (found 2026-12-14).
RSpec.describe 'X-Company-ID from a dealer login', type: :request do
  let(:mine) { Company.create!(name: "Mine-#{SecureRandom.hex(4)}") }
  let(:theirs) { Company.create!(name: "Theirs-#{SecureRandom.hex(4)}") }

  def headers_for(role, company: mine, as: theirs)
    user = User.create!(email: "u-#{SecureRandom.hex(4)}@example.com", first_name: 'T', last_name: 'S',
                        password: 'Pass1234!', company_id: company.id, role: role)
    { 'Authorization' => "Bearer #{JsonWebToken.encode(user_id: user.id, company_id: company.id)}",
      'Content-Type' => 'application/json', 'X-Company-ID' => as.id.to_s }
  end

  it "cannot see, add, change or delete another company's lead sources" do
    headers = headers_for('company_admin')
    source = theirs.sources.create!(name: 'Their Source')
    mine.sources.create!(name: 'My Source')

    get '/api/crm/sources', headers: headers
    expect(response).to have_http_status(:ok)
    expect(response.parsed_body.pluck('name')).to include('My Source')
    expect(response.parsed_body.pluck('name')).not_to include('Their Source')

    post '/api/crm/sources', headers: headers, params: { source: { name: 'Added' } }.to_json
    expect(response).to have_http_status(:created)
    expect(Source.find_by!(name: 'Added').company_id).to eq(mine.id)

    patch "/api/crm/sources/#{source.id}", headers: headers, params: { source: { name: 'Changed' } }.to_json
    expect(response).to have_http_status(:not_found)
    delete "/api/crm/sources/#{source.id}", headers: headers
    expect(response).to have_http_status(:not_found)
    expect(source.reload.name).to eq('Their Source')
  end

  # 'tenant' and 'admin' are older dealer roles, not the platform team.
  %w[company_admin tenant admin].each do |role|
    describe "a #{role}" do
      let(:headers) { headers_for(role) }

      it "gets its own company's settings" do
        get '/api/settings/tenant_basic', headers: headers
        expect(response).to have_http_status(:ok)
        expect(response.body).to include(mine.name)
        expect(response.body).not_to include(theirs.name)
      end

      it "gets its own company's intake forms" do
        theirs.intake_forms.create!(name: 'Their Form')
        mine.intake_forms.create!(name: 'My Form')
        get '/api/crm/intake/forms', headers: headers
        expect(response).to have_http_status(:ok)
        expect(response.body).to include('My Form')
        expect(response.body).not_to include('Their Form')
      end
    end
  end

  it 'still lets a platform admin switch company' do
    theirs.sources.create!(name: 'Their Source')
    theirs.intake_forms.create!(name: 'Their Form')
    headers = headers_for('platform_admin')

    get '/api/crm/sources', headers: headers
    expect(response.body).to include('Their Source')
    get '/api/settings/tenant_basic', headers: headers
    expect(response.body).to include(theirs.name)
    get '/api/crm/intake/forms', headers: headers
    expect(response.body).to include('Their Form')
  end
end
