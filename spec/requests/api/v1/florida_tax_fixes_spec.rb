# frozen_string_literal: true

require 'rails_helper'

# Easy Homesource's Florida sales tax (2026-12-09): the Items not taxed list
# applies on every way a line is added, can be re-applied to open deals after
# a preview, a Deal Sheet line can be split into pieces so the untaxed part
# is its own line, and the sales tax screen works the county out again.
RSpec.describe 'Florida sales tax fixes', type: :request do
  let(:company) do
    Company.create!(name: "Co-#{SecureRandom.hex(4)}", industry: 'manufactured_housing')
           .tap { |c| c.tenant_module_overrides.create!(module_key: 'sales.configurator', is_enabled: true) }
  end
  let(:headers) do
    user = User.create!(email: "u-#{SecureRandom.hex(4)}@example.com", first_name: 'T', last_name: 'S', password: 'Pass1234!',
                        company_id: company.id, role: 'company_admin')
    { 'Authorization' => "Bearer #{JsonWebToken.encode(user_id: user.id, company_id: company.id)}", 'Content-Type' => 'application/json' }
  end
  let(:buyer) { company.contacts.create!(first_name: 'Pat', last_name: 'Smith', email: "p#{SecureRandom.hex(2)}@example.com") }
  let(:settings) { AccountingSettings.for_company(company) }
  let(:list) { ['Dirt Pad (loads)', 'Porch'] }

  before do
    ar = company.chart_of_accounts.where(is_header: [false, nil]).where('name ILIKE ?', '%receivable%').first
    settings.update!(sales_tax_enabled: true, default_ar_account: ar, tax_rates_by_state: { 'FL' => { 'state' => '3', 'rules' => {
      'county_rates' => [{ 'county' => 'Pasco', 'rate' => 1 }], 'no_tax_items' => list } } })
  end

  def json = JSON.parse(response.body)

  # A home sale with no Deal Sheet: the home and what Products holds.
  def products_deal(stage: 'qualification', extra: [])
    d = company.deals.create!(name: "Sale #{SecureRandom.hex(2)}", contact_id: buyer.id, delivery_state: 'FL', tax_county: 'Pasco',
                              tax_county_source: 'rep', stage: stage)
    d.deal_products.create!(product_name: 'Home', product_sku: "CUSTOM-#{SecureRandom.hex(3)}", unit_price: 50_000, quantity: 1, notes: 'category:home')
    extra.each do |name, price, notes|
      d.deal_products.create!(product_name: name, product_sku: "CUSTOM-#{SecureRandom.hex(3)}", unit_price: price, quantity: 1, notes: notes)
    end
    Tax::DealLines.new(d.reload).apply!
    d.reload
  end

  def save_products(deal, lines)
    post "/api/crm/deals/#{deal.id}/products/bulk_create", headers: headers,
                                                           params: { replace: true, products: lines.map { |name, price, notes| { product_name: name, unit_price: price, quantity: 1, notes: notes } } }.to_json
  end

  def line(deal, name) = deal.deal_products.reload.find { |dp| dp.product_name == name }

  describe 'Products' do
    it 'Easy Homesource: a Dirt Pad (2 loads) added in Products starts untaxed by the list' do
      deal = products_deal
      save_products(deal, [['Home', 50_000, 'category:home'], ['Dirt Pad (2 loads)', 2000, 'category:other'], ['Delivery', 1000, 'category:service']])
      expect(response).to have_http_status(:created)
      expect(line(deal, 'Dirt Pad (2 loads)').notes).to include('taxable:no', 'tax_choice:list')
      expect(line(deal, 'Dirt Pad (2 loads)').tax).to eq(0)
      expect(line(deal, 'Delivery').notes).not_to include('taxable:no')
      # 51,000 taxed at 3%, Pasco 1% of the first 5,000.
      expect(deal.reload.tax_amount).to eq(1580)
    end

    it "keeps it untaxed when the page saves again from the copy it had, and leaves the rep's choice alone" do
      deal = products_deal
      save_products(deal, [['Home', 50_000, 'category:home'], ['Dirt Pad (2 loads)', 2000, 'category:other']])
      save_products(deal, [['Home', 50_000, 'category:home'], ['Dirt Pad (2 loads)', 2000, 'category:other'],
                           ['Front Porch', 3000, 'category:other, tax_choice:rep']])
      expect(line(deal, 'Dirt Pad (2 loads)').notes).to include('taxable:no')
      expect(line(deal, 'Front Porch').notes).not_to include('taxable:no')
      expect(line(deal, 'Front Porch').notes).to include('tax_choice:rep')
    end
  end

  describe 'Deal Sheet' do
    let(:mfr) { Manufacturer.create!(name: "Champion #{SecureRandom.hex(3)}", industry_type: 'manufactured_home') }
    let(:factory) { mfr.factories.create!(name: 'Decatur', code: "DEC#{SecureRandom.hex(2)}") }
    let(:book) { CatalogPriceBook.create!(manufacturer: mfr, factory: factory, name: 'Decatur 2026', status: 'published', published_at: 1.day.ago) }
    let(:plan) { CatalogPlan.create!(manufacturer: mfr, factory: factory, series: 'Prime', name: 'Apex') }
    let(:variant) { CatalogPlanVariant.create!(catalog_plan: plan, manufacturer: mfr, model_number: '2856H32P01', width_ft: 28, length_ft: 56) }
    let(:deal) { company.deals.create!(name: 'Smith Apex', contact_id: buyer.id, delivery_state: 'FL') }
    let(:path) { "/api/v1/deals/#{deal.id}/home_build" }

    before do
      CatalogVariantPrice.create!(price_book: book, variant: variant, net_base_price: 40_000)
      company.dealer_catalog_terms.create!(price_update_policy: 'auto_all', doc_fee: 0)
      company.dealer_markup_rules.create!(scope_type: 'all', markup_type: 'percent', value: 25)
      post path, headers: headers, params: { variant_id: variant.id }.to_json
      freight = deal.home_build.lines.find_by(kind: 'freight')
      delete "#{path}/lines/#{freight.id}", headers: headers if freight
    end

    def build = json['build']
    def sheet_line(label) = build['lines'].find { |l| l['label'] == label }

    it 'Easy Homesource: a typed Dirt Pad (2 loads) starts No tax' do
      post "#{path}/lines", headers: headers, params: { kind: 'custom', label: 'Dirt Pad (2 loads)', unit_retail: 2000, unit_cost: 1200 }.to_json
      expect(sheet_line('Dirt Pad (2 loads)')).to include('no_tax' => true)
      expect(line(deal, 'Dirt Pad (2 loads)').notes).to include('taxable:no', 'tax_choice:list')
    end

    it 'takes in a line added another way (not through Products) by the list' do
      deal.deal_products.create!(product_name: 'Rear Porch', product_sku: 'CUSTOM-x', unit_price: 1500, quantity: 1, notes: 'category:other')
      Truebuild::DealBuild.new(deal.home_build).take_products!
      expect(deal.home_build.lines.reload.find_by(label: 'Rear Porch').metadata).to include('no_tax' => true, 'no_tax_by' => 'list')
    end

    it "keeps a rep's No tax choice as theirs" do
      post "#{path}/lines", headers: headers, params: { kind: 'custom', label: 'Dirt Pad (2 loads)', unit_retail: 2000, unit_cost: 1200 }.to_json
      patch "#{path}/lines/#{sheet_line('Dirt Pad (2 loads)')['id']}", headers: headers, params: { no_tax: false }.to_json
      expect(line(deal, 'Dirt Pad (2 loads)').notes).to include('tax_choice:rep')
      expect(line(deal, 'Dirt Pad (2 loads)').notes).not_to include('taxable:no')
    end

    describe 'Split line' do
      before do
        post "#{path}/lines", headers: headers, params: { kind: 'custom', label: 'Site prep', unit_retail: 5000, unit_cost: 3000 }.to_json
      end

      it 'Easy Homesource: splits Site prep so the Dirt Pad (2 loads) piece is untaxed' do
        id = sheet_line('Site prep')['id']
        post "#{path}/lines/#{id}/split", headers: headers, params: { pieces: [
          { label: 'Dirt Pad (2 loads)', price: 2000, cost: 1000 }, { label: 'Site prep labor', price: 3000, cost: 2000 }
        ] }.to_json
        expect(response).to have_http_status(:ok)
        expect(sheet_line('Site prep')).to be_nil
        expect(sheet_line('Dirt Pad (2 loads)')).to include('no_tax' => true, 'retail' => 2000.0)
        expect(sheet_line('Site prep labor')).to include('no_tax' => false, 'retail' => 3000.0)
        expect(line(deal, 'Site prep')).to be_nil
        expect(line(deal, 'Dirt Pad (2 loads)').notes).to include('taxable:no')
      end

      it 'refuses pieces that do not add up to the price and cost' do
        id = sheet_line('Site prep')['id']
        post "#{path}/lines/#{id}/split", headers: headers, params: { pieces: [
          { label: 'A', price: 2000, cost: 1000 }, { label: 'B', price: 2500, cost: 2000 }
        ] }.to_json
        expect(response).to have_http_status(:unprocessable_entity)
        expect(json['error']).to include('add up to $4,500.00, not $5,000.00')
      end

      it 'refuses on a won deal' do
        id = sheet_line('Site prep')['id']
        deal.update_columns(stage: 'closed_won')
        post "#{path}/lines/#{id}/split", headers: headers, params: { pieces: [
          { label: 'A', price: 2000, cost: 1000 }, { label: 'B', price: 3000, cost: 2000 }
        ] }.to_json
        expect(response).to have_http_status(:conflict)
      end

      it 'offers names for the pieces, the untaxed ones marked' do
        company.fee_templates.create!(name: 'Front Porch', fee_type: 'other', default_amount: 3000)
        get "#{path}/split_names", headers: headers
        names = json['names'].index_by { |n| n['name'] }
        expect(names['Front Porch']).to include('no_tax' => true)
        expect(names['Dirt Pad (loads)']).to include('no_tax' => true)
      end
    end

    it 'Easy Homesource: a modular home installed by the dealer, marked on the sheet, is not taxed in Florida' do
      variant.update_columns(building_code: 'MOD') if variant.has_attribute?(:building_code)
      allow(Tax::DealTax).to receive(:home_of).and_return(double(building_code: 'MOD', home_type: nil, dwelling_type: nil))
      patch path, headers: headers, params: { deal: { modular_installed: true } }.to_json
      expect(response).to have_http_status(:ok)
      expect(build.dig('deal_terms', 'modular_installed')).to be(true)
      expect(build.dig('totals', 'tax', 'home_type')).to eq('modular_installed')
      expect(build.dig('totals', 'tax', 'collected')).to eq(0.0)
    end
  end

  describe 'Re-apply this list to open deals' do
    let(:list) { ['Porch'] }
    let(:reapply) { '/api/v1/accounting_settings/no_tax_reapply' }

    def change_list(items)
      rules = settings.reload.tax_rates_by_state['FL']['rules'].merge('no_tax_items' => items)
      settings.update!(tax_rates_by_state: { 'FL' => settings.tax_rates_by_state['FL'].merge('rules' => rules) })
    end

    it 'Easy Homesource: previews deal by deal and line by line, skips a won deal, then applies on confirm' do
      open_deal = products_deal(extra: [['Dirt Pad (2 loads)', 2000, 'category:other'], ['Driveway', 1000, 'category:other, tax_choice:rep']])
      won_deal = products_deal(stage: 'closed_won', extra: [['Dirt Pad (2 loads)', 2000, 'category:other']])
      lost_deal = products_deal(stage: 'closed_lost', extra: [['Dirt Pad (2 loads)', 2000, 'category:other']])
      # 53,000 taxed at 3% and Pasco's 50.
      expect(open_deal.tax_amount).to eq(1640)
      change_list(['Dirt Pad (loads)', 'Driveway', 'Porch'])

      get reapply, headers: headers, params: { state: 'FL' }
      expect(response).to have_http_status(:ok)
      row = json['deals'].find { |d| d['id'] == open_deal.id }
      expect(row['lines']).to contain_exactly(include('name' => 'Dirt Pad (2 loads)', 'from' => 'taxed', 'to' => 'not taxed',
                                                      'entry' => 'Dirt Pad (loads)'))
      expect(row).to include('tax_before' => 1640.0, 'tax_after' => 1580.0, 'tax_change' => -60.0)
      expect(json['skipped']).to contain_exactly(include('id' => won_deal.id, 'reason' => a_string_including('Won')))
      expect(json['deals'].map { |d| d['id'] }).not_to include(lost_deal.id)
      # The preview wrote nothing.
      expect(line(open_deal, 'Dirt Pad (2 loads)').notes).not_to include('taxable:no')

      post reapply, headers: headers, params: { state: 'FL', deal_ids: [open_deal.id, won_deal.id] }.to_json
      expect(response).to have_http_status(:ok)
      expect(json['deals'].map { |d| d['id'] }).to eq([open_deal.id])
      expect(line(open_deal, 'Dirt Pad (2 loads)').notes).to include('taxable:no', 'tax_choice:list')
      expect(line(open_deal, 'Driveway').notes).not_to include('taxable:no')
      expect(open_deal.reload.tax_amount).to eq(1580)
      expect(line(won_deal, 'Dirt Pad (2 loads)').notes).not_to include('taxable:no')

      # Taken off the list, a line the list untaxed goes back to taxed.
      change_list(['Porch'])
      post reapply, headers: headers, params: { state: 'FL' }.to_json
      expect(json['deals'].find { |d| d['id'] == open_deal.id }['lines']).to contain_exactly(include('to' => 'taxed'))
      expect(open_deal.reload.tax_amount).to eq(1640)
    end

    it 'needs the accounting update permission' do
      user = User.create!(email: "r-#{SecureRandom.hex(4)}@example.com", first_name: 'R', last_name: 'S', password: 'Pass1234!',
                          company_id: company.id, role: 'sales_rep')
      rep = { 'Authorization' => "Bearer #{JsonWebToken.encode(user_id: user.id, company_id: company.id)}", 'Content-Type' => 'application/json' }
      get reapply, headers: rep, params: { state: 'FL' }
      expect(response).to have_http_status(:forbidden)
    end
  end

  describe 'sales tax screen' do
    let(:zip_buyer) { company.contacts.create!(first_name: 'Lee', last_name: 'Ray', email: "l#{SecureRandom.hex(2)}@example.com", state: 'FL', zip: '34654') }

    before do
      rules = settings.tax_rates_by_state['FL']['rules'].merge('county_from' => 'buyer_home')
      settings.update!(tax_rates_by_state: { 'FL' => settings.tax_rates_by_state['FL'].merge('rules' => rules) })
    end

    it "Easy Homesource: works the county out again when opened, and never on a won deal" do
      open_deal = products_deal
      open_deal.update_columns(contact_id: zip_buyer.id, tax_county: 'Citrus', tax_county_source: 'lookup')
      get "/api/crm/deals/#{open_deal.id}/sales_tax", headers: headers
      expect(json['tax_county']).to eq('Pasco')

      won = products_deal(stage: 'closed_won')
      won.update_columns(contact_id: zip_buyer.id, tax_county: 'Citrus', tax_county_source: 'lookup')
      get "/api/crm/deals/#{won.id}/sales_tax", headers: headers
      expect(json['tax_county']).to eq('Citrus')
      expect(won.reload.tax_county).to eq('Citrus')
    end

    it 'says whether the home is modular and whether the dealer installs it' do
      deal = products_deal
      put "/api/crm/deals/#{deal.id}", headers: headers, params: { deal: { modular_installed: true } }.to_json
      expect(deal.reload.sale_details['modular_installed']).to be(true)
      get "/api/crm/deals/#{deal.id}/sales_tax", headers: headers
      expect(json).to include('modular_installed' => true, 'modular' => false)
    end
  end
end
