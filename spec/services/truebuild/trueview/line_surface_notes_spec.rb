# frozen_string_literal: true

require 'rails_helper'

# Clayton's Epic kitchens (2026-12-17): the "Kitchen Accent Wall" a buyer
# picks (Cottage Stone, Charwood) is the wallboard panel behind the range.
# TrueView's own words for an accent wall say one painted wall, never stone
# or a backsplash, so all five Epic kitchens drawn that night were outlined
# on the plain walls (masks 4925, 4931, 4940, 4952, 4958). A line now says
# what a surface is in its own photos, and TrueView outlines and checks that
# plant's photos by those words.
RSpec.describe 'TrueView: a line describes its own surfaces' do
  let(:surfaces) { Truebuild::Trueview::Surfaces }
  let(:panel) { 'the decorative wallboard on the kitchen wall behind the range and hood' }
  let(:epic_photo) { 'https://media.ffycdn.net/us/clayton-homes/CEDQ3H34apZoGbLPkAdw.jpg' }
  let(:spec) do
    { manufacturer: { name: "Clayton Homes #{SecureRandom.hex(2)}", code: "CH#{SecureRandom.hex(2)}" },
      factory: { name: 'Lewistown', code: 'LEWIS', city: 'Lewistown', state: 'PA' },
      book: { name: 'Clayton Lewistown decor' },
      surface_notes: { 'accent wall' => panel },
      groups: [],
      models: [{ number: '56CEE28764BH', name: 'Snowcap', series: 'Epic Experience', width_ft: 28, length_ft: 76, beds: 4, baths: 2 }] }
  end

  def show_photo(number, url)
    variant = CatalogPlanVariant.find_by(model_number: number)
    variant.update_columns(media: { 'photos' => [{ 'url' => url, 'room' => 'kitchen' }] })
  end

  it "Clayton's Epic Snowcap kitchen: the accent wall is outlined and checked as the wallboard behind the range" do
    Catalog::UnpricedLine.load!(spec)
    show_photo('56CEE28764BH', epic_photo)

    expect(surfaces.description('accent wall', epic_photo)).to eq(panel)
    expect(surfaces.describe('Kitchen Accent Wall', epic_photo)).to eq(panel)
    expect(Truebuild::Trueview::LayerCheck.scope('Kitchen Accent Wall', 'Charwood', photo_url: epic_photo)).to include(panel)
    # Only the surface the line names: its cabinets keep our words.
    expect(surfaces.description('cabinets', epic_photo)).to start_with('the cabinet doors')
  end

  it "keeps TrueView's own words for another plant's photos and for a photo no model shows" do
    Catalog::UnpricedLine.load!(spec)
    show_photo('56CEE28764BH', epic_photo)
    own = surfaces::CATEGORIES.find { |k, _, _| k == 'accent wall' }.last

    expect(surfaces.description('accent wall', 'https://example.com/other-kitchen.jpg')).to eq(own)
    expect(surfaces.description('accent wall')).to eq(own)
    expect(Truebuild::Trueview::LayerCheck.scope('Kitchen Accent Wall', 'Charwood')).not_to include(panel)
  end

  it 'does not carry an outline made by our words over to a photo its line describes' do
    Catalog::UnpricedLine.load!(spec)
    show_photo('56CEE28764BH', epic_photo)

    expect(surfaces.digest('accent wall', surfaces.description('accent wall', epic_photo))).not_to eq(surfaces.digest('accent wall'))
  end

  it 'stores the notes on the book, drops them when the spec does, and refuses a surface TrueView does not know' do
    book = Catalog::UnpricedLine.load!(spec)[:book]
    expect(book.reload.metadata['surface_notes']).to eq('accent wall' => panel)

    Catalog::UnpricedLine.load!(spec.except(:surface_notes))
    expect(book.reload.metadata).not_to have_key('surface_notes')

    expect { Catalog::UnpricedLine.load!(spec.merge(surface_notes: { 'feature wall' => 'x' })) }
      .to raise_error(ArgumentError, /feature wall/)
  end

  it 'the Clayton Lewistown spec as checked in describes its kitchen accent wall' do
    notes = JSON.parse(File.read(Rails.root.join('db/catalog_specs/clayton_lewistown_line.json')))['surface_notes']
    expect(notes.keys).to eq(['accent wall'])
    expect(notes['accent wall']).to include('behind the range').and include('Not plain painted walls')
  end
end
