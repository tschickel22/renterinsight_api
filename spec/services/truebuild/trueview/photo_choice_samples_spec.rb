# frozen_string_literal: true

require 'rails_helper'

# Northern Mobile Homes, 2026-12-15: six Skyline Leola models (Greenwood,
# Huron, ...) and Clayton Gem's Onyx 60 had no kitchen or bath photo, so
# buyers could not design them. Tom: show a real kitchen or bath of a sister
# home from the same factory, labelled a sample, rather than nothing or a
# generic room.
RSpec.describe Truebuild::Trueview::PhotoChoice do
  let(:mfr) { Manufacturer.create!(name: "Skyline #{SecureRandom.hex(3)}", industry_type: 'manufactured_home') }
  let(:leola) { mfr.factories.create!(name: 'Leola', code: "LEO#{SecureRandom.hex(2)}") }
  let(:other) { mfr.factories.create!(name: 'Other', code: "OTH#{SecureRandom.hex(2)}") }
  let(:book) { CatalogPriceBook.create!(manufacturer: mfr, factory: leola, name: 'Leola 2026', status: 'published') }

  def model(name, number, width:, length: 56, series: 'Sky', factory: leola, rooms: {})
    plan = CatalogPlan.create!(manufacturer: mfr, factory: factory, series: series, name: name, slug: "#{name}-#{number}".parameterize)
    photos = rooms.map { |room, url| { 'url' => url, 'room' => room } }
    CatalogPlanVariant.create!(catalog_plan: plan, manufacturer: mfr, series: series, model_number: number, width_ft: width,
                               length_ft: length, media: { 'photos' => photos }).tap do |v|
      CatalogVariantPrice.create!(price_book: book, variant: v, net_base_price: 90_000)
    end
  end

  before { Rails.cache.clear }

  let!(:symphony) { model('Symphony', '1448H21A7W', width: 14, rooms: { 'kitchen' => 'https://x/sym-kit.jpg', 'bath' => 'https://x/sym-bath.jpg' }) }
  let!(:abundance) { model('Abundance', '2860H32A8F', width: 28, rooms: { 'kitchen' => 'https://x/abu-kit.jpg', 'bath' => 'https://x/abu-bath.jpg' }) }

  it 'lends a multi-section home with no photos the kitchen and bath of the nearest multi-section sister' do
    huron = model('Huron', '2868H42P01', width: 28, length: 68)
    samples = described_class.samples(huron)
    expect(samples['kitchen']).to include(url: 'https://x/abu-kit.jpg', name: 'Abundance', variant_id: abundance.id)
    expect(samples['bath'][:url]).to eq('https://x/abu-bath.jpg')
    expect(described_class.photos(huron).first(2)).to eq([%w[kitchen https://x/abu-kit.jpg], %w[bath https://x/abu-bath.jpg]])
  end

  it 'lends a single-wide the single-wide sister, and never a sister exterior' do
    Setting.set('platform', nil, described_class::SAMPLE_EXTERIOR_FACTORIES_SETTING, [leola.id])
    greenwood = model('Greenwood', '1456H22P01', width: 14)
    samples = described_class.samples(greenwood)
    expect(samples.slice('kitchen', 'bath').transform_values { |s| s[:name] }).to eq('kitchen' => 'Symphony', 'bath' => 'Symphony')
    expect(samples['exterior']).to eq(url: "#{described_class::SAMPLE_EXTERIORS['single']}?factory=#{leola.id}", generic: true)
  end

  # The roof must show so shingle colors change the picture (Tom, 2026-12-15).
  it 'gives a model with no exterior photo the sample house for its width, one copy per factory' do
    Setting.set('platform', nil, described_class::SAMPLE_EXTERIOR_FACTORIES_SETTING, [leola.id, other.id])
    huron = model('Huron', '2868H42P01', width: 28, length: 68)
    lone = model('Lone', '2856H32Z09', width: 28, factory: other)
    expect(described_class.samples(huron)['exterior'][:url]).to eq("#{described_class::SAMPLE_EXTERIORS['multi']}?factory=#{leola.id}")
    expect(described_class.samples(lone)['exterior'][:url]).to eq("#{described_class::SAMPLE_EXTERIORS['multi']}?factory=#{other.id}")
    own = model('Own', '2856H32Z10', width: 28, rooms: { 'exterior' => 'https://x/own-ext.jpg' })
    expect(described_class.samples(own)).not_to have_key('exterior')
  end

  it 'prefers the same series over the same width' do
    model('Lakeside', '2856H32X01', width: 28, series: 'Lake', rooms: { 'kitchen' => 'https://x/lake-kit.jpg' })
    lake_single = model('Lake Cabin', '1456H22X02', width: 14, series: 'Lake')
    expect(described_class.samples(lake_single)['kitchen'][:name]).to eq('Lakeside')
    expect(described_class.samples(lake_single)['bath'][:name]).to eq('Symphony')
  end

  it 'borrows only the rooms a model is missing, and nothing from another factory' do
    otis = model('Otis', '1476H32P01', width: 14, rooms: { 'bath' => 'https://x/otis-bath.jpg' })
    expect(described_class.samples(otis).keys).to eq(%w[kitchen])
    expect(described_class.photos(otis).first(2)).to eq([%w[bath https://x/otis-bath.jpg], %w[kitchen https://x/sym-kit.jpg]])

    lone = model('Lone', '1456H22Z01', width: 14, factory: other)
    expect(described_class.samples(lone)).to eq({})
  end

  # Tom, 2026-12-18: like interiors only within the same series, our sample house outside.
  it "Cavco Phoenix: lends rooms only within a series, and the sample house, never a sister's, for an exterior" do
    Setting.set('platform', nil, described_class::SAME_SERIES_FACTORIES_SETTING, [leola.id])
    Setting.set('platform', nil, described_class::SAMPLE_EXTERIOR_FACTORIES_SETTING, [leola.id])
    model('Liberty 28604A', '2860H42L01', width: 28, series: 'Liberty',
          rooms: { 'kitchen' => 'https://x/lib-kit.jpg', 'bath' => 'https://x/lib-bath.jpg', 'exterior' => 'https://x/lib-ext.jpg' })
    samples = described_class.samples(model('Liberty 28704A', '2870H42L02', width: 28, series: 'Liberty'))
    expect(samples['kitchen'][:url]).to eq('https://x/lib-kit.jpg')
    expect(samples['bath'][:url]).to eq('https://x/lib-bath.jpg')
    expect(samples['exterior']).to include(generic: true)
    # No photographed Sierra Value home: outside only.
    expect(described_class.samples(model('Sierra Value 24402A', '2440H22S01', width: 24, series: 'Sierra Value')).keys).to eq(%w[exterior])
  end

  it 'tells the buyer designer which photo is a sample and whose it is' do
    huron = model('Huron', '2868H42P01', width: 28, length: 68)
    buyer = Truebuild::Trueview::Buyer.new(nil, huron)
    expect(buyer.send(:sample_for, 'https://x/abu-kit.jpg')).to eq(model: 'Abundance', number: '2860H32A8F')
    expect(buyer.send(:sample_for, 'https://x/own.jpg')).to be_nil
    Setting.set('platform', nil, described_class::SAMPLE_EXTERIOR_FACTORIES_SETTING, [leola.id])
    buyer = Truebuild::Trueview::Buyer.new(nil, model('Plain', '2856H32P02', width: 28, rooms: { 'kitchen' => 'https://x/p-k.jpg', 'bath' => 'https://x/p-b.jpg' }))
    expect(buyer.send(:sample_for, "#{described_class::SAMPLE_EXTERIORS['multi']}?factory=#{leola.id}")).to eq(generic: true)
  end

  # Tom, 2026-12-16: Independence offers only siding and shutter colors;
  # Carroll's and Penn's own exteriors show them on an Independence home.
  it "Lewistown's Independence: borrows a same-series exterior, width class first, before the sample house" do
    Setting.set('platform', nil, described_class::SAMPLE_EXTERIOR_FACTORIES_SETTING, [leola.id])
    carroll = model('Carroll', '1456H22I01', width: 14, series: 'Independence', rooms: { 'exterior' => 'https://x/carroll-ext.jpg' })
    model('Penn', '2856H32I02', width: 28, series: 'Independence', rooms: { 'exterior' => 'https://x/penn-ext.jpg' })
    model('Ranch', '2856H32R01', width: 28, rooms: { 'exterior' => 'https://x/sky-ext.jpg' })
    jefferson = model('Jefferson', '1466H22I03', width: 14, series: 'Independence', rooms: { 'kitchen' => 'https://x/jef-kit.jpg' })
    franklin = model('Franklin', '2848H32I04', width: 28, series: 'Independence', rooms: { 'bath' => 'https://x/fra-bath.jpg' })
    expect(described_class.samples(jefferson)['exterior']).to include(url: 'https://x/carroll-ext.jpg', name: 'Carroll', variant_id: carroll.id)
    expect(described_class.samples(franklin)['exterior']).to include(url: 'https://x/penn-ext.jpg', name: 'Penn')
    # No same-series exterior: the sample house, never the Ranch of the "Sky" series.
    lone = model('Lone', '2856H32Q01', width: 28, series: 'Solo')
    expect(described_class.samples(lone)['exterior']).to include(generic: true)
  end
end
