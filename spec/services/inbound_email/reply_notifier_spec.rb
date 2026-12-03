# frozen_string_literal: true

require 'rails_helper'

RSpec.describe InboundEmail::ReplyNotifier do
  let(:company) { Company.create!(name: "C-#{SecureRandom.hex(4)}") }
  let(:owner)  { User.create!(email: "owner-#{SecureRandom.hex(4)}@example.com", first_name: "Owner", last_name: "User", password: "Pass1234!", company_id: company.id) }
  let(:sender) { User.create!(email: "sender-#{SecureRandom.hex(4)}@example.com", first_name: "Sender", last_name: "User", password: "Pass1234!", company_id: company.id) }
  let(:source) { Source.find_or_create_by!(name: "Web") { |s| s.source_type = "web" } }
  let(:lead)   { Lead.create!(company: company, source: source, first_name: "Re", last_name: "Plier", email: "lead-#{SecureRandom.hex(4)}@example.com", owner_id: owner.id) }

  def inbound_comm
    Communication.create!(company_id: company.id, communicable: lead, channel: 'email', direction: 'inbound',
                          subject: 'Re: Hello', body: 'Thanks, interested!', from_address: lead.email,
                          to_address: 'reply+lead-1@mail.renterinsight.com', status: 'delivered')
  end

  def outbound_from(user)
    Communication.create!(company_id: company.id, communicable: lead, channel: 'email', direction: 'outbound',
                          subject: 'Hello', body: 'Hi', from_address: 'rep@example.com', to_address: lead.email,
                          status: 'sent', metadata: { 'sender_user_id' => user.id })
  end

  # scope to the reply notification — creating a Lead with an owner also fires an
  # unrelated 'lead_assigned' notification to the owner.
  def reply_notifs(user)
    Notification.where(recipient_id: user.id, recipient_type: 'User', notification_type: 'email_reply_received')
  end

  it 'notifies the SENDER of the original email, not the owner' do
    outbound_from(sender) # sender != owner
    expect {
      described_class.notify(entity: lead, communication: inbound_comm)
    }.to change { reply_notifs(sender).count }.by(1)
    expect(reply_notifs(owner).count).to eq(0)
  end

  it 'prefers an explicitly passed outbound_communication for sender resolution' do
    out = outbound_from(sender)
    described_class.notify(entity: lead, communication: inbound_comm, outbound_communication: out)
    n = Notification.where(recipient_id: sender.id, recipient_type: 'User').last
    expect(n).to be_present
    expect(n.category).to eq('communications')
    expect(n.notification_type).to eq('email_reply_received')
    expect(n.action_url).to include("/crm/leads/#{lead.id}")
  end

  it 'falls back to the entity owner when no sender is recorded' do
    # no outbound with sender_user_id
    expect {
      described_class.notify(entity: lead, communication: inbound_comm)
    }.to change { reply_notifs(owner).count }.by(1)
  end

  it 'queues an email notification with Reply-To set to the replier' do
    outbound_from(sender)
    expect {
      described_class.notify(entity: lead, communication: inbound_comm)
    }.to have_enqueued_mail(NotificationMailer, :email_reply)
  end

  it 'relays the email to the mailbox the original was sent FROM when it is the rep\'s own connected inbox' do
    UserEmailConnection.create!(user_id: sender.id, provider: 'oauth_outlook', email_address: 'Rep@example.com',
                                is_active: true, oauth_token_encrypted: 'tok', oauth_refresh_token_encrypted: 'rtok')
    outbound_from(sender) # from_address: 'rep@example.com'
    expect(NotificationMailer).to receive(:email_reply)
      .with(hash_including(to_address: 'rep@example.com'))
      .and_return(double(deliver_later: true))
    described_class.notify(entity: lead, communication: inbound_comm)
  end

  # A play, follow-up or campaign often sends from a shared address. The relay
  # goes to the rep who has the lead, not to whoever reads that shared box.
  it 'relays to the rep\'s own email when the original went out from a shared mailbox' do
    Communication.create!(company_id: company.id, communicable: lead, channel: 'email', direction: 'outbound',
                          subject: 'Weekly homes', body: 'Hi', from_address: 'info@dealer.example.com', to_address: lead.email,
                          status: 'sent', metadata: { 'category' => 'nurture' })
    expect(NotificationMailer).to receive(:email_reply)
      .with(hash_including(to_address: owner.email))
      .and_return(double(deliver_later: true))
    described_class.notify(entity: lead, communication: inbound_comm)
  end

  it 'opens the Inbox conversation when the reply is in one' do
    comm = inbound_comm
    conversation = Conversation.create!(company_id: company.id, conversable: lead, channel: 'email', status: 'active',
                                        assistant_enabled: false, started_at: Time.current)
    comm.update_columns(conversation_id: conversation.id)

    described_class.notify(entity: lead, communication: comm)

    expect(reply_notifs(owner).last.action_url).to eq("/inbox?c=#{conversation.id}")
  end

  # The text is often read on a phone with nothing else to hand, so it has to
  # say what they wrote and link straight to the reply itself.
  describe 'the SMS' do
    before { owner.update_columns(phone: '+17205550100') }

    def sent_sms_body
      body = nil
      sms = instance_double(SmsService)
      allow(SmsService).to receive(:new).and_return(sms)
      allow(sms).to receive(:send_sms) { |**kw| body = kw[:body] }
      yield
      body
    end

    it 'carries the reply text and a link that opens that reply' do
      comm = inbound_comm
      body = sent_sms_body { described_class.notify(entity: lead, communication: comm) }

      expect(body).to include('Email reply from Re Plier')
      expect(body).to include('Thanks, interested!')
      expect(body).to include("#{Brand.app_url}/crm/leads/#{lead.id}?tab=communication&comm=#{comm.id}")
    end

    it 'stays plain text so it is billed as GSM, not UCS-2' do
      body = sent_sms_body { described_class.notify(entity: lead, communication: inbound_comm) }
      expect(body).to match(/\A[\x00-\x7F]*\z/)
    end
  end

  describe 'the link' do
    it 'opens a text reply in its Inbox conversation, and one outside the Inbox on its record' do
      conversation = Conversation.create!(company_id: company.id, conversable: lead, channel: 'sms', status: 'active',
                                          assistant_enabled: false, started_at: Time.current)
      text = Communication.create!(company_id: company.id, communicable: lead, channel: 'sms', direction: 'inbound',
                                   body: 'Yes', from_address: '+17205550142', to_address: '+17205550100', status: 'delivered')
      notice = Notification.new(notifiable: text, notification_type: 'sms_reply_received')
      expect(notice.computed_action_url).to eq("/crm/leads/#{lead.id}?tab=communication&comm=#{text.id}")

      text.update_columns(conversation_id: conversation.id)
      expect(Notification.new(notifiable: text.reload, notification_type: 'sms_reply_received').computed_action_url)
        .to eq("/inbox?c=#{conversation.id}")
    end

    it 'uses the contact page root for a contact' do
      contact = Contact.create!(company: company, first_name: 'Con', last_name: 'Tact', email: "c-#{SecureRandom.hex(3)}@example.com")
      comm = Communication.create!(company_id: company.id, communicable: contact, channel: 'email', direction: 'inbound',
                                   subject: 'Re: Hi', body: 'Yes', from_address: contact.email,
                                   to_address: 'rep@example.com', status: 'delivered')
      link = described_class.new(entity: contact, communication: comm).send(:entity_link)
      expect(link).to eq("/contacts/#{contact.id}?tab=communication&comm=#{comm.id}")
    end
  end

  describe 'campaign replies and records nobody owns' do
    let(:admin) do
      User.create!(email: "admin-#{SecureRandom.hex(4)}@example.com", first_name: 'Ad', last_name: 'Min',
                   password: 'Pass1234!', company_id: company.id, status: 'active', role: 'company_admin')
    end

    def campaign_outbound(user)
      Communication.create!(company_id: company.id, communicable: lead, channel: 'email', direction: 'outbound',
                            subject: 'Weekly homes', body: 'Hi', from_address: 'info@example.com', to_address: lead.email,
                            status: 'sent', metadata: { 'source' => 'campaign', 'sender_user_id' => user.id })
    end

    it "tells the record's owner about a campaign reply, not the person it was sent as" do
      out = campaign_outbound(sender)

      described_class.notify(entity: lead, communication: inbound_comm, outbound_communication: out)

      expect(reply_notifs(owner).count).to eq(1)
      expect(reply_notifs(sender).count).to eq(0)
    end

    it 'tells the person the dealer chose when nobody owns the record' do
      chosen = User.create!(email: "chosen-#{SecureRandom.hex(4)}@example.com", first_name: 'Cho', last_name: 'Sen',
                            password: 'Pass1234!', company_id: company.id, status: 'active')
      UnownedReplyRouting.new(company).save!(user_id: chosen.id)
      lead.update_columns(owner_id: nil)

      described_class.notify(entity: lead.reload, communication: inbound_comm)

      expect(reply_notifs(chosen).count).to eq(1)
    end

    it "tells the company's admins when nobody owns it and nobody is chosen" do
      admin
      bystander = User.create!(email: "aaa-#{SecureRandom.hex(4)}@example.com", first_name: 'Aaa', last_name: 'First',
                               password: 'Pass1234!', company_id: company.id, status: 'active')
      lead.update_columns(owner_id: nil)

      described_class.notify(entity: lead.reload, communication: inbound_comm)

      expect(reply_notifs(admin).count).to eq(1)
      expect(reply_notifs(bystander).count).to eq(0)
    end

    it 'passes over a deactivated owner' do
      chosen = User.create!(email: "chosen-#{SecureRandom.hex(4)}@example.com", first_name: 'Cho', last_name: 'Sen',
                            password: 'Pass1234!', company_id: company.id, status: 'active')
      UnownedReplyRouting.new(company).save!(user_id: chosen.id)
      owner.update_columns(status: 'inactive')

      described_class.notify(entity: lead, communication: inbound_comm)

      expect(reply_notifs(chosen).count).to eq(1)
      expect(reply_notifs(owner).count).to eq(0)
    end
  end
end
