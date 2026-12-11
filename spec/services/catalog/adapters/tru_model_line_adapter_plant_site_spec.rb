# frozen_string_literal: true

require 'rails_helper'

# Clayton plant sites (claytonbuilt<town>.com) share the TRU theme family.
# Lewistown, 2026-12-11: names carried "- Clayton Lewistown", "ONYX 48" read as
# 482 bedrooms, the plant-prefixed SKU gave no dimensions, and Independence
# got no features.
RSpec.describe Catalog::Adapters::TruModelLineAdapter do
  def adapter_for(line)
    source = CatalogSource.new(name: 't', adapter_type: 'tru_model_line', config: {},
                               base_url: "https://claytonbuiltlewistown.com/model-lines/#{line}/")
    described_class.new(source)
  end

  def model_page(name, specs)
    <<~HTML
      <html><head><meta property="og:title" content="X :: #{name.upcase} - Clayton Lewistown"></head>
      <body><h1 class="h2 model-name m-0">#{name}</h1>
      <h4 class="model-specs mb-0 mt-10">#{specs}</h4></body></html>
    HTML
  end

  it 'reads a GEM model: plain name, real bedrooms, size from the specs line' do
    a = adapter_for('gem')
    allow(a).to receive(:http_get).and_return(model_page('Onyx 48', '2 beds / 1 baths / 640 sq.ft. / 14x48'))
    home = a.parse(a.fetch('56gem14482ah'))

    expect(home.model_name).to eq('Onyx 48')
    expect(home.bedrooms).to eq(2)
    expect(home.square_feet).to eq(640)
    expect(home.dimensions).to eq('14x48')
    expect(home.property_type).to eq(['Single Wide'])
    expect(home.series).to eq('Gem')
  end

  it 'gives an Independence model the brochure features and series' do
    a = adapter_for('independence')
    allow(a).to receive(:http_get).and_return(model_page('Harrison', '3 beds / 2 baths / 958 sq.ft. / 16x64'))
    home = a.parse(a.fetch('56ind16643ah'))

    expect(home.series).to eq('Independence Series')
    expect(home.features['Kitchen']).to include('Samsung Stainless Stl Appliances')
  end

  it 'takes the name from og:title without the plant suffix when there is no h1' do
    a = adapter_for('gem')
    allow(a).to receive(:http_get).and_return('<html><head><meta property="og:title" content="56GEM14663AH :: TOPAZ - Clayton Lewistown"></head><body></body></html>')
    expect(a.parse(a.fetch('56gem14663ah')).model_name).to eq('TOPAZ')
  end
end
