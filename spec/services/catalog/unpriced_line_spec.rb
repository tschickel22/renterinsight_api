# frozen_string_literal: true

require 'rails_helper'

RSpec.describe Catalog::UnpricedLine do
  let(:spec) do
    { manufacturer: { name: "Timber Creek Housing #{SecureRandom.hex(2)}", code: "TC#{SecureRandom.hex(2)}" },
      factory: { name: 'Bear Creek', code: 'BEAR', city: 'Bear Creek', state: 'AL' },
      book: { name: 'Timber Creek 2026 finishes (no prices)' },
      groups: [{ key: 'exterior', name: 'Exterior', position: 1,
                 sets: [{ name: 'Siding', options: [{ name: 'Graystone', standard: true, swatch: { image_url: 'https://b/graystone.jpg', hex: '#8a8a86', page: 2 } },
                                                    { name: 'Midnight', standard: false }] }] }],
      models: [{ number: 'CS-3240', name: 'The Cedar Creek', series: 'Creekside', width_ft: 32, length_ft: 76, beds: 4, baths: 2 }] }
  end

  it 'stores a decor sample cropped in the session and sent inline' do
    s3 = instance_double(S3UploadService, bucket_name: 'assets', region: 'us-west-2', s3_client: double(put_object: true))
    allow(S3UploadService).to receive(:new).and_return(s3)
    spec[:groups][0][:sets][0][:options][0][:swatch][:image_url] = "data:image/jpeg;base64,#{Base64.strict_encode64('jpegbytes')}"
    result = described_class.load!(spec)
    url = CatalogSwatch.find_by(manufacturer: result[:manufacturer], name: 'Graystone').image_url
    expect(url).to start_with("https://assets.s3.us-west-2.amazonaws.com/truebuild/swatches/#{result[:manufacturer].id}/")
  end

  it "keeps a model's tie to the manufacturer's own record, so the photo linker matches it exactly (Skyline Leola)" do
    spec[:models][0][:external_ids] = { champion_model_id: '82009f57-b55a', champion_slug: 'lake-manor-echo' }
    described_class.load!(spec)
    described_class.load!(spec)
    expect(CatalogPlanVariant.find_by(model_number: 'CS-3240').external_ids)
      .to include('champion_model_id' => '82009f57-b55a', 'champion_slug' => 'lake-manor-echo', 'unpriced' => true)
  end

  it 'loads the Skyline Leola spec as checked in' do
    s3 = instance_double(S3UploadService, bucket_name: 'assets', region: 'us-west-2', s3_client: double(put_object: true))
    allow(S3UploadService).to receive(:new).and_return(s3)
    result = described_class.load!(JSON.parse(File.read(Rails.root.join('db/catalog_specs/skyline_leola_line.json'))))
    expect(result).to include(models: 18, options: 54, swatches: 54)
    expect(result[:factory]).to have_attributes(name: 'Leola, Skyline Homes', city: 'Leola', brand: 'Skyline Homes')
    echo = CatalogPlanVariant.find_by(model_number: '1440H11P01')
    expect(echo).to have_attributes(width_ft: 14, length_ft: 40, beds: 1)
    expect(echo.external_ids['champion_model_id']).to be_present
  end

  it 'loads the Clayton Lewistown spec as checked in, with SKUs the dealer feed matches' do
    s3 = instance_double(S3UploadService, bucket_name: 'assets', region: 'us-west-2', s3_client: double(put_object: true))
    allow(S3UploadService).to receive(:new).and_return(s3)
    result = described_class.load!(JSON.parse(File.read(Rails.root.join('db/catalog_specs/clayton_lewistown_line.json'))))
    expect(result).to include(models: 60, options: 79)
    expect(result[:factory]).to have_attributes(name: 'Lewistown', code: 'LEWISTOWN', state: 'PA')
    tigers_eye = CatalogPlanVariant.find_by(model_number: '56GEM16703AH')
    expect(tigers_eye).to have_attributes(series: 'Gem Series', width_ft: 16, length_ft: 70, beds: 3)
    expect(tigers_eye.catalog_plan.name).to eq("Tiger's Eye")
    expect(CatalogPlanVariant.find_by(model_number: '56IND28544AH')).to have_attributes(series: 'Independence Series', beds: 4)
  end

  it 'Lewistown Independence: one exterior choice, Flint with white shutters or Clay with black, from the Gem decor' do
    s3 = instance_double(S3UploadService, bucket_name: 'assets', region: 'us-west-2', s3_client: double(put_object: true))
    allow(S3UploadService).to receive(:new).and_return(s3)
    result = described_class.load!(JSON.parse(File.read(Rails.root.join('db/catalog_specs/clayton_lewistown_line.json'))))
    offered = ->(number) { Truebuild::OptionSource.offered(result[:book], CatalogPlanVariant.find_by(model_number: number)) }
    independence = offered.call('56IND28544AH').map { |op| [op.option.metadata['color_set'], op.option.name] }
    expect(independence).to contain_exactly(['Exterior Package', 'Flint siding, white shutters'],
                                            ['Exterior Package', 'Clay siding, black shutters'])
    # Gem keeps its whole book and never sees the packages.
    gem = offered.call('56GEM16703AH').map { |op| op.option.metadata['color_set'] }
    expect(gem.size).to eq(59)
    expect(gem).not_to include('Exterior Package')
  end

  it "Clayton's Epic Journey and Epic Experience: decor only as packages, each one choice made of the finishes it names" do
    s3 = instance_double(S3UploadService, bucket_name: 'assets', region: 'us-west-2', s3_client: double(put_object: true))
    allow(S3UploadService).to receive(:new).and_return(s3)
    result = described_class.load!(JSON.parse(File.read(Rails.root.join('db/catalog_specs/clayton_lewistown_line.json'))))
    offered = ->(number) { Truebuild::OptionSource.offered(result[:book], CatalogPlanVariant.find_by(model_number: number)) }
    hudson = offered.call('56CEJ16763AH')
    expect(hudson.map { |op| [op.option.metadata['color_set'], op.option.name] }).to contain_exactly(
      ['Exterior Package', 'White'], ['Exterior Package', 'Flint'], ['Exterior Package', 'Bayou Blue with White accent'],
      ['Exterior Package', 'Iron with Flint accent'], ['Exterior Package', 'Palm with Mist accent'],
      ['Interior Package', 'Cottage Stone'], ['Interior Package', 'Hearthstone'], ['Interior Package', 'Sugi Ban'], ['Interior Package', 'Oakley II']
    )
    expect(offered.call('56CEE28604AH').size).to eq(9)
    sugi = hudson.find { |op| op.option.name == 'Sugi Ban' }.option
    expect(sugi.metadata['parts']).to include({ 'surface' => 'Kitchen Accent Wall', 'value' => 'Charwood' },
                                              { 'surface' => 'Bath Vanity Cabinets', 'value' => 'Onyx' })
    # A part's swatch is stored under its own surface; Gem's are not replaced.
    factory = result[:factory]
    expect(CatalogSwatch.where(factory: factory, set_name: 'Bath Vanity Cabinets').pluck(:name)).to contain_exactly('Rustic Alder', 'Onyx', 'Evergreen')
    expect(CatalogSwatch.where(factory: factory, set_name: 'Siding', name: 'White').count).to eq(1)
    expect(offered.call('56GEM16703AH').size).to eq(59)
    # The designer draws each part, in its own room.
    choices = Truebuild::Trueview::Buyer.new(nil, CatalogPlanVariant.find_by(model_number: '56CEJ16763AH'))
                                        .finish_choices(Truebuild::BuyerCatalog.finish_groups(CatalogPlanVariant.find_by(model_number: '56CEJ16763AH')))
    expect(choices).to include(hash_including(surface: 'Bath Vanity Cabinets', value: 'Evergreen'),
                               hash_including(surface: 'Gable Board and Batten', value: 'Mist'))
  end

  it "Clayton Buckeye vs Addison: a plan another factory owns under the same series and name stops the load, untouched" do
    described_class.load!(spec)
    other = described_class.load!(spec.merge(factory: { name: 'Elsewhere', code: 'ELSE', city: 'X', state: 'AL' }).except(:groups)) rescue $!
    expect(other).to be_a(ArgumentError).and have_attributes(message: /Creekside The Cedar Creek is factory \d+'s plan/)
    expect(CatalogPlan.find_by(slug: 'the-cedar-creek').factory.code).to eq('BEAR')
  end

  it 'loads the Clayton Buckeye spec as checked in: feed SKUs, Tempo West beside Addison Tempo, no Clayton Retail exclusives, exteriors as body and accent pairs' do
    s3 = instance_double(S3UploadService, bucket_name: 'assets', region: 'us-west-2', s3_client: double(put_object: true))
    allow(S3UploadService).to receive(:new).and_return(s3)
    mfr = Manufacturer.create!(name: 'Clayton Homes', code: 'CLAYTON', industry_type: 'manufactured_home', active: true)
    addison = mfr.factories.create!(name: 'Addison', code: 'ADDISON')
    born = CatalogPlan.create!(manufacturer: mfr, factory: addison, series: 'Tempo', name: 'Born To Run', slug: 'born-to-run')
    result = described_class.load!(JSON.parse(File.read(Rails.root.join('db/catalog_specs/clayton_buckeye_line.json'))))
    expect(result).to include(models: 35, options: 22)
    expect(result[:factory]).to have_attributes(code: 'BUCKEYE', state: 'AZ')
    expect(born.reload.factory).to eq(addison)
    expect(CatalogPlanVariant.where("model_number LIKE '51TMR%' OR model_number LIKE '51A%'")).to be_empty
    expect(CatalogPlanVariant.find_by(model_number: '51TPO16602AH')).to have_attributes(series: 'Tempo West', width_ft: 16, beds: 2)
    offered = ->(number) { Truebuild::OptionSource.offered(result[:book], CatalogPlanVariant.find_by(model_number: number)).map { |op| op.option.name } }
    expect(offered.call('51HRM32764AH')).to include('Prospect', 'Urban Grey').and(satisfy { |n| !n.include?('Black') })
    expect(offered.call('51TPO24563AH')).to include('Black').and(satisfy { |n| (n & ['Prospect', 'Urban Grey']).empty? })
    variant = CatalogPlanVariant.find_by(model_number: '51TPO28663AH')
    choices = Truebuild::Trueview::Buyer.new(nil, variant).finish_choices(Truebuild::BuyerCatalog.finish_groups(variant))
    expect(choices).to include(hash_including(surface: 'Siding', value: 'Oatmeal'), hash_including(surface: 'Gable Accent', value: 'Desert Dune'))
    expect(CatalogSwatch.for_finish(manufacturer_id: mfr.id, factory_id: result[:factory].id, surface: 'Gable Accent', value: 'Oatmeal').hex).to eq('#e7e3d7')
  end

  it 'loads the Cavco Phoenix spec as checked in: 85 models with their photos chosen, every finish, and only what can be drawn is drawn' do
    s3 = instance_double(S3UploadService, bucket_name: 'assets', region: 'us-west-2', s3_client: double(put_object: true))
    allow(S3UploadService).to receive(:new).and_return(s3)
    result = described_class.load!(JSON.parse(File.read(Rails.root.join('db/catalog_specs/cavco_phoenix_line.json'))))
    expect(result).to include(models: 85, options: 121)
    factory = result[:factory]
    liberty = CatalogPlanVariant.find_by(model_number: '28604A', series: 'Liberty')
    expect(liberty).to have_attributes(width_ft: 28, beds: 4, unpriced?: true)
    expect(CatalogPlanVariant.find_by(model_number: '16441A').baths).to eq(1.5)

    choices = Truebuild::Trueview::Buyer.new(nil, liberty).finish_choices(Truebuild::BuyerCatalog.finish_groups(liberty))
    drawn = ->(room) { choices.select { |c| Truebuild::Trueview::Buyer.shows_in?(c[:surface], room) }.group_by { |c| c[:surface] }.transform_values(&:size) }
    # Hardware, solid surface, wall tile, metal panels, trim and wall style are listed, never drawn.
    expect(drawn.call('kitchen')).to eq('Cabinets' => 6, 'Countertops' => 15, 'Flooring' => 7)
    expect(drawn.call('bath')).to eq('Cabinets' => 6, 'Countertops' => 15, 'Flooring' => 7)
    expect(drawn.call('exterior')).to eq('Siding' => 20, 'Gable Accent' => 20, 'Shingles' => 5, 'Metal Roof' => 4, 'Wall Style' => 4)
    # Each finish finds its own sample, though "White" and "White Picket Fence" share a word.
    choices.reject { |c| c[:surface] =~ /Style|Height|Door/ }.each do |c|
      swatch = CatalogSwatch.for_finish(manufacturer_id: factory.manufacturer_id, factory_id: factory.id, surface: c[:surface], value: c[:value])
      expect([swatch&.set_name, swatch&.name]).to eq([c[:surface], c[:value]])
    end

    # A photo is chosen for every room a model has one of; no room is left for the paid picker.
    variants = CatalogPlanVariant.joins(:catalog_plan).where(catalog_plans: { factory_id: factory.id }).to_a
    expect(variants.select { |v| Truebuild::Trueview::PhotoChoice.needs_pick?(v) }).to be_empty
    expect(variants.count { |v| Truebuild::Trueview::PhotoChoice.own_photos(v).any? }).to eq(17)
  end

  it 'loads models and finishes with no prices, offers them to a dealer without pricing, and links feed homes by name' do
    result = described_class.load!(spec)
    described_class.load!(spec) # again: updates, adds nothing
    variant = CatalogPlanVariant.find_by(model_number: 'CS-3240')
    expect(variant).to have_attributes(unpriced?: true, width_ft: 32, length_ft: 76)
    expect(CatalogPlanVariant.designable).to include(variant)
    expect(CatalogOption.where(manufacturer: result[:manufacturer]).count).to eq(2)
    prices = result[:book].option_prices.includes(:option).index_by { |p| p.option.name }
    expect(prices['Graystone']).to have_attributes(is_standard: true, price_on_request?: false)
    expect(prices['Midnight']).to have_attributes(is_standard: false, price_on_request?: true, dealer_cost: nil)
    expect(CatalogSwatch.find_by(manufacturer: result[:manufacturer], name: 'Graystone').hex).to eq('#8a8a86')

    company = Company.create!(name: "Dealer #{SecureRandom.hex(3)}")
    allow(company).to receive(:has_module?).and_return(true)
    result[:factory].update!(truebuild_released_at: Time.current)
    company.dealer_factories.create!(factory: result[:factory])
    expect(Truebuild::BuyerCatalog.available?(company, variant)).to be(true) # no markup rules needed

    home = company.vehicles.create!(make: 'Timber Creek', model: 'The Cedar Creek', year: 2026, width: 32, length: 76,
                                    status: 'available_to_order', serial_number: 'S1', vin: 'V1')
    expect(home.catalog_plan_variant_id).to eq(variant.id)
    other = company.vehicles.create!(make: 'Clayton', model: 'The Cedar Creek', year: 2026, serial_number: 'S2', vin: 'V2')
    expect(other.catalog_plan_variant_id).to be_nil # another builder's home of the same name

    engine = Truebuild::PricingEngine.new(company: company, variant: variant, option_ids: CatalogOption.where(manufacturer: result[:manufacturer]).pluck(:id)).call
    expect(engine.lines.map { |l| [l[:label].to_s[0, 9], l[:retail]] }).to include(['The Cedar', nil], ['Graystone', 0.0], ['Midnight', nil])
    expect(engine.totals[:retail]).to be_nil
  end
end
