# frozen_string_literal: true

require 'rails_helper'

# An address added to a contact or account after the lead converted can be
# copied onto its open deals, its account and the account's other contacts.
RSpec.describe 'Address spread', type: :request do
  let(:company) { Company.create!(name: "Co-#{SecureRandom.hex(4)}", industry: 'manufactured_housing') }
  let(:user) do
    User.create!(email: "u-#{SecureRandom.hex(4)}@example.com", first_name: 'A', last_name: 'B',
                 password: 'Pass1234!', company_id: company.id, role: 'company_admin', status: 'active')
  end
  let(:headers) do
    { 'Authorization' => "Bearer #{JsonWebToken.encode(user_id: user.id, company_id: company.id)}", 'Content-Type' => 'application/json' }
  end
  let(:account) { company.accounts.create!(name: 'Diaz household') }
  let(:buyer) do
    company.contacts.create!(first_name: 'Ana', last_name: 'Diaz', account: account,
                             street: '1 Main St', city: 'Tupelo', state: 'MS', zip: '38801')
  end
  let!(:spouse) { company.contacts.create!(first_name: 'Luis', last_name: 'Diaz', account: account) }
  let!(:open_deal) { company.deals.create!(name: 'Open', contact: buyer, account: account, stage: 'proposal') }
  let!(:won_deal) { company.deals.create!(name: 'Won', contact: buyer, account: account, stage: 'closed_won') }

  def body = JSON.parse(response.body)

  it 'offers the open deal, the account and the other contact, never a closed deal' do
    get "/api/v1/address_spread/contact/#{buyer.id}", headers: headers
    expect(response).to have_http_status(:ok)
    offered = body['targets'].map { |t| [t['type'], t['id']] }
    expect(offered).to contain_exactly(['deal', open_deal.id], ['account', account.id], ['contact', spouse.id])
    expect(body.dig('source', 'billing', 'street')).to eq('1 Main St')
  end

  it 'copies billing, and billing into delivery when it is the same address' do
    post "/api/v1/address_spread/contact/#{buyer.id}", headers: headers, params: {
      selections: [{ type: 'deal', id: open_deal.id }, { type: 'account', id: account.id }, { type: 'contact', id: spouse.id },
                   { type: 'deal', id: won_deal.id }],
      billing: true, same_as_billing: true
    }.to_json
    expect(response).to have_http_status(:ok), response.body

    open_deal.reload
    expect([open_deal.billing_street, open_deal.billing_zip]).to eq(['1 Main St', '38801'])
    expect([open_deal.delivery_street, open_deal.delivery_city]).to eq(['1 Main St', 'Tupelo'])
    expect([account.reload.billing_street, account.billing_postal_code, account.shipping_street]).to eq(['1 Main St', '38801', '1 Main St'])
    expect([spouse.reload.street, spouse.delivery_street]).to eq(['1 Main St', '1 Main St'])
    expect(buyer.reload.delivery_street).to eq('1 Main St')
    expect(won_deal.reload.billing_street).to be_nil
  end

  it 'copies only the delivery address when only it is picked' do
    buyer.update!(delivery_street: '9 Lot Rd', delivery_city: 'Saltillo', delivery_state: 'MS', delivery_zip: '38866')
    post "/api/v1/address_spread/contact/#{buyer.id}", headers: headers,
         params: { selections: [{ type: 'deal', id: open_deal.id }], delivery: true }.to_json
    open_deal.reload
    expect([open_deal.delivery_street, open_deal.delivery_zip, open_deal.billing_street]).to eq(['9 Lot Rd', '38866', nil])
  end

  it 'from an account, offers its open deals and its contacts' do
    account.update!(billing_street: '5 Oak Ave', billing_city: 'Tupelo', billing_state: 'MS', billing_postal_code: '38804')
    get "/api/v1/address_spread/account/#{account.id}", headers: headers
    offered = body['targets'].map { |t| [t['type'], t['id']] }
    expect(offered).to contain_exactly(['deal', open_deal.id], ['contact', buyer.id], ['contact', spouse.id])
  end

  it 'will not reach another company' do
    other = Company.create!(name: "O-#{SecureRandom.hex(4)}", industry: 'manufactured_housing')
    stranger = other.contacts.create!(first_name: 'X', last_name: 'Y', street: '1 Elsewhere')
    get "/api/v1/address_spread/contact/#{stranger.id}", headers: headers
    expect(response).to have_http_status(:not_found)
  end
end
