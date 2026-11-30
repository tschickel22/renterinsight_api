# frozen_string_literal: true

require 'rails_helper'

# E119: the county picker offers every county in the state (US Census list).
RSpec.describe UsCounties do
  it 'lists every county in a state, A to Z, without the word County' do
    fl = described_class.for('fl')
    expect(fl.size).to eq(67)
    expect(fl).to eq(fl.sort_by(&:downcase))
    expect(fl).to include('Pasco', 'DeSoto', 'Miami-Dade')
    expect(described_class.for('LA')).to include('Orleans Parish')
    expect(described_class.all.keys.size).to eq(51) # the states and DC
  end

  it 'matches a county typed with or without County' do
    expect(described_class.include?('FL', 'pasco county')).to be(true)
    expect(described_class.include?('FL', 'Pascoe')).to be(false)
  end

  it 'answers the settings editor', type: :request do
    company = Company.create!(name: "Co-#{SecureRandom.hex(4)}", industry: 'manufactured_housing')
    user = User.create!(email: "u-#{SecureRandom.hex(4)}@example.com", first_name: 'T', last_name: 'S', password: 'Pass1234!',
                        company_id: company.id, role: 'company_admin')
    get '/api/v1/accounting_settings/counties', params: { state: 'FL' },
                                                headers: { 'Authorization' => "Bearer #{JsonWebToken.encode(user_id: user.id, company_id: company.id)}" }
    expect(JSON.parse(response.body)['counties'].size).to eq(67)
  end

  it "lists the dealer's add-ons, fees, packages and options for No tax", type: :request do
    company = Company.create!(name: "Co-#{SecureRandom.hex(4)}", industry: 'manufactured_housing')
    user = User.create!(email: "u-#{SecureRandom.hex(4)}@example.com", first_name: 'T', last_name: 'S', password: 'Pass1234!',
                        company_id: company.id, role: 'company_admin')
    company.fee_templates.create!(name: 'Septic system', fee_type: 'other', default_amount: 4000)
    company.fee_templates.create!(name: 'Old fee', fee_type: 'other', default_amount: 1, active: false)
    get '/api/v1/accounting_settings/line_names',
        headers: { 'Authorization' => "Bearer #{JsonWebToken.encode(user_id: user.id, company_id: company.id)}" }
    names = JSON.parse(response.body)['items'].map { |i| i['name'] }
    expect(names).to include('Septic system')
    expect(names).not_to include('Old fee')
  end
end
