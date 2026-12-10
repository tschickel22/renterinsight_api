# frozen_string_literal: true

require 'rails_helper'

RSpec.describe SealAgreementJob, type: :job do
  let(:company) { Company.create!(name: "Co-#{SecureRandom.hex(4)}") }
  let(:preparer) do
    User.create!(email: "Tom-#{SecureRandom.hex(4)}@example.com", first_name: 'Tom', last_name: 'Preparer',
                 password: 'Pass1234!', company_id: company.id, role: 'company_admin')
  end
  let(:agreement) do
    company.agreements.create!(title: 'DealerTide Agreement', content_type: 'upload', status: 'completed',
                               completed_at: Time.current, prepared_by: preparer)
  end
  let(:sent_to) { [] }

  before do
    allow_any_instance_of(AgreementPdfService).to receive(:seal_document)
    allow(CommunicationService).to receive(:send_email) { |**kw| sent_to << [kw[:to], kw.dig(:metadata, :type)] }
  end

  # Agreements 96 and 102 (prod, 2026-12-10): the buyer signed by email, Tom
  # counter-signed at the desk, and Tom got both "All signatures complete" and a
  # signer receipt for the same agreement.
  it 'sends the preparer who also counter-signs one email, not a second receipt' do
    agreement.agreement_signers.create!(name: 'Eric Buyer', email: 'eric@example.com', role: 'signer',
                                        signing_order: 1, status: 'signed', signed_at: 1.day.ago)
    agreement.agreement_signers.create!(name: 'Tom Preparer', email: preparer.email.downcase, role: 'signer',
                                        signing_order: 2, status: 'signed', signed_at: Time.current)

    described_class.perform_now(agreement.id)

    expect(sent_to).to contain_exactly(
      [preparer.email, 'completion_owner'],
      ['eric@example.com', 'completion_signer']
    )
  end
end
