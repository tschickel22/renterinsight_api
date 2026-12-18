# frozen_string_literal: true

require 'rails_helper'

# The Products tab on a deal is a label: Home, or Vehicle for an RV dealer.
RSpec.describe 'The deal products tab label' do
  { 'manufactured_housing' => 'Home', 'installer' => 'Home', 'rv' => 'Vehicle', 'saas' => 'Products' }.each do |industry, word|
    it "reads #{word} for #{industry}" do
      expect(Company.new(industry: industry).label_defaults['deal_products_tab']).to eq(word)
    end
  end

  it 'takes the company’s own word' do
    company = Company.create!(name: "Co-#{SecureRandom.hex(4)}", industry: 'rv')
    company.save_label_overrides('deal_products_tab' => 'Coach')
    expect(company.resolved_labels['deal_products_tab']).to eq('Coach')
  end
end
