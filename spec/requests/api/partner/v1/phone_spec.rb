# frozen_string_literal: true

require 'rails_helper'

# What a dealer's 3CX calls through the template from PhoneCalls::ThreeCxTemplate:
# caller lookup, call journaling, text conversation (chat) journaling, and
# create-lead-for-unknown-numbers.
RSpec.describe 'Api::Partner::V1 Phone (3CX)', type: :request do
  let(:company) { Company.create!(name: "Co-#{SecureRandom.hex(4)}", industry: 'manufactured_housing') }
  let(:other_company) { Company.create!(name: "Other-#{SecureRandom.hex(4)}", industry: 'manufactured_housing') }

  let!(:admin) do
    User.create!(email: "admin-#{SecureRandom.hex(4)}@example.com", first_name: 'Ada', last_name: 'Admin',
                 password: 'Pass1234!', company_id: company.id, role: 'admin', status: 'active')
  end
  let!(:rep) do
    User.create!(email: "meave-#{SecureRandom.hex(4)}@example.com", first_name: 'Meave', last_name: 'Agbon',
                 password: 'Pass1234!', company_id: company.id, role: 'user', status: 'active')
  end

  let!(:lead) { company.leads.create!(first_name: 'Pat', last_name: 'Buyer', phone: '(352) 555-0101', status: 'new', owner_id: rep.id) }

  def make_key(perms = { 'leads' => %w[read write] })
    ApiKey.new(company_id: company.id, name: '3CX phone system', key: "ri_live_#{SecureRandom.hex(24)}",
               permissions: perms, status: 'active', created_by_user_id: admin.id)
          .tap { |k| k.save!(validate: false) }
  end

  let(:key) { make_key }

  def headers(k = key)
    { 'Authorization' => "Bearer #{k.key}", 'Content-Type' => 'application/json' }
  end

  def report(overrides = {})
    {
      provider: '3cx', call_type: 'Inbound', direction: 'Inbound', number: '+13525550101',
      agent: '105', agent_email: rep.email, agent_name: 'Meave Agbon', duration: '95',
      started_at: '2026-11-06T15:00:00Z', entity_id: '[EntityId]', contact_id: '[Contact::ContactID]'
    }.merge(overrides)
  end

  describe 'lookup' do
    it 'finds the lead by the last ten digits and echoes the number asked' do
      post '/api/partner/v1/phone/lookup', params: { number: '+13525550101' }.to_json, headers: headers
      expect(response).to have_http_status(:ok)
      c = response.parsed_body['contacts'].first
      expect(c['id']).to eq("lead-#{lead.id}")
      expect(c['first_name']).to eq('Pat')
      expect(c['phone']).to eq('+13525550101')
      expect(c['url']).to end_with("/crm/leads/#{lead.id}")
    end

    it 'matches the seven digits 3CX sends when its digits-to-match setting is 7' do
      post '/api/partner/v1/phone/lookup', params: { number: '5550101' }.to_json, headers: headers
      c = response.parsed_body['contacts'].first
      expect(c['id']).to eq("lead-#{lead.id}")
      expect(c['phone']).to eq('5550101')
    end

    it 'logs a call reported with seven digits on the right lead' do
      post '/api/partner/v1/phone/calls', params: report(number: '5550101').to_json, headers: headers
      expect(lead.lead_activities.where(activity_type: 'call').count).to eq(1)
    end

    it 'returns an empty list for an unknown number' do
      get '/api/partner/v1/phone/lookup', params: { number: '+19995550000' }, headers: headers.except('Content-Type')
      expect(response.parsed_body['contacts']).to eq([])
    end

    it 'never reaches another company' do
      other_company.leads.create!(first_name: 'Not', last_name: 'Mine', phone: '3035550199', status: 'new')
      post '/api/partner/v1/phone/lookup', params: { number: '3035550199' }.to_json, headers: headers
      expect(response.parsed_body['contacts']).to eq([])
    end

    it 'refuses a key without leads permission' do
      k = make_key({ 'deals' => %w[read] })
      post '/api/partner/v1/phone/lookup', params: { number: '3525550101' }.to_json, headers: headers(k)
      expect(response).to have_http_status(:forbidden)
    end
  end

  describe 'calls' do
    it 'logs an answered call on the lead, credited to the rep, once' do
      expect do
        post '/api/partner/v1/phone/calls', params: report.to_json, headers: headers
      end.to change { lead.lead_activities.count }.by(1)
      expect(response).to have_http_status(:created)

      act = lead.lead_activities.last
      expect(act.activity_type).to eq('call')
      expect(act.call_direction).to eq('inbound')
      expect(act.call_outcome).to eq('answered')
      expect(act.user_id).to eq(rep.id)
      expect(act.status).to eq('completed')
      expect(act.duration_minutes).to eq(2)
      expect(act.subject).to eq('Incoming call (1 min 35 sec)')

      # 3CX retries: the same report again is recognised, not logged twice.
      expect do
        post '/api/partner/v1/phone/calls', params: report.to_json, headers: headers
      end.not_to(change { lead.lead_activities.count })
      expect(response.parsed_body['duplicate']).to be(true)
    end

    it 'uses the entity id 3CX hands back from the lookup' do
      contact = company.contacts.create!(first_name: 'Sam', last_name: 'Seller', phone: '4075550123')
      post '/api/partner/v1/phone/calls',
           params: report(number: '+14075559999', entity_id: "contact-#{contact.id}").to_json, headers: headers
      expect(contact.contact_activities.where(activity_type: 'call').count).to eq(1)
    end

    it 'keeps an unknown caller in the log without creating a lead when lead creation is off' do
      expect do
        post '/api/partner/v1/phone/calls', params: report(number: '+19995550000', create_lead: 'False').to_json,
                                            headers: headers
      end.not_to(change { company.leads.count })
      expect(response.parsed_body['matched']).to be(false)
      expect(company.phone_call_logs.unmatched.count).to eq(1)
    end

    it 'makes an unknown incoming caller a lead and logs the call on it when lead creation is on' do
      expect do
        post '/api/partner/v1/phone/calls', params: report(number: '3215550177', create_lead: 'True').to_json,
                                            headers: headers
      end.to change { company.leads.count }.by(1)
      body = response.parsed_body
      expect(body['created_lead']).to be(true)
      new_lead = company.leads.order(:id).last
      expect(body['record']).to eq("lead-#{new_lead.id}")
      expect(new_lead.last_name).to eq('(321) 555-0177')
      expect(new_lead.lead_activities.where(activity_type: 'call').count).to eq(1)
    end

    describe 'who owns a lead the phone system makes' do
      let!(:robert) do
        User.create!(email: "robert-#{SecureRandom.hex(4)}@example.com", first_name: 'Robert', last_name: "O'Donnell",
                     password: 'Pass1234!', company_id: company.id, role: 'user', status: 'active')
      end
      let(:queue_call) do
        report(number: '+13525550188', create_lead: 'True', agent: '802', agent_email: '', agent_name: ' ',
               queue_extension: '802')
      end

      before { UnmatchedTextRouting.new(company).save!(mode: 'user', user_id: rep.id) }

      def robert_call(overrides = {})
        report({ number: '+13525550188', agent: '106', agent_email: robert.email, agent_name: "Robert O'Donnell",
                 started_at: '2026-11-06T15:05:00Z' }.merge(overrides))
      end

      it 'gives the new lead to the rep who answered, not the default owner' do
        post '/api/partner/v1/phone/calls',
             params: robert_call(create_lead: 'True', queue_extension: '802').to_json, headers: headers
        expect(company.leads.order(:id).last.owner_id).to eq(robert.id)
        expect(company.phone_call_logs.last.waiting_owner_id).to be_nil
      end

      it 'finds the rep by name when 3CX sends no email' do
        post '/api/partner/v1/phone/calls',
             params: robert_call(create_lead: 'True', agent_email: '[AgentEmail]').to_json, headers: headers
        expect(company.leads.order(:id).last.owner_id).to eq(robert.id)
      end

      it 'gives a queue call with no rep to the default owner, then hands it to the first rep who calls back' do
        post '/api/partner/v1/phone/calls', params: queue_call.to_json, headers: headers
        new_lead = company.leads.order(:id).last
        expect(new_lead.owner_id).to eq(rep.id)
        expect(company.phone_call_logs.last.waiting_owner_id).to eq(rep.id)

        post '/api/partner/v1/phone/calls', params: robert_call(call_type: 'Outbound').to_json, headers: headers
        expect(new_lead.reload.owner_id).to eq(robert.id)
        expect(company.phone_call_logs.where.not(waiting_owner_id: nil)).to be_empty

        # Only the first named rep: a later call by someone else leaves it with Robert.
        post '/api/partner/v1/phone/calls', params: report(number: '+13525550188', started_at: '2026-11-06T16:00:00Z').to_json,
                                            headers: headers
        expect(new_lead.reload.owner_id).to eq(robert.id)
      end

      it 'leaves a waiting lead alone once someone has assigned or worked it' do
        post '/api/partner/v1/phone/calls', params: queue_call.to_json, headers: headers
        new_lead = company.leads.order(:id).last
        new_lead.update!(owner_id: admin.id)

        post '/api/partner/v1/phone/calls', params: robert_call.to_json, headers: headers
        expect(new_lead.reload.owner_id).to eq(admin.id)

        post '/api/partner/v1/phone/calls', params: queue_call.merge(number: '+13525550199').to_json, headers: headers
        other = company.leads.order(:id).last
        other.update!(status: 'contacted')
        post '/api/partner/v1/phone/calls', params: robert_call(number: '+13525550199').to_json, headers: headers
        expect(other.reload.owner_id).to eq(rep.id)
      end

      it 'never moves a lead that was in the CRM before the call' do
        post '/api/partner/v1/phone/calls', params: robert_call(number: '+13525550101').to_json, headers: headers
        expect(lead.reload.owner_id).to eq(rep.id)
      end

      it 'gives a lead made from a text conversation to the agent who handled it' do
        post '/api/partner/v1/phone/chats',
             params: { provider: '3cx', number: '+13215550155', messages: "Pat: hi\nRobert O'Donnell: hello",
                       agent: '106', agent_email: robert.email, agent_name: "Robert O'Donnell",
                       started_at: '2026-11-17T15:00:00Z', create_lead: 'True' }.to_json, headers: headers
        expect(company.leads.order(:id).last.owner_id).to eq(robert.id)
      end
    end

    it 'does not make a lead of an outgoing call or a number cut to seven digits' do
      expect do
        post '/api/partner/v1/phone/calls',
             params: report(call_type: 'Outbound', number: '3215550166', create_lead: 'True').to_json, headers: headers
        post '/api/partner/v1/phone/calls',
             params: report(number: '5550166', create_lead: 'True', started_at: '2026-11-06T17:00:00Z').to_json,
             headers: headers
      end.not_to(change { company.leads.count })
    end

    it 'treats an unfilled [CreateLeadEnabled] as off' do
      expect do
        post '/api/partner/v1/phone/calls', params: report(number: '3215550155', create_lead: '[CreateLeadEnabled]').to_json,
                                            headers: headers
      end.not_to(change { company.leads.count })
    end

    it 'falls back to the record owner when the extension matches nobody, and tells them about a missed call' do
      post '/api/partner/v1/phone/calls',
           params: report(call_type: 'Missed', agent_email: '', agent_name: 'Front Desk', duration: '0',
                          started_at: 5.minutes.ago.utc.iso8601).to_json,
           headers: headers
      act = lead.lead_activities.last
      expect(act.user_id).to eq(rep.id)
      expect(act.call_outcome).to eq('no_answer')
      expect(act.subject).to eq('Missed call')
      expect(Notification.where(recipient: rep, notification_type: 'missed_call').count).to eq(1)
    end

    it 'logs an old missed call from the history 3CX replays without telling anyone' do
      post '/api/partner/v1/phone/calls',
           params: report(call_type: 'Missed', duration: '0', started_at: 3.days.ago.utc.iso8601).to_json,
           headers: headers
      expect(lead.lead_activities.last.subject).to eq('Missed call')
      expect(Notification.where(notification_type: 'missed_call').count).to eq(0)
    end

    it 'reads a .NET TimeSpan duration and an outbound unanswered call' do
      post '/api/partner/v1/phone/calls',
           params: report(call_type: 'Notanswered', duration: '00:00:12', started_at: '2026-11-06T16:00:00Z').to_json,
           headers: headers
      act = lead.lead_activities.last
      expect(act.call_direction).to eq('outbound')
      expect(act.call_outcome).to eq('no_answer')
    end
  end

  describe 'create contact' do
    it 'creates one lead for an unknown caller and returns it in lookup shape' do
      expect do
        post '/api/partner/v1/phone/contacts', params: { number: '+13215550188' }.to_json, headers: headers
      end.to change { company.leads.count }.by(1)
      expect(response).to have_http_status(:created)
      expect(response.parsed_body['contacts'].first['last_name']).to eq('(321) 555-0188')

      post '/api/partner/v1/phone/contacts', params: { number: '+13215550188' }.to_json, headers: headers
      expect(company.leads.count).to eq(2) # Pat plus the one caller, no duplicate
    end

    it 'uses the name and email typed into 3CX, and ignores fields 3CX left unfilled' do
      post '/api/partner/v1/phone/contacts',
           params: { number: '3215550199', first_name: 'Rita', last_name: 'Home', email: '[Email]' }.to_json,
           headers: headers
      new_lead = company.leads.order(:id).last
      expect([new_lead.first_name, new_lead.last_name, new_lead.email]).to eq(['Rita', 'Home', nil])
    end
  end

  describe 'chats (text conversations)' do
    def chat(overrides = {})
      {
        provider: '3cx', number: '3525550101', email: '[Email]', name: 'Pat Buyer',
        messages: "Pat Buyer: Is the Hamilton still available?\nMeave Agbon: Yes, want to come see it Saturday?",
        agent: '105', agent_email: rep.email, agent_name: 'Meave Agbon', duration: '600',
        started_at: '2026-11-17T15:00:00Z', ended_at: '2026-11-17T15:10:00Z',
        entity_id: '[EntityId]', entity_type: '[EntityType]', create_lead: 'True'
      }.merge(overrides)
    end

    it 'saves the conversation on the matching lead as one text, credited to the rep, and keeps the raw report' do
      post '/api/partner/v1/phone/chats', params: chat.to_json, headers: headers
      expect(response).to have_http_status(:created)
      expect(response.parsed_body['record']).to eq("lead-#{lead.id}")
      comm = Communication.where(communicable: lead, channel: 'sms').last
      expect(comm.body).to include('Hamilton')
      expect(comm.direction).to eq('inbound')
      expect(comm.user_id).to eq(rep.id)
      expect(comm.metadata['transcript']).to be(true)
      log = company.phone_call_logs.last
      expect(log.call_type).to eq('sms')
      expect(log.payload['messages']).to include('Hamilton')
    end

    it 'updates the saved transcript when 3CX reports the same conversation again with more' do
      post '/api/partner/v1/phone/chats', params: chat.to_json, headers: headers
      more = chat[:messages] + "\nPat Buyer: Saturday works"
      expect do
        post '/api/partner/v1/phone/chats', params: chat(messages: more).to_json, headers: headers
      end.not_to(change { Communication.count })
      expect(response.parsed_body['duplicate']).to be(true)
      expect(Communication.where(communicable: lead, channel: 'sms').last.body).to include('Saturday works')
    end

    it 'makes an unknown number a lead, puts the conversation on it and tells its owner' do
      UnmatchedTextRouting.new(company).save!(mode: 'user', user_id: rep.id)
      expect do
        post '/api/partner/v1/phone/chats', params: chat(number: '+13215550144', name: '[Name]').to_json, headers: headers
      end.to change { company.leads.count }.by(1)
      new_lead = company.leads.order(:id).last
      expect(response.parsed_body['created_lead']).to be(true)
      expect(new_lead.first_name).to eq('Text from')
      expect(new_lead.origin).to eq(Lead::ORIGIN_SMS)
      expect(Communication.where(communicable: new_lead, channel: 'sms').count).to eq(1)
      expect(new_lead.owner_id).to eq(rep.id)
      expect(Notification.where(recipient: rep, notification_type: 'sms_new_lead', notifiable: new_lead).count).to eq(1)
    end

    it 'keeps an unknown number in the log only, when lead creation is off' do
      expect do
        post '/api/partner/v1/phone/chats', params: chat(number: '+13215550133', create_lead: 'False').to_json,
                                            headers: headers
      end.not_to(change { company.leads.count })
      expect(response.parsed_body['matched']).to be(false)
      expect(company.phone_call_logs.unmatched.where(call_type: 'sms').count).to eq(1)
    end

    it 'opts the person out of texts when they replied STOP' do
      post '/api/partner/v1/phone/chats',
           params: chat(messages: "Meave Agbon: Still looking for a home?\nPat Buyer: STOP").to_json, headers: headers
      expect(response.parsed_body['opted_out']).to be(true)
      expect(CommunicationOptOut.check(channel: 'sms', company: company, record: lead)).to be_opted_out
    end

    it 'does not opt out on a message that merely mentions stopping' do
      post '/api/partner/v1/phone/chats',
           params: chat(messages: 'Pat Buyer: please stop by Saturday instead').to_json, headers: headers
      expect(response.parsed_body['opted_out']).to be(false)
      expect(CommunicationOptOut.check(channel: 'sms', company: company, record: lead)).not_to be_opted_out
    end

    it "reads 3CX's plain US date text and recognises the same conversation reported again" do
      first = chat(started_at: '11/17/2026 9:38:00 PM', ended_at: '11/17/2026 9:40:12 PM')
      post '/api/partner/v1/phone/chats', params: first.to_json, headers: headers
      expect(company.phone_call_logs.last.started_at).to eq(Time.utc(2026, 11, 17, 21, 38))
      expect do
        post '/api/partner/v1/phone/chats',
             params: first.merge(messages: first[:messages] + "\nPat Buyer: ok").to_json, headers: headers
      end.not_to(change { Communication.count })
    end

    it 'keeps one transcript per conversation when 3CX leaves the times unfilled' do
      bare = chat(started_at: '[ChatStartTimeUTC]', ended_at: '[ChatEndTimeUTC]', duration: nil)
      post '/api/partner/v1/phone/chats', params: bare.to_json, headers: headers
      expect(response).to have_http_status(:created)
      expect do
        post '/api/partner/v1/phone/chats',
             params: bare.merge(messages: bare[:messages] + "\nPat Buyer: ok").to_json, headers: headers
      end.not_to(change { Communication.count })
      expect(Communication.where(communicable: lead, channel: 'sms').last.body).to include('Pat Buyer: ok')
    end

    it 'logs a report with an empty message list without adding an empty text' do
      expect do
        post '/api/partner/v1/phone/chats', params: chat(messages: '[ChatMessages]').to_json, headers: headers
      end.not_to(change { Communication.count })
      expect(company.phone_call_logs.where(call_type: 'sms').count).to eq(1)
    end
  end

  describe 'template' do
    it 'is well formed XML carrying the key and the scenarios 3CX runs' do
      xml = PhoneCalls::ThreeCxTemplate.new(base_url: 'https://api.example.com/', api_key: 'ri_live_abc&<x>').to_xml
      doc = Nokogiri::XML(xml) { |c| c.strict }
      expect(doc.errors).to be_empty
      expect(doc.xpath('//Scenario').map { |s| s['Id'] })
        .to eq(['', 'CreateContactRecordFromClient', 'ReportCall', 'ReportChat'])
      expect(doc.at_xpath("//Parameter[@Name='ApiKey']")['Default']).to eq('ri_live_abc&<x>')
      expect(doc.at_xpath("//Parameter[@Name='Url']")['Default']).to eq('https://api.example.com')
      expect(doc.at_xpath("//Parameter[@Name='CreateLeadEnabled']")['Default']).to eq('True')
      chat_keys = doc.xpath("//Scenario[@Id='ReportChat']//PostValues/Value").map { |n| n['Key'] }
      expect(chat_keys).to include('number', 'messages', 'started_at', 'create_lead')
      # Chat journaling sends plain variables: no SkipIf, no formulas (see chat_values).
      expect(doc.at_xpath("//Scenario[@Id='ReportChat']/Request")['SkipIf']).to be_nil
      expect(doc.xpath("//Scenario[@Id='ReportChat']//PostValues/Value").map(&:text).join).not_to include('ToString')
      expect(doc.xpath("//Scenario[@Id='ReportCall']//PostValues/Value").map { |n| n['Key'] }).to include('create_lead')
      expect(doc.at_xpath('//Number')['MaxLength']).to eq('10')
    end
  end
end
