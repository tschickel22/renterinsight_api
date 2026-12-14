# frozen_string_literal: true

module Truebuild
  # The rule for a home's price (Tom 2026-12-14): the price book sets it, every
  # home of the model follows, and a price typed on one home is the exception
  # that overrides it until someone syncs that home again. Whichever screen
  # changes the price comes through here.
  #
  # Following means a blank asking price: the book's price is then read live
  # (InventoryPricing), so nothing is copied and nothing can fall out of step.
  class AskingPrice
    SCOPES = %w[model home price_book].freeze

    def initialize(company, vehicle)
      @company = company
      @vehicle = vehicle
    end

    # Returns what the home sells at now, and for a model how many homes took it.
    def set!(scope:, amount: nil)
      raise ArgumentError, 'Choose what this price is for' unless SCOPES.include?(scope)

      amount = parse(amount)
      ActiveRecord::Base.transaction do
        case scope
        when 'model' then set_model!(amount)
        when 'home' then set_home!(amount)
        when 'price_book'
          raise ArgumentError, 'This home is not in your price book' unless book_price

          follow!
        end
      end
      summary
    end

    private

    def set_model!(amount)
      raise ArgumentError, 'This home is not in your price book' unless book_price
      raise ArgumentError, 'Enter a price' unless amount

      DealerPrices.set_retail!(company: @company, target: @vehicle.catalog_plan_variant, value: amount)
      @company.reload
      @book_price = nil
      follow!
      TruebuildModelListWarmJob.perform_later(@company.id)
    end

    # The same price as the book's is no exception: the home just follows.
    def set_home!(amount)
      return follow! if amount.nil? || (book_price && (book_price - amount.to_f).abs < 0.01)

      @vehicle.msrp = amount
      # An older home holds its asking price here too; a sale works its own out.
      @vehicle.sale_price = amount if !@vehicle.special_discount_enabled && @vehicle.sale_price.present?
      @vehicle.save!
    end

    def follow!
      @vehicle.msrp = nil
      @vehicle.sale_price = nil unless @vehicle.special_discount_enabled
      @vehicle.save! if @vehicle.changed?
    end

    def summary
      own = HomeSale.own_price(@vehicle)&.to_f
      siblings = @vehicle.catalog_plan_variant_id ? same_model : Vehicle.none
      overriding = siblings.where('COALESCE(msrp, 0) > 0').count
      { price: own || book_price, follows_book: own.nil? && book_price.present?, book_price: book_price,
        model_number: @vehicle.catalog_plan_variant&.model_number,
        homes_following: siblings.count - overriding, homes_overriding: overriding }
    end

    def same_model
      @company.vehicles.where(is_deleted: [false, nil], catalog_plan_variant_id: @vehicle.catalog_plan_variant_id,
                              status: StorewideSale::FOR_SALE_STATUSES)
    end

    def book_price
      return nil unless @vehicle.catalog_plan_variant_id

      @book_price ||= InventoryPricing.new(@company).summary(@vehicle)&.dig(:retail)
    end

    def parse(amount)
      return nil if amount.blank?

      value = BigDecimal(amount.to_s.delete(',$ '))
      raise ArgumentError, 'A price must be more than zero' unless value.positive?

      value.round(2)
    rescue TypeError, ArgumentError => e
      raise ArgumentError, e.message.start_with?('A price') ? e.message : "#{amount} is not an amount"
    end
  end
end
