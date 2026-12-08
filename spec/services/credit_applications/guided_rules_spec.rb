# frozen_string_literal: true

require 'rails_helper'

# Tom, 2026-12-07: "if there is a no, the fill form doesn't show the
# corresponding questions", and the dependent ages box says how to fill it.
RSpec.describe CreditApplications::GuidedRules do
  let(:company) { Company.create!(name: "Rules-#{SecureRandom.hex(3)}") }
  let(:box) do
    lambda do |key, signer = 0, type = 'text_input'|
      { 'id' => key, 'fieldKey' => "credit_app.#{key}", 'fieldType' => type, 'isSignerField' => true, 'signerIndex' => signer }
    end
  end
  let(:template) do
    AgreementTemplate.create!(
      company: company, name: 'Credit Application', template_type: 'upload', status: 'active',
      document_url: 'private://b/t.pdf',
      merge_field_placements: [
        box.call('a_dependents'), box.call('a_dependent_ages'), box.call('a_emp2_name'),
        box.call('a_bonus_how_often'), box.call('b_emp2_name', 1), box.call('b_dependent_ages', 1),
        { 'id' => 'sig', 'fieldKey' => 'signer.signature', 'fieldType' => 'signature' }
      ]
    )
  end

  def placement(key) = template.reload.merge_field_placements.find { |p| p['fieldKey'] == "credit_app.#{key}" }

  it 'adds the ages help, and shows the ages only when there are dependents' do
    described_class.apply!(template)

    expect(placement('a_dependent_ages')).to include(
      'helpText' => a_string_including('separated by commas'),
      'showWhen' => { 'numberAbove0' => 'credit_app.a_dependents' }
    )
  end

  it 'asks first, and hides behind a No, with the co-applicant asked separately' do
    described_class.apply!(template)

    expect(placement('a_emp2_name')['askFirst']).to eq('id' => 'a_second_job', 'question' => 'Do you have a second job?')
    expect(placement('b_emp2_name')['askFirst']['id']).to eq('b_second_job')
    expect(placement('b_dependent_ages')['showWhen']).to eq('numberAbove0' => 'credit_app.b_dependents')
    expect(placement('a_bonus_how_often')['showWhen']).to eq('checked' => ['credit_app.a_bonus_yes'])
  end

  it 'leaves boxes it has no rule for alone, and gives the same result twice' do
    described_class.apply!(template)
    first = template.reload.merge_field_placements

    expect(described_class.apply!(template)).to eq(changed: 0)
    expect(template.reload.merge_field_placements).to eq(first)
    expect(first.find { |p| p['id'] == 'sig' }.keys).not_to include('helpText', 'showWhen', 'askFirst')
  end

  it 'names only questions that exist on the 21st layout' do
    rules = described_class.rules
    named = rules['help'].keys + rules['showWhen'].keys + rules['askFirst'].flat_map { |g| g['keys'] }
    expect(named).to all(match(/\A(a_|land_|loan_|site_|down_|hoa_|coop|park_|gov_)/))
  end
end
