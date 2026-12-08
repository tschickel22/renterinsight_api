# frozen_string_literal: true

require 'rails_helper'
require_relative '../../support/mcp_connector_helpers'

# Tom, 2026-12-08: a lead who finishes a credit application becomes a customer
# (matched on email or mobile, never on name, no deal opened); New Application
# works from a lead, a contact, or someone typed in on the Agreements page; the
# lead page links to an application started; a website application whose code
# cannot be texted tells the rep, who fixes the number with Send again.
RSpec.describe 'Credit applications for leads', type: :request do
  include McpConnectorHelpers

  let(:company) { Company.create!(name: "Dealer-#{SecureRandom.hex(3)}", use_rbac_system: true) }
  let(:template) do
    AgreementTemplate.create!(company: company, name: 'Credit Application', template_type: 'upload', status: 'active',
                              document_url: 'private://dealertide-private-test/t/credit.pdf', sensitive: true,
                              field_placements: [{ 'id' => 'p1', 'fieldKey' => 'credit_app.ssn', 'fieldType' => 'text_input',
                                                   'isSignerField' => true, 'signerIndex' => 0 },
                                                 { 'id' => 'p2', 'fieldKey' => 'credit_app.b_ssn', 'fieldType' => 'text_input',
                                                   'isSignerField' => true, 'signerIndex' => 1 }])
  end
  let(:user) { connector_user(company, { 'agreements' => %w[read create update] }, connector: nil) }
  let(:lead) do
    company.leads.create!(first_name: 'Nora', last_name: 'Lindgren', email: 'nora@example.com', phone: '3035550193', owner_id: user.id)
  end
  let(:texts) { [] }
  let(:emails) { [] }

  before do
    seed_rbac!
    TenantModuleOverride.create!(company: company, module_key: 'finance.applications', is_enabled: true)
    template
    allow(CommunicationService).to receive(:send_sms) { |**a| texts << a; { success: true, communication: nil } }
    allow(CommunicationService).to receive(:send_email) { |**a| emails << a; { success: true } }
  end

  def start_for(record, type, person = record, delivery = 'send')
    post '/api/v1/credit_applications/start',
         params: { entity_type: type, entity_id: record.id, template_id: template.id, contact_id: person.id, delivery: delivery },
         headers: app_headers(user)
    JSON.parse(response.body)
  end

  # Signed by everyone: what ConvertLead runs on.
  def finish!(agreement)
    agreement.agreement_signers.update_all(status: 'signed', signed_at: Time.current)
    agreement.update!(status: Agreement::STATUS_COMPLETED, completed_at: Time.current)
    agreement.reload
  end

  describe 'New Application on a lead' do
    it 'is filed on the lead, not on a contact, and the lead is the one applying' do
      body = start_for(lead, 'Lead')

      expect(response).to have_http_status(:ok)
      a = company.agreements.find(body['agreement_id'])
      expect(a).to have_attributes(lead_id: lead.id, contact_id: nil)
      expect(a.agreement_signers.first.signable).to eq(lead)
    end

    it 'offers the lead as the only person' do
      get '/api/v1/credit_applications/start_options', params: { entity_type: 'Lead', entity_id: lead.id }, headers: app_headers(user)
      expect(JSON.parse(response.body)['people'].map { |p| [p['name'], p['role']] }).to eq([['Nora Lindgren', 'Lead']])
    end
  end

  describe 'finishing it converts the lead' do
    it 'makes a customer and contact, moves the application to them, and tells the rep' do
      a = company.agreements.find(start_for(lead, 'Lead')['agreement_id'])
      finish!(a)

      expect { CreditApplications::ConvertLead.call(a) }.to change { company.accounts.count }.by(1)
      contact = company.contacts.find_by(email: 'nora@example.com')
      expect(lead.reload.is_converted).to be(true)
      expect(a.reload).to have_attributes(contact_id: contact.id, account_id: contact.account_id, lead_id: lead.id)
      expect(a.agreement_signers.first.signable).to eq(contact)
      expect(company.deals.count).to eq(0)
      notice = Notification.where(recipient: user, notification_type: 'credit_application_completed').last
      expect(notice.message).to eq('Nora Lindgren finished a credit application and is now a customer.')
      expect(notice.action_url).to eq("/agreements/#{a.id}")
    end

    it 'joins the existing contact with the same email instead of making a second one' do
      household = company.accounts.create!(name: 'Lindgren household')
      known = company.contacts.create!(first_name: 'Nora', last_name: 'Lindgren', email: 'NORA@example.com', phone: '7205550000', account_id: household.id)
      a = company.agreements.find(start_for(lead, 'Lead')['agreement_id'])
      finish!(a)

      expect { CreditApplications::ConvertLead.call(a) }.not_to(change { company.contacts.count })
      expect(a.reload).to have_attributes(contact_id: known.id, account_id: household.id)
      expect(lead.reload.converted_account_id).to eq(household.id)
    end

    it 'joins the existing contact with the same mobile' do
      known = company.contacts.create!(first_name: 'N', last_name: 'L', email: 'other@example.com', phone: '(303) 555-0193',
                                       account_id: company.accounts.create!(name: 'Known').id)
      a = company.agreements.find(start_for(lead, 'Lead')['agreement_id'])
      finish!(a)

      CreditApplications::ConvertLead.call(a)
      expect(a.reload.contact_id).to eq(known.id)
    end

    it 'never joins a customer just because the name matches (two families can share a name)' do
      same_name = company.accounts.create!(name: 'Nora Lindgren')
      a = company.agreements.find(start_for(lead, 'Lead')['agreement_id'])
      finish!(a)

      CreditApplications::ConvertLead.call(a)
      expect(a.reload.account_id).not_to eq(same_name.id)
    end

    it 'makes the website co-applicant the second contact on the customer' do
      a = company.agreements.find(start_for(lead, 'Lead')['agreement_id'])
      CreditApplications::CoApplicant.add!(a, { name: 'Erik Lindgren', email: 'erik@example.com', phone: '3035550194' })
      finish!(a)

      contact = CreditApplications::ConvertLead.call(a)
      erik = company.contacts.find_by(first_name: 'Erik', last_name: 'Lindgren')
      expect(erik.account_id).to eq(contact.account_id)
      expect(a.agreement_signers.order(:signing_order).last.signable).to eq(erik)
    end

    it 'leaves a lead who started but has not finished as a lead' do
      a = company.agreements.find(start_for(lead, 'Lead')['agreement_id'])

      expect(CreditApplications::ConvertLead.call(a)).to be_nil
      expect(lead.reload.is_converted).to be(false)
    end

    it 'is started by completing the agreement' do
      a = company.agreements.find(start_for(lead, 'Lead')['agreement_id'])
      allow(SealAgreementJob).to receive(:perform_now)
      a.agreement_signers.update_all(status: 'signed', signed_at: Time.current)

      a.reload.complete!
      expect(lead.reload.is_converted).to be(true)
    end

    it 'converting a lead by hand also moves its applications to the new contact' do
      a = company.agreements.find(start_for(lead, 'Lead')['agreement_id'])
      result = Leads::Converter.new(lead, company: company, user: user).call(account_mode: 'new', create_contact_param: true)

      expect(a.reload.contact_id).to eq(result.contact.id)
    end
  end

  describe 'New Application on the Agreements page' do
    def new_customer(params)
      post '/api/v1/credit_applications/new_customer', params: params, headers: app_headers(user)
      JSON.parse(response.body)
    end

    it 'saves someone typed in as a customer and contact, not a lead, and the application can start on them' do
      body = new_customer(first_name: 'Ada', last_name: 'Walker', email: 'ada@example.com', phone: '(303) 555-0150')

      expect(response).to have_http_status(:created)
      contact = company.contacts.find(body['entity_id'])
      expect(body).to include('entity_type' => 'Contact', 'existing' => false)
      expect(contact.account.name).to eq('Ada Walker')
      expect(company.leads.where(email: 'ada@example.com')).to be_empty

      a = company.agreements.find(start_for(contact, 'Contact')['agreement_id'])
      expect(a).to have_attributes(contact_id: contact.id, account_id: contact.account_id)
    end

    it 'uses the contact already here with that email or mobile' do
      known = company.contacts.create!(first_name: 'Ada', last_name: 'Walker', email: 'ada@example.com', phone: '3035550150')
      body = new_customer(first_name: 'Ada', last_name: 'W', email: 'other@example.com', phone: '303-555-0150')

      expect(body).to include('entity_id' => known.id, 'existing' => true)
    end

    it 'needs a name and a mobile number' do
      new_customer(first_name: 'Ada', last_name: '', phone: '3035550150')
      expect(response).to have_http_status(:unprocessable_entity)
      new_customer(first_name: 'Ada', last_name: 'Walker', phone: '555')
      expect(response).to have_http_status(:unprocessable_entity)
    end
  end

  describe 'the lead page link' do
    it 'lists the applications the lead started, and nothing for a lead with none' do
      a = company.agreements.find(start_for(lead, 'Lead')['agreement_id'])
      other = company.leads.create!(first_name: 'No', last_name: 'Apps', email: 'none@example.com', phone: '3035550101')

      get '/api/v1/credit_applications/for_lead', params: { lead_id: lead.id }, headers: app_headers(user)
      expect(JSON.parse(response.body)['applications'].map { |x| x['id'] }).to eq([a.id])
      get '/api/v1/credit_applications/for_lead', params: { lead_id: other.id }, headers: app_headers(user)
      expect(JSON.parse(response.body)['applications']).to eq([])
    end
  end

  # The fact check on the training video found this (2026-12-08): a code that
  # failed on an application staff sent told only the buyer.
  describe 'an application staff sent, whose code fails when the buyer opens it' do
    it 'tells the rep who sent it, with the reason, and marks the application' do
      a = company.agreements.find(start_for(lead, 'Lead')['agreement_id'])
      signer = a.agreement_signers.first
      allow(CommunicationService).to receive(:send_sms).and_return({ success: false, error: 'carrier rejected' })

      post "/sign/#{signer.access_token}/send_code"

      expect(response).to have_http_status(:unprocessable_entity)
      expect(a.reload.metadata['code_not_sent']).to be(true)
      notice = Notification.where(recipient: user, notification_type: 'credit_application_code_failed').last
      expect(notice.message).to eq("We could not text Nora Lindgren the code to open the credit application: the text to (***) ***-0193 did not go through. " \
                                   'Open it and use Send again to fix the mobile number, or call them.')
    end

    it 'tells the rep when the number has opted out of texts' do
      a = company.agreements.find(start_for(lead, 'Lead')['agreement_id'])
      allow(CommunicationService).to receive(:send_sms).and_raise(CommunicationService::OptOutError.new('opted out'))

      CreditApplications::PhoneCheck.new(a.agreement_signers.first).send_code!
      expect(Notification.where(notification_type: 'credit_application_code_failed').last.message).to include('has opted out of texts')
    end
  end

  describe 'a website application whose code could not be texted' do
    let(:form) { company.intake_forms.create!(name: 'Apply for Financing', credit_application_template_id: template.id, is_active: true, notified_user_id: user.id) }
    let(:submission) do
      form.intake_submissions.create!(data: { 'first_name' => 'Nora', 'last_name' => 'Lindgren', 'email' => 'nora@example.com',
                                              'phone' => '3035550193' }, submitted_at: Time.current)
    end

    before do
      allow(CommunicationService).to receive(:send_sms).and_raise(ActiveRecord::RecordInvalid.new(Communication.new))
    end

    it 'keeps the application, says the code failed, and tells the rep (the buyer saw a plain Thank you, 2026-12-08)' do
      result = CreditApplications::StartFromForm.call(form: form, submission: submission)

      expect(result.code_failed).to be(true)
      expect(result.token).to be_nil
      expect(result.agreement.reload.metadata['code_not_sent']).to be(true)
      notice = Notification.where(notification_type: 'credit_application_code_failed').last
      expect(notice.message).to include('could not text Nora Lindgren the code').and include('they started on your website')
      expect(notice.action_url).to eq("/agreements/#{result.agreement.id}")
    end

    it 'tells the rep once, not on every try, and clears when a code gets through' do
      result = CreditApplications::StartFromForm.call(form: form, submission: submission)
      signer = result.agreement.agreement_signers.first
      signer.update_columns(phone_code_sent_at: 1.hour.ago)
      CreditApplications::PhoneCheck.new(signer.reload).send_code!
      expect(Notification.where(notification_type: 'credit_application_code_failed').count).to eq(1)

      allow(CommunicationService).to receive(:send_sms).and_return({ success: true, communication: nil })
      signer.update_columns(phone_code_sent_at: 1.hour.ago)
      expect(CreditApplications::PhoneCheck.new(signer.reload).send_code![:success]).to be(true)
      expect(result.agreement.reload.metadata).not_to have_key('code_not_sent')
    end

    it 'Send again fixes the mobile on the application and the lead, and sends the link' do
      result = CreditApplications::StartFromForm.call(form: form, submission: submission)
      a = result.agreement
      allow(CommunicationService).to receive(:send_sms) { |**x| texts << x; { success: true, communication: nil } }

      post "/api/v1/credit_applications/#{a.id}/send_again", params: { email: 'nora@example.com', phone: '(720) 555-0177' },
                                                             headers: app_headers(user)

      expect(response).to have_http_status(:ok)
      signer = a.agreement_signers.first.reload
      expect(signer.phone.gsub(/\D/, '')).to end_with('7205550177')
      expect(signer.phone_code_digest).to be_nil
      expect(signer.signable.phone.gsub(/\D/, '')).to end_with('7205550177')
      expect(a.reload.metadata).not_to have_key('code_not_sent')
      expect(texts.last[:to].gsub(/\D/, '')).to end_with('7205550177')
    end
  end
end
