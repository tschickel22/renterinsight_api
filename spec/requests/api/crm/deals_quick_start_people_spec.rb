# frozen_string_literal: true

require 'rails_helper'

# Quick Deal with someone already in the system (Tom, 2026-12-14): the rep is
# never stuck and never surprised. They see who was found and whose they are, and
# can always carry on.
RSpec.describe 'Quick Deal with someone already here', type: :request do
  let(:company) { Company.create!(name: "Co-#{SecureRandom.hex(4)}") }
  let(:other_company) { Company.create!(name: "Other-#{SecureRandom.hex(4)}") }
  let(:rep) { make_user('Sam', 'Desk') }
  let(:maria) { make_user('Maria', 'Lopez', phone: '303-555-0142') }
  let(:headers) do
    { 'Authorization' => "Bearer #{JsonWebToken.encode(user_id: rep.id, company_id: company.id)}",
      'Content-Type' => 'application/json' }
  end
  let(:pat) { { first_name: 'Pat', last_name: 'Smith', phone: '555-213-7788', email: 'pat@example.com' } }

  def make_user(first, last, **attrs)
    User.create!(email: "#{first.downcase}-#{SecureRandom.hex(4)}@example.com", first_name: first, last_name: last,
                 password: 'Pass1234!', company_id: company.id, role: 'company_admin', status: 'active', **attrs)
  end

  def lead!(**attrs) = company.leads.create!(**pat, owner: maria, status: 'new', **attrs)

  def quick_start(payload) = post('/api/crm/deals/quick_start', headers: headers, params: payload.to_json)

  def people(query)
    get '/api/crm/deals/quick_start_people', headers: headers, params: query
    expect(response).to have_http_status(:ok)
    response.parsed_body['people']
  end

  def use(type, record) = { mode: 'use', type: type, id: record.id }

  # The rep's role limits them to one lot, and cannot read what is elsewhere.
  def only_location(location)
    allow_any_instance_of(User).to receive(:uses_rbac?).and_return(true)
    allow_any_instance_of(User).to receive(:effective_admin?).and_return(false)
    allow_any_instance_of(PermissionService).to receive(:can?).and_return(true)
    allow_any_instance_of(PermissionService).to receive(:accessible_location_ids).and_return([location.id])
  end

  describe 'finding people' do
    it 'finds contacts and open leads by name, phone or email, with their rep' do
      lead!(last_activity_at: 1.day.ago)
      company.leads.create!(first_name: 'Pat', last_name: 'Done', is_converted: true, status: 'new')
      other_company.contacts.create!(first_name: 'Pat', last_name: 'Elsewhere')

      ['pat sm', 'smith pat', '2137788', 'pat@exam'].each do |text|
        found = people(search: text)
        expect(found.pluck('name')).to eq(['Pat Smith']), text
      end
      expect(people(search: 'pat').first).to include('type' => 'lead', 'isLead' => true, 'canOpen' => true)
      expect(people(search: 'pat').first['owner']).to include('name' => 'Maria Lopez', 'phone' => '303-555-0142', 'email' => maria.email, 'isMe' => false)
      expect(people(search: 'pat').first['dealOwner']['name']).to eq('Maria Lopez')
    end

    it 'shows a contact and their open lead as one person' do
      lead!
      contact = company.contacts.create!(**pat)
      expect(people(phone: '(555) 213-7788').map { |p| p.values_at('type', 'id', 'isLead') }).to eq([['contact', contact.id, true]])
    end

    it 'keeps two people who share a phone apart' do
      lead!(email: nil)
      company.contacts.create!(first_name: 'Chris', last_name: 'Smith', phone: pat[:phone])
      expect(people(phone: pat[:phone]).pluck('name')).to contain_exactly('Chris Smith', 'Pat Smith')
    end

    it 'shows their open deals, not closed ones' do
      contact = company.contacts.create!(**pat)
      open = company.deals.create!(name: 'Open one', contact_id: contact.id, value: 0)
      closed = company.deals.create!(name: 'Old one', contact_id: contact.id, value: 0)
      closed.update_columns(stage: company.won_stage_keys.first)
      expect(people(email: pat[:email]).first['openDeals'].pluck('id')).to eq([open.id])
    end

    it 'says only whose they are when the rep cannot open them' do
      here = company.locations.create!(name: 'Here', timezone: 'America/Denver')
      there = company.locations.create!(name: 'There', timezone: 'America/Denver')
      contact = company.contacts.create!(**pat, street: '9 Secret Rd', location: there, owner: maria)
      company.deals.create!(name: 'Secret deal', contact_id: contact.id, location: there, value: 0, owner: maria)
      only_location(here)

      expect(people(search: 'pat')).to eq([])
      found = people(phone: pat[:phone])
      expect(found.first).to include('canOpen' => false, 'type' => 'contact')
      expect(found.first['owner']).to include('name' => 'Maria Lopez', 'phone' => '303-555-0142')
      expect(response.body).not_to match(/Smith|Secret|example\.com",?"phone":"555/)
    end
  end

  describe 'asking first' do
    it 'stops and says who was found, and saves nothing' do
      lead!
      expect { quick_start(buyer: pat, buyer_match: { mode: 'ask' }) }.not_to change(Deal, :count)
      expect(response).to have_http_status(:conflict)
      expect(response.parsed_body).to include('who' => 'buyer')
      expect(response.parsed_body['people'].pluck('type')).to eq(['lead'])
      expect(company.contacts.count + company.accounts.count).to eq(0)
    end

    it 'goes straight through for someone new' do
      quick_start(buyer: pat, buyer_match: { mode: 'ask' })
      expect(response).to have_http_status(:created)
    end

    it 'does not take the buyer for their own co-buyer when they share a phone' do
      quick_start(buyer: pat, co_buyer: { first_name: 'Lee', last_name: 'Smith', phone: pat[:phone] },
                  buyer_match: { mode: 'ask' }, co_buyer_match: { mode: 'ask' })
      expect(response).to have_http_status(:created)
      expect(company.contacts.pluck(:first_name)).to contain_exactly('Pat', 'Lee')
    end

    it 'makes a new person when the rep says it is someone else' do
      company.contacts.create!(first_name: 'Chris', last_name: 'Smith', phone: pat[:phone])
      quick_start(buyer: pat, buyer_match: { mode: 'separate' })
      expect(response).to have_http_status(:created)
      expect(company.deals.sole.contact.first_name).to eq('Pat')
    end
  end

  describe 'using a lead' do
    let(:source) { company.sources.create!(name: 'Facebook') }

    it "converts it, keeps its salesperson and source on the deal, and tells them once" do
      follower = make_user('Fran', 'Follows')
      lead = lead!(source_id: source.id, notes: 'Wants a porch')
      lead.add_followers!([follower.id])
      Note.create!(entity_type: 'lead', entity_id: lead.id.to_s, content: 'Called Tuesday')
      Notification.where(recipient: maria).delete_all

      quick_start(buyer: pat.merge(street: '12 Oak Ln', city: 'Pueblo', state: 'CO', zip: '81001'), buyer_match: use('lead', lead))

      expect(response).to have_http_status(:created)
      expect(response.parsed_body).to include('convertedLead' => true, 'dealOwnerName' => 'Maria Lopez')
      deal = company.deals.sole
      expect(deal).to have_attributes(owner_id: maria.id, primary_salesperson_id: maria.id, source_id: source.id)
      expect(deal.follower_ids_list).to contain_exactly(rep.id, follower.id)
      expect(lead.reload).to have_attributes(is_converted: true, converted_account_id: deal.account_id)
      expect(deal.account.account_type).to eq('customer')
      expect(deal.contact).to have_attributes(first_name: 'Pat', street: '12 Oak Ln', account_id: deal.account_id)
      expect(Note.where(entity_type: 'account', entity_id: deal.account_id.to_s).pluck(:content)).to include('Called Tuesday')
      notices = Notification.where(recipient: maria)
      expect(notices.pluck(:message)).to eq(['Sam Desk started a deal with your lead Pat Smith. The deal is yours.'])
    end

    it 'joins the contact who is the same person instead of making a second' do
      lead = lead!
      contact = company.contacts.create!(**pat)
      quick_start(buyer: pat, buyer_match: use('contact', contact))
      expect(response).to have_http_status(:created)
      expect(company.contacts.count).to eq(1)
      expect(lead.reload.is_converted).to be(true)
      expect(company.deals.sole.contact_id).to eq(contact.id)
    end

    it 'gives the deal to the rep when the lead has no working salesperson' do
      maria.update!(status: 'inactive')
      quick_start(buyer: pat, buyer_match: use('lead', lead!))
      expect(company.deals.sole.owner_id).to eq(rep.id)
    end

    it 'leaves the lead alone when the deal cannot be saved' do
      lead = lead!
      quick_start(buyer: pat, buyer_match: use('lead', lead), deal: { vehicle_id: 0 })
      expect(response).to have_http_status(:unprocessable_entity)
      expect(lead.reload.is_converted).to be_falsey
      expect(company.contacts.count + company.accounts.count + company.deals.count).to eq(0)
    end

    it 'brings a co-buyer who is a lead onto the buyer’s account' do
      lead = lead!(first_name: 'Lee', email: 'lee@example.com', phone: '555-213-9999')
      quick_start(buyer: pat, co_buyer: { first_name: 'Lee', last_name: 'Smith' }, co_buyer_match: use('lead', lead))
      expect(response).to have_http_status(:created)
      deal = company.deals.sole
      expect(deal.co_applicant_contact).to have_attributes(first_name: 'Lee', email: 'lee@example.com', account_id: deal.account_id, is_primary: false)
      expect(deal).to have_attributes(owner_id: rep.id)
      expect(deal.account).to have_attributes(email: 'pat@example.com')
      expect(lead.reload.is_converted).to be(true)
      expect(company.accounts.count).to eq(1)
    end
  end

  describe 'using a customer' do
    it 'makes their account when they have none, and keeps what the rep corrected' do
      contact = company.contacts.create!(**pat, street: 'Old St', owner: maria)
      quick_start(buyer: pat.merge(first_name: 'Patricia', street: 'New St'), buyer_match: use('contact', contact))
      expect(response).to have_http_status(:created)
      expect(contact.reload).to have_attributes(first_name: 'Patricia', street: 'New St')
      expect(contact.account).to be_present
      expect(company.deals.sole.owner_id).to eq(rep.id)
      expect(Notification.where(recipient: maria).pluck(:message)).to include('Sam Desk started a deal with your customer Patricia Smith.')
    end

    it 'uses an account that has no contact yet' do
      account = company.accounts.create!(name: 'Pat Smith', email: pat[:email], status: 'active')
      expect(people(email: pat[:email]).map { |p| p.values_at('type', 'id') }).to eq([['account', account.id]])
      quick_start(buyer: pat, buyer_match: use('account', account))
      expect(company.accounts.count).to eq(1)
      expect(company.deals.sole.contact.account_id).to eq(account.id)
    end

    it 'lets a rep who cannot open them carry on, changing nothing on file' do
      here = company.locations.create!(name: 'Here', timezone: 'America/Denver')
      there = company.locations.create!(name: 'There', timezone: 'America/Denver')
      contact = company.contacts.create!(**pat, street: '9 Secret Rd', location: there, owner: maria)
      only_location(here)

      quick_start(buyer: { first_name: 'P', last_name: 'S' }, buyer_match: use('contact', contact))
      expect(response).to have_http_status(:unprocessable_entity)

      quick_start(buyer: pat.merge(first_name: 'P', street: 'Typed St'), buyer_match: use('contact', contact))
      expect(response).to have_http_status(:created)
      expect(contact.reload).to have_attributes(first_name: 'Pat', street: '9 Secret Rd')
    end

    it "refuses another company's person" do
      theirs = other_company.contacts.create!(**pat)
      quick_start(buyer: pat, buyer_match: use('contact', theirs))
      expect(response).to have_http_status(:unprocessable_entity)
      expect(company.deals.count).to eq(0)
    end
  end
end
