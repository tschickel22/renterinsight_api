# frozen_string_literal: true

module Truebuild
  # What a buyer pays for a home in TrueBuild once the home's own asking price
  # and a running sale are counted (Tom 2026-12-14: the designer showed the
  # price before the sale while inventory and the website showed the sale).
  #
  #   own price   an asking price typed on this home overrides the price book
  #   sale        the one on the home (its own, or the storewide sale), else
  #               for a model to order the storewide sale on its builder
  #
  # A sale comes off the home itself, never off options or add-ons, as it does
  # on a deal sheet (DealBuild#discounts_for), so the two agree.
  class HomeSale
    def self.for(company, variant:, vehicle: nil)
      if vehicle
        return nil unless vehicle.special_discount_enabled && vehicle.discount_value.to_f.positive?
        return nil if vehicle.sale_not_started? || vehicle.sale_expired?

        storewide = vehicle.special_discount_source == 'storewide'
        return new(type: vehicle.discount_type, value: vehicle.discount_value, ends_on: vehicle.special_discount_ends_on,
                   label: (company.storewide_sale&.label if storewide))
      end

      sale = StorewideSale.for_deal(company, variant: variant)
      sale && new(type: sale.discount_type, value: sale.discount_value, label: sale.label, ends_on: sale.ends_on)
    end

    # The asking price typed on the home, or nil when it follows the price
    # book. An older home may carry only sale_price.
    def self.own_price(vehicle)
      return nil unless vehicle

      own = vehicle.msrp.to_d.positive? ? vehicle.msrp : (vehicle.special_discount_enabled ? nil : vehicle.sale_price)
      own.to_d.positive? ? own.to_d : nil
    end

    # An engine result as this buyer sees it. Buyer lines only, never cost.
    #   { lines:, regular:, total:, sale: }  regular and total nil when unpriced
    def self.price(company, result, vehicle: nil)
      lines = result.retail_only[:lines].map(&:dup)
      regular = result.totals[:retail]
      home = lines.find { |l| l[:kind] == 'base' }
      own = own_price(vehicle)
      if own && home && home[:retail] && regular
        home[:retail] = own.to_f
        regular = PricingEngine.round_retail(lines.sum { |l| l[:retail].to_d },
                                             DealerCatalogTerm.effective(company, result.variant.manufacturer_id)).to_f
      end

      sale = self.for(company, variant: result.variant, vehicle: vehicle)
      off = regular && sale&.off(home && home[:retail])
      return { lines: lines, regular: regular, total: regular, sale: nil } unless off

      lines << { kind: 'sale', label: sale.name, retail: -off }
      { lines: lines, regular: regular, total: (regular.to_d - off.to_d).round(2).to_f, sale: sale }
    end

    attr_reader :label, :ends_on

    def initialize(type:, value:, label: nil, ends_on: nil)
      @type = type
      @value = value.to_d
      @label = label.presence
      @ends_on = ends_on
    end

    def name = label || 'Sale'

    # Dollars off a home at this price, or nil when the sale would leave nothing.
    def off(price)
      price = price.to_d
      return nil unless price.positive?

      off = (@type == StorewideSale::AMOUNT ? @value : price * @value / 100).round(2)
      off.positive? && off < price ? off.to_f : nil
    end

    def to_h = { label: label, ends_on: ends_on&.iso8601 }
  end
end
