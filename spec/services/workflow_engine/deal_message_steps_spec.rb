# frozen_string_literal: true

require 'rails_helper'

# Coastal Breeze's "New Deal: Contact Intro Email" (rule 131, 2026-12-14): its CC
# to the rep was never sent, its text did not check the buyer's own opt-out, and
# its preview showed made-up people with no way to see the real thing.
RSpec.describe 'Email and text steps on a deal', type: :service do
  let(:company) { Company.create!(name: "Co-#{SecureRandom.hex(4)}", industry: 'manufactured_housing') }
  let(:owner) do
    User.create!(email: 'cedric@dealer.com', first_name: 'Cedric', last_name: 'Calloway',
                 password: 'Pass1234!', company_id: company.id, role: 'sales_rep', status: 'active')
  end
  let(:contact) do
    company.contacts.create!(first_name: 'Ashley', last_name: 'Cox', email: 'ashley@buyer.com', phone: '662-524-0584')
  end
  let(:deal) { company.deals.create!(contact: contact, owner_id: owner.id, name: 'Cox, Ashley', stage: 'prospecting') }
  let(:steps) do
    { 'nodes' => [
      { 'id' => 'has_home', 'type' => 'branch',
        'config' => { 'condition' => { 'field' => 'entity.vehicle_id', 'operator' => 'is_set' },
                      'on_true_branch' => 'with_home', 'on_false_branch' => 'no_home' } },
      { 'id' => 'with_home', 'type' => 'send_email',
        'config' => { 'to' => '{{entity.contact_email}}', 'subject' => 'Hi', 'body' => '{{home.model}}' } },
      { 'id' => 'no_home', 'type' => 'send_email',
        'config' => { 'to' => '{{entity.contact_email}}', 'cc' => '{{entity.owner_email}}', 'subject' => 'Welcome',
                      'body' => '<p>Hi {{contact.first_name}} {{home.description}}</p>' } },
      { 'id' => 'text', 'type' => 'send_sms',
        'config' => { 'to' => '{{contact.phone}}', 'body' => 'Hi {{contact.first_name}}' } }
    ], 'edges' => [{ 'source' => 'with_home', 'target' => 'text' }, { 'source' => 'no_home', 'target' => 'text' }] }
  end
  let(:rule) do
    WorkflowRule.create!(company: company, name: 'Intro', entity_type: 'Deal', status: 'active',
                         trigger: { 'event_type' => 'deal.created' }, conditions: [], steps: steps)
  end
  let(:run) do
    WorkflowRun.create!(company: company, workflow_rule: rule, entity_type: 'Deal', entity_id: deal.id,
                        status: 'running', started_at: Time.current, rule_snapshot: steps,
                        variables: WorkflowEngine.variables_for(deal))
  end

  def step(id) = steps['nodes'].find { |node| node['id'] == id }

  describe 'CC on an email step' do
    def send_with(config)
      sent = nil
      allow(CommunicationService).to receive(:send_email) { |**args| sent = args; { success: true } }
      WorkflowEngine::StepExecutors::SendEmail.new(run: run, step: step('no_home').deep_merge('config' => config)).call
      sent
    end

    it 'copies the rep' do
      expect(send_with({})).to include(to: 'ashley@buyer.com', cc: 'cedric@dealer.com')
    end

    it 'drops blanks, repeats, anything that is not an address, and whoever it is already to' do
      sent = send_with('cc' => '{{entity.nope}}, ASHLEY@buyer.com, a@x.com, A@x.com, not an address')
      expect(sent[:cc]).to eq('a@x.com')
      expect(send_with('cc' => '')).not_to have_key(:cc)
    end
  end

  # Rule 131 (2026-12-15): the dealer wanted to choose who it is from, and the
  # buyer's welcome email went to the rep when the buyer had no email.
  describe 'Send from and an empty To' do
    def send_with(config)
      sent = nil
      allow(CommunicationService).to receive(:send_email) { |**args| sent = args; { success: true } }
      result = WorkflowEngine::StepExecutors::SendEmail.new(run: run, step: step('no_home').deep_merge('config' => config)).call
      [sent, result]
    end

    let(:manager) do
      User.create!(email: 'gm@dealer.com', first_name: 'Gail', last_name: 'Manning',
                   password: 'Pass1234!', company_id: company.id, role: 'sales_manager', status: 'active')
    end

    it 'sends from the deal owner unless a user is chosen' do
      expect(send_with({}).first[:user]).to eq(owner)
      expect(send_with('from_user_id' => manager.id).first[:user]).to eq(manager)
    end

    it 'falls back to the owner when the chosen user is gone or in another company' do
      other = Company.create!(name: "Other-#{SecureRandom.hex(4)}", industry: 'manufactured_housing')
      outsider = User.create!(email: 'x@other.com', first_name: 'X', last_name: 'Y', password: 'Pass1234!',
                              company_id: other.id, role: 'sales_rep', status: 'active')
      expect(send_with('from_user_id' => outsider.id).first[:user]).to eq(owner)
      expect(send_with('from_user_id' => 999_999).first[:user]).to eq(owner)
    end

    it 'skips a buyer with no email instead of sending their email to the rep' do
      contact.update!(email: nil)
      run.update!(variables: WorkflowEngine.variables_for(deal.reload))
      sent, result = send_with({})
      expect(sent).to be_nil
      expect(result).to include(status: 'success', output: include(skipped: 'no_address'))
    end

    it 'still uses the live owner when an owner address comes out blank' do
      run.update!(variables: run.variables.merge('entity' => run.variables['entity'].merge('owner_email' => nil)))
      expect(send_with('to' => '{{entity.owner_email}}', 'cc' => '').first[:to]).to eq('cedric@dealer.com')
    end
  end

  describe 'a buyer who opted out of texts' do
    def send_text = WorkflowEngine::StepExecutors::SendSms.new(run: run, step: step('text')).call

    it 'is not texted from their deal, by STOP or by the box on their contact, and the run carries on' do
      expect(CommunicationService).not_to receive(:send_sms)

      preference = CommunicationPreference.find_or_create_for(recipient: contact, channel: 'sms')
      preference.opt_out!('SMS STOP keyword received')
      expect(send_text).to include(status: 'success', output: include(skipped: 'opted_out'))

      preference.destroy!
      contact.update!(opt_out_sms: true)
      expect(send_text).to include(status: 'success', output: include(skipped: 'opted_out'))
    end

    it 'texts everyone else' do
      expect(CommunicationService).to receive(:send_sms)
        .with(hash_including(to: '662-524-0584', body: 'Hi Ashley')).and_return({ success: true })
      send_text
    end
  end

  describe 'the preview' do
    subject(:preview) { deal; WorkflowPreviewService.preview(rule, company: company) }

    def sim(id) = preview[:action_simulations].find { |s| s[:step_id] == id }

    it 'fills in the newest real deal, names what is blank, and marks the branch it would not take' do
      expect(preview).to include(status: 'active', trigger_event: 'deal.created', sample_label: 'Cox, Ashley')
      expect(sim('no_home')).to include(reached: true, blank_tags: ['home.description'])
      expect(sim('no_home')[:filled_config]).to include('to' => 'ashley@buyer.com', 'cc' => 'cedric@dealer.com')
      expect(sim('with_home')[:reached]).to be(false)
      expect(sim('text')[:reached]).to be(true)
    end

    it 'does not fill in a rule that is not saved' do
      deal
      draft = company.workflow_rules.new(rule.attributes.slice('name', 'entity_type', 'trigger', 'conditions', 'steps'))
      result = WorkflowPreviewService.preview(draft, company: company)
      expect(result[:sample_label]).to be_nil
      expect(result[:action_simulations].first).not_to have_key(:filled_config)
    end
  end

  describe WorkflowTestSend do
    let(:me) do
      User.create!(email: 'me@dealer.com', first_name: 'Me', last_name: 'Too', phone: '+13035550100',
                   password: 'Pass1234!', company_id: company.id, role: 'company_admin', status: 'active')
    end

    def test_step(id) = described_class.new(rule, company: company, user: me).call(id)

    it 'goes only to the person asking, copies nobody, and is not filed on the deal' do
      deal
      expect(CommunicationService).to receive(:send_email) do |**args|
        expect(args).to include(to: 'me@dealer.com', communicable: rule, subject: '[Test] Welcome', body: '<p>Hi Ashley </p>')
        expect(args).not_to have_key(:cc)
        { success: true }
      end
      expect(test_step('no_home')).to include(success: true, sent_to: 'me@dealer.com')

      expect(CommunicationService).to receive(:send_sms)
        .with(hash_including(to: '+13035550100', communicable: rule, body: 'Hi Ashley')).and_return({ success: true })
      test_step('text')
      expect(WorkflowRun.count).to eq(0)
    end

    it 'goes through the real send path, as does the CC of a real run' do
      deal
      mail = []
      texts = []
      # Both, because DEFAULT_EMAIL_PROVIDER in a developer's .env picks between them.
      [Providers::Email::SmtpProvider, Providers::Email::AwsSesProvider].each do |provider|
        allow_any_instance_of(provider).to receive(:send_message) { |_, **args| mail << args; { success: true, external_id: 'm' } }
      end
      allow_any_instance_of(Providers::Sms::TwilioProvider).to receive(:send_message) { |_, **args| texts << args; { success: true, external_id: 's' } }

      expect(test_step('no_home')).to include(success: true)
      expect(test_step('text')).to include(success: false, error: include("From address can't be blank"))
      allow_any_instance_of(CommunicationService).to receive(:default_from_address).and_return('+16015550100')
      expect(test_step('text')).to include(success: true)
      expect(mail.last).to include(to: 'me@dealer.com', reply_to: 'me@dealer.com', cc: nil)
      expect(texts.last[:to]).to eq('+13035550100')
      expect(Communication.where(communicable: deal)).to be_empty

      WorkflowEngine::StepExecutors::SendEmail.new(run: run, step: step('no_home')).call
      expect(mail.last).to include(to: 'ashley@buyer.com', cc: 'cedric@dealer.com')
    end

    it 'says why when it cannot' do
      expect(test_step('no_home')[:error]).to include('no deal to fill this in with')
      expect(test_step('has_home')[:error]).to include('email or text step')
      deal
      me.update_columns(phone: nil)
      expect(test_step('text')[:error]).to include('mobile number')
    end
  end

  # Coastal Breeze, 2026-12-14: a test of the intro email had no picture of the
  # home, and the dealer asked for a link to it on their website instead.
  describe 'a link to the home and its photo' do
    let(:home) do
      Vehicle.create!(company: company, year: 2026, make: 'Live Oak', model: 'Earnhardt', status: 'available_to_order', vin: 'CBH-TEST-1',
                      images: ['https://cdn.example.com/earnhardt.jpg'])
    end
    let(:location) { company.locations.create!(name: 'Main lot') }
    let(:site) { company.websites.create!(name: 'Site', location: location, status: :published, kind: 'site', published_at: 1.day.ago) }

    before do
      deal.update!(vehicle_id: home.id)
      allow_any_instance_of(Website).to receive(:public_url).and_return('https://www.dealer.com')
      site
    end

    def home_vars = WorkflowEngine.variables_for(deal.reload)['home']

    it "gives the home's page on the dealer's site and a picture linked to it" do
      expect(home_vars['url']).to eq("https://www.dealer.com/homes/2026-live-oak-earnhardt-#{home.id}")
      expect(home_vars['photo']).to include(%(<a href="https://www.dealer.com/homes/), 'src="https://cdn.example.com/earnhardt.jpg"', 'alt="2026 Live Oak Earnhardt"')
    end

    it 'gives no link to a home the site would not show, and no picture when there is none' do
      home.update_columns(status: 'sold', images: [])
      expect(home_vars).to include('url' => nil, 'photo' => nil)
    end

    it 'gives no link when the dealer has no live website, but still the picture' do
      site.update!(status: :draft)
      expect(home_vars['url']).to be_nil
      expect(home_vars['photo']).to start_with('<img src="https://cdn.example.com/earnhardt.jpg"')
    end
  end
end
