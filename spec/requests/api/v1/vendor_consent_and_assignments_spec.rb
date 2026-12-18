# frozen_string_literal: true

require 'rails_helper'

# Consent asked while adding a vendor, and their work grouped by project (Tom, 2026-12-18).
RSpec.describe 'Vendor consent and assignments', type: :request do
  let(:company) { Company.create!(name: "Co-#{SecureRandom.hex(4)}", industry: 'manufactured_housing') }
  let(:admin) do
    User.create!(email: "u-#{SecureRandom.hex(4)}@example.com", first_name: 'Tess', last_name: 'Shaw', password: 'Pass1234!',
                 company_id: company.id, role: 'company_admin', status: 'active')
  end
  let(:headers) do
    { 'Authorization' => "Bearer #{JsonWebToken.encode(user_id: admin.id, company_id: company.id)}", 'Content-Type' => 'application/json' }
  end
  let(:vendor) { { name: 'Volt Electric', email: 'volt@example.com', phone: '3035550100' } }

  before { allow(ContractorAssignmentNotifierJob).to receive_message_chain(:set, :perform_later) }

  def body = JSON.parse(response.body)
  def add(**more) = post('/api/v1/vendors', headers: headers, params: { vendor: vendor }.merge(more).to_json)

  it 'records both answers with who and how' do
    add(sms_consent: true, sms_consent_note: 'Said yes on the phone', email_consent: true)

    expect(response).to have_http_status(:created)
    expect(body['smsConsent']).to include('smsOptIn' => true, 'consentSource' => 'dealer_recorded',
                                          'consentNote' => 'Said yes on the phone', 'consentRecordedBy' => 'Tess Shaw')
    expect(body['emailConsent']).to include('emailOptIn' => true, 'recordedBy' => 'Tess Shaw')
  end

  it 'adds nobody when texts are ticked without a phone or a note' do
    add(sms_consent: true)
    expect(response).to have_http_status(:unprocessable_entity)
    vendor[:phone] = ''
    add(sms_consent: true, sms_consent_note: 'Yes')
    expect(response).to have_http_status(:unprocessable_entity)
    expect(company.vendors.count).to eq(0)
  end

  it 'leaves emails going when nothing was ticked, and holds them once turned off' do
    add(sms_consent: false, email_consent: false)
    v = company.vendors.sole
    expect(body['emailConsent']['emailOptIn']).to be_nil
    expect(v.notice_recipients.map(&:email)).to eq(['volt@example.com'])

    post "/api/v1/vendors/#{v.id}/email-consent", headers: headers, params: { opted_in: false }.to_json
    expect(body['emailConsent']['emailOptIn']).to be(false)
    expect(company.vendors.sole.notice_recipients.map(&:email)).to eq([nil])
  end

  it "does not reach another company's vendor" do
    theirs = Company.create!(name: 'Elsewhere').vendors.create!(name: 'Not ours')
    post "/api/v1/vendors/#{theirs.id}/email-consent", headers: headers, params: { opted_in: false }.to_json
    expect(response).to have_http_status(:not_found)
    expect(theirs.reload.email_opt_in).to be_nil
  end

  it 'gives each task its phase and project, for any vendor type, and drops deleted projects' do
    supplier = company.vendors.create!(name: 'Steps Inc', vendor_type: 'supplier')
    task_on = lambda do |name, deleted|
      project = company.projects.create!(name: name, status: 'active', is_deleted: deleted)
      phase = project.project_phases.create!(company: company, name: 'Set', position: 0, status: 'not_started')
      task = phase.project_phase_tasks.create!(company: company, name: 'Level home', position: 0)
      ContractorAssignment.create!(contractor: supplier, assignable: task, company: company, status: 'assigned')
      [project, task]
    end
    project, task = task_on.call('Diaz home', false)
    task_on.call('Gone', true)

    get "/api/v1/contractors/#{supplier.id}/contractor_assignments", headers: headers

    expect(body.size).to eq(1)
    expect(body.first['assignable']).to include('id' => task.id, 'title' => 'Level home', 'phase' => hash_including('name' => 'Set'),
                                                'project' => hash_including('id' => project.id, 'name' => 'Diaz home', 'dealId' => nil))
  end
end
