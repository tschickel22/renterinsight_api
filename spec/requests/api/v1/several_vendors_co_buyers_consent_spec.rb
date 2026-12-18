# frozen_string_literal: true

require 'rails_helper'

# What the screens send for several vendors, co-buyers and consent (Tom, 2026-12-18).
RSpec.describe 'Several vendors, co-buyers and consent', type: :request do
  let(:company) { Company.create!(name: "Co-#{SecureRandom.hex(4)}", industry: 'manufactured_housing') }
  let(:admin) do
    User.create!(email: "u-#{SecureRandom.hex(4)}@example.com", first_name: 'T', last_name: 'S', password: 'Pass1234!',
                 company_id: company.id, role: 'company_admin', status: 'active')
  end
  let(:headers) do
    { 'Authorization' => "Bearer #{JsonWebToken.encode(user_id: admin.id, company_id: company.id)}", 'Content-Type' => 'application/json' }
  end
  let(:setter) { Contractor.create!(company: company, name: 'Smith Set-Up', status: 'active') }
  let(:electrician) { Contractor.create!(company: company, name: 'Volt Electric', status: 'active') }

  before { allow(ContractorAssignmentNotifierJob).to receive_message_chain(:set, :perform_later) }

  def body = JSON.parse(response.body)

  it 'saves several vendors at every level of a template and returns them' do
    both = [electrician.id, setter.id]
    post '/api/v1/project-templates', headers: headers, params: {
      project_template: { name: 'Set-up', default_vendor_ids: both },
      phases: [{ name: 'Set', default_vendor_ids: both, tasks: [{ name: 'Level', default_vendor_ids: both }] }]
    }.to_json

    expect(response).to have_http_status(:created)
    phase = body['template']['project_template_phases'].first
    expect(body['template']['default_vendor_ids']).to eq(both)
    expect(phase['default_vendor_ids']).to eq(both)
    expect(phase['default_tasks'].first['default_vendor_ids']).to eq(both)
    expect(phase['project_template_phase_tasks'].first['default_vendor_ids']).to eq(both)
  end

  it "refuses a list with another company's vendor in it" do
    theirs = Contractor.create!(company: Company.create!(name: 'Elsewhere'), name: 'Not Ours', status: 'active')
    post '/api/v1/project-templates', headers: headers,
         params: { project_template: { name: 'Set-up', default_vendor_ids: [setter.id, theirs.id] } }.to_json
    expect(response).to have_http_status(:unprocessable_entity)

    project = company.projects.create!(name: 'Diaz home', status: 'active')
    post "/api/v1/projects/#{project.id}/assign_project", headers: headers, params: { assigned_vendor_ids: [theirs.id] }.to_json
    expect(response).to have_http_status(:unprocessable_entity)
  end

  it 'puts several vendors on a live project and shows them all' do
    project = company.projects.create!(name: 'Diaz home', status: 'active')
    project.project_phases.create!(company: company, name: 'Set', position: 0, status: 'not_started')
    post "/api/v1/projects/#{project.id}/assign_project", headers: headers,
         params: { assigned_vendor_ids: [setter.id, electrician.id], apply_to_phases: true }.to_json
    expect(response).to have_http_status(:ok)

    get "/api/v1/projects/#{project.id}", headers: headers
    expect(body['project']['assigned_vendors'].map { |v| v['name'] }).to eq(['Smith Set-Up', 'Volt Electric'])
    expect(body['phases'].first['assigned_vendor_ids']).to eq([setter.id, electrician.id])
  end

  describe 'converting a lead' do
    let!(:lead) { company.leads.create!(first_name: 'Sam', last_name: 'Walker', email: 'sam@example.com') }

    it 'takes a spouse from their own lead' do
      spouse = company.leads.create!(first_name: 'Dre', last_name: 'Walker', email: 'dre@example.com')
      post "/api/crm/leads/#{lead.id}/convert", headers: headers, params: {
        account_name: 'Walker', create_contact: true, co_buyers: [{ lead_id: spouse.id, first_name: 'Andre', last_name: 'Walker' }]
      }.to_json
      expect(response).to have_http_status(:ok)
      expect(body['coApplicant'] || body['co_applicant']).to include('email' => 'dre@example.com')
      expect(spouse.reload.is_converted).to be(true)
    end

    it 'says why when a co-buyer is on another account, and converts nothing' do
      other = company.accounts.create!(name: 'Elsewhere', status: 'active')
      known = company.contacts.create!(first_name: 'Ana', last_name: 'Walker', account_id: other.id)
      post "/api/crm/leads/#{lead.id}/convert", headers: headers,
           params: { account_name: 'Walker', co_buyers: [{ contact_id: known.id }] }.to_json
      expect(response).to have_http_status(:unprocessable_entity)
      expect(body['error']).to match(/already on the account Elsewhere/)
      expect(lead.reload.is_converted).to be_falsey
    end
  end

  describe 'consent' do
    let!(:person) do
      User.create!(email: "p-#{SecureRandom.hex(4)}@example.com", first_name: 'Nia', last_name: 'Lee', password: 'Pass1234!',
                   company_id: company.id, role: 'staff', status: 'active')
    end

    it 'is saved from Add User' do
      expect_any_instance_of(InvitationService).to receive(:send_invitation)
      post "/api/companies/#{company.id}/invitations", headers: headers, params: {
        invitationType: 'company_user', email: 'new@example.com', recipientName: 'New Person', role: 'staff', sms_consent: true, email_consent: false
      }.to_json
      expect(response).to have_http_status(:created)
      expect(company.users.find_by!(email: 'new@example.com')).to have_attributes(sms_opt_in: true, email_opt_in: false)
    end

    it 'can be changed later, and an edit that leaves it out keeps it' do
      url = "/api/companies/#{company.id}/users/#{person.id}"
      patch url, headers: headers, params: { user: { first_name: 'Nia' }, sms_consent: false, email_consent: true }.to_json
      expect(person.reload).to have_attributes(sms_opt_in: false, email_opt_in: true, contact_consent_recorded_by_id: admin.id)
      patch url, headers: headers, params: { user: { first_name: 'Nya' } }.to_json
      expect(person.reload).to have_attributes(first_name: 'Nya', sms_opt_in: false)
    end

    it 'becomes a yes when they switch texts on for themselves' do
      admin.update!(sms_opt_in: false)
      pref = NotificationPreference.get_or_create_for(admin, 'lead_assigned')
      patch "/api/v1/notification-preferences/#{pref.id}", headers: headers, params: { notification_preference: { sms_enabled: true } }.to_json
      expect(response).to have_http_status(:ok)
      expect(admin.reload).to have_attributes(sms_opt_in: true, contact_consent_recorded_by_id: admin.id)
    end
  end
end
