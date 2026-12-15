# frozen_string_literal: true

require 'rails_helper'

# Factory Direct, 2026-12-07 23:54 UTC: their website posts every lead with the
# visitor's marketing consent written into a top-level `message`. A new lead
# kept it in its note; a repeat inquiry wrote a note holding only name, email
# and phone, because the repeat path listed the `raw` block and nothing else.
# The consent (and every returning customer's message) was lost.
RSpec.describe 'Api::Partner::V1 Leads marketing consent and repeat-inquiry messages', type: :request do
  let(:company) { Company.create!(name: "Co-#{SecureRandom.hex(4)}", industry: 'manufactured_housing') }
  let(:location) { Location.create!(company_id: company.id, name: 'Main', code: 'MAIN', active: true) }

  let(:owner) do
    User.create!(email: "owner-#{SecureRandom.hex(4)}@example.com", first_name: 'O', last_name: 'W',
                 password: 'Pass1234!', company_id: company.id, role: 'sales_rep', status: 'active')
  end

  let(:creator) do
    User.create!(email: "c-#{SecureRandom.hex(4)}@example.com", first_name: 'C', last_name: 'R',
                 password: 'Pass1234!', company_id: company.id, role: 'platform_admin')
  end

  let(:key) do
    ApiKey.new(company_id: company.id, name: 'Dealer website leads',
               key: "ri_live_#{SecureRandom.hex(24)}",
               permissions: { 'leads' => %w[read create] }, status: 'active',
               created_by_user_id: creator.id,
               webhook_config: { default_location_id: location.id, dedupe_enabled: true })
          .tap { |k| k.save!(validate: false) }
  end

  let(:wording) { 'Yes, send me sale alerts. I agree to marketing calls, texts and emails.' }

  let(:consent_fields) do
    {
      marketing_consent: true,
      marketing_consent_text: wording,
      marketing_consent_at: '2026-12-07T23:54:00Z',
      marketing_consent_version: 'v2026-12-07',
      marketing_consent_page_url: 'https://dealer.example.com/floor-plans',
      marketing_consent_ip: '203.0.113.9'
    }
  end

  def post_inquiry(payload)
    post '/api/partner/v1/leads',
         params: payload.to_json,
         headers: { 'Authorization' => "Bearer #{key.key}", 'Content-Type' => 'application/json' }
  end

  def marketing_pref(record, channel)
    CommunicationPreference.find_by(recipient: record, channel: channel, category: 'marketing')
  end

  context "Factory Direct's repeat inquiry: the message rides in a top-level field" do
    let!(:contact) do
      Contact.create!(company_id: company.id, owner_id: owner.id,
                      first_name: 'Kyle', last_name: 'D', email: 'kyle@example.com')
    end

    it 'keeps the message in the note on the existing contact' do
      post_inquiry(first_name: 'Kyle', last_name: 'D', email: 'kyle@example.com', source: 'Website',
                   message: "Form: Exit Pop-up\nMARKETING CONSENT: YES")

      expect(response).to have_http_status(:accepted)
      note = Note.find_by(entity_type: 'contact', entity_id: contact.id.to_s)
      expect(note.content).to include('REPEAT INQUIRY')
      expect(note.content).to include('MARKETING CONSENT: YES')
      expect(contact.reload.notes).to include('MARKETING CONSENT: YES')
    end

    it 'records marketing_consent on the existing contact for email and text' do
      post_inquiry({ email: 'kyle@example.com', first_name: 'Kyle' }.merge(consent_fields))

      expect(response).to have_http_status(:accepted)
      expect(JSON.parse(response.body)['marketing_consent_recorded']).to be(true)

      email_pref = marketing_pref(contact, 'email')
      expect(email_pref).to be_opted_in
      expect(marketing_pref(contact, 'sms')).to be_opted_in
      expect(contact.reload.opt_in_sms).to be(true)

      meta = email_pref.compliance_metadata
      expect(meta['source']).to eq('partner_api')
      expect(meta['consent_text']).to eq(wording)
      expect(meta['consent_version']).to eq('v2026-12-07')
      expect(meta['page_url']).to eq('https://dealer.example.com/floor-plans')
      expect(Time.zone.parse(meta['consented_at'])).to eq(Time.zone.parse('2026-12-07T23:54:00Z'))
      # The visitor's IP, never the dealer server's that made the request.
      expect(email_pref.ip_address).to eq('203.0.113.9')

      note = Note.find_by(entity_type: 'contact', entity_id: contact.id.to_s)
      expect(note.content).to include('Marketing consent: YES')
      expect(note.content).to include(wording)
      expect(note.content).not_to include('marketing consent ip')
    end

    it 'does not revoke an earlier consent when the box is left clear' do
      CommunicationPreferenceService.opt_in(recipient: contact, channel: 'email', category: 'marketing')

      post_inquiry(email: 'kyle@example.com', marketing_consent: false)

      expect(JSON.parse(response.body)['marketing_consent_recorded']).to be(false)
      expect(marketing_pref(contact, 'email')).to be_opted_in
      note = Note.find_by(entity_type: 'contact', entity_id: contact.id.to_s)
      expect(note.content).to include('Marketing consent: NO')
    end
  end

  context 'a new lead' do
    it 'records marketing_consent on the lead it creates' do
      post_inquiry({ first_name: 'New', last_name: 'Person', email: 'new@example.com' }.merge(consent_fields))

      expect(response).to have_http_status(:created)
      body = JSON.parse(response.body)
      expect(body['marketing_consent_recorded']).to be(true)

      lead = Lead.find(body.dig('data', 'id'))
      expect(marketing_pref(lead, 'email')).to be_opted_in
      expect(marketing_pref(lead, 'sms')).to be_opted_in
      expect(lead.reload.opt_in_sms).to be(true)
    end

    it 'writes nothing and adds no response flag when marketing_consent is not sent' do
      post_inquiry(first_name: 'No', last_name: 'Field', email: 'nofield@example.com')

      body = JSON.parse(response.body)
      expect(body).not_to have_key('marketing_consent_recorded')
      lead = Lead.find(body.dig('data', 'id'))
      expect(marketing_pref(lead, 'email')).to be_nil
    end
  end
end
