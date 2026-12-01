require 'rails_helper'

RSpec.describe Lead, '#full_name' do
  let(:lead) { build(:lead, first_name: nil, last_name: nil, company_name: nil, email: nil) }

  it 'uses the first and last name when present' do
    lead.first_name = 'Mathew'
    lead.last_name = 'Bruce'
    expect(lead.full_name).to eq('Mathew Bruce')
  end

  it 'falls back to the company name when the lead has no name' do
    lead.company_name = 'River Bend Homes Helena'
    expect(lead.full_name).to eq('River Bend Homes Helena')
  end

  it 'falls back to the email, then the id, without raising' do
    lead.email = 'info@example.com'
    expect(lead.full_name).to eq('info@example.com')
    lead.email = nil
    lead.id = 42
    expect(lead.full_name).to eq('Lead #42')
  end
end
