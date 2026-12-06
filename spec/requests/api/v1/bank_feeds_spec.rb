# frozen_string_literal: true

require 'rails_helper'

RSpec.describe 'Api::V1 bank feeds (connect a bank)', type: :request do
  let(:company) { Company.create!(name: "BF-#{SecureRandom.hex(4)}") }
  let(:user) do
    User.create!(email: "bf-#{SecureRandom.hex(4)}@example.com", first_name: 'B', last_name: 'F',
                 password: 'Pass1234!', company_id: company.id, role: 'company_admin')
  end
  let(:admin) do
    User.create!(email: "pa-#{SecureRandom.hex(4)}@example.com", first_name: 'P', last_name: 'A',
                 password: 'Pass1234!', company_id: company.id, role: 'platform_admin')
  end
  # A platform admin impersonating the dealer's admin, as Tom works on a tenant.
  let(:headers) do
    { 'Authorization' => "Bearer #{JsonWebToken.encode(user_id: user.id, company_id: company.id, impersonated_by: admin.id)}" }
  end
  let(:dealer_headers) { { 'Authorization' => "Bearer #{JsonWebToken.encode(user_id: user.id, company_id: company.id)}" } }

  it 'starts a session and connects every account it holds' do
    service = instance_double(StripeBankFeedService)
    allow(StripeBankFeedService).to receive(:new).with(company).and_return(service)
    allow(service).to receive(:create_company_session).and_return(client_secret: 'secret', session_id: 'fcsess_1')
    bank = company.bank_accounts.create!(bank_name: 'Wells Fargo Visa', account_type: 'credit_card', account_purpose: 'sync_only')
    allow(service).to receive(:connect_session_accounts!).with('fcsess_1')
                                                           .and_return([{ bank_account: bank, status: 'created', name: bank.bank_name }])

    post '/api/v1/bank_feeds/session', headers: headers
    expect(response).to have_http_status(:ok)
    expect(JSON.parse(response.body)).to include('client_secret' => 'secret', 'session_id' => 'fcsess_1')

    post '/api/v1/bank_feeds/connect', params: { session_id: 'fcsess_1' }, headers: headers, as: :json
    expect(response).to have_http_status(:ok)
    expect(JSON.parse(response.body)['accounts']).to eq([
      { 'status' => 'created', 'name' => 'Wells Fargo Visa', 'reason' => nil, 'bank_account_id' => bank.id,
        'account_type' => 'credit_card', 'institution_name' => nil, 'account_mask' => nil,
        'chart_of_account_id' => nil, 'suggested_chart_of_account_id' => nil }
    ])
  end

  # Coastal Breeze, 2026-12-06: a connected bank had no ledger account, so it
  # could not take a deposit until someone found Edit on its card. Connecting
  # now offers the likely ledger account for each new one.
  it 'suggests the ledger account each connected account belongs to, never the same one twice' do
    # Only the accounts named here, whatever the company was seeded with.
    company.chart_of_accounts.where(account_type: %w[asset liability]).update_all(is_active: false)
    coa = lambda do |num, name, type, sub|
      a = company.chart_of_accounts.find_or_initialize_by(account_number: num)
      a.update!(name: name, account_type: type, sub_type: sub, is_header: false, is_active: true)
      a
    end
    operating = coa.call('1010', 'Operating Checking', 'asset', 'bank')
    payroll = coa.call('1020', 'Payroll Checking', 'asset', 'bank')
    savings = coa.call('1030', 'Savings / Reserve', 'asset', 'bank')
    coa.call('2410', 'Earnest Money Deposits', 'liability', 'current_liability')
    visa = coa.call('2110', 'Visa Credit Card', 'liability', 'current_liability')
    company.bank_accounts.create!(bank_name: 'Payroll', account_type: 'checking', account_purpose: 'sync_only', chart_of_account: payroll)

    service = instance_double(StripeBankFeedService)
    allow(StripeBankFeedService).to receive(:new).with(company).and_return(service)
    chk = company.bank_accounts.create!(bank_name: 'BankPlus Checking', account_type: 'checking', account_purpose: 'sync_only')
    chk2 = company.bank_accounts.create!(bank_name: 'BankPlus Checking 2', account_type: 'checking', account_purpose: 'sync_only')
    sav = company.bank_accounts.create!(bank_name: 'BankPlus Savings', account_type: 'savings', account_purpose: 'sync_only')
    card = company.bank_accounts.create!(bank_name: 'BankPlus Visa', account_type: 'credit_card', account_purpose: 'sync_only')
    allow(service).to receive(:connect_session_accounts!).and_return(
      [chk, chk2, sav, card].map { |b| { bank_account: b, status: 'created', name: b.bank_name } }
    )

    post '/api/v1/bank_feeds/connect', params: { session_id: 'fcsess_2' }, headers: headers, as: :json
    expect(response).to have_http_status(:ok)
    got = JSON.parse(response.body)['accounts'].to_h { |a| [a['bank_account_id'], a['suggested_chart_of_account_id']] }
    # 1020 is taken by the payroll account; two checking accounts can't both
    # be 1010, and the only other bank-type account is the savings one by name.
    expect(got[chk.id]).to eq(operating.id)
    expect(got[chk2.id]).to be_nil
    expect(got[sav.id]).to eq(savings.id)
    expect(got[card.id]).to eq(visa.id)
  end

  it 'needs a session id' do
    post '/api/v1/bank_feeds/connect', params: {}, headers: headers, as: :json
    expect(response).to have_http_status(:unprocessable_entity)
  end

  it "lets the dealer's own company admin connect a bank" do
    service = instance_double(StripeBankFeedService)
    allow(StripeBankFeedService).to receive(:new).with(company).and_return(service)
    allow(service).to receive(:create_company_session).and_return(client_secret: 'secret', session_id: 'fcsess_1')

    post '/api/v1/bank_feeds/session', headers: dealer_headers
    expect(response).to have_http_status(:ok)
  end

  it 'keeps it from staff who are not admins' do
    staff = User.create!(email: "st-#{SecureRandom.hex(4)}@example.com", first_name: 'S', last_name: 'T',
                         password: 'Pass1234!', company_id: company.id, role: 'user')
    staff_headers = { 'Authorization' => "Bearer #{JsonWebToken.encode(user_id: staff.id, company_id: company.id)}" }
    expect(StripeBankFeedService).not_to receive(:new)
    post '/api/v1/bank_feeds/session', headers: staff_headers
    expect(response).to have_http_status(:forbidden)
    post '/api/v1/bank_feeds/connect', params: { session_id: 'fcsess_1' }, headers: staff_headers, as: :json
    expect(response).to have_http_status(:forbidden)
  end
end
