# frozen_string_literal: true

require 'rails_helper'

# Tom, 2026-12-09: Queue for Check Printing marked a bill Paid and posted the
# payment the moment the check was queued, before any check existed. A bill
# paid by a queued check is now paid when the check prints. And a bill paid by
# credit card credited a bank account; it now credits the card's liability.
RSpec.describe 'Paying a bill by queued check or credit card', type: :request do
  let(:company) { create(:company, industry: 'manufactured_housing') } # seeds the chart of accounts
  let(:dealer) do
    User.create!(email: "u-#{SecureRandom.hex(4)}@example.com", first_name: 'T', last_name: 'S', password: 'Pass1234!',
                 company_id: company.id, role: 'company_admin', status: 'active')
  end
  let(:headers) do
    { 'Authorization' => "Bearer #{JsonWebToken.encode(user_id: dealer.id, company_id: company.id)}", 'Content-Type' => 'application/json' }
  end
  let(:vendor) { Vendor.create!(company: company, name: 'Smith Set-Up') }
  let(:expense) { company.chart_of_accounts.where(account_type: 'expense', is_header: false, is_active: true).order(:account_number).first }
  let(:bank_gl) { company.chart_of_accounts.create!(account_number: '1099', name: 'Operating Checking', account_type: 'asset', sub_type: 'bank') }
  let(:card_gl) { company.chart_of_accounts.create!(account_number: '2199', name: 'Company Visa', account_type: 'liability', sub_type: 'current_liability') }
  let!(:bank) do
    BankAccount.create!(company: company, account_purpose: 'sync_only', account_type: 'checking', bank_name: 'First Bank',
                        is_active: true, check_printing_enabled: true, check_number: 1001, chart_of_account: bank_gl)
  end
  let!(:card) do
    BankAccount.create!(company: company, account_purpose: 'sync_only', account_type: 'credit_card', bank_name: 'Company Visa',
                        is_active: true, chart_of_account: card_gl)
  end

  def body = JSON.parse(response.body)

  def make_bill(amount = 500)
    company.bills.create!(vendor: vendor, bill_date: Date.new(2026, 12, 1), status: 'pending',
                          bill_line_items_attributes: [{ chart_of_account_id: expense.id, amount: amount }])
  end

  def pay(bill, **payment)
    post "/api/v1/bills/#{bill.id}/record_payment", headers: headers,
                                                     params: { payment: { amount: bill.total_amount, payment_date: '2026-12-09' }.merge(payment) }.to_json
  end

  def print_checks(checks, start = 1001)
    allow(CheckPrintingService).to receive(:generate_pdf_bytes).and_return('%PDF')
    post '/api/v1/printed_checks/print_batch', headers: headers,
                                               params: { check_ids: checks.map(&:id), starting_check_number: start }.to_json
    expect(response).to have_http_status(:ok), response.body
  end

  def credits_to(account) = JournalEntryLine.joins(:journal_entry)
                                            .where(chart_of_account_id: account.id, journal_entries: { is_void: false })
                                            .sum(:credit_amount)

  describe 'a bill paid by a queued printed check' do
    it 'stays unpaid with nothing posted until the check prints' do
      bill = make_bill
      pay(bill, payment_method: 'print_check', bank_account_id: bank.id)
      expect(response).to have_http_status(:ok), response.body

      bill.reload
      payment = bill.bill_payments.last
      expect(bill.status).to eq('pending')
      expect(bill.balance_due).to eq(500)
      expect(bill.amount_awaiting_print).to eq(500)
      expect(payment.awaiting_print).to be(true)
      expect(payment.journal_entry).to be_nil
      expect(credits_to(bank_gl)).to eq(0)
      expect(body['bill']['amount_awaiting_print'].to_d).to eq(500)
    end

    it 'posts the payment (debit AP, credit the bank) and marks the bill paid when the check prints' do
      bill = make_bill
      pay(bill, payment_method: 'print_check', bank_account_id: bank.id)
      check = company.printed_checks.find_by!(bill_id: bill.id)

      print_checks([check], 1001)

      bill.reload
      payment = bill.bill_payments.last
      expect(bill.status).to eq('paid')
      expect(bill.balance_due).to eq(0)
      expect(payment.awaiting_print).to be(false)
      expect(payment.check_number).to eq('1001')
      expect(payment.payment_date).to eq(check.reload.printed_on)
      lines = payment.journal_entry.journal_entry_lines
      expect(lines.find_by(chart_of_account_id: bank_gl.id).credit_amount).to eq(500)
      expect(lines.where('debit_amount > 0').sum(:debit_amount)).to eq(500)
      expect(check.journal_entry_id).to be_nil # the bill payment's entry carries it, not a second one
    end

    it 'leaves the bill unpaid with nothing posted when the queued check is voided' do
      bill = make_bill
      pay(bill, payment_method: 'print_check', bank_account_id: bank.id)
      check = company.printed_checks.find_by!(bill_id: bill.id)

      post "/api/v1/printed_checks/#{check.id}/void", headers: headers
      expect(response).to have_http_status(:ok), response.body

      bill.reload
      expect(bill.status).to eq('pending')
      expect(bill.balance_due).to eq(500)
      expect(bill.amount_awaiting_print).to eq(0)
      expect(bill.bill_payments.last.voided).to be(true)
      expect(JournalEntry.where(company_id: company.id, source_type: 'auto').where('memo LIKE ?', 'Payment for Bill%')).to be_empty
    end

    it 'refuses a second payment that would pay past a check already queued' do
      bill = make_bill
      pay(bill, payment_method: 'print_check', bank_account_id: bank.id)
      pay(bill, payment_method: 'ach', bank_account_id: bank.id)

      expect(response).to have_http_status(:unprocessable_entity)
      expect(body['error']).to include('already queued')
    end

    it 'Queue for Check Printing on the Bills list waits for the print too, and will not queue a bill twice' do
      bill = make_bill(300)
      2.times do
        post '/api/v1/bills/bulk_action', headers: headers,
                                          params: { bill_ids: [bill.id], action_type: 'queue_for_printing', bank_account_id: bank.id }.to_json
      end
      expect(body['errors'].first).to include('already queued')
      expect(company.printed_checks.where(bill_id: bill.id).count).to eq(1)
      expect(bill.reload.status).to eq('pending')

      print_checks(company.printed_checks.where(bill_id: bill.id), 2001)
      expect(bill.reload.status).to eq('paid')
      expect(credits_to(bank_gl)).to eq(300)
    end

    it 'voids the waiting check when the bill is voided, so it never prints' do
      bill = make_bill
      pay(bill, payment_method: 'print_check', bank_account_id: bank.id)
      check = company.printed_checks.find_by!(bill_id: bill.id)

      bill.reload.void!

      expect(check.reload.status).to eq('voided')
      expect(bill.bill_payments.last.voided).to be(true)
    end

    it 'leaves a payment queued before this rule alone when its check prints (it already posted)' do
      bill = make_bill
      payment = bill.record_payment!(amount: 500, payment_date: Date.new(2026, 12, 1), payment_method: 'ach', bank_account_id: bank.id)
      payment.update_columns(payment_method: 'print_check')
      check = company.printed_checks.create!(bank_account: bank, paid_to: 'Smith Set-Up', amount: 500, status: 'queued',
                                             bill_id: bill.id, bill_payment_id: payment.id)

      print_checks([check], 3001)

      expect(credits_to(bank_gl)).to eq(500)
      expect(bill.reload.status).to eq('paid')
    end
  end

  describe 'a bill paid by credit card' do
    it "credits the card's liability account, not a bank" do
      bill = make_bill
      pay(bill, payment_method: 'credit_card', bank_account_id: card.id)
      expect(response).to have_http_status(:ok), response.body

      expect(bill.reload.status).to eq('paid')
      expect(credits_to(card_gl)).to eq(500)
      expect(credits_to(bank_gl)).to eq(0)
    end

    it 'refuses a bank account picked as the card' do
      bill = make_bill
      pay(bill, payment_method: 'credit_card', bank_account_id: bank.id)

      expect(response).to have_http_status(:unprocessable_entity)
      expect(body['error']).to eq('Choose the credit card the bill was paid with')
      expect(bill.reload.status).to eq('pending')
    end

    it 'refuses a card that is not linked to a ledger account, instead of reading Paid with nothing posted' do
      card.update!(chart_of_account: nil)
      bill = make_bill
      pay(bill, payment_method: 'credit_card', bank_account_id: card.id)

      expect(response).to have_http_status(:unprocessable_entity)
      expect(body['error']).to include('not linked to a ledger account')
    end
  end
end
