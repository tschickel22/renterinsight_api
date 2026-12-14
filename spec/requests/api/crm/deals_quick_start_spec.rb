# frozen_string_literal: true

require 'rails_helper'

# Quick Deal (Tom, 2026-12-14): the walk-in. One save has to leave behind records
# an agreement can actually print from — a Contact with a name and address, and a
# Buyers card that names Buyer 1 and Buyer 2 — because a deal carrying only
# customer_name prints a name over an empty address.
RSpec.describe 'POST /api/crm/deals/quick_start', type: :request do
  let(:company) { Company.create!(name: "Co-#{SecureRandom.hex(4)}") }
  let(:user) do
    User.create!(email: "u-#{SecureRandom.hex(4)}@example.com", first_name: 'T', last_name: 'S',
                 password: 'Pass1234!', company_id: company.id, role: 'company_admin')
  end
  let(:headers) do
    { 'Authorization' => "Bearer #{JsonWebToken.encode(user_id: user.id, company_id: company.id)}",
      'Content-Type' => 'application/json' }
  end

  def quick_start(payload)
    post '/api/crm/deals/quick_start', headers: headers, params: payload.to_json
  end

  let(:buyer) do
    { first_name: 'Pat', last_name: 'Smith', phone: '(555) 213-7788', email: 'Pat@Example.com',
      street: '12 Oak Ln', city: 'Pueblo', state: 'CO', zip: '81001' }
  end

  it 'makes the customer, the contact and the deal, and points the deal at both' do
    quick_start(buyer: buyer)

    expect(response).to have_http_status(:created)
    body = JSON.parse(response.body)
    expect(body['reusedContact']).to be(false)
    expect(body['customerName']).to eq('Pat Smith')

    deal = company.deals.find(body['dealId'])
    contact = company.contacts.find(body['contactId'])
    account = company.accounts.find(body['accountId'])

    expect(deal.contact_id).to eq(contact.id)
    expect(deal.account_id).to eq(account.id)
    expect(contact.account_id).to eq(account.id)
    expect(account.name).to eq('Pat Smith')
    expect(account.account_type).to eq('customer')
  end

  it 'saves the address the agreement prints, on the contact and the deal' do
    quick_start(buyer: buyer)

    contact = company.contacts.find(JSON.parse(response.body)['contactId'])
    deal = company.deals.find(JSON.parse(response.body)['dealId'])

    expect(contact.slice(:street, :city, :state, :zip).values).to eq(['12 Oak Ln', 'Pueblo', 'CO', '81001'])
    expect(deal.billing_city).to eq('Pueblo')
    expect(deal.billing_zip).to eq('81001')
  end

  it 'saves the shipping address on the deal, the contact and the new account' do
    quick_start(buyer: buyer, deal: { delivery_street: '8 Ranch Rd', delivery_city: 'Trinidad',
                                      delivery_state: 'CO', delivery_zip: '81082' })

    body = JSON.parse(response.body)
    expect(company.deals.find(body['dealId'])).to have_attributes(delivery_street: '8 Ranch Rd', delivery_zip: '81082')
    expect(company.contacts.find(body['contactId'])).to have_attributes(street: '12 Oak Ln', delivery_street: '8 Ranch Rd')
    expect(company.accounts.find(body['accountId'])).to have_attributes(billing_city: 'Pueblo', shipping_city: 'Trinidad')
  end

  # agreement_buyers is what the Form 500's buyer blocks read. Without the card
  # being filled in, Buyer 1 is blank until someone opens the deal.
  it 'puts the buyer on the Buyers card so the agreement has a Buyer 1' do
    quick_start(buyer: buyer)

    deal = company.deals.find(JSON.parse(response.body)['dealId'])
    expect(deal.agreement_buyers.map(&:id)).to include(deal.contact_id)
  end

  it 'lowercases the email so the duplicate check matches later' do
    quick_start(buyer: buyer)

    contact = company.contacts.find(JSON.parse(response.body)['contactId'])
    expect(contact.email).to eq('pat@example.com')
  end

  describe 'the co-buyer' do
    let(:co) { { first_name: 'Dana', last_name: 'Smith', phone: '555-444-0101' } }

    it 'becomes a second contact on the same account and the deal Co-Buyer' do
      expect { quick_start(buyer: buyer, co_buyer: co) }.to change { company.contacts.count }.by(2)

      body = JSON.parse(response.body)
      deal = company.deals.find(body['dealId'])
      co_contact = company.contacts.find(body['coBuyerId'])

      expect(deal.co_applicant_contact_id).to eq(co_contact.id)
      expect(co_contact.account_id).to eq(deal.account_id)
      expect(co_contact.is_primary).to be_falsey
    end

    it 'shares the household address when none was typed for them' do
      quick_start(buyer: buyer, co_buyer: co)

      co_contact = company.contacts.find(JSON.parse(response.body)['coBuyerId'])
      expect(co_contact.city).to eq('Pueblo')
      expect(co_contact.zip).to eq('81001')
    end

    it 'is Buyer 2 on the agreement, behind the buyer' do
      quick_start(buyer: buyer, co_buyer: co)

      body = JSON.parse(response.body)
      deal = company.deals.find(body['dealId'])
      expect(deal.agreement_buyers.map(&:id).first(2)).to eq([body['contactId'], body['coBuyerId']])
    end

    it 'is ignored when only blank names were sent' do
      expect { quick_start(buyer: buyer, co_buyer: { first_name: '', last_name: '' }) }
        .to change { company.contacts.count }.by(1)

      expect(JSON.parse(response.body)['coBuyerId']).to be_nil
    end
  end

  describe 'a co-buyer who matches someone' do
    it 'is still a second person when the couple gives one phone number' do
      quick_start(buyer: buyer, co_buyer: { first_name: 'Dana', last_name: 'Smith', phone: buyer[:phone] })

      expect(response).to have_http_status(:created)
      body = JSON.parse(response.body)
      expect(body['coBuyerId']).not_to eq(body['contactId'])
      expect(company.contacts.find(body['coBuyerId']).first_name).to eq('Dana')
    end

    it 'comes across from another account, and the rep is told which' do
      account = company.accounts.create!(name: 'Dana Household', status: 'active')
      dana = company.contacts.create!(first_name: 'Dana', last_name: 'Smith', phone: '555-444-0101',
                                      account_id: account.id, is_primary: true)

      quick_start(buyer: buyer, co_buyer: { first_name: 'Dana', last_name: 'Smith', phone: '555-444-0101' })

      expect(response).to have_http_status(:created)
      body = JSON.parse(response.body)
      expect(body['coBuyerId']).to eq(dana.id)
      expect(body['coBuyerMovedFrom']).to eq('Dana Household')
      expect(dana.reload.account_id).to eq(body['accountId'])
      expect(dana.is_primary).to be(false)
      deal = company.deals.find(body['dealId'])
      expect(deal.agreement_buyers.map(&:id)).to eq([body['contactId'], dana.id])
    end

    it 'leaves their older deal on the other account editable' do
      account = company.accounts.create!(name: 'Old Household', status: 'active')
      lee = company.contacts.create!(first_name: 'Lee', last_name: 'Jones', account_id: account.id)
      dana = company.contacts.create!(first_name: 'Dana', last_name: 'Smith', phone: '555-444-0101', account_id: account.id)
      older = company.deals.create!(name: 'Older', value: 0, stage: company.default_deal_stage, account_id: account.id,
                                    contact_id: lee.id, co_applicant_contact_id: dana.id)

      quick_start(buyer: buyer, co_buyer: { first_name: 'Dana', last_name: 'Smith', phone: '555-444-0101' })

      expect(response).to have_http_status(:created)
      older = company.deals.find(older.id)
      expect(older.update(description: 'Still editable')).to be(true)
      expect(older.co_applicant_contact_id).to eq(dana.id)
    end
  end

  describe 'the home' do
    def home_for(owner)
      owner.vehicles.create!(year: 2026, make: 'Champion', model: 'Apex', sale_price: 100_000, status: 'available',
                             vin: SecureRandom.hex(8).upcase, inventory_id: "S-#{SecureRandom.hex(3)}")
    end

    it 'goes on the deal at the price the rep typed, not the list price' do
      quick_start(buyer: buyer, deal: { vehicle_id: home_for(company).id, value: '95000' })

      deal = company.deals.find(JSON.parse(response.body)['dealId'])
      expect(deal.deal_products.map { |line| line.unit_price.to_f }).to eq([95_000.0])
      expect(deal.selling_price.to_f).to eq(95_000.0)
    end

    it 'takes the list price when none was typed' do
      quick_start(buyer: buyer, deal: { vehicle_id: home_for(company).id })

      deal = company.deals.find(JSON.parse(response.body)['dealId'])
      expect(deal.deal_products.map { |line| line.unit_price.to_f }).to eq([100_000.0])
    end

    it "refuses another company's home, whose price and cost the deal would copy" do
      other = Company.create!(name: "Other-#{SecureRandom.hex(4)}")

      expect { quick_start(buyer: buyer, deal: { vehicle_id: home_for(other).id }) }
        .not_to change { [company.deals.count, company.contacts.count] }

      expect(response).to have_http_status(:unprocessable_entity)
      expect(JSON.parse(response.body)['error']).to eq('That home is not in your inventory.')
    end
  end

  describe 'the other items' do
    let(:template) do
      company.package_templates.create!(name: 'Skirting', default_price: 1_500, cost: 900,
                                        description: 'Vinyl, white [category:service]', is_active: true)
    end
    let(:home) do
      company.vehicles.create!(year: 2026, make: 'Champion', model: 'Apex', sale_price: 100_000, status: 'available',
                               vin: SecureRandom.hex(8).upcase, inventory_id: "S-#{SecureRandom.hex(3)}")
    end

    it 'go on the deal beside the home, typed or from a template' do
      quick_start(buyer: buyer, deal: { vehicle_id: home.id, value: '95000' },
                  lines: [{ template_id: template.id, name: 'Skirting', price: '1600', quantity: 1 },
                          { name: 'Steps', price: '250', quantity: 2 }])

      expect(response).to have_http_status(:created)
      deal = company.deals.find(JSON.parse(response.body)['dealId'])
      skirting = deal.deal_products.find_by(product_name: 'Skirting')
      steps = deal.deal_products.find_by(product_name: 'Steps')

      expect(skirting).to have_attributes(unit_price: 1_600, cost: 900, source_type: 'template')
      expect(skirting.notes).to eq('Vinyl, white, category:service, source:template, taxable:no')
      expect(steps).to have_attributes(unit_price: 250, quantity: 2, source_type: nil)
      expect(deal.value.to_f).to eq(97_100.0)
      expect(deal.total_amount.to_f).to eq(97_100.0)
      expect(deal.selling_price.to_f).to eq(95_000.0) # the home's price only
    end

    it 'can be a Standard Item, tagged so Max Advance knows it' do
      item = company.company_allowance_defaults.create!(category: 'ac', name: 'Heat pump', dealer_price: 5_000, dealer_cost: 3_200)

      quick_start(buyer: buyer, lines: [{ allowance_id: item.id, name: 'Heat pump', price: '5000' }])

      line = company.deals.find(JSON.parse(response.body)['dealId']).deal_products.sole
      expect(line).to have_attributes(source_type: 'standard_item', cost: 3_200)
      expect(line.notes).to include("allowance:#{item.id}")
    end

    it "refuses another company's template, and saves nothing" do
      other = Company.create!(name: "Other-#{SecureRandom.hex(4)}")
      theirs = other.package_templates.create!(name: 'Theirs', default_price: 10, cost: 5, is_active: true)

      expect { quick_start(buyer: buyer, lines: [{ template_id: theirs.id, name: 'Theirs', price: '10' }]) }
        .not_to change { [company.deals.count, company.contacts.count, company.accounts.count] }
      expect(response).to have_http_status(:unprocessable_entity)
    end

    it 'never loses a price: one that is not a number is refused, not saved as 0' do
      quick_start(buyer: buyer, lines: [{ name: 'Steps', price: 'two fifty' }])

      expect(response).to have_http_status(:unprocessable_entity)
      expect(JSON.parse(response.body)['error']).to eq('Enter a price for Steps.')
      expect(company.deals.count).to eq(0)
    end

    it 'asks which home a price is for when items are added without one' do
      quick_start(buyer: buyer, deal: { value: '95000' }, lines: [{ name: 'Steps', price: '250' }])

      expect(response).to have_http_status(:unprocessable_entity)
      expect(JSON.parse(response.body)['error']).to match(/Pick the home that price is for/)
    end

    it 'skips a row left blank' do
      quick_start(buyer: buyer, lines: [{ name: '', price: '', quantity: 1 }])

      expect(response).to have_http_status(:created)
      expect(company.deals.find(JSON.parse(response.body)['dealId']).deal_products).to be_empty
    end
  end

  it 'tells the agreement page who is buying, Buyer 1 first' do
    quick_start(buyer: buyer, co_buyer: { first_name: 'Dana', last_name: 'Smith', email: 'dana@example.com' })
    get '/api/v1/agreements/entity_context', headers: headers,
                                             params: { entity_type: 'Deal', entity_id: JSON.parse(response.body)['dealId'] }

    expect(JSON.parse(response.body)['buyers'].map { |b| b.values_at('name', 'email') })
      .to eq([['Pat Smith', 'pat@example.com'], ['Dana Smith', 'dana@example.com']])
  end

  it "refuses another company's source" do
    other = Company.create!(name: "Other-#{SecureRandom.hex(4)}")
    source = other.sources.create!(name: 'Their source')

    expect { quick_start(buyer: buyer, deal: { source_id: source.id }) }.not_to change { company.deals.count }
    expect(response).to have_http_status(:unprocessable_entity)
  end

  it 'records the opening stage in the stage history' do
    quick_start(buyer: buyer)

    deal = company.deals.find(JSON.parse(response.body)['dealId'])
    expect(deal.deal_stage_histories.pluck(:stage)).to eq([deal.stage])
  end

  it "files a location-limited rep's deal at their location, so they can see it" do
    location = company.locations.create!(name: 'North Lot')
    allow_any_instance_of(User).to receive(:uses_rbac?).and_return(true)
    allow_any_instance_of(User).to receive(:effective_admin?).and_return(false)
    allow_any_instance_of(Api::Crm::DealsController).to receive(:authorize_action!).and_return(true)
    allow_any_instance_of(PermissionService).to receive(:accessible_location_ids).and_return([location.id])

    quick_start(buyer: buyer)

    body = JSON.parse(response.body)
    expect(company.deals.find(body['dealId']).location_id).to eq(location.id)
    expect(company.contacts.find(body['contactId']).location_id).to eq(location.id)
  end

  describe 'someone already here' do
    it 'files the deal on a contact with the same mobile instead of a second copy' do
      account = company.accounts.create!(name: 'Smith Household', status: 'active')
      existing = company.contacts.create!(first_name: 'Pat', last_name: 'Smith', phone: '555-213-7788',
                                          account_id: account.id, street: '99 Elm St', city: 'Trinidad',
                                          state: 'CO', zip: '81082')

      expect { quick_start(buyer: buyer) }.not_to change { company.contacts.count }

      body = JSON.parse(response.body)
      expect(body['reusedContact']).to be(true)
      expect(body['contactId']).to eq(existing.id)
      expect(body['accountId']).to eq(account.id)
      expect(company.deals.find(body['dealId']).account_id).to eq(account.id)
    end

    it 'matches on email too' do
      company.contacts.create!(first_name: 'Pat', last_name: 'Smith', email: 'pat@example.com')

      expect { quick_start(buyer: buyer.merge(phone: '555-000-0000')) }.not_to change { company.contacts.count }
      expect(JSON.parse(response.body)['reusedContact']).to be(true)
    end

    # A rep retyping a half-remembered address must not overwrite the address on
    # file; only blanks are filled.
    it 'keeps the address already on the contact' do
      account = company.accounts.create!(name: 'Smith Household', status: 'active')
      existing = company.contacts.create!(first_name: 'Pat', last_name: 'Smith', phone: '555-213-7788',
                                          account_id: account.id, street: '99 Elm St', city: 'Trinidad',
                                          state: 'CO', zip: '81082')

      quick_start(buyer: buyer)

      expect(existing.reload.street).to eq('99 Elm St')
      expect(existing.city).to eq('Trinidad')
    end

    it 'fills only what the contact was missing' do
      company.contacts.create!(first_name: 'Pat', last_name: 'Smith', phone: '555-213-7788')

      quick_start(buyer: buyer)

      contact = company.contacts.find(JSON.parse(response.body)['contactId'])
      expect(contact.street).to eq('12 Oak Ln')
      expect(contact.email).to eq('pat@example.com')
    end
  end

  describe 'refusals' do
    it 'needs a first and last name' do
      expect { quick_start(buyer: { first_name: 'Pat', last_name: '  ' }) }
        .not_to change { company.deals.count }

      expect(response).to have_http_status(:unprocessable_entity)
      expect(JSON.parse(response.body)['error']).to match(/first and last name/i)
    end

    it 'undoes the account and contact when the deal will not save' do
      allow_any_instance_of(Deal).to receive(:save).and_return(false)
      allow_any_instance_of(Deal).to receive_message_chain(:errors, :full_messages, :to_sentence).and_return('nope')

      expect { quick_start(buyer: buyer) }.not_to change { company.accounts.count }
      expect(company.contacts.count).to eq(0)
      expect(response).to have_http_status(:unprocessable_entity)
    end
  end

  # Tenant isolation: company_id is not in either whitelist, so a request naming
  # another company cannot plant records there.
  it 'ignores a company_id sent in the body' do
    other = Company.create!(name: "Other-#{SecureRandom.hex(4)}")

    quick_start(buyer: buyer.merge(company_id: other.id), deal: { company_id: other.id, name: 'Smith Apex' })

    expect(response).to have_http_status(:created)
    body = JSON.parse(response.body)
    expect(company.deals.exists?(body['dealId'])).to be(true)
    expect(other.deals.count).to eq(0)
    expect(other.accounts.count).to eq(0)
  end
end
