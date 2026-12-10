# frozen_string_literal: true

require 'rails_helper'

# Production agreement 109 (Coastal Breeze, 2026-12-10). One window saved the
# draft while another was about to hand the screen to the buyer. Every draft save
# deleted and recreated the signers, so the other window asked for a signer id
# that no longer existed: "Signer not found" on Sign in person. Signing in person
# then took the draft to "sent" with nothing sent, and automatic reminders would
# have emailed the buyer three days later to sign something she was never sent.
# Agreement 112 the same day: that "sent" also locked the dealer out of editing.
RSpec.describe "Agreement 109: Sign in person after a save in another window", type: :request do
  let(:company) { Company.create!(name: "Coastal #{SecureRandom.hex(3)}") }
  let(:user) { User.create!(email: "rep-#{SecureRandom.hex(4)}@example.com", first_name: 'Cedric', last_name: 'Rep', password: 'Pass1234!', company_id: company.id, role: 'company_admin') }
  let(:headers) { { 'Authorization' => "Bearer #{JsonWebToken.encode(user_id: user.id, company_id: company.id)}", 'Content-Type' => 'application/json' } }
  let(:agreement) do
    company.agreements.create!(title: 'Form 500', status: 'draft', delivery_method: 'email', prepared_by: user,
                               reminder_frequency_days: 3)
  end
  let!(:buyer) { agreement.agreement_signers.create!(name: 'Kimberly Lee', email: 'kim@example.com', phone: '6625550100', role: 'signer', signing_order: 1) }
  let!(:dealer) { agreement.agreement_signers.create!(name: 'Dealer Dan', email: 'dan@example.com', role: 'signer', signing_order: 2) }

  def body = JSON.parse(response.body)

  def save_signers(*signers)
    patch "/api/v1/agreements/#{agreement.id}", headers: headers,
                                                params: { agreement: { title: 'Form 500', signers: signers } }.to_json
    expect(response).to have_http_status(:ok)
  end

  before do
    allow(CommunicationService).to receive(:send_email).and_return({ success: true })
    allow(CommunicationService).to receive(:send_sms).and_return({ success: true })
    allow(PortalPushService).to receive(:document_signature_reminder)
  end

  describe 'saving a draft keeps the signers it sends back' do
    it 'keeps the id and signing link of a signer saved again, so another window can still hand them over' do
      token = buyer.access_token
      save_signers({ name: 'Kimberly Lee', email: 'KIM@example.com', phone: '6625550100', role: 'signer', signing_order: 1 })

      expect(agreement.reload.agreement_signers.pluck(:id)).to eq([buyer.id])
      expect(buyer.reload.access_token).to eq(token)
      expect(AgreementSigner.exists?(dealer.id)).to be(false)

      post "/api/v1/agreements/#{agreement.id}/sign_in_person", headers: headers, params: { signer_id: buyer.id }.to_json
      expect(response).to have_http_status(:ok)
    end

    it 'adds a new signer and updates a kept one in place' do
      save_signers({ name: 'Kimberly Lee', email: 'kim@example.com', phone: '6625550199', role: 'signer', signing_order: 2 },
                   { name: 'Co Buyer', email: 'co@example.com', role: 'signer', signing_order: 3 })

      expect(buyer.reload).to have_attributes(phone: '6625550199', signing_order: 2)
      expect(agreement.agreement_signers.order(:id).pluck(:name)).to eq(['Kimberly Lee', 'Co Buyer'])
    end

    it 'forgets a texted code when the number changes' do
      buyer.update_columns(phone_code_digest: 'x', phone_code_sent_at: Time.current, phone_code_attempts: 2)
      save_signers({ name: 'Kimberly Lee', email: 'kim@example.com', phone: '6625550199', role: 'signer', signing_order: 1 })

      expect(buyer.reload).to have_attributes(phone_code_digest: nil, phone_code_attempts: 0)
    end
  end

  # Agreement 112 (2026-12-10): Sign in person read "sent" and the dealer could
  # no longer edit it. Now it stays a draft until someone signs.
  describe 'signing in person' do
    before do
      post "/api/v1/agreements/#{agreement.id}/sign_in_person", headers: headers, params: { signer_id: buyer.id }.to_json
      expect(response).to have_http_status(:ok)
    end

    it 'leaves a draft a draft, still editable, with no sent date' do
      expect(agreement.reload).to have_attributes(status: 'draft', sent_at: nil)
      expect(body.dig('agreement', 'can_edit')).to be(true)
      save_signers({ name: 'Kimberly Lee', email: 'kim@example.com', phone: '6625550100', role: 'signer', signing_order: 1 })
    end

    it 'gets no automatic reminder when the buyer did not finish' do
      AgreementReminderService.check_and_send_reminders(now: 4.days.from_now)

      expect(agreement.agreement_reminders).to be_empty
      expect(CommunicationService).not_to have_received(:send_email)
    end

    it 'leaves draft once the buyer signs, and can no longer be edited' do
      buyer.reload.sign!(signature_method: 'typed', typed_signature: 'Kimberly Lee')

      expect(agreement.reload.status).to eq('partially_signed')
      expect(agreement.can_edit?).to be(false)
      patch "/api/v1/agreements/#{agreement.id}", headers: headers, params: { agreement: { title: 'Changed' } }.to_json
      expect(response).to have_http_status(:unprocessable_entity)
    end
  end

  describe 'a sent agreement nobody has signed yet (like a DocuSign correction)' do
    before do
      agreement.send_to_signers!(user)
      allow(SendAgreementJob).to receive(:perform_later)
    end

    it 'can still be edited, keeps the links already sent, and invites anyone added' do
      token = buyer.access_token
      save_signers({ name: 'Kimberly Lee', email: 'kim@example.com', phone: '6625550100', role: 'signer', signing_order: 1 },
                   { name: 'Dealer Dan', email: 'dan@example.com', role: 'signer', signing_order: 2 },
                   { name: 'Co Buyer', email: 'co@example.com', role: 'signer', signing_order: 3 })

      expect(buyer.reload.access_token).to eq(token)
      added = agreement.agreement_signers.find_by!(email: 'co@example.com')
      expect(SendAgreementJob).to have_received(:perform_later).with(agreement.id, added.id).once
      expect(SendAgreementJob).to have_received(:perform_later).once
      expect(agreement.reload.status).to eq('sent')
    end

    it 'is locked once anyone signs' do
      dealer.update!(status: 'signed', signed_at: Time.current)
      expect(agreement.reload.can_edit?).to be(false)
    end
  end

  it 'still reminds an agreement that was sent by email' do
    agreement.send_to_signers!(user)
    agreement.update_columns(sent_at: 4.days.ago)

    expect(AgreementReminderService.due_agreements).to include(agreement)
  end
end
