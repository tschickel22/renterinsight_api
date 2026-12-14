# frozen_string_literal: true

module Deals
  # The lines a rep adds to a Quick Deal besides the home (Tom, 2026-12-14):
  # typed by hand, or picked from Item Templates and Standard Items. Written the
  # way the deal page writes them (notes tags, source_type), so the Deal Line
  # Items card, Max Advance and the tax rules read them like any other line.
  #
  # A picked item is looked up in this company, and its cost comes from there,
  # never from the browser. Raises QuickStart::Problem on a bad line, so a
  # price the rep typed is never quietly lost.
  class ExtraLines
    KEYS = %i[template_id allowance_id name price quantity taxable].freeze
    MAX_LINES = 50

    def self.add(deal, company:, lines:)
      new(deal, company).add(lines)
    end

    def initialize(deal, company)
      @deal = deal
      @company = company
    end

    def add(lines)
      rows = attributes_of(lines)
      return if rows.empty?

      rows.each { |attrs| @deal.deal_products.create!(attrs) }

      # As a save on the deal page does: the state's home sale tax rules, then
      # the contract total.
      Tax::DealLines.new(@deal.reload).apply!
      Deals::ContractTotals.refresh!(@deal.reload)
    end

    # The lines, unsaved. Quick Deal's tax figure is worked out from the same ones.
    def attributes_of(lines)
      rows = Array(lines).map { |line| line.to_h.symbolize_keys }.reject { |row| blank_row?(row) }
      raise QuickStart::Problem, "A quick deal takes up to #{MAX_LINES} extra items." if rows.size > MAX_LINES

      state = Tax::DealTax.taxing_state(@deal)
      rows.map { |row| attributes_for(row, state) }
    end

    private

    def blank_row?(row)
      row[:name].blank? && row[:price].blank? && row[:template_id].blank? && row[:allowance_id].blank?
    end

    def attributes_for(row, state)
      item = picked_item(row)
      name = row[:name].to_s.strip.presence || item&.name
      raise QuickStart::Problem, 'Give each extra item a name.' if name.blank?

      price = number(row[:price], "Enter a price for #{name}.")
      quantity = row[:quantity].blank? ? 1 : number(row[:quantity], "Enter a whole number of #{name}.")
      raise QuickStart::Problem, "Enter a whole number of #{name}." unless quantity.positive? && quantity == quantity.to_i

      taxable = ActiveModel::Type::Boolean.new.cast(row[:taxable]) == true
      attrs = {
        product_name: name,
        product_sku: "CUSTOM-#{SecureRandom.hex(4)}",
        quantity: quantity.to_i,
        unit_price: price,
        cost: cost_of(item),
        discount: 0,
        discount_type: 'fixed',
        tax: taxable ? (price * quantity * tax_rate / 100).round(2) : 0,
        source_type: source_of(item),
        notes: notes_for(item, taxable)
      }
      # A new line the state's Items not taxed list names starts untaxed.
      Tax::NoTaxList.products_attrs(@deal, attrs, {}, state: state)
    end

    def picked_item(row)
      if row[:template_id].present?
        @company.package_templates.active.find_by(id: row[:template_id])
      elsif row[:allowance_id].present?
        @company.company_allowance_defaults.active.find_by(id: row[:allowance_id])
      else
        return nil
      end || raise(QuickStart::Problem, 'One of the items picked is not in your templates any more.')
    end

    def cost_of(item)
      case item
      when PackageTemplate then item.cost.to_d
      when CompanyAllowanceDefault then item.dealer_cost.to_d
      else 0
      end
    end

    def source_of(item)
      case item
      when PackageTemplate then 'template'
      when CompanyAllowanceDefault then 'standard_item'
      end
    end

    def notes_for(item, taxable)
      source = source_of(item)
      [template_notes(item), "category:#{category_of(item)}", ("source:#{source}" if source),
       ("allowance:#{item.id}" if source == 'standard_item'), ('taxable:no' unless taxable)].compact_blank.join(', ')
    end

    # A template keeps its category in its description, as [category:service].
    CATEGORY_TAG = /\s*\[category:(\w+)\]\s*/

    def category_of(item)
      return 'service' if item.is_a?(CompanyAllowanceDefault)

      # Never 'home': that would make it the deal's home line.
      tag = item.is_a?(PackageTemplate) ? item.description.to_s[CATEGORY_TAG, 1] : nil
      tag && !%w[home land].include?(tag) ? tag : 'fee'
    end

    def template_notes(item)
      item.description.to_s.sub(CATEGORY_TAG, '').strip.presence if item.is_a?(PackageTemplate)
    end

    def number(raw, message)
      BigDecimal(raw.to_s.delete('$,').strip)
    rescue ArgumentError
      raise QuickStart::Problem, message
    end

    def tax_rate
      @tax_rate ||= HomeLine.new(@deal, @company).tax_rate
    end
  end
end
