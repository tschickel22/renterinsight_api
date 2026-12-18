# frozen_string_literal: true

require 'rails_helper'

# A husband and wife who came in as two leads (Tom, 2026-12-18).
RSpec.describe Leads::Converter, 'co-buyers picked from other leads and contacts' do
  let(:company) { Company.create!(name: "Co-#{SecureRandom.hex(4)}") }
  let(:user) do
    User.create!(email: "u-#{SecureRandom.hex(4)}@example.com", first_name: 'T', last_name: 'S', password: 'Pass1234!',
                 company_id: company.id, role: 'company_admin')
  end
  let!(:lead) { company.leads.create!(first_name: 'Sam', last_name: 'Walker', email: 'sam@example.com', phone: '2605550100') }
  let!(:spouse) { company.leads.create!(first_name: 'Dre', last_name: 'Walker', email: 'dre@example.com', phone: '2605550101', notes: 'Wants a porch') }

  def convert(rows, **opts)
    ActiveRecord::Base.transaction do
      described_class.new(lead, company: company, user: user).call(deal_params: { name: 'Walker' }, co_buyers: rows, **opts)
    end
  end

  it "converts the spouse's own lead into the same account and puts them on the deal" do
    result = convert([{ 'lead_id' => spouse.id }])
    expect(result.co_applicant.email).to eq('dre@example.com')
    expect(result.co_applicant.account_id).to eq(result.account.id)
    expect(result.deal.co_applicant_contact_id).to eq(result.co_applicant.id)
    expect(spouse.reload).to have_attributes(is_converted: true, converted_account_id: result.account.id)
    expect(Note.where(entity_type: 'account', entity_id: result.account.id.to_s).pluck(:content)).to include('Wants a porch')
  end

  it 'takes several people: a lead, a contact with no account, and a typed name' do
    known = company.contacts.create!(first_name: 'Ana', last_name: 'Walker')
    result = convert([{ lead_id: spouse.id }, { contact_id: known.id }, { first_name: 'Lee', last_name: 'Walker' }])
    people = result.deal.reload.entity_buyers.active.ordered.map { |e| [e.contact.first_name, e.role] }
    expect(people).to eq([%w[Sam buyer], %w[Dre co_buyer], %w[Ana co_buyer], %w[Lee co_buyer]])
    expect(known.reload.account_id).to eq(result.account.id)
  end

  it 'refuses a contact on another account, and converts nothing' do
    other = company.accounts.create!(name: 'Elsewhere', status: 'active')
    known = company.contacts.create!(first_name: 'Ana', last_name: 'Walker', account_id: other.id)
    expect { convert([{ lead_id: spouse.id }, { contact_id: known.id }]) }.to raise_error(ArgumentError, /already on the account Elsewhere/)
    expect([lead.reload.is_converted, spouse.reload.is_converted]).to all(be_falsey)
  end

  it "joins that contact's account when the rep picks it" do
    home = company.accounts.create!(name: 'Walker', status: 'active')
    known = company.contacts.create!(first_name: 'Ana', last_name: 'Walker', account_id: home.id)
    result = convert([{ contact_id: known.id }], account_mode: 'existing', account_id: home.id)
    expect(result.deal.co_applicant_contact_id).to eq(known.id)
  end

  it "never reaches another company's lead" do
    theirs = Company.create!(name: 'Other').leads.create!(first_name: 'X', last_name: 'Y')
    expect { convert([{ lead_id: theirs.id }]) }.to raise_error(ArgumentError, /not found/)
  end

  it 'drops the second person on the lead when the list is empty' do
    lead.update!(co_applicant_first_name: 'Old', co_applicant_last_name: 'Name')
    expect(convert([]).co_applicant).to be_nil
  end
end
