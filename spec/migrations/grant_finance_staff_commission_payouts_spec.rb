# frozen_string_literal: true

require 'rails_helper'
require Rails.root.join('db/migrate/20261209154317_grant_finance_staff_commission_payouts')

# The bookkeeper could approve a commission payment but never mark it paid: the
# controller checks commission_payments:mark_paid and :reverse, and no database
# had those actions, so only admins (who skip the role check) got past it.
RSpec.describe GrantFinanceStaffCommissionPayouts do
  let(:resource) { Resource.find_or_create_by!(key: 'commission_payments') { |r| r.name = 'Commission Payments'; r.category = 'operations'; r.active = true } }
  let!(:all_scope) { Scope.find_or_create_by!(key: 'all') { |s| s.name = 'All' } }
  let(:company) { Company.create!(name: "Payout Co #{SecureRandom.hex(3)}") }

  def system_role(key)
    Role.find_by(key: key, company_id: nil) ||
      Role.create!(key: key, name: key.titleize, tier: 'company', company_id: nil, is_system_role: true, active: true)
  end

  def actions_on(role)
    role.role_permissions.granted.joins(:resource, :action)
        .where(resources: { key: 'commission_payments' }).pluck('actions.key')
  end

  around { |example| ActiveRecord::Migration.suppress_messages(&example) }

  before do
    resource
    RolePermission.joins(:action).where(actions: { key: %w[mark_paid reverse] }).delete_all
    Action.where(key: %w[mark_paid reverse]).delete_all
  end

  it 'creates the actions and grants them to the system Finance Staff and Company Administrator roles' do
    finance = system_role('finance_staff')
    admin = system_role('company_admin')

    described_class.new.up

    expect(Action.where(key: %w[mark_paid reverse]).count).to eq(2)
    expect(actions_on(finance)).to include('mark_paid', 'reverse')
    expect(actions_on(admin)).to include('mark_paid', 'reverse')
  end

  it 'leaves custom company roles alone' do
    system_role('finance_staff')
    custom = Role.create!(key: 'finance_staff', name: 'Our Bookkeeper', tier: 'company', company_id: company.id, active: true)

    described_class.new.up

    expect(actions_on(custom)).to be_empty
  end

  it 'is safe to run twice and keeps an explicit revoke' do
    finance = system_role('finance_staff')
    described_class.new.up
    finance.role_permissions.joins(:action).where(actions: { key: 'reverse' }).update_all(granted: false)

    expect { described_class.new.up }.not_to(change { RolePermission.count })
    expect(actions_on(finance)).to include('mark_paid')
    expect(actions_on(finance)).not_to include('reverse')
  end

  it 'gives a freshly seeded Finance Staff role approve, mark paid and reverse' do
    Action.seed_defaults
    finance = system_role('finance_staff')

    Role.grant_finance_staff_permissions!(finance)

    expect(actions_on(finance)).to include('approve', 'mark_paid', 'reverse')
  end
end
