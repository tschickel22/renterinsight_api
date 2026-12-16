# frozen_string_literal: true

require 'rails_helper'

# The 2026 Form 500 has a Dealer License # box. Licenses are issued per state,
# so Company Settings (States of Operation) keeps one per state and each state's
# form prints its own.
RSpec.describe 'Dealer license numbers', type: :request do
  let(:company) { create(:company, state: 'MS') }
  let(:user) do
    User.create!(email: "admin-#{SecureRandom.hex(4)}@example.com", password: 'Pass1234!',
                 company_id: company.id, role: 'company_admin', first_name: 'A', last_name: 'B')
  end
  let(:headers) { { 'Authorization' => "Bearer #{JsonWebToken.encode(user_id: user.id, company_id: company.id)}" } }

  def template_for(state)
    AgreementTemplate.create!(company_id: company.id, name: "Form 500 #{state}", form_number: "T500_#{state}_#{SecureRandom.hex(2)}",
                              state_code: state, status: 'active', template_type: 'upload', form_type: 'purchase_agreement',
                              is_platform_template: true)
  end

  def license_on_form(template_id: nil)
    get '/api/v1/agreement_merge_fields', params: { template_id: template_id }.compact, headers: headers
    expect(response).to have_http_status(:ok)
    response.parsed_body['merge_fields'].values.flat_map { |g| g['fields'] }.find { |f| f['key'] == 'company.license_number' }['value']
  end

  it 'saves one number per state from States of Operation and reads them back' do
    patch '/api/v1/company_settings/form_states', headers: headers, as: :json,
          params: { allowed_form_states: %w[MS ME], dealer_license_numbers: { 'ms' => ' MS-123 ', 'ME' => 'ME-9', 'NH' => '', 'bad' => 'x' } }
    expect(response).to have_http_status(:ok)
    expect(response.parsed_body['dealer_license_numbers']).to eq('MS' => 'MS-123', 'ME' => 'ME-9')

    get '/api/v1/company_settings/form_states', headers: headers
    expect(response.parsed_body['dealer_license_numbers']).to eq('MS' => 'MS-123', 'ME' => 'ME-9')
  end

  it 'leaves the numbers alone when a save does not send them' do
    Agreements::DealerLicense.save(company, { 'MS' => 'MS-123' })
    patch '/api/v1/company_settings/form_states', headers: headers, as: :json, params: { allowed_form_states: %w[MS] }
    expect(Agreements::DealerLicense.numbers(company)).to eq('MS' => 'MS-123')
  end

  it "prints the license for the form's own state" do
    Agreements::DealerLicense.save(company, { 'MS' => 'MS-123', 'ME' => 'ME-9' })
    expect(license_on_form(template_id: template_for('ME').id)).to eq('ME-9')
    expect(license_on_form(template_id: template_for('MS').id)).to eq('MS-123')
  end

  it "never prints another state's license on a state form" do
    Agreements::DealerLicense.save(company, { 'MS' => 'MS-123' })
    expect(license_on_form(template_id: template_for('NH').id)).to be_nil
  end

  it "uses the company's state when the form has none" do
    Agreements::DealerLicense.save(company, { 'MS' => 'MS-123', 'ME' => 'ME-9' })
    expect(license_on_form).to eq('MS-123')
  end
end
