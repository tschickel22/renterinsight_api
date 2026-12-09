# frozen_string_literal: true

require 'rails_helper'

# Easy Homesource names deals by the site address, so searching the buyer's
# name ("Frank") found his contact and account but not his deal (2026-12-09).
RSpec.describe 'Deal search by the buyer', type: :request do
  let(:company) { Company.create!(name: "Co-#{SecureRandom.hex(4)}") }
  let(:user) do
    User.create!(email: "a-#{SecureRandom.hex(4)}@ex.com", first_name: 'A', last_name: 'D', password: 'Pass1234!',
                 company_id: company.id, role: 'company_admin')
  end
  let(:headers) { { 'Authorization' => "Bearer #{JsonWebToken.encode(user_id: user.id, company_id: company.id)}" } }
  let!(:frank) { company.contacts.create!(first_name: 'Frank', last_name: 'Ortolano', email: 'frank@example.com') }
  let!(:account) { company.accounts.create!(name: 'Ortolano Household') }
  let!(:deal) { company.deals.create!(name: '348 Sligh Ave, Seffner, FL 33584', contact: frank, account: account, user: user, stage: 'prospecting') }
  let!(:pat) { company.contacts.create!(first_name: 'Pat', last_name: 'Lee') }
  let!(:other) { company.deals.create!(name: '12 Other Rd, Hudson, FL', contact: pat, user: user, stage: 'prospecting') }

  it 'finds a deal named by its address from the buyer, account or email' do
    expect(company.deals.matching_text('frank').pluck(:id)).to eq([deal.id])
    expect(company.deals.matching_text('Frank Ortolano').pluck(:id)).to eq([deal.id])
    expect(company.deals.matching_text('Ortolano Household').pluck(:id)).to eq([deal.id])
    expect(company.deals.matching_text('frank@example').pluck(:id)).to eq([deal.id])
    expect(company.deals.matching_text('Sligh').pluck(:id)).to eq([deal.id])
  end

  it 'finds it from the co-buyer' do
    co = company.contacts.create!(first_name: 'Maria', last_name: 'Ortolano')
    other.update_columns(co_applicant_contact_id: co.id)
    expect(company.deals.matching_text('maria').pluck(:id)).to eq([other.id])
  end

  it 'treats % and _ as plain text' do
    expect(company.deals.matching_text('%').pluck(:id)).to eq([])
  end

  it 'the deals list search finds it by the buyer' do
    get '/api/crm/deals', params: { search: 'Frank', view: 'all', per_page: 50 }, headers: headers
    expect(response).to have_http_status(:ok)
    ids = Array(JSON.parse(response.body).then { |b| b['deals'] || b['items'] || b['data'] || b }).map { |d| d['id'] }
    expect(ids).to eq([deal.id])
  end

  it 'global search shows the deal with the buyer under it' do
    get '/api/v1/search/global', params: { query: 'Frank' }, headers: headers
    expect(response).to have_http_status(:ok)
    hit = JSON.parse(response.body)['results'].find { |r| r['type'] == 'deal' }
    expect(hit).to include('id' => deal.id)
    expect(hit['subtitle']).to include('Ortolano')
  end
end
