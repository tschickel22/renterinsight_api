require 'rails_helper'

RSpec.describe SmtpAuthAdvice do
  # The exact reply Coastal Breeze (Microsoft 365 through GoDaddy) got on 2026-11-30.
  let(:ms_disabled) { '504 5.7.4 Unrecognized authentication type [CY5PR19CA0058.namprd19.prod.outlook.com 2026-11-30T17:23:51.935Z 08DF4EA89F36627D]' }

  it 'tells a Microsoft 365 mailbox with password sign-in off to use the Microsoft 365 button' do
    msg = described_class.message('smtp.office365.com', ms_disabled)
    expect(msg).to include('Connect Microsoft 365')
    expect(msg).to include('GoDaddy')
    expect(msg).to include('5.7.4')
  end

  it 'treats basic-auth-disabled replies the same way' do
    msg = described_class.message('smtp.office365.com', '535 5.7.139 Authentication unsuccessful, basic authentication is disabled.')
    expect(msg).to start_with('Microsoft 365 does not allow')
  end

  it 'suggests the button but blames the password on an ordinary Microsoft refusal' do
    msg = described_class.message('smtp-mail.outlook.com', '535 5.7.139 Authentication unsuccessful, the user credentials were incorrect.')
    expect(msg).to start_with('Microsoft refused the sign-in. Check the password')
  end

  it 'sends Gmail app-password refusals to the Google button' do
    msg = described_class.message('smtp.gmail.com', '534-5.7.9 Application-specific password required.')
    expect(msg).to include('Connect Google')
  end

  it 'leaves other providers alone' do
    expect(described_class.message('smtp.example.net', '535 bad password'))
      .to eq('Authentication failed: 535 bad password')
  end

  it 'does not mistake a lookalike host for Microsoft' do
    expect(described_class.microsoft_host?('smtp.notoffice365.com.evil.net')).to be(false)
    expect(described_class.microsoft_host?(' smtp.office365.com ')).to be(true)
  end
end
