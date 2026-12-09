# frozen_string_literal: true

require 'rails_helper'

# Found filming "The Accounting Dashboard" (2026-12-09): Commissions to Approve
# summed every commission, Bills Due This Week asked by bill date, the P&L
# trend ignored a Cash company and past recurring runs read as upcoming.
RSpec.describe 'Accounting dashboard figures', type: :request do
  let(:company) { create(:company, industry: 'manufactured_housing') } # seeds the chart of accounts
  let(:admin) do
    User.create!(email: "a-#{SecureRandom.hex(4)}@example.com", first_name: 'Ada', last_name: 'Admin', password: 'Pass1234!',
                 company_id: company.id, role: 'company_admin', status: 'active')
  end
  let(:headers) do
    { 'Authorization' => "Bearer #{JsonWebToken.encode(user_id: admin.id, company_id: company.id)}", 'Content-Type' => 'application/json' }
  end
  let(:location) { company.locations.first || company.locations.create!(name: 'Main') }
  let(:expense) { company.chart_of_accounts.where(account_type: 'expense', is_header: false, is_active: true).order(:account_number).first }

  def body = JSON.parse(response.body)

  describe 'commission payments total' do
    it 'sums only the commissions the list holds, not every status' do
      buyer = company.contacts.create!(first_name: 'Ana', last_name: 'Diaz')
      deal = company.deals.create!(location: location, contact_id: buyer.id, name: 'Approved home', selling_price: 100_000,
                                   home_cost: 80_000, actual_close_date: Date.current, stage: 'closed_won',
                                   owner_id: admin.id, primary_salesperson_id: admin.id)
      deal.update_columns(gl_posted: true)
      company.commission_payments.create!(deal: deal, payee_user: admin, amount: 1_500, status: 'pending')
      approved = company.commission_payments.create!(deal: deal, payee_user: admin, amount: 4_000, status: 'pending')
      approved.update_columns(status: 'approved')

      get '/api/v1/commission-payments', headers: headers, params: { status: 'pending', per_page: 1 }
      expect(response).to have_http_status(:ok), response.body
      expect(body['meta']['total']).to eq(1)
      expect(body['meta']['total_amount'].to_d).to eq(1_500)
    end
  end

  describe 'bills due by a day' do
    def bill(bill_date:, due_date:, status: 'pending', amount: 100)
      b = company.bills.create!(vendor_name: 'Acme', bill_date: bill_date, due_date: due_date, status: 'draft',
                                bill_line_items_attributes: [{ chart_of_account_id: expense.id, amount: amount }])
      b.update!(status: status) unless status == 'draft'
      b
    end

    it 'counts bills owed and due by then, overdue ones too, whenever they were entered' do
      today = Date.current
      due_this_week = bill(bill_date: today - 40, due_date: today + 3, amount: 300)
      overdue = bill(bill_date: today - 60, due_date: today - 5, amount: 200)
      due_later = bill(bill_date: today, due_date: today + 30, amount: 50)
      draft = bill(bill_date: today - 10, due_date: today + 1, status: 'draft', amount: 70)

      get '/api/v1/bills', headers: headers, params: { due_by: (today + 7).iso8601, per_page: 200 }
      expect(response).to have_http_status(:ok), response.body
      ids = body['items'].map { |b| b['id'] }
      expect(ids).to contain_exactly(due_this_week.id, overdue.id)
      expect(ids).not_to include(due_later.id, draft.id)
      expect(body['meta']['balance_due_total'].to_d).to eq(500)
    end
  end

  describe 'dashboard widgets' do
    it 'runs the P&L trend on the company accounting method' do
      AccountingSettings.for_company(company).update!(accounting_method: 'cash')
      expect_any_instance_of(Reports::ProfitAndLossReportService)
        .to receive(:generate).exactly(6).times.with(hash_including(basis: 'cash'))
        .and_return(total_revenue: 0, total_expenses: 0, total_cogs: 0, net_income: 0)

      get '/api/v1/accounting/dashboard', headers: headers
      expect(response).to have_http_status(:ok), response.body
    end

    it 'never reports Total AP as 0 when the AP report fails' do
      allow_any_instance_of(Reports::ApAgingReportService).to receive(:generate).and_raise(RuntimeError, 'ap report failed')

      expect { get '/api/v1/accounting/dashboard', headers: headers }.to raise_error(RuntimeError, 'ap report failed')
    end

    it 'totals AP from the unpaid bills the AP Aging report ages' do
      b = company.bills.create!(vendor_name: 'Acme', bill_date: Date.current - 10, due_date: Date.current + 3, status: 'draft',
                                bill_line_items_attributes: [{ chart_of_account_id: expense.id, amount: 275 }])
      b.update!(status: 'pending')
      expect(b.reload.balance_due.to_d).to eq(275)

      get '/api/v1/accounting/dashboard', headers: headers
      expect(response).to have_http_status(:ok), response.body
      expect(body['ar_ap_summary']['total_ap'].to_d).to eq(275)
    end

    it 'marks recurring runs dated before today as overdue, not upcoming' do
      company.recurring_journal_entries.create!(name: 'Missed accrual', frequency: 'monthly', next_run_date: Date.current - 3, is_active: true)
      company.recurring_journal_entries.create!(name: 'Next accrual', frequency: 'monthly', next_run_date: Date.current + 3, is_active: true)

      get '/api/v1/accounting/dashboard', headers: headers
      expect(response).to have_http_status(:ok), response.body
      rows = body['upcoming_recurring'].index_by { |r| r['name'] }
      expect(rows['Missed accrual']['overdue']).to be(true)
      expect(rows['Next accrual']['overdue']).to be(false)
      expect(rows['Next accrual']['id']).to be_present
    end

    it 'says why a recurring run could not post' do
      rje = company.recurring_journal_entries.create!(name: 'Blocked accrual', frequency: 'monthly', next_run_date: company.today - 40,
                                                      is_active: true, auto_post: true)
      rje.record_run_problem!(code: 'closed_period', message: 'Nov 1, 2026 is in a closed month')

      get '/api/v1/accounting/dashboard', headers: headers
      row = body['upcoming_recurring'].find { |r| r['name'] == 'Blocked accrual' }
      expect(row).to include('overdue' => true, 'auto_post' => true, 'problem' => 'Nov 1, 2026 is in a closed month')
    end
  end
end
