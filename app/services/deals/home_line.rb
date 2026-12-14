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

      price = if @price.positive?
                @price.to_f
              else
                Truebuild::InventoryPricing.new(@company).list_price(vehicle)&.dig(:amount).to_f
              end
      # Taxed the way the deal form taxes a home added from inventory: the dealer's
      # rate for the buyer's state, else the company default.
      rate = tax_rate
      tax = (price.to_d * rate / 100).round(2)
      ActiveRecord::Base.transaction(requires_new: true) do
        @deal.deal_products.create!(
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
          notes: tax.positive? ? 'category:home, source:home' : 'category:home, source:home, taxable:no'
        )
      end
      # A home sale takes the state's tax rules, as the deal form does (E119).
      Tax::DealLines.new(@deal.reload).apply!
      Deals::ContractTotals.refresh!(@deal.reload)
    rescue StandardError => e
      Rails.logger.error("[Deals::HomeLine] Home line for deal #{@deal.id}: #{e.class} #{e.message}")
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
        .map { |s| s.to_s.strip.upcase }.find { |s| s.match?(/\A[A-Z]{2}\z/) }.to_s
    end
  end
end
