# frozen_string_literal: true

require 'rails_helper'

# Credit applications are kept 25 months after their last use (signed, or the
# deal closed), as long as an open deal is still being worked, and 30 days
# after one that was never signed ended. Then the PDF and every answer go.
RSpec.describe CreditApplications::Retention do
  let(:company) { Company.create!(name: "Co-#{SecureRandom.hex(4)}") }
  let(:now) { Time.zone.parse('2029-06-01 04:15') }
  let(:sealed) { "private://dealertide-private-test/agreements/#{company.id}/signed/app.pdf" }

  let(:buyer) { company.contacts.create!(first_name: 'Jane', last_name: 'Buyer') }

  before { allow(PrivateFiles).to receive(:delete).and_return(true) }

  def application(status: 'completed', completed_at: nil, deal: nil, updated_at: nil, **attrs)
    a = company.agreements.create!({ title: 'Credit Application', content_type: 'upload', status: status,
                                     completed_at: completed_at, sealed_document_url: sealed, sensitive: true,
                                     sensitive_values: { 'x' => 'y' }.to_json, deal: deal }.merge(attrs))
    a.update_columns(updated_at: updated_at) if updated_at
    a
  end

  def purged?(agreement) = agreement.reload.metadata['purged_at'].present?

  it 'deletes a signed application 25 months after signing' do
    old = application(completed_at: now - 26.months)
    recent = application(completed_at: now - 24.months)

    described_class.run(now: now)

    expect(purged?(old)).to be(true)
    expect(old).to have_attributes(sealed_document_url: nil, sensitive_values: nil, merge_field_values: {})
    expect(PrivateFiles).to have_received(:delete).with(sealed).once
    expect(purged?(recent)).to be(false)
  end

  it 'keeps it while its deal is still being worked' do
    deal = company.deals.create!(name: 'Open deal', contact: buyer)
    deal.update_columns(updated_at: now - 2.months)
    kept = application(completed_at: now - 30.months, deal: deal)

    described_class.run(now: now)
    expect(purged?(kept)).to be(false)
  end

  it 'counts 25 months from the day the deal closed' do
    deal = company.deals.create!(name: 'Won', contact: buyer)
    deal.update_columns(won_at: now - 10.months, updated_at: now - 10.months)
    kept = application(completed_at: now - 30.months, deal: deal)

    described_class.run(now: now)
    expect(purged?(kept)).to be(false)
  end

  it 'does not let a deal left open and untouched keep it forever' do
    deal = company.deals.create!(name: 'Abandoned', contact: buyer)
    deal.update_columns(updated_at: now - 26.months)
    gone = application(completed_at: now - 30.months, deal: deal)

    described_class.run(now: now)
    expect(purged?(gone)).to be(true)
  end

  it 'clears an application never signed 30 days after it ended' do
    ended = application(status: 'expired', updated_at: now - 31.days)
    fresh = application(status: 'expired', updated_at: now - 5.days)
    signer = ended.agreement_signers.create!(name: 'Jane', email: 'j@example.com', role: 'signer', signing_order: 1)
    signer.save_draft!('credit_app.ssn' => '123-45-6789')

    described_class.run(now: now)

    expect(purged?(ended)).to be(true)
    expect(signer.reload.draft_values).to be_nil
    expect(purged?(fresh)).to be(false)
  end

  it 'leaves ordinary agreements alone' do
    plain = company.agreements.create!(title: 'Purchase Agreement', content_type: 'upload', status: 'completed',
                                       completed_at: now - 5.years, sealed_document_url: sealed)

    described_class.run(now: now)
    expect(plain.reload.sealed_document_url).to eq(sealed)
  end
end
