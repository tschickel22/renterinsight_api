# frozen_string_literal: true

require 'rails_helper'

# Two gaps a bookkeeper hit (Tom, 2026-12-09):
#  - Finance Staff could approve a commission payment but not mark it paid or
#    reverse it; no role held commission_payments:mark_paid or :reverse.
#  - Pending GL Approval asked for accounting update even to look, while the page
#    that shows it asked for the commissions permission. It now follows
#    accounting alone: read to look, update to approve.
RSpec.describe 'Bookkeeper permissions on commission payouts and GL approval', type: :request do
  let(:company) do
    create(:company, industry: 'manufactured_housing').tap { |c| c.update!(use_rbac_system: true) }
  end
  let(:all_scope) { Scope.find_by!(key: 'all') }

  before do
    Resource.seed_defaults
    Action.seed_defaults
    Scope.seed_defaults
  end

  def headers_for(user)
    { 'Authorization' => "Bearer #{JsonWebToken.encode(user_id: user.id, company_id: company.id)}", 'Content-Type' => 'application/json' }
  end

  def user_with(role)
    user = company.users.create!(email: "u-#{SecureRandom.hex(4)}@example.com", first_name: 'Bo', last_name: 'Keeper',
                                 password: 'Pass1234!', role: 'user', status: 'active')
    user.user_role_assignments.create!(role: role, company_id: company.id, tier: 'company')
    user
  end

  def custom_role(grants)
    role = Role.create!(company_id: company.id, tier: 'company', key: "r_#{SecureRandom.hex(3)}", name: 'Custom', active: true)
    grants.each do |resource_key, action_keys|
      resource = Resource.find_by!(key: resource_key)
      Action.where(key: action_keys).each do |action|
        RolePermission.create!(role: role, resource: resource, action: action, scope: all_scope, granted: true)
      end
    end
    role
  end

  describe 'Finance Staff and commission payouts' do
    let(:finance_role) do
      Role.create!(company_id: nil, is_system_role: true, tier: 'company', key: 'finance_staff', name: 'Finance Staff', active: true)
          .tap { |r| Role.grant_finance_staff_permissions!(r) }
    end
    let(:bookkeeper) { user_with(finance_role) }
    let(:rep) do
      company.users.create!(email: "r-#{SecureRandom.hex(4)}@example.com", first_name: 'Rita', last_name: 'Rep',
                            password: 'Pass1234!', role: 'user', status: 'active')
    end
    let(:payment) do
      location = company.locations.first || company.locations.create!(name: 'Main')
      deal = company.deals.create!(location: location, account: company.accounts.create!(name: 'Diaz'), name: 'Diaz home',
                                   selling_price: 100_000, actual_close_date: Date.current, stage: 'closed_won')
      company.commission_payments.create!(deal: deal, payee_user: rep, amount: 1_000, status: 'approved',
                                          approved_by_user: rep, approved_at: Time.current)
    end

    # Missing payment_method / reason is refused with 400 only after the
    # permission check passes, so a 400 proves the door is open.
    it 'gets past the mark paid and reverse checks' do
      post "/api/v1/commission-payments/#{payment.id}/mark-paid", headers: headers_for(bookkeeper), params: {}.to_json
      expect(response).to have_http_status(:bad_request)

      post "/api/v1/commission-payments/#{payment.id}/reverse", headers: headers_for(bookkeeper), params: {}.to_json
      expect(response).to have_http_status(:bad_request)
    end

    it 'still refuses a role without them' do
      other = user_with(custom_role('commission_payments' => %w[read approve]))
      post "/api/v1/commission-payments/#{payment.id}/mark-paid", headers: headers_for(other), params: {}.to_json
      expect(response).to have_http_status(:forbidden)
    end
  end

  describe 'Pending GL Approval' do
    let(:location) { company.locations.first || company.locations.create!(name: 'Main') }
    let(:deal) do
      company.deals.create!(location: location, account: company.accounts.create!(name: 'Diaz'), name: 'Diaz home', selling_price: 100_000,
                            actual_close_date: Date.current, stage: 'closed_won')
    end

    it 'lets accounting read look but not approve, without any commissions permission' do
      reader = user_with(custom_role('accounting' => %w[read]))

      get '/api/v1/deal_approvals/pending', headers: headers_for(reader)
      expect(response).to have_http_status(:ok)
      get '/api/v1/deal_approvals/stats', headers: headers_for(reader)
      expect(response).to have_http_status(:ok)

      post "/api/v1/deal_approvals/#{deal.id}/approve", headers: headers_for(reader), params: {}.to_json
      expect(response).to have_http_status(:forbidden)
      expect(deal.reload.gl_posted).to be_falsey
    end

    it 'lets accounting update reach approval without any commissions permission' do
      bookkeeper = user_with(custom_role('accounting' => %w[read update]))

      post "/api/v1/deal_approvals/#{deal.id}/approve", headers: headers_for(bookkeeper), params: {}.to_json
      expect(response).not_to have_http_status(:forbidden)
    end

    it 'refuses someone with commissions but no accounting' do
      commissions_only = user_with(custom_role('commissions' => %w[read update]))

      get '/api/v1/deal_approvals/pending', headers: headers_for(commissions_only)
      expect(response).to have_http_status(:forbidden)
    end
  end
end
