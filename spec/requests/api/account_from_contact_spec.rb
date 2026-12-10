# frozen_string_literal: true

require 'rails_helper'

# Add Account on a contact that has none: POST /api/v1/accounts with
# from_contact_id creates the account and links the contact to it as primary.
RSpec.describe 'Add Account from a contact', type: :request do
  let(:company) { Company.create!(name: "Co-#{SecureRandom.hex(4)}") }
  let(:other_company) { Company.create!(name: "Other-#{SecureRandom.hex(4)}") }
  let(:here) { company.locations.create!(name: 'Denver', timezone: 'UTC') }
  let(:there) { company.locations.create!(name: 'Aurora', timezone: 'UTC') }

  let(:admin) do
    User.create!(email: "admin-#{SecureRandom.hex(3)}@example.com", first_name: 'Ada', last_name: 'Admin',
                 password: 'Pass1234!', company_id: company.id, role: 'platform_admin', status: 'active')
  end
  let(:owner) do
    User.create!(email: "own-#{SecureRandom.hex(3)}@example.com", first_name: 'Olive', last_name: 'Owner',
                 password: 'Pass1234!', company_id: company.id, role: 'sales_rep', status: 'active')
  end

  def headers_for(user)
    { 'Authorization' => "Bearer #{JsonWebToken.encode(user_id: user.id, company_id: company.id)}",
      'Content-Type' => 'application/json' }
  end

  def json = JSON.parse(response.body)

  let!(:contact) do
    company.contacts.create!(first_name: 'Jane', last_name: 'Doe', email: 'jane@example.com',
                             street: '1 Main St', city: 'Denver', state: 'CO', zip: '80202',
                             owner_id: owner.id, location_id: here.id)
  end

  def create_from(contact_id, name: 'Jane Doe', user: admin)
    post '/api/v1/accounts',
         params: { account: { name: name, address: { street: '1 Main St', city: 'Denver', state: 'CO', zipCode: '80202' } },
                   from_contact_id: contact_id }.to_json,
         headers: headers_for(user)
  end

  it "creates the account with the contact's owner and location and links the contact as primary" do
    expect { create_from(contact.id) }.to change(Account, :count).by(1)

    expect(response).to have_http_status(:created), response.body
    account = company.accounts.find(json['id'])
    expect(account.name).to eq('Jane Doe')
    expect(account.billing_city).to eq('Denver')
    expect(account.owner_id).to eq(owner.id)
    expect(account.location_id).to eq(here.id)
    expect(contact.reload.account_id).to eq(account.id)
    expect(contact.is_primary).to be(true)
  end

  describe 'Create a deal now' do
    def create_with_deal(deal)
      post '/api/v1/accounts',
           params: { account: { name: 'Jane Doe' }, from_contact_id: contact.id, create_deal: deal }.to_json,
           headers: headers_for(admin)
    end

    it 'opens a deal for the contact on the new account, like Convert Lead' do
      expect { create_with_deal(name: 'Doe, Jane', stage: 'no-such-stage', close_date: '2027-01-15') }
        .to change(Deal, :count).by(1)

      expect(response).to have_http_status(:created), response.body
      deal = company.deals.find(json.dig('deal', 'id'))
      expect(deal.name).to eq('Doe, Jane')
      expect(deal.account_id).to eq(json['id'])
      expect(deal.contact_id).to eq(contact.id)
      expect(deal.stage).to eq(company.default_deal_stage)
      expect(deal.expected_close_date.to_s).to eq('2027-01-15')
      expect(deal.owner_id).to eq(owner.id)
      expect(deal.location_id).to eq(here.id)
      expect(deal.billing_city).to eq('Denver')
      expect(json['dealError']).to be_nil
    end

    it 'opens no deal when not asked' do
      expect { create_from(contact.id) }.not_to change(Deal, :count)
      expect(json['deal']).to be_nil
    end
  end

  it 'refuses a contact that already has an account and creates nothing' do
    existing = company.accounts.create!(name: 'Doe Family')
    contact.update_columns(account_id: existing.id)

    expect { create_from(contact.id, name: 'Someone New') }.not_to change(Account, :count)
    expect(response).to have_http_status(:unprocessable_entity)
    expect(json['code']).to eq('contact_has_account')
    expect(contact.reload.account_id).to eq(existing.id)
  end

  it "never links another company's contact" do
    foreign = other_company.contacts.create!(first_name: 'Not', last_name: 'Mine')

    expect { create_from(foreign.id, name: 'Not Mine') }.not_to change(Account, :count)
    expect(response).to have_http_status(:not_found)
    expect(foreign.reload.account_id).to be_nil
  end

  it 'does not let a location-restricted rep link a contact in a location they cannot see' do
    contact.update_columns(location_id: there.id)
    allow_any_instance_of(ApplicationController).to receive(:authorize_action!).and_return(true)
    allow_any_instance_of(User).to receive(:uses_rbac?).and_return(true)
    allow_any_instance_of(User).to receive(:effective_admin?).and_return(false)
    allow_any_instance_of(PermissionService).to receive(:accessible_location_ids).and_return([here.id])

    expect { create_from(contact.id, user: owner) }.not_to change(Account, :count)
    expect(response).to have_http_status(:not_found)
  end

  it 'still asks with 409 when the name is in use, before linking anything' do
    company.accounts.create!(name: 'Jane Doe')

    expect { create_from(contact.id) }.not_to change(Account, :count)
    expect(response).to have_http_status(:conflict)
    expect(contact.reload.account_id).to be_nil
  end
end
