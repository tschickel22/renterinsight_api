# frozen_string_literal: true

require 'rails_helper'

RSpec.describe Truebuild::CatalogReviews do
  let(:mfr) { Manufacturer.create!(name: "Champion #{SecureRandom.hex(3)}", industry_type: 'manufactured_home') }
  let(:topeka) do
    mfr.factories.create!(name: 'Topeka', code: "TOP#{SecureRandom.hex(2)}", state: 'KS', latitude: 39.05, longitude: -95.68,
                          truebuild_released_at: 1.day.ago)
  end
  let(:book) { CatalogPriceBook.create!(manufacturer: mfr, factory: topeka, name: 'Topeka 2026', status: 'published') }
  let(:plan) { CatalogPlan.create!(manufacturer: mfr, factory: topeka, series: 'Aspire', name: 'Belvidere', slug: "b-#{SecureRandom.hex(2)}") }
  let(:variant) do
    CatalogPlanVariant.create!(catalog_plan: plan, manufacturer: mfr, model_number: '2856H32392', width_ft: 28, length_ft: 56)
                      .tap { |v| CatalogVariantPrice.create!(price_book: book, variant: v, net_base_price: 90_000) }
  end
  let(:dealer) do
    Company.create!(name: "Summit #{SecureRandom.hex(2)}").tap do |c|
      c.tenant_module_overrides.create!(module_key: 'sales.configurator', is_enabled: true)
      DealerFactory.create!(company: c, factory: topeka)
    end
  end
  let(:other_dealer) { Company.create!(name: "No TrueBuild #{SecureRandom.hex(2)}") }
  let!(:admin) { User.create!(email: "pa#{SecureRandom.hex(3)}@example.com", password: 'Passw0rd!x', role: 'platform_admin', company: dealer) }
  let(:since) { 1.hour.ago }

  def home(company = dealer, **attrs)
    company.vehicles.create!({ make: 'Champion', model: 'Belvidere', year: 2026, bedrooms: 3, bathrooms: 2, serial_number: SecureRandom.hex(4),
                               listing_type: 'manufactured_home', source: 'catalog_import', status: 'available_to_order', catalog_plan_variant_id: variant.id }.merge(attrs))
  end

  it "asks about a new undrawn model on a TrueBuild dealer's lot, says the finishes are needed, all in the digest's one email" do
    home
    home(other_dealer) # not a TrueBuild dealer: not asked about
    expect { Truebuild::NewHomes.digest! }
      .to change { Notification.where(recipient: admin).count }.by(1) # one email, not two

    reviews = TruebuildCatalogReview.all.to_a
    expect(reviews.size).to eq(1)
    expect(reviews.first).to have_attributes(kind: 'new', status: 'pending', catalog_plan_variant_id: variant.id, company_ids: [dealer.id])
    expect(reviews.first.details).to include('priced' => true, 'drawn' => false, 'finishes' => 'needed', 'factory' => 'Topeka')
    note = Notification.where(recipient: admin).last
    expect(note).to have_attributes(notification_type: 'truebuild_catalog_review', action_url: '/settings?tab=catalog-changes')
    expect(note.title).to include('2 new homes', '1 model to build or skip to review')
    expect(note.message).to include('Needs a factory run', "1 needs the factory's finishes from you", 'nothing is built or removed')
    expect(NotificationPreference.get_or_create_for(admin, :truebuild_catalog_review).email_enabled).to be(true)

    home # another home of the same model, the next day: asked once
    expect(described_class.sweep!(since, Time.current)).to be_empty
  end

  it 'says the finishes are loaded when the factory has samples' do
    CatalogSwatch.create!(manufacturer: mfr, factory: topeka, set_name: 'Siding', name: 'Clay', hex: '#A0978B', image_url: 'https://x/clay.png')
    home
    expect(described_class.sweep!(since, Time.current).first.details).to include('finishes' => 'loaded', 'swatches' => 1)
  end

  it "skips a home whose factory the dealer's TrueBuild does not have" do
    other = mfr.factories.create!(name: 'Lancaster', code: "LAN#{SecureRandom.hex(2)}", state: 'PA', latitude: 40, longitude: -76)
    other_plan = CatalogPlan.create!(manufacturer: mfr, factory: other, series: 'X', name: 'Y', slug: "y-#{SecureRandom.hex(2)}")
    other_variant = CatalogPlanVariant.create!(catalog_plan: other_plan, manufacturer: mfr, model_number: '2856H32111', width_ft: 28, length_ft: 56)
    home(catalog_plan_variant_id: other_variant.id)
    expect(described_class.sweep!(since, Time.current)).to be_empty
  end

  it 'asks about a home no model matched' do
    home(model: 'Mystery 1676', catalog_plan_variant_id: nil)
    review = described_class.sweep!(since, Time.current).first
    expect(review).to have_attributes(kind: 'new', name: 'Champion Mystery 1676', catalog_plan_variant_id: nil)
    expect { described_class.decide!(review, 'build', by: admin) }.to raise_error(ArgumentError, /No model matched/)
    expect(described_class.decide!(review, 'skip', by: admin)).to have_attributes(status: 'skip', decided_by_id: admin.id)
  end

  it 'asks before taking a model out of TrueBuild, keeps it out through a new price book, and can put it back' do
    gone = home(created_at: 2.days.ago)
    gone.update_columns(is_deleted: true, deleted_at: 10.minutes.ago)
    review = described_class.sweep!(since, Time.current).first
    expect(review).to have_attributes(kind: 'removed', status: 'pending')
    expect(variant.reload.status).to eq('active') # nothing removed without an answer

    described_class.decide!(review, 'remove', by: admin)
    expect(variant.reload.status).to eq('discontinued')
    variant.update!(status: 'active') # a publish makes it active again
    expect(described_class.apply_removed!).to eq(1)
    expect(variant.reload.status).to eq('discontinued')

    described_class.restore!(review)
    expect(variant.reload.status).to eq('active')
    expect(review.reload.status).to eq('pending')
    expect(described_class.apply_removed!).to eq(0)
  end

  it 'does not ask to remove a model still on another TrueBuild lot, and settles a waiting removal when the model comes back' do
    gone = home(created_at: 2.days.ago) # on the lot before this window
    home(created_at: 2.days.ago) # still carried
    gone.update_columns(is_deleted: true, deleted_at: 10.minutes.ago)
    expect(described_class.sweep!(since, Time.current)).to be_empty

    Vehicle.where(catalog_plan_variant_id: variant.id).update_all(is_deleted: true, deleted_at: 10.minutes.ago)
    review = described_class.sweep!(since, Time.current).first
    expect(review.kind).to eq('removed')

    home # back on the lot
    described_class.sweep!(since, Time.current)
    expect(review.reload.status).to eq('resolved')
  end

  it 'does not ask to remove a model while a home of it is in stock' do
    gone = home(created_at: 2.days.ago)
    gone.update_columns(is_deleted: true, deleted_at: 10.minutes.ago)
    other_dealer.vehicles.create!(make: 'Champion', model: 'Belvidere', year: 2026, bedrooms: 3, bathrooms: 2, serial_number: SecureRandom.hex(4),
                                  listing_type: 'manufactured_home', source: 'manual', status: 'available', catalog_plan_variant_id: variant.id,
                                  created_at: 2.days.ago)
    expect(described_class.sweep!(since, Time.current)).to be_empty
  end

  it 'follows a price book that drops a model: off TrueBuild and off the lots to order, unless one is in stock' do
    to_order = home(created_at: 2.days.ago)
    worked = home(created_at: 2.days.ago, sale_price: 95_000) # a dealer priced it: theirs
    expect(described_class.book_removed!(variant)).to eq(:discontinued)
    expect(variant.reload.status).to eq('discontinued')
    expect(to_order.reload.is_deleted).to be(true)
    expect(worked.reload.is_deleted).to be(false)

    variant.update!(status: 'active')
    another = home(created_at: 2.days.ago)
    home(created_at: 2.days.ago, status: 'available', source: 'manual') # in stock
    expect(described_class.book_removed!(variant)).to eq(:kept_in_stock)
    expect(variant.reload.status).to eq('active')
    expect(another.reload.is_deleted).to be(true) # cannot be ordered any more
  end

  it 'builds a priced model with a batch factory run at its estimate' do
    review = TruebuildCatalogReview.create!(kind: 'new', subject_key: "variant:#{variant.id}", catalog_plan_variant: variant, name: 'Belvidere')
    allow(Truebuild::Trueview::FactoryRun).to receive(:estimate).and_return(totals: { cost_usd: 1.0 })
    run = instance_double(TruebuildFactoryRun, id: 99)
    expect(Truebuild::Trueview::FactoryRun).to receive(:start!)
      .with([variant], budget_usd: 1.1, scope: { manufacturer_id: mfr.id }, by: admin, batch: true).and_return(run)
    expect(described_class.decide!(review, 'build', by: admin)).to have_attributes(status: 'build', factory_run_id: 99)
    expect { described_class.decide!(review, 'skip', by: admin) }.to raise_error(ArgumentError, /Already answered/)
  end
end
