# frozen_string_literal: true

# A dealer's sale over the whole lot, or over chosen builders. One per company.
#
# It is not a second price: it fills in each home's own sale fields (Special
# Discount), marked special_discount_source 'storewide', so inventory, Featured
# Homes, websites, brochures and deal sheets read one sale from one place and
# cannot disagree. A home with its own sale keeps it, and a home taken out
# ('excluded') stays out until someone puts it back.
#
# A home with an asking price gets a sale price at once. A home priced from the
# price book has no price of its own to take it off, so its sale price is
# worked out live off the book's (Vehicle#sale_price_off).
#
# Vehicle#settle_storewide_sale keeps a single home right as it is saved;
# #apply! does the whole lot after the sale itself changes.
class StorewideSale < ApplicationRecord
  PERCENT = '% of Home Price'
  AMOUNT = '$ Flat Amount'
  DISCOUNT_TYPES = [PERCENT, AMOUNT].freeze
  # Homes a buyer can still buy.
  FOR_SALE_STATUSES = %w[available repo available_to_order].freeze

  belongs_to :company

  validates :company_id, uniqueness: true
  validates :discount_type, inclusion: { in: DISCOUNT_TYPES }
  validates :discount_value, numericality: { greater_than: 0 }, if: :active?
  validates :discount_value, numericality: { less_than: 100, message: 'must be less than 100 percent' },
                             if: -> { active? && percent? && discount_value.present? }
  validates :label, length: { maximum: 60 }
  validate :ends_after_it_starts

  before_validation :tidy

  def percent? = discount_type == PERCENT

  def today = Time.current.in_time_zone(company&.time_zone.presence || 'America/New_York').to_date

  def running?(on = today)
    active? && discount_value.to_f.positive? && (starts_on.nil? || starts_on <= on) && (ends_on.nil? || ends_on >= on)
  end

  # Whether this home takes the sale, its own sale aside.
  def covers?(vehicle)
    running? && vehicle.company_id == company_id && !vehicle.is_deleted && vehicle.status.in?(FOR_SALE_STATUSES) &&
      covers_make?(vehicle.make) && fits?(vehicle)
  end

  def covers_make?(make)
    makes.blank? || makes.any? { |m| m.to_s.strip.casecmp?(make.to_s.strip) }
  end

  # For a deal on a model with no inventory home: the builder goes by the name
  # this dealer's own inventory gives it ("Clayton" for "Clayton Homes").
  def covers_manufacturer?(manufacturer)
    return false unless running? && manufacturer
    return true if makes.blank?

    names = company.vehicles.joins(:catalog_plan_variant).where(catalog_plan_variants: { manufacturer_id: manufacturer.id })
                   .distinct.pluck(:make) << manufacturer.name
    names.any? { |name| covers_make?(name) }
  end

  # Whether the sale fields on this home are still this sale's.
  def same_as?(vehicle)
    vehicle.discount_type == discount_type && vehicle.discount_value.to_d == discount_value.to_d &&
      vehicle.special_discount_starts_on == starts_on && vehicle.special_discount_ends_on == ends_on
  end

  # A home switched to on sale with no amount entered has no sale to keep.
  NO_SALE = '(vehicles.special_discount_enabled IS NOT TRUE OR COALESCE(vehicles.discount_value, 0) <= 0)'

  # Puts the sale on, changes it on, or takes it off every home it should.
  # Homes with their own sale, homes taken out, and homes no longer for sale (a
  # deal is on them at the price it was made at) are left alone.
  def apply!
    changed = 0
    scope = company.vehicles.where(is_deleted: [false, nil], status: FOR_SALE_STATUSES)
    scope.where(special_discount_source: 'storewide')
         .or(scope.where(special_discount_source: nil).where(NO_SALE))
         .includes(:inventory_packages).find_each do |vehicle|
      vehicle.association(:company).target = company
      if covers?(vehicle) then vehicle.join_storewide_sale(self)
      elsif vehicle.special_discount_source == 'storewide' then vehicle.leave_storewide_sale
      end
      next unless vehicle.changed?

      # The sale is the news, not one entry in the activity feed per home.
      vehicle.skip_activity_tracking = true
      vehicle.settling_storewide_sale = true
      vehicle.save!(validate: false)
      changed += 1
    end
    changed
  end

  # While it runs, the dealer's websites and TrueBuild show asking prices
  # whatever their own setting says: a sale nobody can see is not a sale (Tom
  # 2026-12-14). The setting itself is not touched, so it is back as it was
  # the day the sale ends.
  def self.shows_prices?(company)
    !!company&.storewide_sale&.running?
  end

  # Hourly: a sale starts on its first day and is off the day after its last,
  # in the dealer's own time zone.
  def self.refresh_all!
    includes(:company).find_each do |sale|
      sale.apply!
    rescue StandardError => e
      Rails.logger.error("[StorewideSale] company #{sale.company_id}: #{e.class} #{e.message}")
    end
  end

  # The sale a new deal sheet starts with: the one on the home, or for a home
  # to order, the one on its builder. Nil when the storewide sale is not it.
  def self.for_deal(company, variant:, vehicle: nil)
    sale = company.storewide_sale
    return nil unless sale&.running?
    return (sale if vehicle.special_discount_source == 'storewide' && vehicle.special_discount_enabled) if vehicle

    sale if sale.covers_manufacturer?(variant&.manufacturer)
  end

  private

  # Dollars off must leave a price. A percent always does, and a price book
  # home is checked when its price is worked out.
  def fits?(vehicle)
    return true if percent?

    base = vehicle.msrp.to_f.positive? ? vehicle.msrp.to_f : vehicle.sale_price.to_f
    base.zero? || base > discount_value.to_f
  end

  def tidy
    self.label = label.to_s.squish.presence
    self.makes = Array(makes).map { |m| m.to_s.squish }.reject(&:blank?).uniq(&:downcase)
  end

  def ends_after_it_starts
    errors.add(:ends_on, 'must be on or after the day the sale starts') if starts_on && ends_on && ends_on < starts_on
  end
end
