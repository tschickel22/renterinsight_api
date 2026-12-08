# frozen_string_literal: true

require 'rails_helper'

# Easy Homesource marked INV-001001 paid with a 74,548.20 wire on 2026-11-18
# without saying which bank it went into. With no default bank linked to the
# books the payment posted nothing: the invoice read 49,062.10 owed while
# receivables still held the full 123,610.30. Every payment now names its
# bank, as a deal payment already did.
RSpec.describe 'Invoice payments name their bank', type: :request do
  let(:company) { create(:company, industry: 'manufactured_housing') }
  let(:user) do
    User.create!(email: "u-#{SecureRandom.hex(4)}@example.com", first_name: 'Pay', last_name: 'Ton', password: 'Pass1234!',
                 company_id: company.id, role: 'company_admin', status: 'active')
  end
  let(:headers) do
    { 'Authorization' => "Bearer #{JsonWebToken.encode(user_id: user.id, company_id: company.id)}", 'Content-Type' => 'application/json' }
  end
  let(:location) { company.locations.first || company.locations.create!(name: 'Main') }
  let(:bank_gl) { company.chart_of_accounts.where(account_type: 'asset', is_header: false).order(:account_number).first }
  let(:bank) { company.bank_accounts.create!(bank_name: 'Bank of America', account_type: 'checking', account_purpose: 'sync_only', chart_of_account: bank_gl) }
  let(:card) { company.bank_accounts.create!(bank_name: 'CORP CC', account_type: 'credit_card', account_purpose: 'sync_only', chart_of_account: bank_gl) }
  let(:settings) { AccountingSettings.for_company(company) }
  let(:williams) { company.contacts.create!(first_name: 'Alexander', last_name: 'Williams', email: "aw-#{SecureRandom.hex(3)}@example.com") }
  let!(:invoice) do
    inv = company.invoices.create!(location: location, contact: williams, invoice_number: "INV-#{SecureRandom.hex(3)}",
                                   invoice_date: Date.new(2026, 11, 1), due_date: Date.new(2026, 11, 30), status: 'sent')
    inv.update_columns(total: 123_610.30, amount_due: 123_610.30)
    revenue = company.chart_of_accounts.where(account_type: 'revenue', is_header: false).first
    je = company.journal_entries.build(entry_date: Date.new(2026, 11, 1), memo: 'Invoice', source_type: 'auto', source_entity: inv)
    je.journal_entry_lines.build(chart_of_account: settings.default_ar_account, debit_amount: 123_610.30, credit_amount: 0)
    je.journal_entry_lines.build(chart_of_account: revenue, debit_amount: 0, credit_amount: 123_610.30)
    je.save!
    inv
  end

  def body = JSON.parse(response.body)

  def mark_paid(extra = {})
    post "/api/v1/invoices/#{invoice.id}/mark_paid", headers: headers,
         params: { amount: 74_548.20, notes: 'BO Wire', payment_method: 'wire', payment_date: '2026-11-18' }.merge(extra).to_json
  end

  it 'refuses a payment with no bank, or a bank that cannot take a deposit' do
    settings.update!(auto_post_payments: true)
    mark_paid
    expect(response).to have_http_status(:unprocessable_entity)
    expect(body).to include('error' => 'Pick the bank account the money went into', 'code' => 'bank_required')

    mark_paid(bank_account_id: card.id)
    expect(response).to have_http_status(:unprocessable_entity)
    expect(body['error']).to match(/credit card/)
    expect(company.payments.count).to eq(0)
  end

  it 'records the bank and the date given, and posts the money into that bank' do
    settings.update!(auto_post_payments: true)
    mark_paid(bank_account_id: bank.id)
    expect(response).to have_http_status(:ok), response.body

    payment = company.payments.last
    expect(payment).to have_attributes(bank_account_id: bank.id, payment_date: Date.new(2026, 11, 18))
    je = company.journal_entries.find_by!(source_entity_type: 'Payment', source_entity_id: payment.id)
    expect(je.journal_entry_lines.find_by(chart_of_account_id: bank_gl.id).debit_amount).to eq(74_548.20)
    expect(invoice.reload.amount_paid).to eq(74_548.20)
  end

  it 'asks for the bank on Receive Payment too' do
    post '/api/v1/cash_receipts', headers: headers,
         params: { cash_receipt: { receipt_date: '2026-11-18', amount: 100, payment_method: 'wire', contact_id: williams.id },
                   applications: [{ invoice_id: invoice.id, amount_applied: 100 }] }.to_json
    expect(response).to have_http_status(:unprocessable_entity)
    expect(body['code']).to eq('bank_required')

    post '/api/v1/cash_receipts', headers: headers,
         params: { cash_receipt: { receipt_date: '2026-11-18', amount: 100, payment_method: 'wire', contact_id: williams.id, bank_account_id: bank.id },
                   applications: [{ invoice_id: invoice.id, amount_applied: 100 }] }.to_json
    expect(response).to have_http_status(:created), response.body
    expect(company.cash_receipts.last.journal_entry).to be_present
  end
end
