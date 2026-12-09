# frozen_string_literal: true

require 'rails_helper'

# A receipt taken on a deal names the same customer the deal does. The deal
# shows its typed customer name first (Deal#customer_display_name), so the
# receipt, its journal entry and the receipts list must too, even when the
# deal's linked contact has a different name.
RSpec.describe CashReceipt, '#display_customer', type: :request do
  let(:company) { create(:company, industry: 'manufactured_housing') }
  let(:dealer) do
    User.create!(email: "u-#{SecureRandom.hex(4)}@example.com", first_name: 'Tom', last_name: 'S', password: 'Pass1234!',
                 company_id: company.id, role: 'company_admin', status: 'active')
  end
  let(:headers) do
    { 'Authorization' => "Bearer #{JsonWebToken.encode(user_id: dealer.id, company_id: company.id)}", 'Content-Type' => 'application/json' }
  end
  let(:location) { company.locations.first || company.locations.create!(name: 'Main') }
  let(:contact) { company.contacts.create!(first_name: 'Susan', last_name: 'Miller', email: 'susan@example.com') }
  let(:bank_gl) { company.chart_of_accounts.where(account_type: 'asset', is_header: false).order(:account_number).first }
  let(:bank) { company.bank_accounts.create!(bank_name: 'Chase', account_type: 'checking', account_purpose: 'sync_only', chart_of_account: bank_gl) }
  let(:deal) do
    company.deals.create!(location: location, name: 'Martinez home', contact: contact, customer_name: 'Carlos Martinez',
                          selling_price: 100_000, stage: 'proposal')
  end

  def take_deposit
    post "/api/v1/deals/#{deal.id}/record_payment", headers: headers,
         params: { amount: 500, payment_date: Date.current.to_s, bank_account_id: bank.id, payment_method: 'cash' }.to_json
    expect(response).to have_http_status(:ok), response.body
    company.cash_receipts.find(JSON.parse(response.body).dig('cash_receipt', 'id'))
  end

  it 'names the deal customer, not the linked contact, on a deal deposit and its entry' do
    expect(deal.customer_display_name).to eq('Carlos Martinez')
    receipt = take_deposit

    expect(receipt.display_customer).to eq('Carlos Martinez')
    expect(receipt.journal_entry.memo).to include('Carlos Martinez')
    expect(receipt.journal_entry.memo).not_to include('Susan Miller')
  end

  it 'still names the contact when the deal has no typed customer name' do
    deal.update_columns(customer_name: nil)
    expect(take_deposit.display_customer).to eq('Susan Miller')
  end

  it 'keeps the account first on a receipt not taken on a deal' do
    account = company.accounts.create!(name: 'Prairie Supply')
    receipt = company.cash_receipts.new(account: account, customer_name: 'Typed name', amount: 1, receipt_date: Date.current)
    expect(receipt.display_customer).to eq('Prairie Supply')
  end
end
