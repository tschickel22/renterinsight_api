# frozen_string_literal: true

require 'rails_helper'

# Easy Homesource, 2026-12-03: campaigns sent through their verified domain read
# "DealerTide" whatever Display name they typed, a Company sender could not be
# picked without a mailbox, and every campaign carried one person's card.
RSpec.describe 'Campaign sender name, verified-domain senders and signature' do
  let(:company) { Company.create!(name: 'Easy Test Homes', email: 'info@easytest.example') }
  let(:rep) do
    User.create!(email: 'meave@easytest.example', first_name: 'Meave', last_name: 'Agbon',
                 password: 'Pass1234!', company_id: company.id, status: 'active')
  end
  let!(:domain) do
    company.company_domains.create!(
      hostname: 'easytest.example', email_enabled: true, email_verified_at: Time.current,
      ses_dkim_tokens: %w[a b c], ses_mail_from_domain: 'mail.easytest.example'
    )
  end

  def campaign_for(type, id, display: nil)
    Campaign.create!(company_id: company.id, created_by_user_id: rep.id, name: 'C',
                     campaign_type: 'blast', channel: 'email', audience_mode: 'static',
                     from_identity_type: type, from_identity_id: id, from_display_name: display,
                     throttle_per_day: 500)
  end

  describe 'Campaign#sender_display_name' do
    it 'uses the Display name when one is set' do
      expect(campaign_for('User', rep.id, display: 'Easy HomeSource').sender_display_name).to eq('Easy HomeSource')
    end

    it 'falls back to the person, the location, then the company' do
      location = Location.create!(company: company, name: 'Ocala Lot', email: 'ocala@easytest.example')

      expect(campaign_for('User', rep.id).sender_display_name).to eq('Meave Agbon')
      expect(campaign_for('Location', location.id).sender_display_name).to eq('Ocala Lot')
      expect(campaign_for('Company', company.id).sender_display_name).to eq('Easy Test Homes')
    end
  end

  describe 'CampaignSender' do
    let(:source) { Source.find_or_create_by!(name: 'Web') { |s| s.source_type = 'web' } }
    let(:lead) do
      Lead.create!(company: company, source: source, first_name: 'Sam', last_name: 'K', email: 'sam@example.com')
    end

    before do
      CommunicationPreferenceService.opt_in(recipient: lead, channel: 'email', category: 'marketing',
                                            ip_address: '203.0.113.10', user_agent: 'RSpec')
      allow(CommunicationService).to receive(:send_email).and_return(
        { success: true, communication: instance_double(Communication, id: 999, body: '<p>x</p>', update_column: true) }
      )
    end

    it 'sends the Display name as the From name over the verified domain' do
      campaign = campaign_for('User', rep.id, display: 'Easy HomeSource')
      campaign.campaign_steps.create!(position: 0, channel: 'email', subject: 'Hi',
                                      body_blocks: [{ 'type' => 'text', 'html' => 'Hi' }])
      enrollment = CampaignEnrollment.create!(company_id: company.id, campaign_id: campaign.id,
                                              recipient_type: 'Lead', recipient_id: lead.id,
                                              email_address_snapshot: lead.email, status: 'pending')

      Campaigns::CampaignSender.new(enrollment: enrollment).deliver_current_step

      expect(CommunicationService).to have_received(:send_email)
        .with(hash_including(from: 'meave@easytest.example', from_name: 'Easy HomeSource', provider: :aws_ses))
    end
  end

  describe 'Providers::Email::AwsSesProvider' do
    it 'prefers the caller-chosen From name over the settings one' do
      provider = Providers::Email::AwsSesProvider.new(company: company)
      allow(provider).to receive(:config).and_return(
        { from_name: 'DealerTide', from_email: 'x@easytest.example', aws_access_key_id: 'k',
          aws_secret_access_key: 's', aws_region: 'us-west-2' }
      )
      captured = nil
      allow(CommunicationMailer).to receive(:send_communication) { |**args| captured = args; raise 'stop' }

      begin
        provider.send_message(to: 'a@example.com', from: 'info@easytest.example', subject: 's', body: 'b',
                              from_name: 'Easy HomeSource')
      rescue StandardError
        nil
      end

      expect(captured[:from_name]).to eq('Easy HomeSource')
    end
  end

  describe 'CommunicationSettingsService From name default' do
    def from_name_with(stored)
      Setting.set('Company', company.id, 'communications', { 'email' => { 'provider' => 'aws_ses', 'fromName' => stored } })
      CommunicationSettingsService.for_company(company).email_config[:from_name]
    end

    it "uses the company's name when the stored name is the platform's" do
      expect(from_name_with(Brand.from_name)).to eq('Easy Test Homes')
      expect(from_name_with('Renter Insight')).to eq('Easy Test Homes')
    end

    it "uses the company's name when none is stored" do
      expect(from_name_with('')).to eq('Easy Test Homes')
    end

    it 'keeps a name the dealer chose' do
      expect(from_name_with('Easy Homesource Sales')).to eq('Easy Homesource Sales')
    end

    it 'leaves platform mail with no company alone' do
      expect(CommunicationSettingsService.platform.email_config[:from_name]).to be_present
    end
  end

  describe 'sender signature in the email' do
    it "renders the company's signature for a Company send, not a person's card" do
      Campaigns::SenderSignature.write('Company', company.id, "The Easy Team\n(352) 555-0100")
      campaign = campaign_for('Company', company.id)

      contact = Messaging::ContactResolver.new(sender_user: nil, campaign: campaign, company: company).resolve
      html = Messaging::BlockRenderer.new(blocks: [{ 'type' => 'sender_cta' }], context: {}, company: company,
                                          unsubscribe_url: nil, inventory_units: [], branding: {},
                                          contact: contact, referral_url: nil).render

      expect(contact[:custom_signature]).to eq("The Easy Team\n(352) 555-0100")
      expect(html).to include('The Easy Team').and include('(352) 555-0100')
    end

    it "uses the company's signature for a location that has none of its own" do
      Campaigns::SenderSignature.write('Company', company.id, 'Company sign-off')
      location = Location.create!(company: company, name: 'Ocala Lot')

      expect(Campaigns::SenderSignature.resolve(company: company, location: location)).to eq('Company sign-off')

      Campaigns::SenderSignature.write('Location', location.id, 'Ocala sign-off')
      expect(Campaigns::SenderSignature.resolve(company: company, location: location)).to eq('Ocala sign-off')
    end

    it "never puts a company signature on a person's campaign" do
      Campaigns::SenderSignature.write('Company', company.id, 'Company sign-off')
      campaign = campaign_for('User', rep.id)

      contact = Messaging::ContactResolver.new(sender_user: rep, campaign: campaign, company: company).resolve

      expect(contact[:custom_signature]).to be_nil
    end
  end
end
