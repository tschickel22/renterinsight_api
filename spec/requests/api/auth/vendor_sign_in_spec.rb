# frozen_string_literal: true

require 'rails_helper'

# Carl Parker at Best Buy Homes (2026-12-18) set a contractor portal password,
# then tried it nine times in the phone app, which only opens the main sign-in
# page. Forgot password there found nobody either.
RSpec.describe 'Vendors on the shared sign-in pages', type: :request do
  let(:email) { 'carl@vendor.example' }
  let(:company) { Company.create!(name: 'Best Buy Homes') }
  let(:other_company) { Company.create!(name: 'Another Dealer') }
  let!(:vendor) { make_vendor(company) }

  before do
    AbuseRateLimit::STORE.clear
    allow(CommunicationService).to receive(:send_email).and_return(double(id: 1))
    allow_any_instance_of(PasswordResetService).to receive(:delivery_enabled?).and_return(true)
    allow_any_instance_of(PasswordResetService).to receive(:send_email_reset) { |_, _user, token, *| @token = token }
  end

  def make_vendor(company, **attrs)
    Vendor.create!({ company: company, name: 'Carl Parker', email: email, vendor_type: 'contractor',
                     status: 'active' }.merge(attrs))
  end

  def json_post(path, body)
    post path, params: body.to_json, headers: { 'CONTENT_TYPE' => 'application/json' }
  end

  def request_reset
    json_post '/api/auth/request_password_reset', email: email, delivery_method: 'email', user_type: 'auto'
  end

  it 'resets a vendor password that then signs in, at every dealer' do
    second = make_vendor(other_company)
    request_reset
    expect(@token).to be_present

    json_post '/api/auth/reset_password', token: @token, new_password: 'NewPass123'
    expect(response).to have_http_status(:ok)
    expect(response.parsed_body).not_to have_key('token')
    expect(second.reload.authenticate('NewPass123')).to be_truthy

    json_post '/api/contractor/sessions/login', email: email, password: 'NewPass123'
    expect(response).to have_http_status(:ok)
    expect(response.parsed_body['token']).to be_present
  end

  it 'will not reset a vendor deactivated after asking' do
    request_reset
    vendor.update!(status: 'inactive')
    json_post '/api/auth/reset_password', token: @token, new_password: 'NewPass123'
    expect(response).to have_http_status(:unprocessable_entity)
  end

  it 'emails a vendor a working code from the magic link page' do
    json_post '/api/auth/request_magic_link', email: email
    code = vendor.reload.portal_access_token
    expect(CommunicationService).to have_received(:send_email)
      .with(hash_including(to: email, body: include(code, "/contractor/login?token=#{code}")))

    json_post '/api/contractor/sessions/verify', token: code
    expect(response).to have_http_status(:ok)
  end

  it 'still emails a code from the contractor page' do
    json_post '/api/contractor/sessions/magic_link', email: email
    expect(CommunicationService).to have_received(:send_email).with(hash_including(to: email))
  end

  it 'sends nothing to an inactive vendor, and answers the same' do
    vendor.update!(status: 'inactive')
    json_post '/api/auth/request_magic_link', email: email
    expect(response.parsed_body['message']).to eq(Api::Auth::MagicLinkController::NEUTRAL_SENT_MESSAGE)
    expect(CommunicationService).not_to have_received(:send_email)
  end

  it 'prefers the staff account when an address is both' do
    user = User.create!(company: company, email: email, first_name: 'Carl', last_name: 'Parker',
                        password: 'Password123!', status: 'active')
    request_reset
    expect(PasswordResetToken.last).to have_attributes(user_type: 'admin', user_id: user.id)
  end
end
