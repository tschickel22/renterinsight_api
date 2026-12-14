# frozen_string_literal: true

module Deals
  # The sales tax a Quick Deal will save with, shown while the rep fills in the
  # form (Tom, 2026-12-14: reps were missing the tax). The deal and its lines are
  # built the way Deals::QuickStart builds them and never saved, and the tax comes
  # from the same rules, so the figure on the form is the figure on the deal.
  #
  # No dealer cost goes out, nor the use tax a dealer owes on it.
  class QuickStartTax
    def initialize(company:, location_id: nil)
      @company = company
      @location_id = location_id
    end

    # buyer: { state, zip }, deal and lines as Deals::QuickStart takes them.
    def call(buyer: {}, deal: {}, lines: [])
      buyer = plain(buyer)
      given = plain(deal)
      record = @company.deals.new(
        location: @location_id && @company.locations.find_by(id: @location_id),
        contact: @company.contacts.new(state: buyer['state'], zip: buyer['zip'],
                                       delivery_state: given['delivery_state'], delivery_zip: given['delivery_zip']),
        billing_state: buyer['state'], billing_zip: buyer['zip'],
        delivery_state: given['delivery_state'], delivery_zip: given['delivery_zip'],
        trade_allowance: QuickStart.trade_amount(given['trade_allowance'], 'Trade-in allowance'),
        trade_payoff: QuickStart.trade_amount(given['trade_payoff'], 'Payoff owed on the trade')
      )
      vehicle = given['vehicle_id'].present? ? @company.vehicles.find_by(id: given['vehicle_id']) : nil
      record.vehicle = vehicle

      products = []
      products << HomeLine.new(record, @company, price: given['value']).attributes_for(vehicle) if vehicle
      products += ExtraLines.new(record, @company).attributes_of(lines)
      products = products.map { |attrs| record.deal_products.build(attrs) }

      figures(record, products)
    end

    private

    def plain(given) = (given.respond_to?(:to_unsafe_h) ? given.to_unsafe_h : given.to_h).stringify_keys.transform_values(&:presence)

    def figures(deal, products)
      rules = Tax::DealLines.new(deal)
      by_rules = rules.applies?
      if by_rules
        county = Tax::CountyLookup.new(deal)
        deal.tax_county = county.call&.dig(:county) if county.needed?
        result = rules.result(lines: products)
      end
      subtotal = products.sum { |dp| dp.quantity.to_i * dp.unit_price.to_d }
      untaxed = products.select { |dp| rules.untaxed?(dp) && dp.unit_price.to_d.nonzero? }
      tax = (by_rules ? result[:collected] : products.sum { |dp| dp.tax.to_d }).to_d
      {
        enabled: AccountingSettings.for_company(@company).sales_tax_enabled,
        homeSale: by_rules,
        state: by_rules ? result[:state] : Tax::DealTax.taxing_state(deal),
        # Worked out from the lot or the mailing address: the rep is told which.
        stateFrom: state_from(deal),
        payer: result&.dig(:payer), exempt: result&.dig(:exempt) || false,
        explain: [result&.dig(:disclosure), result&.dig(:note)].compact_blank.join(' ').presence,
        untaxed: untaxed.map(&:product_name),
        # Ticked taxable, but the dealer's list for the state says otherwise.
        untaxedByList: untaxed.select { |dp| Tax::NoTaxList.choice(dp.notes) == 'list' }.map(&:product_name),
        subtotal: subtotal.to_f, tax: tax.to_f,
        tradeCredit: (deal.trade_allowance - deal.trade_payoff).to_f,
        # As Deals::ContractTotals works it out.
        total: [subtotal + tax - deal.trade_allowance + deal.trade_payoff, 0].max.to_f
      }
    end

    def state_from(deal)
      return 'shipping' if Tax::DealTax.state_code(deal.delivery_state)
      return 'mailing' if Tax::DealTax.state_code(deal.billing_state)

      'lot' if Tax::DealTax.state_code(deal.location&.state)
    end
  end
end
