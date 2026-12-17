# frozen_string_literal: true

require 'rails_helper'

# A home with only a name links to an unpriced line's model of that name, but
# never to one another plant builds: on 2026-12-16 loading Clayton Buckeye
# (plant 51) linked 33 homes of other dealers by name alone.
RSpec.describe Truebuild::HomeMatcher, '#by_name' do
  let(:mfr) { Manufacturer.create!(name: 'Clayton Homes', code: "CL#{SecureRandom.hex(2)}", industry_type: 'manufactured_home') }
  let(:buckeye) { mfr.factories.create!(name: 'Buckeye', code: "BK#{SecureRandom.hex(2)}") }
  let(:addison) { mfr.factories.create!(name: 'Addison', code: "AD#{SecureRandom.hex(2)}") }

  def model(name, number, factory: buckeye, series: 'Tempo West')
    plan = CatalogPlan.create!(manufacturer: mfr, factory: factory, series: series, name: name)
    CatalogPlanVariant.create!(catalog_plan: plan, manufacturer: mfr, series: series, model_number: number, building_code: 'HUD',
                               status: 'active', external_ids: { 'unpriced' => true, 'names' => [name] })
  end

  def source(factory_ids = nil)
    CatalogSource.create!(name: "Clayton feed #{SecureRandom.hex(2)}", adapter_type: 'clayton_retail_home_center', base_url: 'https://www.claytonhomes.com',
                          config: factory_ids ? { 'factory_ids' => factory_ids } : {})
  end

  def home(company, name, key: nil, from: nil)
    company.vehicles.create!(listing_type: 'manufactured_home', status: 'available_to_order', year: 2026, make: 'Clayton', model: name,
                             bedrooms: 3, bathrooms: 2.0, serial_number: "SN-#{SecureRandom.hex(4)}", catalog_source_key: key,
                             catalog_source_id: from&.id)
  end

  def dealer = Company.create!(name: "Dealer #{SecureRandom.hex(3)}")

  it "Clayton Buckeye vs Acme Homes: a feed home from plants 57 and 58 is not Buckeye's Born To Run, a plant 51 one is" do
    born = model('Born To Run', '51TPO16602AH')
    acme = dealer
    feed = source
    expect(home(acme, 'BORN TO RUN', key: '57TPO16602AH', from: feed).catalog_plan_variant_id).to be_nil
    expect(home(acme, 'BORN TO RUN', key: '58TPO16602AM', from: feed).catalog_plan_variant_id).to be_nil
    expect(home(dealer, 'Born To Run', key: '51TPO16602AH', from: source).catalog_plan_variant_id).to eq(born.id)
  end

  it "Mobile Home Masters' GRAND from plant 35 is not Buckeye's Harmony Grand, however the name matches" do
    model('Grand', '51HRM32764AH', series: 'Harmony')
    expect(home(dealer, 'GRAND', key: '35MYO18803DH', from: source).catalog_plan_variant_id).to be_nil
  end

  it "Easy Homesource's typed Hey Jude: a dealer given other factories does not get Buckeye's; Best Buy's typed Believe does" do
    model('Hey Jude', '51TPO28724AH')
    believe = model('Believe', '51TPO28604DH')
    ehs = dealer
    addison.update!(truebuild_released_at: Time.current)
    ehs.dealer_factories.create!(factory: addison)
    expect(home(ehs, 'Hey Jude').catalog_plan_variant_id).to be_nil
    expect(home(dealer, 'Believe').catalog_plan_variant_id).to eq(believe.id) # no factories given: the name decides
  end

  it "a feed that names the factories it feeds links only to those (Best Buy's source 26 feeds Buckeye)" do
    born = model('Born To Run', '51TPO16602AH')
    expect(home(dealer, 'Born To Run', from: source([addison.id])).catalog_plan_variant_id).to be_nil
    expect(home(dealer, 'Born To Run', from: source([buckeye.id])).catalog_plan_variant_id).to eq(born.id)
  end

  it 'link_by_name_all, as the line loader runs it, skips the other plants too' do
    born = model('Born To Run', '51TPO16602AH')
    acme = dealer
    feed = source
    other = home(acme, 'BORN TO RUN', key: '57TPO16602AH', from: feed)
    ours = home(acme, 'BORN TO RUN', key: '51TPO16602AH', from: feed)
    Vehicle.where(id: [other.id, ours.id]).update_all(catalog_plan_variant_id: nil)
    expect(described_class.new.link_by_name_all(Vehicle.where(id: [other.id, ours.id]))).to eq([[ours.id, born.model_number]])
  end
end
