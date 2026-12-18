# frozen_string_literal: true

require 'rails_helper'

# Best Buy Homes (2026-12-18): phone and address typed on the location, the
# company record blank. Quinn said it had neither, and its settings page showed
# "Your company" as not done.
RSpec.describe Concierge::Knowledge do
  let(:company) { Company.create!(name: "Best #{SecureRandom.hex(3)} Homes", industry: 'manufactured_housing') }

  def lot(name, street, phone, **extra)
    company.locations.create!(name: name, address_line1: street, city: 'Paulden', state: 'AZ', phone: phone, **extra)
  end

  def contact(**args)
    described_class.new(website: nil, company: company, **args).contact
  end

  it 'uses the only location with an address when the company record is blank' do
    company.locations.create!(name: 'Corporate Office')
    lot('Paulden', '150 Sweet Valley Rd', '9286366869')
    expect(contact).to include(phone: '9286366869', address: '150 Sweet Valley Rd, Paulden, AZ')
  end

  it 'keeps what the company record says' do
    lot('Paulden', '150 Sweet Valley Rd', '9286366869')
    company.update!(phone: '9285550100', address_line1: '1 Main St', city: 'Prescott', state: 'AZ')
    expect(contact).to include(phone: '9285550100', address: '1 Main St, Prescott, AZ')
  end

  it 'with several lots, answers for the conversation\'s lot and never guesses' do
    lot('North', '1 North Rd', '9285550101')
    south = lot('South', '2 South Rd', '9285550102')
    expect(contact).to include(phone: nil, address: nil)
    expect(contact(location: south)).to include(phone: '9285550102', address: '2 South Rd, Paulden, AZ')
  end

  it 'ignores a closed lot, another company\'s lot, and a shared demo\'s lot' do
    lot('Closed', '9 Old Rd', '9285550109', active: false)
    other = Company.create!(name: "Other #{SecureRandom.hex(3)}", industry: 'manufactured_housing')
    theirs = other.locations.create!(name: 'Theirs', address_line1: '5 Their Rd', city: 'Mesa', state: 'AZ', phone: '9285550105')
    expect(contact(location: theirs)).to include(phone: nil, address: nil)

    lot('Paulden', '150 Sweet Valley Rd', '9286366869')
    expect(contact(dealer_name: 'A Prospect')).to include(phone: nil, address: nil)
  end
end
