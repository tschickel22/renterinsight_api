# frozen_string_literal: true

module Deals
  # The home chosen before a deal existed (a lead's home, a contact's preferred
  # home) becomes the deal's home line, priced the way the inventory list prices
  # it. Linking deal.vehicle_id alone left the deal with no line items, so the
  # home and its price never showed on the deal. Used by Convert Lead and by
  # Add Account on a contact. A problem here must not stop the caller: the rep
  # can still add the home by hand.
  class HomeLine
    # price: what the rep agreed at the desk, when it is not the list price.
    def self.add(deal, company:, price: nil)
      new(deal, company, price: price).add
    end

    def initialize(deal, company, price: nil)
      @deal = deal
      @company = company
      @price = price.to_s.to_d
    end

    def add
      vehicle = @deal.vehicle_id && @company.vehicles.find_by(id: @deal.vehicle_id)
      return unless vehicle

      ActiveRecord::Base.transaction(requires_new: true) { @deal.deal_products.create!(attributes_for(vehicle)) }
      # A home sale takes the state's tax rules, as the deal form does (E119).
      Tax::DealLines.new(@deal.reload).apply!
      Deals::ContractTotals.refresh!(@deal.reload)
    rescue StandardError => e
      Rails.logger.error("[Deals::HomeLine] Home line for deal #{@deal.id}: #{e.class} #{e.message}")
    end

    # The home's line, unsaved. Quick Deal's tax figure is worked out from the same one.
    def attributes_for(vehicle)
      price = if @price.positive?
                @price.to_f
              else
                Truebuild::InventoryPricing.new(@company).list_price(vehicle)&.dig(:amount).to_f
              end
      # Taxed the way the deal form taxes a home added from inventory: the dealer's
      # rate for the buyer's state, else the company default.
      tax = (price.to_d * tax_rate / 100).round(2)
      # "taxable:no" is kept for good, so it is written only when the dealer does not
      # charge sales tax. Written because the rate was 0 today, it left an Indiana
      # home untaxed (its 7% comes from the state's rules, not the saved rate), and a
      # home whose state was corrected later (Tom, 2026-12-14).
      untaxed = !tax.positive? && !AccountingSettings.for_company(@company).sales_tax_enabled
      {
        product_name: "#{vehicle.year} #{vehicle.make} #{vehicle.model}".squish,
        product_sku: "VEHICLE-#{vehicle.id}",
        product_id: vehicle.id,
        source_type: 'home',
        quantity: 1,
        unit_price: price,
        cost: vehicle.structured_cost.to_f,
        discount: 0,
        discount_type: 'fixed',
        tax: tax,
        total: price.to_d + tax,
        notes: untaxed ? 'category:home, source:home, taxable:no' : 'category:home, source:home'
      }
    end

    def tax_rate
      AccountingSettings.for_company(@company).combined_tax_rate(tax_state)[:combined].to_d
    end

    private

    # Same order the deal form looks: the deal's delivery then billing state, the
    # contact's delivery then main address, then the account's shipping then billing.
    def tax_state
      contact = @deal.contact
      account = @deal.try(:account)
      [@deal.try(:delivery_state), @deal.try(:billing_state), contact.try(:delivery_state), contact.try(:state),
       account.try(:shipping_state), account.try(:billing_state)]
        .filter_map { |s| Tax::DealTax.state_code(s) }.first.to_s
    end
  end
end
