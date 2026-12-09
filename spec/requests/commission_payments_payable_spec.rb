# frozen_string_literal: true

require 'rails_helper'

# A commission is payable once its deal is approved to the books (or at close
# where the company pays at close). The accounting list already hid the rest;
# My Commissions and bulk approve did not (commission payouts video, 2026-12-08).
RSpec.describe 'Commission payments payable rule', type: :request do
  let(:company) { create(:company, industry: 'manufactured_housing') }
  let(:admin) do
    User.create!(email: "a-#{SecureRandom.hex(4)}@example.com", first_name: 'Ada', last_name: 'Admin', password: 'Pass1234!',
                 company_id: company.id, role: 'company_admin', status: 'active')
  end
  let(:rep) do
    User.create!(email: "r-#{SecureRandom.hex(4)}@example.com", first_name: 'Rita', last_name: 'Rep', password: 'Pass1234!',
                 company_id: company.id, role: 'user', status: 'active')
  end
  let(:location) { company.locations.first || company.locations.create!(name: 'Main') }
  let(:buyer) { company.contacts.create!(first_name: 'Ana', last_name: 'Diaz') }

  def headers_for(user)
    { 'Authorization' => "Bearer #{JsonWebToken.encode(user_id: user.id, company_id: company.id)}", 'Content-Type' => 'application/json' }
  end

  def make_deal(name, gl_posted:)
    deal = company.deals.create!(location: location, contact_id: buyer.id, name: name, selling_price: 100_000, home_cost: 80_000,
                                 actual_close_date: Date.current, stage: 'closed_won', owner_id: rep.id,
                                 primary_salesperson_id: rep.id)
    deal.update_columns(gl_posted: gl_posted)
    deal
  end

  def make_payment(deal, amount)
    company.commission_payments.create!(deal: deal, payee_user: rep, amount: amount, status: 'pending')
  end

  let!(:approved_deal) { make_deal('Approved home', gl_posted: true) }
  let!(:unapproved_deal) { make_deal('Waiting home', gl_posted: false) }
  let!(:payable) { make_payment(approved_deal, 1_500) }
  let!(:not_payable) { make_payment(unapproved_deal, 2_000) }

  def body = JSON.parse(response.body)

  it 'shows a rep only payable commissions in My Commissions, and totals only those' do
    get '/api/v1/commission-payments/my-commissions', headers: headers_for(rep)
    expect(response).to have_http_status(:ok), response.body

    ids = body['payments'].map { |p| p['id'] }
    expect(ids).to include(payable.id)
    expect(ids).not_to include(not_payable.id)
    expect(body['meta']['total']).to eq(1)
    expect(body['meta']['total_amount'].to_d).to eq(1_500)
  end

  it 'still filters My Commissions by date with the deals join in place' do
    today = Date.current.iso8601
    get '/api/v1/commission-payments/my-commissions', headers: headers_for(rep),
                                                      params: { start_date: today, end_date: today }
    expect(response).to have_http_status(:ok), response.body
    expect(body['payments'].map { |p| p['id'] }).to eq([payable.id])
  end

  it 'bulk approves only commissions whose deal has reached the payable point' do
    post '/api/v1/commission-payments/bulk-approve', headers: headers_for(admin),
                                                     params: { payment_ids: [payable.id, not_payable.id] }.to_json
    expect(response).to have_http_status(:ok), response.body

    expect(body['approved_count']).to eq(1)
    expect(body['errors'].size).to eq(1)
    expect(body['errors'].first).to include(not_payable.payment_number)
    expect(payable.reload.status).to eq('approved')
    expect(not_payable.reload.status).to eq('pending')
  end
end
