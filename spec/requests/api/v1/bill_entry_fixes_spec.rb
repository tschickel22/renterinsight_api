# frozen_string_literal: true

require 'rails_helper'
require Rails.root.join('spec/support/private_files_stub')

# Found filming "Enter a bill" (2026-12-08): terms never set a due date, a line
# on a bill for a job could not say it was for no job, and one stored file the
# signer could not handle took the whole Bills list down.
RSpec.describe 'Entering a bill', type: :request do
  let(:company) { create(:company, industry: 'manufactured_housing') } # seeds the chart of accounts
  let(:dealer) do
    User.create!(email: "u-#{SecureRandom.hex(4)}@example.com", first_name: 'T', last_name: 'S', password: 'Pass1234!',
                 company_id: company.id, role: 'company_admin', status: 'active')
  end
  let(:headers) do
    { 'Authorization' => "Bearer #{JsonWebToken.encode(user_id: dealer.id, company_id: company.id)}", 'Content-Type' => 'application/json' }
  end
  let(:project) { company.projects.create!(name: 'Diaz home', status: 'active') }
  let(:installer) { Contractor.create!(company: company, name: 'Smith Set-Up', status: 'active') }
  let(:expense) { company.chart_of_accounts.where(account_type: 'expense', is_header: false, is_active: true).order(:account_number).first }

  def body = JSON.parse(response.body)

  def create_bill(**attrs)
    post '/api/v1/bills', headers: headers, params: {
      bill: { vendor_id: installer.id, bill_date: '2026-12-01', status: 'draft',
              bill_line_items_attributes: [{ chart_of_account_id: expense.id, amount: 100 }] }.merge(attrs)
    }.to_json
    expect(response.status).to be_between(200, 201), response.body
    company.bills.find(body['id'])
  end

  describe 'payment terms' do
    it 'sets the due date from the terms when none is typed' do
      expect(create_bill(payment_terms: 'net_30').due_date).to eq(Date.new(2026, 12, 31))
      expect(create_bill(payment_terms: 'due_on_receipt').due_date).to eq(Date.new(2026, 12, 1))
      expect(create_bill(payment_terms: 'Net 15').due_date).to eq(Date.new(2026, 12, 16))
    end

    it 'keeps a typed due date, and leaves it blank for terms with no days' do
      expect(create_bill(payment_terms: 'net_30', due_date: '2026-12-20').due_date).to eq(Date.new(2026, 12, 20))
      expect(create_bill(payment_terms: '2% 10').due_date).to be_nil
      expect(create_bill.due_date).to be_nil
    end
  end

  describe 'a line that is for no job' do
    it 'stays off the job on a bill for a job, in the ledger and the job cost' do
      bill = create_bill(status: 'pending', project_id: project.id, bill_line_items_attributes: [
        { chart_of_account_id: expense.id, amount: 400, description: 'Set' },
        { chart_of_account_id: expense.id, amount: 60, description: 'Showroom bulbs', no_project: true }
      ])
      bulbs = bill.bill_line_items.find_by(description: 'Showroom bulbs')
      expect(bulbs.project_id).to be_nil
      expect(bulbs.effective_project_id).to be_nil
      expect(bill.bill_line_items.find_by(description: 'Set').project_id).to eq(project.id)

      debits = bill.journal_entry.journal_entry_lines.where('debit_amount > 0')
      expect(debits.where(project_id: project.id).sum(:debit_amount)).to eq(400)
      expect(debits.where(project_id: nil).sum(:debit_amount)).to eq(60)
      expect(project.project_cost_items.not_deleted.sum(:amount)).to eq(400)

      patch "/api/v1/bills/#{bill.id}", headers: headers, params: {
        bill: { bill_line_items_attributes: [{ id: bulbs.id, no_project: false, project_id: project.id }] }
      }.to_json
      expect(response).to have_http_status(:ok), response.body
      expect(project.project_cost_items.not_deleted.sum(:amount)).to eq(460)
    end
  end

  describe 'the Bills list' do
    before { stub_private_files }

    it 'still loads when one stored file cannot be signed' do
      good = create_bill
      bad = create_bill
      good.update_column(:attachments, [{ 'url' => 's3://dt-private-test/bills/1/ok.pdf', 'name' => 'ok.pdf' }])
      bad.update_column(:attachments, [{ 'url' => 'https://legacy-public-test.s3.amazonaws.com/bills/%FF.pdf', 'name' => 'x.pdf' }])

      get '/api/v1/bills', headers: headers, params: { accounting_location_id: 'all' }
      expect(response).to have_http_status(:ok)
      by_id = body['items'].index_by { |b| b['id'] }
      expect(by_id[good.id]['attachments'].first['url']).to start_with('https://')
      expect(by_id[bad.id]['attachments'].first['url']).to be_nil
      expect(by_id[bad.id]['attachments'].first['name']).to eq('x.pdf')
    end
  end
end
