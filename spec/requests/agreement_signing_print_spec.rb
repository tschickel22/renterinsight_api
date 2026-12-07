# frozen_string_literal: true

require 'rails_helper'

# A signer can print the agreement from the signing link to read it before signing.
RSpec.describe 'GET /sign/:token/print', type: :request do
  let(:company) { Company.create!(name: "Co-#{SecureRandom.hex(4)}") }
  let(:agreement) do
    company.agreements.create!(title: 'Purchase Agreement', content_type: 'upload', status: 'sent',
                               document_url: 'private://dealertide-private-test/agreements/purchase.pdf')
  end
  let!(:signer) { agreement.agreement_signers.create!(name: 'Jane Doe', email: 'jane@example.com', role: 'signer', signing_order: 0) }

  before do
    allow(PrivateFiles).to receive(:url) { |v, **_| "https://s3.example.com/#{v.to_s.split('/').last}" }
    allow_any_instance_of(AgreementPdfService).to receive(:print_copy_pdf).and_return('%PDF-1.4 filled')
  end

  it 'returns the filled-in PDF and records it in the audit trail' do
    expect { get "/sign/#{signer.access_token}/print" }
      .to change { agreement.agreement_audit_logs.where(action: AgreementAuditLog::ACTION_DOWNLOADED).count }.by(1)

    expect(response).to have_http_status(:ok)
    expect(response.media_type).to eq('application/pdf')
    expect(response.body).to eq('%PDF-1.4 filled')
    expect(agreement.agreement_audit_logs.last.metadata).to eq('via' => 'print_before_signing')
  end

  it 'tells the signing page it can print' do
    get "/sign/#{signer.access_token}"
    expect(JSON.parse(response.body).dig('agreement', 'printable')).to be(true)
  end

  it 'refuses a credit application' do
    agreement.update_columns(sensitive: true)

    get "/sign/#{signer.access_token}"
    expect(JSON.parse(response.body).dig('agreement', 'printable')).to be(false)

    get "/sign/#{signer.access_token}/print"
    expect(response).to have_http_status(:forbidden)
  end

  it 'refuses a voided agreement' do
    agreement.update_columns(status: 'voided')
    get "/sign/#{signer.access_token}/print"
    expect(response).to have_http_status(:gone)
  end

  it 'says so when there is no PDF' do
    allow_any_instance_of(AgreementPdfService).to receive(:print_copy_pdf).and_return(nil)
    get "/sign/#{signer.access_token}/print"
    expect(response).to have_http_status(:not_found)
  end
end
