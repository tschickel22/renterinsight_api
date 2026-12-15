require 'rails_helper'

# The canvas condition builder saves fields without "entity." and uses
# is_empty / is_not_empty / is_true / is_false, with values typed as text.
# A branch built there used to take the False path every time.
RSpec.describe WorkflowEngine::ConditionEvaluator, 'conditions built on the canvas' do
  let(:company) { Company.create!(name: "Co-#{SecureRandom.hex(4)}", industry: 'manufactured_housing') }
  let(:contact) { company.contacts.create!(first_name: 'Ashley', last_name: 'Cox', email: 'ashley@buyer.com') }
  let(:deal) do
    company.deals.create!(contact: contact, name: 'Cox, Ashley', stage: 'prospecting', value: 85_000,
                          expected_close_date: Date.new(2026, 12, 20))
  end
  let(:branch_ctx) { { 'entity' => deal, 'entity_hash' => {}, 'variables' => {}, 'trigger' => {} } }

  def leaf(field, operator, value = nil)
    { 'logic' => 'and', 'conditions' => [{ 'field' => field, 'operator' => operator, 'value' => value }] }
  end

  def check(field, operator, value = nil, ctx: branch_ctx)
    described_class.evaluate(leaf(field, operator, value), ctx)
  end

  it 'reads an unprefixed field from the record in a branch' do
    expect(check('stage', 'equals', 'prospecting')).to be true
    expect(check('entity.stage', 'equals', 'prospecting')).to be true
    expect(check('stage', 'equals', 'closed_won')).to be false
  end

  it 'compares numbers typed as text with the number on the record' do
    expect(check('value', 'equals', '85000')).to be true
    expect(check('value', 'not_equals', '85000')).to be false
    expect(check('value', 'greater_than', '50000')).to be true
    expect(check('value', 'less_than', '50000')).to be false
    expect(check('value', 'greater_than_or_equal', '85000')).to be true
  end

  it 'compares dates typed as text' do
    expect(check('expected_close_date', 'equals', '2026-12-20')).to be true
    expect(check('expected_close_date', 'greater_than', '2026-12-01')).to be true
    expect(check('expected_close_date', 'less_than', '2026-12-01')).to be false
  end

  it 'accepts the canvas spellings of the empty operators' do
    expect(check('notes', 'is_empty')).to be true
    expect(check('notes', 'is_not_empty')).to be false
    expect(check('stage', 'is_not_empty')).to be true
  end

  it 'reads is true and is false' do
    expect(check('flag', 'is_true', nil, ctx: { 'flag' => true })).to be true
    expect(check('flag', 'is_true', nil, ctx: { 'flag' => 't' })).to be true
    expect(check('flag', 'is_false', nil, ctx: { 'flag' => false })).to be true
    expect(check('flag', 'is_false', nil, ctx: { 'flag' => nil })).to be true
  end

  it 'treats a missing value as no match for comparisons' do
    expect(check('score', 'greater_than', '10', ctx: { 'score' => nil })).to be false
  end

  it 'still reads rule-level conditions straight off the record' do
    expect(described_class.evaluate(leaf('stage', 'equals', 'prospecting'), deal)).to be true
  end
end

RSpec.describe WorkflowEngine, 'deal amount merge tag' do
  it 'fills {{entity.amount}} from the deal value' do
    company = Company.create!(name: "Co-#{SecureRandom.hex(4)}", industry: 'manufactured_housing')
    contact = company.contacts.create!(first_name: 'Ashley', last_name: 'Cox', email: 'ashley@buyer.com')
    deal = company.deals.create!(contact: contact, name: 'Cox', stage: 'prospecting', value: 124_500)
    expect(WorkflowEngine.variables_for(deal)['entity']['amount']).to eq('$124,500')
  end
end
