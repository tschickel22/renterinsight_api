# frozen_string_literal: true

require 'rails_helper'

# Contacts: company_id is never taken from a request, and account_id must name
# an account in the signed-in company. Before 2026-12-10 an update carrying
# another company's id moved the contact into that company, and another
# company's account_id linked the contact to it (showing that account's name).
RSpec.describe 'Contacts stay in their company', type: :request do
  let(:company) { Company.create!(name: "Co-#{SecureRandom.hex(4)}") }
  let(:other) { Company.create!(name: "Other-#{SecureRandom.hex(4)}") }
  let(:admin) do
    User.create!(email: "admin-#{SecureRandom.hex(3)}@example.com", first_name: 'Ada', last_name: 'Admin',
                 password: 'Pass1234!', company_id: company.id, role: 'platform_admin', status: 'active')
  end
  let(:headers) do
    { 'Authorization' => "Bearer #{JsonWebToken.encode(user_id: admin.id, company_id: company.id)}",
      'Content-Type' => 'application/json' }
  end
  let!(:contact) { company.contacts.create!(first_name: 'Jane', last_name: 'Doe') }
  let!(:foreign_account) { other.accounts.create!(name: 'Not Yours') }
  let!(:own_account) { company.accounts.create!(name: 'Doe Family') }

  def json = JSON.parse(response.body)

  it "ignores a company_id sent on update" do
    put "/api/v1/contacts/#{contact.id}", params: { contact: { companyId: other.id, title: 'Buyer' } }.to_json, headers: headers

    expect(response).to have_http_status(:ok), response.body
    expect(contact.reload.company_id).to eq(company.id)
    expect(contact.title).to eq('Buyer')
  end

  it 'ignores a company_id sent on create' do
    post '/api/v1/contacts', params: { contact: { firstName: 'New', lastName: 'Person', company_id: other.id } }.to_json,
                             headers: headers

    expect(response).to have_http_status(:created), response.body
    expect(Contact.find(json['id']).company_id).to eq(company.id)
  end

  it "refuses another company's account on update" do
    put "/api/v1/contacts/#{contact.id}", params: { contact: { accountId: foreign_account.id } }.to_json, headers: headers

    expect(response).to have_http_status(:unprocessable_entity)
    expect(contact.reload.account_id).to be_nil
    expect(response.body).not_to include('Not Yours')
  end

  it "refuses another company's account on create" do
    expect {
      post '/api/v1/contacts', params: { contact: { firstName: 'New', lastName: 'Person', accountId: foreign_account.id } }.to_json,
                               headers: headers
    }.not_to change(Contact, :count)

    expect(response).to have_http_status(:unprocessable_entity)
  end

  it 'links an account in the same company' do
    put "/api/v1/contacts/#{contact.id}", params: { contact: { accountId: own_account.id } }.to_json, headers: headers

    expect(response).to have_http_status(:ok), response.body
    expect(contact.reload.account_id).to eq(own_account.id)
  end
end
