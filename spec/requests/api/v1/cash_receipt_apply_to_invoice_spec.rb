# frozen_string_literal: true

require 'rails_helper'

# Unapplied receipt money sat in Earnest Money Deposits (2410) and only deal
# approval ever applied it to an invoice. Apply to invoice on the Cash
# Receipts list now moves it (Dr deposits, Cr AR) through the same
# apply_deposit_to! deal approval uses, and Undo voids that entry.
RSpec.describe 'Cash receipt apply to invoice', type: :request do
  let(:company) { create(:company, industry: 'manufactured_housing') } # seeds the chart of accounts
  let(:user) do
    User.create!(email: "u-#{SecureRandom.hex(4)}@example.com", first_name: 'Ap', last_name: 'Ply', password: 'Pass1234!',
                 company_id: company.id, role: 'company_admin', status: 'active')
  end
  let(:headers) do
    { 'Authorization' => "Bearer #{JsonWebToken.encode(user_id: user.id, company_id: company.id)}", 'Content-Type' => 'application/json' }
  end
  let(:location) { company.locations.first || company.locations.create!(name: 'Main') }
  let(:other_location) { company.locations.create!(name: 'North lot') }
  let(:ar) do
    company.chart_of_accounts.create!(account_number: '1190', name: 'Accounts Receivable', account_type: 'asset',
                                      sub_type: 'accounts_receivable', normal_balance: 'debit')
  end
  let(:deposits) { company.chart_of_accounts.find_by!(account_number: '2410') }
  let(:bank_gl) { company.chart_of_accounts.where(account_type: 'asset', is_header: false).order(:account_number).first }
  let(:bank) { company.bank_accounts.create!(bank_name: 'Chase', account_type: 'checking', account_purpose: 'sync_only', chart_of_account: bank_gl) }
  let(:buyer) { company.contacts.create!(first_name: 'Ana', last_name: 'Diaz', email: "ana-#{SecureRandom.hex(3)}@example.com") }

  before { AccountingSettings.for_company(company).update!(default_ar_account: ar) }

  def body = JSON.parse(response.body)

  def open_invoice(total, company_for: company, loc: other_location)
    inv = company_for.invoices.create!(location: loc, contact: company_for == company ? buyer : nil,
                                       invoice_number: "INV-#{SecureRandom.hex(3)}", invoice_date: Date.current,
                                       due_date: Date.current + 30, status: 'sent',
                                       invoice_items_attributes: [{ description: 'Home', quantity: 1, rate: total }])
    expect(inv.reload.amount_due).to eq(total)
    inv
  end

  def take_receipt(amount)
    post '/api/v1/cash_receipts', headers: headers,
         params: { cash_receipt: { receipt_date: Date.current.to_s, amount: amount, payment_method: 'check',
                                   contact_id: buyer.id, bank_account_id: bank.id, location_id: location.id } }.to_json
    expect(response).to have_http_status(:created), response.body
    company.cash_receipts.find(body['id'])
  end

  def apply(receipt, invoice, amount)
    post "/api/v1/cash_receipts/#{receipt.id}/apply_to_invoice", headers: headers,
         params: { invoice_id: invoice.id, amount: amount }.to_json
  end

  def balance(account_id, location_id: nil)
    lines = JournalEntryLine.joins(:journal_entry).merge(JournalEntry.in_ledger)
                            .where(journal_entries: { company_id: company.id }, chart_of_account_id: account_id)
    lines = lines.where(location_id: location_id) if location_id
    lines.sum('debit_amount - credit_amount').to_d
  end

  it 'moves held money from deposits to AR at the invoice location, pays the invoice, and undoes it' do
    receipt = take_receipt(1000)
    invoice = open_invoice(2500)
    expect(receipt.amount_unapplied).to eq(1000)
    expect(balance(deposits.id)).to eq(-1000)
    ar_before = balance(ar.id, location_id: other_location.id)

    apply(receipt, invoice, 600)
    expect(response).to have_http_status(:ok), response.body
    expect(body).to include('amountApplied' => '600.0', 'amountUnapplied' => '400.0')
    app = body['applications'].first
    expect(app).to include('invoiceId' => invoice.id, 'canUnapply' => true)

    expect(balance(deposits.id)).to eq(-400)
    expect(balance(ar.id, location_id: other_location.id)).to eq(ar_before - 600)
    je = company.journal_entries.find(app['journalEntryId'])
    ar_line = je.journal_entry_lines.find_by(chart_of_account_id: ar.id)
    expect(ar_line).to have_attributes(credit_amount: 600, location_id: other_location.id, contact_id: buyer.id)
    expect(je.journal_entry_lines.find_by(chart_of_account_id: deposits.id)).to have_attributes(debit_amount: 600, location_id: location.id)
    expect(invoice.reload).to have_attributes(amount_paid: 600, amount_due: 1900, status: 'partial')

    post "/api/v1/cash_receipts/#{receipt.id}/unapply", headers: headers, params: { application_id: app['id'] }.to_json
    expect(response).to have_http_status(:ok), response.body
    expect(body).to include('amountApplied' => '0.0', 'amountUnapplied' => '1000.0', 'applications' => [])
    expect(je.reload.is_void).to be(true)
    expect(balance(deposits.id)).to eq(-1000)
    expect(balance(ar.id, location_id: other_location.id)).to eq(ar_before)
    expect(invoice.reload).to have_attributes(amount_paid: 0, amount_due: 2500, status: 'sent')
  end

  # Staging INV-001003 was saved before every invoice needed a location, and
  # applying to it failed on that check (2026-12-09).
  it 'applies to an old invoice that has no location' do
    receipt = take_receipt(100)
    invoice = open_invoice(500)
    invoice.update_column(:location_id, nil)
    apply(receipt, invoice, 100)
    expect(response).to have_http_status(:ok), response.body
    expect(invoice.reload.amount_due).to eq(400)
  end

  it 'leaves loan installments out: they are paid on the loan' do
    receipt = take_receipt(100)
    invoice = open_invoice(500)
    invoice.update_column(:loan_id, 987_654)
    get '/api/v1/cash_receipts/open_invoices?exclude_loans=1', headers: headers
    expect(body.map { |i| i['id'] }).not_to include(invoice.id)
    apply(receipt, invoice, 100)
    expect(response).to have_http_status(:unprocessable_entity)
    expect(body['error']).to include('loan')
  end

  it 'refuses more than the receipt holds or the invoice owes' do
    receipt = take_receipt(1000)
    small = open_invoice(300)

    apply(receipt, small, 301)
    expect(response).to have_http_status(:unprocessable_entity)
    expect(body['error']).to match(/Only 300.00 can be applied/)

    apply(receipt, open_invoice(5000), 1000.01)
    expect(response).to have_http_status(:unprocessable_entity)
    expect(body['error']).to match(/Only 1000.00 can be applied/)

    apply(receipt, small, 0)
    expect(response).to have_http_status(:unprocessable_entity)
    expect(receipt.reload.amount_unapplied).to eq(1000)
    expect(balance(deposits.id)).to eq(-1000)
  end

  it "refuses another company's invoice" do
    receipt = take_receipt(1000)
    other = create(:company, industry: 'manufactured_housing')
    foreign = open_invoice(500, company_for: other, loc: other.locations.first || other.locations.create!(name: 'X'))

    apply(receipt, foreign, 100)
    expect(response).to have_http_status(:not_found)
    expect(foreign.reload.amount_due).to eq(500)
    expect(receipt.reload.amount_unapplied).to eq(1000)
  end

  it 'refuses a voided receipt and a second application to the same invoice' do
    receipt = take_receipt(1000)
    invoice = open_invoice(2500)
    apply(receipt, invoice, 100)
    expect(response).to have_http_status(:ok)
    apply(receipt, invoice, 100)
    expect(response).to have_http_status(:unprocessable_entity)
    expect(body['error']).to match(/already applied/)

    voided = take_receipt(50)
    voided.void!
    apply(voided, invoice, 10)
    expect(response).to have_http_status(:unprocessable_entity)
    expect(body['error']).to match(/voided/)
  end

  it 'will not undo an amount applied as the receipt was recorded (it is in the receipt entry)' do
    invoice = open_invoice(2500)
    post '/api/v1/cash_receipts', headers: headers,
         params: { cash_receipt: { receipt_date: Date.current.to_s, amount: 1000, payment_method: 'check', contact_id: buyer.id,
                                   bank_account_id: bank.id, location_id: location.id },
                   applications: [{ invoice_id: invoice.id, amount_applied: 1000 }] }.to_json
    expect(response).to have_http_status(:created), response.body
    app = body['applications'].first
    expect(app['canUnapply']).to be(false)

    post "/api/v1/cash_receipts/#{body['id']}/unapply", headers: headers, params: { application_id: app['id'] }.to_json
    expect(response).to have_http_status(:unprocessable_entity)
    expect(body['error']).to match(/Void the receipt/)
  end

  it 'needs the permission that records a receipt' do
    receipt = take_receipt(1000)
    invoice = open_invoice(2500)
    allow_any_instance_of(Api::V1::CashReceiptsController).to receive(:authorize_action!) do |ctrl, _res, action|
      next true unless action == 'create'

      ctrl.render json: { error: 'Permission denied' }, status: :forbidden
      false
    end
    apply(receipt, invoice, 100)
    expect(response).to have_http_status(:forbidden)
    expect(receipt.reload.amount_unapplied).to eq(1000)
  end

  # Delete used to void a posted receipt and then hide it, leaving its
  # reversal on the books with nothing to explain it (2026-12-09).
  it 'will not delete a receipt that is on the books, posted or voided' do
    receipt = take_receipt(500)
    delete "/api/v1/cash_receipts/#{receipt.id}", headers: headers
    expect(response).to have_http_status(:unprocessable_entity)
    expect(body['error']).to include('Void it instead')
    expect(receipt.reload).to have_attributes(status: 'posted', is_deleted: false)

    receipt.void!
    delete "/api/v1/cash_receipts/#{receipt.id}", headers: headers
    expect(response).to have_http_status(:unprocessable_entity)
    expect(receipt.reload.is_deleted).to be_falsey
  end
end
