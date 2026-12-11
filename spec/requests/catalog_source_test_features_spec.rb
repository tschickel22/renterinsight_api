# frozen_string_literal: true

require 'rails_helper'

# Clayton Buckeye AZ, 2026-12-11: the feed test showed no features figure at
# all, so "is it pulling features?" could not be answered from the screen.
RSpec.describe 'Catalog source Test shows features', type: :request do
  let(:company) { Company.create!(name: "DealerTide #{SecureRandom.hex(3)}") }
  let(:admin) do
    User.create!(email: "pa-#{SecureRandom.hex(4)}@example.com", first_name: 'P', last_name: 'A', password: 'Pass1234!',
                 company_id: company.id, role: 'platform_admin', status: 'active')
  end
  let(:source) { create(:catalog_source, adapter_type: 'clayton_retail_home_center', config: { 'untracked_fields' => %w[series description] }) }

  def home(features)
    Catalog::NormalizedHome.new(source_key: SecureRandom.hex(3), model_name: 'The Elm', model_id: '97TRT14562EH', bedrooms: 2,
                                bathrooms: 1, square_feet: 737, images: ['https://api.claytonhomes.com/a.jpg'], features: features)
  end

  it 'reports the share of sampled homes with features, without counting it toward the threshold' do
    adapter = double(discover: %w[a b], sample: [home({ 'Home features' => ['Kitchen island'] }), home({})])
    allow_any_instance_of(CatalogSource).to receive(:adapter).and_return(adapter)

    post "/api/admin/catalog_sources/#{source.id}/test",
         headers: { 'Authorization' => "Bearer #{JsonWebToken.encode(user_id: admin.id, company_id: company.id)}" }

    expect(response).to have_http_status(:ok)
    body = JSON.parse(response.body)
    expect(body['field_extraction_rates']['features']).to eq(0.5)
  end
end
