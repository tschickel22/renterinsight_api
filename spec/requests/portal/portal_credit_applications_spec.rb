# frozen_string_literal: true

require 'rails_helper'

# Tom, 2026-12-08: an application sent to a buyer is in their portal to fill
# in, like any agreement, without the portal handing out the signed copy.
RSpec.describe 'Credit applications in the buyer portal', type: :request do
  let(:company) { Company.create!(name: "Dealer-#{SecureRandom.hex(3)}") }
  let(:other) { Company.create!(name: "Other-#{SecureRandom.hex(3)}") }
  let(:contact) { company.contacts.create!(first_name: 'Tom', last_name: 'Buyer', email: 'tom.buyer@example.com', phone: '3035709810') }
  let(:access) do
    BuyerPortalAccess.create!(buyer: contact, company: company, email: contact.email,
                              password: 'Password123!', password_confirmation: 'Password123!', portal_enabled: true)
  end
  let(:headers) { { 'Authorization' => "Bearer #{JsonWebToken.encode({ buyer_portal_access_id: access.id }, 1.hour.from_now)}" } }

  def agreement_for(co, title, sensitive: false, status: 'sent', email: contact.email)
    a = co.agreements.create!(title: title, status: status, content_type: 'editor', content: 'x', sensitive: sensitive,
                              metadata: sensitive ? { 'credit_application' => true, 'verify_phone' => true } : {})
    a.agreement_signers.create!(role: 'signer', signing_order: 1, name: 'Tom Buyer', email: email, phone: '3035709810')
    a
  end

  let!(:application) { agreement_for(company, 'Credit Application', sensitive: true) }
  let!(:purchase) { agreement_for(company, 'Purchase Agreement') }

  it 'lists the application to fill in, step by step, apart from agreements' do
    get '/api/portal/agreements', params: { kind: 'applications' }, headers: headers
    items = JSON.parse(response.body)['items']
    expect(items.map { |i| i['title'] }).to eq(['Credit Application'])
    expect(items.first).to include('credit_application' => true, 'document_url' => nil, 'started' => false)
    expect(items.first['signing_url']).to end_with('?view=steps')

    get '/api/portal/agreements', params: { kind: 'agreements' }, headers: headers
    expect(JSON.parse(response.body)['items'].map { |i| i['title'] }).to eq(['Purchase Agreement'])
  end

  it 'never hands out the signed application' do
    application.update_columns(status: 'completed', sealed_document_url: 'private://b/sealed.pdf')
    get "/api/portal/agreements/#{application.id}/download", headers: headers
    expect(response).to have_http_status(:forbidden)
  end

  it "shows nothing from another dealer, even with the same email" do
    theirs = agreement_for(other, 'Their Application', sensitive: true)
    get '/api/portal/agreements', headers: headers
    expect(JSON.parse(response.body)['items'].map { |i| i['title'] }).not_to include('Their Application')
    get "/api/portal/agreements/#{theirs.id}", headers: headers
    expect(response).to have_http_status(:not_found)
  end
end
