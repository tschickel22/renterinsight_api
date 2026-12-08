# frozen_string_literal: true

require 'rails_helper'

# Coastal Breeze, 2026-12-07: a buyer on the dealer's website applies for
# financing. They send name, phone and email (that is a lead), go straight on
# to the credit application, prove the phone with a texted code, can save and
# finish later, and the answers never reach anyone else.
RSpec.describe 'Website credit application', type: :request do
  include ActiveJob::TestHelper

  let(:company) { Company.create!(name: "Coastal-#{SecureRandom.hex(3)}") }
  let(:placements) do
    [
      { 'id' => 'p1', 'fieldKey' => 'credit_app.ssn', 'fieldType' => 'text_input', 'isSignerField' => true, 'signerIndex' => 0 },
      { 'id' => 'p2', 'fieldKey' => 'credit_app.income', 'fieldType' => 'text_input', 'isSignerField' => true, 'signerIndex' => 0,
        'askFirst' => { 'id' => 'a_second_job', 'question' => 'Do you have a second job?' } },
      { 'id' => 'p3', 'fieldKey' => 'credit_app.co_ssn', 'fieldType' => 'text_input', 'isSignerField' => true, 'signerIndex' => 1 },
      { 'id' => 'sig', 'fieldKey' => 'signer.signature', 'fieldType' => 'signature', 'isSignerField' => true, 'signerIndex' => 0 }
    ]
  end
  let(:sensitive) { true }
  let(:template) do
    AgreementTemplate.create!(company: company, name: 'Credit Application', template_type: 'upload', status: 'active',
                              document_url: 'private://dealertide-private-test/t/credit.pdf',
                              field_placements: placements, sensitive: sensitive)
  end
  let(:schema) do
    [
      { 'name' => 'first_name', 'label' => 'First name', 'type' => 'text', 'leadField' => 'first_name', 'order' => 1 },
      { 'name' => 'last_name', 'label' => 'Last name', 'type' => 'text', 'leadField' => 'last_name', 'order' => 2 },
      { 'name' => 'email', 'label' => 'Email', 'type' => 'email', 'leadField' => 'email', 'order' => 3 },
      { 'name' => 'phone', 'label' => 'Mobile', 'type' => 'tel', 'leadField' => 'phone', 'order' => 4 }
    ]
  end
  let(:form) do
    IntakeForm.create!(company_id: company.id, name: 'Apply for Financing', schema: schema, is_active: true,
                       auto_create_lead: true, credit_application_template_id: template.id)
  end
  let(:texts) { [] }

  before do
    AbuseRateLimit::STORE.clear
    allow(TurnstileVerifier).to receive(:configured?).and_return(false)
    allow(CommunicationService).to receive(:send_sms) do |**args|
      texts << args
      comm = Communication.new
      allow(comm).to receive(:update_columns) { |attrs| texts.last[:saved_body] = attrs[:body] }
      { success: true, communication: comm }
    end
    allow(PrivateFiles).to receive(:url) { |v, **_| v && "https://s3.example.com/#{v.to_s.split('/').last}" }
  end

  def apply!(phone: '303-570-9810')
    post "/f/#{form.public_id}/submit",
         params: { first_name: 'Tom', last_name: 'Buyer', email: 'tom.buyer@example.com', phone: phone }.to_json,
         headers: { 'CONTENT_TYPE' => 'application/json' }
    JSON.parse(response.body)
  end

  let(:agreement) { company.agreements.order(:id).last }
  let(:signer) { agreement.agreement_signers.first }
  let(:token) { signer.access_token }

  def code_from_text
    texts.find { |t| t.dig(:metadata, 'type') == 'credit_application_code' }[:body][/(\d{6}) is your code/, 1]
  end

  def pass!
    post "/sign/#{token}/send_code"
    post "/sign/#{token}/verify_code", params: { code: code_from_text }
    JSON.parse(response.body)['pass']
  end

  describe 'starting from the website form' do
    # Tom, 2026-12-07: in the dealer's office the buyer fills it in right there.
    # The code goes at once; no "please sign a document" email or text.
    it 'makes the lead, opens the application in place and texts the code, nothing else' do
      body = nil
      expect { body = apply! }.to change(company.leads, :count).by(1)
      expect(enqueued_jobs.map { |j| j['job_class'] }).not_to include('SendAgreementJob')

      expect(body['credit_application']['token']).to eq(token)
      expect(body['credit_application']['next_url']).to end_with("/sign/#{token}?view=steps")
      expect(body['redirect_url']).to eq(body['credit_application']['next_url'])
      expect(texts.map { |t| t.dig(:metadata, 'type') }).to eq(['credit_application_code'])
      expect(texts.first[:body]).to match(/\A.+: \d{6} is your code for your credit application\./)
      get "/sign/#{token}"
      expect(JSON.parse(response.body)['phone_check']).to include('code_sent' => true)
      expect(agreement).to have_attributes(title: 'Credit Application', status: 'sent', sensitive: true,
                                           delivery_method: 'both')
      expect(agreement.metadata).to include('credit_application' => true, 'verify_phone' => true, 'source' => 'website',
                                            'lead_id' => company.leads.last.id)
      expect(signer).to have_attributes(name: 'Tom Buyer', email: 'tom.buyer@example.com', phone: '303-570-9810',
                                        signable: company.leads.last)
      expect(agreement.merge_field_values).to include('contact.first_name' => 'Tom', 'contact.email' => 'tom.buyer@example.com')
    end

    it 'addresses it to the person typing, even when the form matched someone else by phone' do
      company.leads.create!(first_name: 'Rosa', last_name: 'Delgado', email: 'rosa@example.com', phone: '303-570-9810')
      apply!

      expect(signer.name).to eq('Tom Buyer')
      expect(agreement.merge_field_values).to include('contact.first_name' => 'Tom')
    end

    # Tom, 2026-12-07: "this shouldn't trigger a repeat inquiry".
    it 'tells the rep a credit application started, never a repeat inquiry' do
      rep = User.create!(email: "rep-#{SecureRandom.hex(3)}@example.com", password: 'Pass1234!', company_id: company.id,
                         role: 'sales_rep', first_name: 'R', last_name: 'P')
      form.update!(notified_user_id: rep.id)
      company.leads.create!(first_name: 'Rosa', last_name: 'Delgado', email: 'rosa@example.com', phone: '303-570-9810')
      emails = []
      allow(CommunicationService).to receive(:send_email) { |**a| emails << a; { success: true } }

      apply!

      subjects = emails.map { |e| e[:subject] }
      expect(subjects).to include('Credit application started: Tom Buyer - Apply for Financing')
      expect(subjects.grep(/Repeat Inquiry/i)).to be_empty
      expect(emails.map { |e| e[:body] }.join).not_to include('re-submitted')
    end

    it 'still takes the lead, without an application, when no mobile number was given' do
      body = apply!(phone: '')

      expect(body['success']).to be(true)
      expect(body['credit_application']).to be_nil
      expect(company.agreements.count).to eq(0)
    end

    it 'opens a new application each time, never one already in progress' do
      apply!
      first = agreement.id
      apply!

      expect(company.agreements.order(:id).last.id).not_to eq(first)
    end

    it 'refuses a template from another company' do
      other = AgreementTemplate.create!(company: Company.create!(name: 'Other'), name: 'Theirs', template_type: 'upload')
      form.credit_application_template_id = other.id

      expect(form).not_to be_valid
    end
  end

  describe 'the texted code' do
    before { apply! }

    it 'shows nothing of the application before the code' do
      get "/sign/#{token}"
      body = JSON.parse(response.body)

      expect(body['phone_check']).to include('required' => true, 'phone_hint' => '(***) ***-9810')
      expect(body['agreement'].keys).to contain_exactly('id', 'title', 'status')
      expect(body.to_s).not_to include('tom.buyer@example.com')

      post "/sign/#{token}/sign", params: { typed_signature: 'Tom Buyer' }
      expect(response).to have_http_status(:forbidden)
    end

    it 'texts a code to the phone on file, kept only as a digest and blanked from the saved text' do
      post "/sign/#{token}/send_code"
      expect(response).to have_http_status(:unprocessable_entity) # one just went with the form

      travel 31.seconds do
        post "/sign/#{token}/send_code"
      end
      expect(response).to have_http_status(:ok)
      expect(texts.count { |t| t.dig(:metadata, 'type') == 'credit_application_code' }).to eq(2)
      sms = texts.find { |t| t.dig(:metadata, 'type') == 'credit_application_code' }
      expect(sms[:to]).to eq('303-570-9810')
      expect(sms[:saved_body]).to include('[code removed after sending]')
      expect(signer.reload.phone_code_digest).to be_present
      expect(signer.phone_code_digest).not_to include(code_from_text)
    end

    it 'turns away a wrong code and locks after five tries' do
      post "/sign/#{token}/send_code"
      5.times { post "/sign/#{token}/verify_code", params: { code: '000000' } }
      post "/sign/#{token}/verify_code", params: { code: code_from_text }

      expect(response).to have_http_status(:unprocessable_entity)
      expect(JSON.parse(response.body)['error']).to include('Too many tries')
    end

    it 'opens the application for the browser that passed' do
      pass = pass!
      get "/sign/#{token}", headers: { 'X-Signer-Pass' => pass }
      body = JSON.parse(response.body)

      expect(body['phone_check']).to be_nil
      expect(body['agreement']['field_placements']).to be_present
      expect(body['saved_values']).to eq({})
    end

    it 'does not open for a pass from another application' do
      pass = pass!
      apply!
      other = company.agreements.order(:id).last.agreement_signers.first

      get "/sign/#{other.access_token}", headers: { 'X-Signer-Pass' => pass }
      expect(JSON.parse(response.body)['phone_check']).to be_present
    end
  end

  describe 'finishing later' do
    before { apply! }

    it 'keeps only this signer’s own answers, encrypted, and brings them back after the code' do
      pass = pass!
      post "/sign/#{token}/progress", headers: { 'X-Signer-Pass' => pass },
                                      params: { field_values: { 'credit_app.ssn' => '123-45-6789', 'credit_app.co_ssn' => '999-99-9999' } }

      expect(JSON.parse(response.body)['saved']).to eq(1)
      raw = AgreementSigner.connection.select_value("SELECT draft_values FROM agreement_signers WHERE id = #{signer.id}")
      expect(raw).not_to include('123-45-6789')

      get "/sign/#{token}", headers: { 'X-Signer-Pass' => pass }
      expect(JSON.parse(response.body)['saved_values']).to eq('credit_app.ssn' => '123-45-6789')
    end

    it 'sends the link to finish, in plain words, only when they choose Finish later' do
      emails = []
      allow(CommunicationService).to receive(:send_email) { |**a| emails << a; { success: true } }
      pass = pass!
      post "/sign/#{token}/finish_later", headers: { 'X-Signer-Pass' => pass },
                                          params: { field_values: { 'credit_app.income' => '5000' } }

      expect(response).to have_http_status(:ok)
      expect(signer.reload.draft_answers).to eq('credit_app.income' => '5000')
      sms = texts.find { |t| t.dig(:metadata, 'type') == 'credit_application_saved' }
      expect(sms[:body]).to include('your credit application is saved', "/sign/#{token}?view=steps")
      email = emails.find { |e| e.dig(:metadata, 'type') == 'credit_application_saved' }
      expect(email[:subject]).to start_with('Your credit application with')
      expect([sms[:body], email[:subject], email[:body]].join).not_to match(/sign(ature)? (this|the|a) document|waiting for your signature/i)
      expect(email[:body]).not_to include('5000')
    end

    # Tom, 2026-12-08: the record's details were fake demo data, so the link
    # went nowhere. Finish later now says, and lets them fix, where it goes.
    describe 'where the finish link goes' do
      let(:staff) { company.users.create!(email: "s-#{SecureRandom.hex(3)}@example.com", first_name: 'S', last_name: 'T', password: 'Pass1234!', role: 'company_admin', status: 'active') }

      it 'at the desk: takes a corrected email and mobile, fixes the contact, and asks for the code again after' do
        allow(CommunicationService).to receive(:send_email).and_return(success: true)
        signer.start_in_person!(staff)
        contact = Contact.create!(company: company, first_name: 'Tom', last_name: 'Buyer', email: 'old@example.com', phone: '303-555-0113')
        signer.update!(signable: contact)

        post "/sign/#{token}/finish_later", params: { field_values: {}, email: 'New@Example.com', phone: '(720) 555-0142' }

        expect(response).to have_http_status(:ok)
        expect(JSON.parse(response.body)).to include('email' => 'new@example.com', 'phone' => '(***) ***-0142')
        expect(signer.reload).to have_attributes(email: 'new@example.com', phone: '(720) 555-0142', in_person_until: nil)
        expect(contact.reload.email).to eq('new@example.com')
        expect(contact.phone.gsub(/\D/, '')).to eq('7205550142')
        expect(texts.last[:to]).to eq('(720) 555-0142')
        expect(AgreementAuditLog.where(agreement: agreement, action: 'signer_contact_updated')).to exist

        get "/sign/#{token}"
        expect(JSON.parse(response.body)).to include('phone_check')
      end

      it 'from their own link: the email may change, the mobile may not' do
        pass = pass!
        post "/sign/#{token}/finish_later", headers: { 'X-Signer-Pass' => pass }, params: { email: 'me@example.com', phone: '720-555-0142' }
        expect(response).to have_http_status(:unprocessable_entity)
        expect(JSON.parse(response.body)['error']).to include('ask the dealership')

        post "/sign/#{token}/finish_later", headers: { 'X-Signer-Pass' => pass }, params: { email: 'me@example.com', phone: signer.phone }
        expect(response).to have_http_status(:ok)
        expect(signer.reload.email).to eq('me@example.com')
      end

      it 'refuses an email that is not one' do
        post "/sign/#{token}/finish_later", headers: { 'X-Signer-Pass' => pass! }, params: { email: 'nope' }
        expect(response).to have_http_status(:unprocessable_entity)
      end
    end

    it 'will not send the finish link without the code' do
      post "/sign/#{token}/finish_later"
      expect(response).to have_http_status(:forbidden)
    end

    it 'reminds them in plain words, not "waiting for your signature"' do
      emails = []
      allow(CommunicationService).to receive(:send_email) { |**a| emails << a; { success: true } }

      expect(SendAgreementReminderJob.perform_now(agreement.id, signer.id)).to be(true)
      sms = texts.find { |t| t.dig(:metadata, 'type') == 'credit_application_reminder' }
      expect(sms[:body]).to include('not finished yet', '?view=steps')
      expect(emails.map { |e| e[:subject] }.join).to include('is not finished')
      expect(emails.map { |e| e[:subject] }.join).not_to include('signature')
    end

    it 'keeps their yes/no answers with the saved answers, and no one else’s' do
      pass = pass!
      post "/sign/#{token}/progress", headers: { 'X-Signer-Pass' => pass },
                                      params: { field_values: { 'gate.a_second_job' => 'no', 'gate.b_second_job' => 'yes' } }

      get "/sign/#{token}", headers: { 'X-Signer-Pass' => pass }
      expect(JSON.parse(response.body)['saved_values']).to eq('gate.a_second_job' => 'no')
    end

    it 'drops the part-way copy once they sign' do
      pass = pass!
      post "/sign/#{token}/progress", headers: { 'X-Signer-Pass' => pass }, params: { field_values: { 'credit_app.ssn' => '123-45-6789' } }
      allow_any_instance_of(AgreementPdfService).to receive(:seal_document).and_return(true)

      post "/sign/#{token}/sign", headers: { 'X-Signer-Pass' => pass },
                                  params: { typed_signature: 'Tom Buyer', signature_method: 'type',
                                            field_values: { 'credit_app.ssn' => '123-45-6789' } }

      expect(response).to have_http_status(:ok)
      expect(signer.reload.draft_values).to be_nil
    end
  end

  # Tom, 2026-12-08: the co-applicant is the second signer on the same
  # application, added by the applicant before they sign.
  describe 'adding a co-applicant' do
    before { apply! }

    def add_co!(pass, **over)
      post "/sign/#{token}/co_applicant", headers: { 'X-Signer-Pass' => pass },
                                          params: { first_name: 'Pat', last_name: 'Buyer', email: 'pat@example.com', phone: '303-555-0100' }.merge(over)
      JSON.parse(response.body)
    end

    it 'asks the applicant, and makes the co-applicant the second signer with their own link' do
      pass = pass!
      get "/sign/#{token}", headers: { 'X-Signer-Pass' => pass }
      expect(JSON.parse(response.body)['co_applicant']).to eq('can_add' => true, 'name' => nil)

      allow(CommunicationService).to receive(:send_email).and_return({ success: true })
      body = add_co!(pass)

      expect(response).to have_http_status(:ok)
      expect(body).to include('name' => 'Pat Buyer', 'phone' => '(***) ***-0100')
      co = agreement.agreement_signers.order(:signing_order).last
      expect(co).to have_attributes(name: 'Pat Buyer', signing_order: 2)
      expect(texts.last.dig(:metadata, 'type')).to eq('credit_application_co_invite')
      expect(texts.last[:body]).to include('Tom Buyer added you as co-applicant')

      get "/sign/#{token}", headers: { 'X-Signer-Pass' => pass }
      expect(JSON.parse(response.body)['co_applicant']).to eq('can_add' => false, 'name' => 'Pat Buyer')
    end

    it 'gives the co-applicant the second part, behind their own code' do
      allow(CommunicationService).to receive(:send_email).and_return({ success: true })
      add_co!(pass!)
      co = agreement.agreement_signers.order(:signing_order).last

      get "/sign/#{co.access_token}"
      expect(JSON.parse(response.body)['phone_check']).to be_present
      travel 31.seconds
      post "/sign/#{co.access_token}/send_code"
      code = texts.last[:body][/(\d{6}) is your code/, 1]
      post "/sign/#{co.access_token}/verify_code", params: { code: code }
      get "/sign/#{co.access_token}", headers: { 'X-Signer-Pass' => JSON.parse(response.body)['pass'] }
      expect(JSON.parse(response.body)['signer']['signer_index']).to eq(1)
    end

    it 'adds only one, never without the code, and checks the mobile number' do
      post "/sign/#{token}/co_applicant", params: { first_name: 'Pat', last_name: 'Buyer', phone: '3035550100' }
      expect(response).to have_http_status(:forbidden).or have_http_status(:unauthorized)

      pass = pass!
      expect(add_co!(pass, phone: '555')['error']).to include('mobile number')
      allow(CommunicationService).to receive(:send_email).and_return({ success: true })
      add_co!(pass)
      add_co!(pass, first_name: 'Sam')
      expect(response).to have_http_status(:unprocessable_entity)
      expect(agreement.agreement_signers.count).to eq(2)
    end
  end

  describe 'when the dealer switched the template’s sensitive flag off' do
    let(:sensitive) { false }

    it 'is still a credit application, behind the code and the permission' do
      apply!

      expect(agreement.sensitive).to be(false)
      expect(agreement.credit_application?).to be(true)
      get "/sign/#{token}"
      expect(JSON.parse(response.body)['phone_check']).to be_present
    end
  end
end
