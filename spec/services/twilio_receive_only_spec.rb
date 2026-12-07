# frozen_string_literal: true

require 'rails_helper'

# Easy Homesource, 2026-12-07: sending moved back from +13525583273 to their
# old number +13525588888, but people were still answering texts sent from
# 3273 over the previous three weeks. 3273 stays as a receive-only number:
# replies to it still land on the company, nothing is sent from it.
RSpec.describe 'A receive-only Twilio number' do
  let(:company) { Company.create!(name: "RecvOnly-#{SecureRandom.hex(4)}", sms_provisioning_mode: 'dedicated') }

  def own(number, sid, metadata = {})
    TwilioAccount.create!(company: company, phone_number: number, phone_number_sid: sid, status: 'active',
                          sub_account_sid: 'ACdealer0000000000000000000000000', auth_token: 'dealertoken',
                          metadata: { 'own_account' => true }.merge(metadata))
  end

  let!(:old_number) { own('+13525583273', 'PN3273', 'receive_only' => true, 'messaging_service_sid' => 'MGdealer') }
  let!(:new_number) { own('+13525588888', 'PN8888', 'messaging_service_sid' => 'MGdealer') }

  it 'sends from the other number' do
    expect(company.reload.twilio_account).to eq(new_number)
    expect(CommunicationSettingsService.for_company(company).sms_config[:from_number]).to eq('+13525588888')
    expect(TwilioAccount.resolve_for(company_id: company.id)).to eq(new_number)
    expect(TwilioAccount.sending.where(company_id: company.id)).to contain_exactly(new_number)
  end

  it 'still takes incoming texts for the company' do
    expect(old_number.receive_only?).to be true
    expect(TwilioAccount.active.find_by(phone_number: '+13525583273')&.company).to eq(company)
  end

  it 'is never picked when it is the only number' do
    new_number.destroy!
    expect(company.reload.twilio_account).to be_nil
    expect(TwilioAccount.resolve_for(company_id: company.id)).to be_nil
  end

  it 'leaves room to connect the new sending number beside it' do
    new_number.destroy!
    phone = double('phone', sid: 'PN8888', sms_url: 'https://3cx.example/sms')
    numbers = double('numbers', list: [phone])
    number_ctx = double('number', update: true)
    api = double('api', incoming_phone_numbers: numbers)
    allow(api).to receive(:incoming_phone_numbers).with('PN8888').and_return(number_ctx)
    allow(Twilio::REST::Client).to receive(:new).and_return(double('client', api: api))

    result = TwilioProvisioningService.connect_own_number(
      company.reload, account_sid: 'ACdealer0000000000000000000000000', auth_token: 'dealertoken',
                      phone_number: '+13525588888', messaging_service_sid: 'MGdealer'
    )

    expect(result[:success]).to be(true), result[:error].to_s
    expect(old_number.reload.phone_number).to eq('+13525583273')
    expect(old_number.receive_only?).to be true
    expect(company.reload.twilio_account.phone_number).to eq('+13525588888')
    expect(result[:previous_sms_url]).to eq('https://3cx.example/sms')
  end
end
