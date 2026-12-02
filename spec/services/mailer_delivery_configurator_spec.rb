# frozen_string_literal: true

require 'rails_helper'

RSpec.describe MailerDeliveryConfigurator do
  let(:company) { Company.create!(name: 'Mailbox Co') }

  def connect(provider, extra = {})
    Setting.set('Company', company.id, 'communications', {
      'email' => { 'provider' => provider, 'oauthProvider' => provider.sub('oauth_', ''), 'oauthEmail' => 'office@mailbox.test',
                   'oauthAccessToken' => 'saved-token', 'oauthRefreshToken' => 'refresh',
                   'oauthExpiresAt' => 2.hours.ago.iso8601, 'fromEmail' => 'office@mailbox.test' }.merge(extra)
    })
  end

  context 'with a Microsoft 365 mailbox' do
    before { connect('oauth_microsoft') }

    # Microsoft turns SMTP sign-in off for a 365 tenant by default
    # (535 5.7.139), so these go through Graph as CommunicationService's do.
    it 'sends through Microsoft Graph, not SMTP' do
      delivery = described_class.resolve(company: company)

      expect(delivery[:delivery_method]).to eq(MicrosoftGraphMailDelivery)
      expect(delivery[:delivery_method_options]).to eq(company_id: company.id, location_id: nil)
      expect(delivery[:from_address]).to eq('office@mailbox.test')
    end
  end

  context 'with a Google mailbox' do
    before { connect('oauth_google') }

    it 'signs in to Gmail with a refreshed token, not the saved one' do
      allow_any_instance_of(CommunicationSettingsService).to receive(:perform_oauth_token_refresh)
        .and_return({ access_token: 'fresh-token', refresh_token: 'refresh2', expires_in: 3600 })

      opts = described_class.resolve(company: company)[:delivery_method_options]

      expect(opts).to include(address: 'smtp.gmail.com', port: 587, user_name: 'office@mailbox.test', authentication: :xoauth2)
      expect(opts[:password]).to eq('fresh-token')
    end

    it "uses Gmail's server whatever SMTP host the platform has saved" do
      Setting.set('Platform', 0, 'communications', { 'email' => { 'provider' => 'aws_ses', 'smtpHost' => 'smtp.example.test', 'smtpPort' => 465 } })
      allow_any_instance_of(CommunicationSettingsService).to receive(:perform_oauth_token_refresh).and_return(nil)

      expect(described_class.resolve(company: company)[:delivery_method_options]).to include(address: 'smtp.gmail.com', port: 587)
    end

    it 'falls back to the saved token when the refresh cannot be made' do
      allow_any_instance_of(CommunicationSettingsService).to receive(:email_config).and_raise(StandardError, 'down')

      expect(described_class.resolve(company: company)[:delivery_method_options][:password]).to eq('saved-token')
    end
  end
end

RSpec.describe MicrosoftGraphMailDelivery do
  let(:company) { Company.create!(name: 'Mailbox Co') }

  it "hands the message to the Graph provider for the company's mailbox" do
    provider = instance_double(Providers::Email::MicrosoftGraphProvider, config: { from_email: 'office@mailbox.test' })
    allow(Providers::Email::MicrosoftGraphProvider).to receive(:new).with(company: company, location: nil).and_return(provider)
    expect(provider).to receive(:send_message).with(
      hash_including(to: ['buyer@example.com'], from: 'office@mailbox.test', subject: 'Ready for review',
                     content_type: 'text/html', body: a_string_including('<p>Approve it</p>'))
    ).and_return(success: true)

    mail = Mail.new do
      from 'office@mailbox.test'
      to 'buyer@example.com'
      subject 'Ready for review'
      text_part { body 'Approve it' }
      html_part do
        content_type 'text/html; charset=UTF-8'
        body '<p>Approve it</p>'
      end
    end
    mail.delivery_method(described_class, company_id: company.id, location_id: nil)
    mail.deliver
  end
end
