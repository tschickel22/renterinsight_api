# frozen_string_literal: true

require 'rails_helper'

# Found while filming "Trial balance, general ledger and aging" (2026-12-09):
# the General Ledger ignored the Accounting View, AR Aging named a customer
# billed as an account Unknown, and AP Aging aged purchase orders, not bills.
RSpec.describe 'Accounting reports: ledger and aging', type: :request do
  let(:company) { create(:company, industry: 'manufactured_housing') }
  let(:user) do
    User.create!(email: "u-#{SecureRandom.hex(4)}@example.com", first_name: 'Book', last_name: 'Keeper', password: 'Pass1234!',
                 company_id: company.id, role: 'company_admin', status: 'active')
  end
  let(:headers) do
    { 'Authorization' => "Bearer #{JsonWebToken.encode(user_id: user.id, company_id: company.id)}", 'Content-Type' => 'application/json' }
  end
  let(:north) { company.locations.create!(name: "North-#{SecureRandom.hex(3)}", timezone: 'UTC') }
  let(:south) { company.locations.create!(name: "South-#{SecureRandom.hex(3)}", timezone: 'UTC') }

  def body = JSON.parse(response.body)

  describe 'General Ledger' do
    let(:accounts) { company.chart_of_accounts.where(is_header: [false, nil]) }
    let(:cash) { accounts.where(account_type: 'asset').order(:account_number).first }
    let(:expense) { accounts.where(account_type: 'expense').order(:account_number).first }

    def entry(amount, location)
      je = company.journal_entries.build(entry_date: Date.new(2026, 11, 10), memo: 'Entry', source_type: 'manual', posted_by: user)
      je.journal_entry_lines.build(chart_of_account: expense, debit_amount: amount, credit_amount: 0, location_id: location.id)
      je.journal_entry_lines.build(chart_of_account: cash, debit_amount: 0, credit_amount: amount, location_id: location.id)
      je.save!
      je
    end

    it 'covers the location picked in the Accounting View, as the Trial Balance does' do
      in_north = entry(75, north)
      entry(900, south)

      get '/api/v1/accounting/reports/general_ledger', headers: headers,
          params: { account_id: expense.id, start_date: '2026-11-01', end_date: '2026-11-30', accounting_location_id: north.id }
      expect(body['transactions'].map { |t| t['journal_entry_id'] }).to eq([in_north.id])
      expect(body['closing_balance'].to_d).to eq(75)

      get '/api/v1/accounting/reports/trial_balance', headers: headers,
          params: { as_of_date: '2026-11-30', accounting_location_id: north.id }
      row = body['rows'].find { |r| r['account_id'] == expense.id }
      expect(row['debit_balance'].to_d).to eq(75)
    end

    it 'still lets a location picked on the report win' do
      entry(75, north)
      in_south = entry(900, south)

      get '/api/v1/accounting/reports/general_ledger', headers: headers,
          params: { account_id: expense.id, start_date: '2026-11-01', end_date: '2026-11-30',
                    accounting_location_id: north.id, location_id: south.id }
      expect(body['transactions'].map { |t| t['journal_entry_id'] }).to eq([in_south.id])
    end
  end

  describe 'AR Aging' do
    it 'names the account an invoice is billed to when it has no contact' do
      account = company.accounts.create!(name: 'Prairie View Rentals')
      invoice = company.invoices.create!(invoice_number: "INV-#{SecureRandom.hex(3)}", recipient: account, status: 'sent',
                                         invoice_date: Date.current - 10, due_date: Date.current + 20, location: north)
      invoice.update_columns(total: 300, amount_due: 300)

      get '/api/v1/accounting/reports/ar_aging', headers: headers
      row = body.dig('buckets', 'current', 'items').find { |r| r['id'] == invoice.id }
      expect(row.dig('party', 'name')).to eq('Prairie View Rentals')
    end

    it 'does not name a customer from another company' do
      other = create(:company, industry: 'manufactured_housing')
      foreign = other.accounts.create!(name: 'Someone Else LLC')
      invoice = company.invoices.create!(invoice_number: "INV-#{SecureRandom.hex(3)}", status: 'sent',
                                         invoice_date: Date.current - 10, due_date: Date.current + 20, location: north)
      invoice.update_columns(total: 300, amount_due: 300, recipient_type: 'Account', recipient_id: foreign.id)

      get '/api/v1/accounting/reports/ar_aging', headers: headers
      row = body.dig('buckets', 'current', 'items').find { |r| r['id'] == invoice.id }
      expect(row.dig('party', 'name')).to eq('Unknown')
    end
  end

  describe 'AP Aging' do
    def bill(status:, total:, due:, location:, vendor_name: 'Ridgeview Supply')
      b = company.bills.create!(vendor_name: vendor_name, bill_number: "B-#{SecureRandom.hex(3)}", bill_date: due - 30,
                                due_date: due, status: 'draft', total_amount: total, location: location)
      b.update_columns(status: status, balance_due: status == 'paid' ? 0 : total)
      b
    end

    it 'ages unpaid bills, the documents that post to Accounts Payable' do
      late = bill(status: 'pending', total: 400, due: Date.current - 45, location: north)
      part = bill(status: 'partially_paid', total: 250, due: Date.current + 5, location: north, vendor_name: 'Cedar Freight')
      bill(status: 'draft', total: 999, due: Date.current - 5, location: north)
      bill(status: 'paid', total: 120, due: Date.current - 5, location: north)
      bill(status: 'void', total: 80, due: Date.current - 5, location: north)

      get '/api/v1/accounting/reports/ap_aging', headers: headers
      expect(body['grand_total'].to_d).to eq(650)
      overdue = body.dig('buckets', 'days_31_60', 'items')
      expect(overdue.map { |r| r['id'] }).to eq([late.id])
      expect(overdue.first).to include('reference_number' => late.bill_number)
      expect(overdue.first.dig('party', 'name')).to eq('Ridgeview Supply')
      expect(body.dig('buckets', 'current', 'items').map { |r| r['id'] }).to eq([part.id])
    end

    it 'covers the location picked in the Accounting View' do
      bill(status: 'pending', total: 400, due: Date.current + 5, location: north)
      bill(status: 'pending', total: 700, due: Date.current + 5, location: south)

      get '/api/v1/accounting/reports/ap_aging', headers: headers, params: { accounting_location_id: south.id }
      expect(body['grand_total'].to_d).to eq(700)
    end
  end
end
