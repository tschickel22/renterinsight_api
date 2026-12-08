# frozen_string_literal: true

require 'rails_helper'
require_relative '../../support/mcp_connector_helpers'

# Found filming the credit application video (2026-12-08): a finished
# application converting its lead by itself (no one signed in) also told the
# rep "Someone assigned contact 'Nora Lindgren' to you" and "Someone assigned
# account 'Nora Lindgren' to you", three bell notices for one finish.
RSpec.describe 'Credit application conversion notices', type: :request do
  include McpConnectorHelpers

  let(:company) { Company.create!(name: "Dealer-#{SecureRandom.hex(3)}", use_rbac_system: true) }
  let(:template) do
    AgreementTemplate.create!(company: company, name: 'Credit Application', template_type: 'upload', status: 'active',
                              document_url: 'private://dealertide-private-test/t/credit.pdf', sensitive: true,
                              field_placements: [{ 'id' => 'p1', 'fieldKey' => 'credit_app.ssn', 'fieldType' => 'text_input',
                                                   'isSignerField' => true, 'signerIndex' => 0 }])
  end
  let(:user) { connector_user(company, { 'agreements' => %w[read create update] }, connector: nil) }
  let(:lead_owner) { user }
  let(:lead) do
    company.leads.create!(first_name: 'Nora', last_name: 'Lindgren', email: 'nora@example.com', phone: '3035550193', owner_id: lead_owner.id)
  end

  before do
    seed_rbac!
    TenantModuleOverride.create!(company: company, module_key: 'finance.applications', is_enabled: true)
    template
    allow(CommunicationService).to receive(:send_sms).and_return({ success: true, communication: nil })
    allow(CommunicationService).to receive(:send_email).and_return({ success: true })
  end

  after { Current.reset }

  def finished_application
    post '/api/v1/credit_applications/start',
         params: { entity_type: 'Lead', entity_id: lead.id, template_id: template.id, contact_id: lead.id, delivery: 'send' },
         headers: app_headers(user)
    a = company.agreements.find(JSON.parse(response.body)['agreement_id'])
    a.agreement_signers.update_all(status: 'signed', signed_at: Time.current)
    a.update!(status: Agreement::STATUS_COMPLETED, completed_at: Time.current)
    Current.reset
    a.reload
  end

  def notices_for(person)
    Notification.where(recipient: person).where.not(notification_type: 'lead_assigned').pluck(:notification_type, :message)
  end

  it 'tells the rep once that the lead is now a customer, not also that a contact and account were assigned' do
    a = finished_application
    before_ids = Notification.pluck(:id)

    CreditApplications::ConvertLead.call(a)

    new_notices = Notification.where.not(id: before_ids).where(recipient: user)
    expect(new_notices.pluck(:notification_type, :message))
      .to eq([['credit_application_completed', 'Nora Lindgren finished a credit application and is now a customer.']])
  end

  context 'when the lead belongs to a different rep from the one who sent the application' do
    let(:lead_owner) do
      User.create!(email: "owner-#{SecureRandom.hex(4)}@example.com", first_name: 'Riley', last_name: 'Owner',
                   password: 'Pass1234!', company_id: company.id, role: 'sales_rep')
    end

    it 'still tells the owner, without saying Someone assigned it' do
      a = finished_application
      a.update_columns(prepared_by_id: user.id)
      CreditApplications::ConvertLead.call(a.reload)

      messages = Notification.where(recipient: lead_owner, notification_type: %w[contact_assigned account_assigned]).pluck(:message)
      expect(messages).to contain_exactly("Contact 'Nora Lindgren' was assigned to you", "Account 'Nora Lindgren' was assigned to you")
    end
  end

  describe 'a contact or account assigned with no one signed in' do
    it 'says it was assigned, and names whoever assigned it when someone is signed in' do
      Current.user = nil
      account = company.accounts.create!(name: 'Price household', owner_id: user.id)
      contact = company.contacts.create!(first_name: 'Dana', last_name: 'Price', account_id: account.id, owner_id: user.id)
      expect(Notification.find_by(notifiable: account, notification_type: 'account_assigned').message)
        .to eq("Account 'Price household' was assigned to you")
      expect(Notification.find_by(notifiable: contact, notification_type: 'contact_assigned').message)
        .to eq("Contact 'Dana Price' was assigned to you")

      manager = User.create!(email: "m-#{SecureRandom.hex(4)}@example.com", first_name: 'Morgan', last_name: 'Lead',
                             password: 'Pass1234!', company_id: company.id, role: 'sales_manager')
      Current.user = manager
      other = company.contacts.create!(first_name: 'Sam', last_name: 'Price', account_id: account.id, owner_id: user.id)
      expect(Notification.find_by(notifiable: other, notification_type: 'contact_assigned').message)
        .to eq("#{manager.name} assigned contact 'Sam Price' to you")
    end
  end
end
