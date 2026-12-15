require 'rails_helper'

RSpec.describe WorkflowRule, 'halt on reply' do
  let(:company) { Company.create!(name: "Co-#{SecureRandom.hex(4)}", industry: 'manufactured_housing') }

  def rule_with(value)
    WorkflowRule.create!(company: company, name: 'R', entity_type: 'Lead', status: 'draft',
                         trigger: { 'event_type' => 'lead.created' }, halt_on_reply: value)
  end

  it 'stores the true from a JSON boolean as "true", not "t"' do
    expect(rule_with(true).reload.halt_on_reply).to eq('true')
    expect(rule_with(false).reload.halt_on_reply).to eq('false')
    expect(rule_with('branch').reload.halt_on_reply).to eq('branch')
  end

  it 'reads a "t" saved before the fix as Yes' do
    rule = rule_with('false')
    rule.update_column(:halt_on_reply, 't')
    expect(rule.reload.halt_mode).to eq('true')
  end
end
