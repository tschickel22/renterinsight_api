# frozen_string_literal: true

require 'rails_helper'

# A factory keeps links to its sales material (Champion's Box folder for the
# Leola plant, 2026-12-11) so the next dealer with homes from it starts there.
RSpec.describe 'TrueBuild factory resource links', type: :request do
  let(:company) { create(:company) }
  let(:admin) do
    User.create!(email: "a-#{SecureRandom.hex(4)}@example.com", first_name: 'Tom', last_name: 'S', password: 'Pass1234!',
                 company_id: company.id, role: 'platform_admin')
  end
  let(:headers) { { 'Authorization' => "Bearer #{JsonWebToken.encode(user_id: admin.id, company_id: company.id)}" } }
  let(:mfr) { Manufacturer.create!(name: "Champion #{SecureRandom.hex(3)}", industry_type: 'manufactured_home') }
  let(:leola) { mfr.factories.create!(name: 'Leola', code: "LEO#{SecureRandom.hex(2)}", state: 'PA') }
  let(:box) { 'https://championh.app.box.com/s/abc/folder/1' }

  it 'saves the links, tidied, and shows them on the board' do
    put "/api/admin/truebuild_factories/#{leola.id}/links", headers: headers, as: :json,
        params: { links: [{ label: ' Box folder ', url: " #{box} " }, { label: 'empty', url: '' }, { url: 'https://example.com/b.pdf' }] }

    expect(response).to have_http_status(:ok)
    expect(leola.reload.resource_links).to eq([{ 'label' => 'Box folder', 'url' => box },
                                               { 'label' => 'https://example.com/b.pdf', 'url' => 'https://example.com/b.pdf' }])
    get '/api/admin/truebuild_factories', headers: headers
    expect(response.parsed_body['rows'].find { |r| r['id'] == leola.id }['resource_links'].first['url']).to eq(box)
  end

  it 'refuses something that is not a web address' do
    put "/api/admin/truebuild_factories/#{leola.id}/links", headers: headers, as: :json,
        params: { links: [{ label: 'x', url: 'javascript:alert(1)' }] }
    expect(response).to have_http_status(:unprocessable_entity)
    expect(leola.reload.resource_links).to eq([])
  end

  it 'is for platform admins only' do
    admin.update!(role: 'company_admin')
    put "/api/admin/truebuild_factories/#{leola.id}/links", headers: headers, as: :json, params: { links: [{ url: box }] }
    expect(response.status).to be >= 400
    expect(leola.reload.resource_links).to eq([])
  end
end
