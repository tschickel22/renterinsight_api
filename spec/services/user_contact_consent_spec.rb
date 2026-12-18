# frozen_string_literal: true

require 'rails_helper'

# Consent to alerts recorded while adding a user (Tom, 2026-12-18).
RSpec.describe 'User contact consent' do
  let(:company) { create(:company) }
  let(:admin) do
    User.create!(email: "a-#{SecureRandom.hex(3)}@dealer.example", password: 'password123', first_name: 'Ada', last_name: 'Min',
                 company_id: company.id, status: 'active', role: 'company_admin')
  end
  let(:email) { "new-#{SecureRandom.hex(3)}@dealer.example" }

  def invite(**opts)
    InvitationService.new(invited_by: admin, company: company)
                     .create_invitation(invitation_type: 'company_user', email: email, phone: '2605550123', recipient_name: 'Nia Lee', skip_send: true, **opts)
  end

  it 'is kept on the new user with who recorded it' do
    invite(consent: { sms: true, email: false })
    user = company.users.find_by!(email: email)
    expect(user).to have_attributes(sms_opt_in: true, email_opt_in: false, contact_consent_recorded_by_id: admin.id)
    expect(user.contact_consent_recorded_at).to be_present
  end

  it 'stays unanswered when nobody asked, and alerts still go' do
    invite
    user = company.users.find_by!(email: email)
    expect(user.sms_opt_in).to be_nil
    expect([user.text_alerts_allowed?, user.email_alerts_allowed?]).to eq([true, true])
  end

  it 'will not text an invitation to someone who has not agreed to texts' do
    result = invite(delivery_method: 'sms', consent: { sms: false })
    expect(result[:success]).to be(false)
    expect(result[:error]).to match(/agreed to texts/)
  end

  it 'holds alerts back on a channel they did not agree to' do
    admin.update!(sms_opt_in: false, email_opt_in: false, phone: '2605550124')
    expect(Providers::Sms::TwilioProvider).not_to receive(:new)
    expect(NotificationMailer).not_to receive(:broadcast_notification)
    notice = Notification.new(title: 'Hi', message: 'There', company_id: company.id)
    NotificationService.send_sms(notice, admin)
    expect(NotificationService.send_email(notice, admin)).to be(false)
  end
end
