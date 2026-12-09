# frozen_string_literal: true

require 'rails_helper'

# Several deposits taken on one deal (a buyer paying $100 a week) each keep
# their own date, show on the deal with who took them, and can be emailed to
# the buyer as a receipt when taken or later.
RSpec.describe 'Deal payment receipts', type: :request do
  include ActiveJob::TestHelper

  let(:company) { create(:company, industry: 'manufactured_housing') }
  let(:dealer) do
    User.create!(email: "u-#{SecureRandom.hex(4)}@example.com", first_name: 'Tom', last_name: 'S', password: 'Pass1234!',
                 company_id: company.id, role: 'company_admin', status: 'active')
  end
  let(:headers) do
    { 'Authorization' => "Bearer #{JsonWebToken.encode(user_id: dealer.id, company_id: company.id)}", 'Content-Type' => 'application/json' }
  end
  let(:location) { company.locations.first || company.locations.create!(name: 'Main') }
  let(:buyer) { company.contacts.create!(first_name: 'Ana', last_name: 'Diaz', email: 'ana@example.com') }
  let(:bank_gl) { company.chart_of_accounts.where(account_type: 'asset', is_header: false).order(:account_number).first }
  let(:bank) { company.bank_accounts.create!(bank_name: 'Chase', account_type: 'checking', account_purpose: 'sync_only', chart_of_account: bank_gl) }
  let(:deal) { company.deals.create!(location: location, name: 'Diaz home', contact: buyer, selling_price: 100_000, stage: 'proposal') }

  def body = JSON.parse(response.body)

  def take(amount, date, extra = {})
    post "/api/v1/deals/#{deal.id}/record_payment", headers: headers,
         params: { amount: amount, payment_date: date.to_s, bank_account_id: bank.id, payment_method: 'cash' }.merge(extra).to_json
    expect(response).to have_http_status(:ok), response.body
  end

  it 'lists each weekly deposit with its date, who took it and the running total' do
    take(100, Date.current - 14)
    take(100, Date.current - 7)
    take(100, Date.current)

    get "/api/v1/deals/#{deal.id}/funding", headers: headers
    expect(body['total_received']).to eq(300.0)
    expect(body['buyer_email']).to eq('ana@example.com')
    expect(body['receipts'].map { |r| r['receipt_date'] }).to eq([Date.current - 14, Date.current - 7, Date.current].map(&:to_s))
    expect(body['receipts'].first['created_by_name']).to eq('Tom S')
    expect(body['receipts'].first['receipt_emailed_at']).to be_nil
  end

  it 'emails the buyer a receipt when asked and records where it went' do
    expect { take(100, Date.current, send_receipt: true) }
      .to have_enqueued_mail(InvoiceMailer, :deal_receipt)
    expect(body['receipt_emailed_to']).to eq('ana@example.com')
    expect(company.cash_receipts.find(body.dig('cash_receipt', 'id')).receipt_emailed_at).to be_present
  end

  it 'sends no receipt unless asked' do
    expect { take(100, Date.current) }.not_to have_enqueued_mail(InvoiceMailer, :deal_receipt)
  end

  it 'saves the payment but says so when the buyer has no email' do
    buyer.update_columns(email: nil)
    take(100, Date.current, send_receipt: true)
    expect(body['receipt_error']).to match(/no email/)
    expect(company.cash_receipts.where(deal_id: deal.id).count).to eq(1)
  end

  it 'emails a receipt later to an address typed in' do
    take(100, Date.current)
    id = body.dig('cash_receipt', 'id')
    expect do
      post "/api/v1/deals/#{deal.id}/email_receipt", headers: headers, params: { cash_receipt_id: id, email: 'co@example.com' }.to_json
    end.to have_enqueued_mail(InvoiceMailer, :deal_receipt)
    expect(body.dig('receipt', 'receipt_emailed_to')).to eq('co@example.com')
  end

  it 'renders the deposit receipt with the amount and total to date' do
    take(100, Date.current - 7)
    take(250, Date.current)
    receipt = company.cash_receipts.find(body.dig('cash_receipt', 'id'))
    mail = InvoiceMailer.deal_receipt(receipt, to: 'ana@example.com')
    text = mail.text_part.body.to_s
    expect(text).to include('$250.00', 'Total received to date: $350.00', 'held as a deposit')
    expect(mail.html_part.body.to_s).not_to match(/[–—]/)
  end

  describe 'deposits and the deal sheet' do
    it 'fills the down payment from deposits while there is no Deal Sheet, and keeps raising it' do
      take(100, Date.current - 7)
      expect(deal.reload.contract_down_payment.to_d).to eq(100)
      expect(deal.sale_details['deposit_received_on']).to eq((Date.current - 7).iso8601)
      take(100, Date.current)
      expect(deal.reload.contract_down_payment.to_d).to eq(200)
      expect(deal.sale_details['deposit_received_on']).to eq((Date.current - 7).iso8601)
    end

    it 'never overwrites a down payment a rep typed' do
      deal.update!(contract_down_payment: 5000)
      take(100, Date.current)
      expect(deal.reload.contract_down_payment.to_d).to eq(5000)
    end

    it 'stops following deposits once a rep changes the figure' do
      take(100, Date.current)
      deal.update!(contract_down_payment: 2500)
      take(100, Date.current)
      expect(deal.reload.contract_down_payment.to_d).to eq(2500)
    end

    it 'shows what is owed: the down payment still due and the balance on the deal' do
      deal.update!(contract_down_payment: 5000)
      take(300, Date.current)
      get "/api/v1/deals/#{deal.id}/funding", headers: headers
      owed = body['owed']
      expect(owed['basis']).to eq('deal')
      expect(owed['down_payment']).to eq(5000.0)
      expect(owed['down_payment_due']).to eq(4700.0)
      expect(owed['outstanding']).to eq(99_700.0)
    end
  end

  # Coastal Breeze, 2026-12-06: the deposit window refused a bank account only
  # after it was picked. The list now says which accounts can take customer money.
  it 'says which bank accounts can take a deposit' do
    ar = company.chart_of_accounts.create!(account_number: '1199', name: 'AR clearing', account_type: 'asset',
                                           sub_type: 'accounts_receivable', is_header: false)
    good = bank
    unlinked = company.bank_accounts.create!(bank_name: 'Unlinked', account_type: 'checking', account_purpose: 'sync_only')
    on_ar = company.bank_accounts.create!(bank_name: 'Wrong', account_type: 'checking', account_purpose: 'sync_only', chart_of_account: ar)
    # A card on the checking account's ledger account is refused now; this
    # is one saved before that, which the warning still has to catch.
    card = company.bank_accounts.create!(bank_name: 'Visa', account_type: 'credit_card', account_purpose: 'sync_only')
    card.update_column(:chart_of_account_id, bank_gl.id)

    get '/api/v1/bank_accounts', headers: headers
    expect(response).to have_http_status(:ok), response.body
    problems = body['bank_accounts'].to_h { |b| [b['id'], b['deposit_problem']] }
    expect(problems[good.id]).to be_nil
    expect(problems[unlinked.id]).to include("isn't linked")
    expect(problems[on_ar.id]).to include('receivables')
    expect(problems[card.id]).to include('credit card')
  end

end

