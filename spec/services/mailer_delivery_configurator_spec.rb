# frozen_string_literal: true

require 'rails_helper'

RSpec.describe MailerDeliveryConfigurator do
  let(:company) { Company.create!(name: 'Mailbox Co') }

  before do
    Setting.set('Company', company.id, 'communications', {
      'email' => { 'provider' => 'oauth_microsoft', 'oauthProvider' => 'microsoft', 'oauthEmail' => 'office@mailbox.test',
                   'oauthAccessToken' => 'saved-token', 'oauthRefreshToken' => 'refresh',
                   'oauthExpiresAt' => 2.hours.ago.iso8601, 'fromEmail' => 'office@mailbox.test' }
    })
  end

  it 'signs in to a Microsoft mailbox with a refreshed token, not the saved one' do
    allow_any_instance_of(CommunicationSettingsService).to receive(:perform_oauth_token_refresh)
      .and_return({ access_token: 'fresh-token', refresh_token: 'refresh2', expires_in: 3600 })

    opts = described_class.resolve(company: company)[:delivery_method_options]

    expect(opts).to include(address: 'smtp.office365.com', user_name: 'office@mailbox.test', authentication: :xoauth2)
    expect(opts[:password]).to eq('fresh-token')
  end

  it "sends a Microsoft mailbox to Office 365 even though the platform's SMTP host is Gmail" do
    Setting.set('Platform', 0, 'communications', { 'email' => { 'provider' => 'aws_ses', 'smtpHost' => 'smtp.gmail.com', 'smtpPort' => 465 } })
    allow_any_instance_of(CommunicationSettingsService).to receive(:perform_oauth_token_refresh).and_return(nil)

    opts = described_class.resolve(company: company)[:delivery_method_options]

    expect(opts).to include(address: 'smtp.office365.com', port: 587)
  end

  it 'falls back to the saved token when the refresh cannot be made' do
    allow_any_instance_of(CommunicationSettingsService).to receive(:email_config).and_raise(StandardError, 'down')

    expect(described_class.resolve(company: company)[:delivery_method_options][:password]).to eq('saved-token')
  end
end
