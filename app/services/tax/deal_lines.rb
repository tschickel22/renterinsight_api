# frozen_string_literal: true

module Tax
  # Sales tax on a home sale's lines when the deal has no Deal Sheet (backlog
  # E119). The Products tab used to put a flat rate on each line while
  # approval posted the state's rules (Tax::DealTax), so a Florida deal could
  # show one tax and post another. This works out the tax the way approval
  # does and spreads it over the taxable lines in proportion to their price,
  # so Products, the deal, its invoice and the books all carry the same tax.
  #
  # A deal with a LIVE Deal Sheet reprices the sheet instead, which does the
  # same for the sheet's lines. A won or posted deal keeps the tax it closed
  # with, and a deal that is not a home sale keeps its per-line rates.
  class DealLines
    def self.refresh!(deal)
      build = deal.home_build
      if build
        return if build.locked? || deal.cost_snapshotted? || Agreements::DealSheetLock.edit_problem(build)

        Truebuild::DealBuild.new(build).reprice!
      else
        new(deal).apply!
        # The lines, the tax or the trade moved: what the buyer owes moves with them.
        Deals::ContractTotals.refresh!(deal)
      end
    rescue StandardError => e
      Rails.logger.error("[Tax::DealLines] deal #{deal.id}: #{e.class} #{e.message}")
      nil
    end

    def initialize(deal)
      @deal = deal
    end

    def applies?
      return false if @deal.home_build || @deal.gl_posted? || @deal.cost_snapshotted?
      return false unless AccountingSettings.for_company(@deal.company).sales_tax_enabled

      Tax::DealTax.home_sale?(@deal)
    end

    # The tax result for the deal's lines as they stand (Tax::DealTax#call).
    # untaxed: { deal_product_id => true/false } to work out the tax as if
    # those lines were (un)taxed, writing nothing (Tax::NoTaxReapply's preview).
    # lines: the lines of a deal that is not saved yet (Deals::QuickStartTax).
    def result(untaxed: nil, lines: nil)
      # The county from the address the state's rule names, unless the rep picked one.
      Tax::CountyLookup.sync!(@deal) if lines.nil? && untaxed.nil? && applies?
      lines ||= @deal.deal_products.reload.to_a
      home = @deal.home_line_item
      taxed = lines.reject { |dp| untaxed&.key?(dp.id) ? untaxed[dp.id] : untaxed?(dp) }.sum { |dp| net(dp) }
      Tax::DealTax.new(deal: @deal, selling_price: [taxed, 0].max, trade: @deal.try(:trade_allowance) || 0,
                       cost_basis: @deal.try(:landed_cost) || 0,
                       used: (home && @deal.try(:vehicle))&.condition.to_s.casecmp?('used')).call
    end

    # Writes the tax onto the lines and the deal. Returns the result, or nil
    # when the deal is not one this applies to.
    def apply!
      return nil unless applies?

      tax = result
      collected = tax[:collected].to_d
      lines = @deal.deal_products.reload.to_a
      taxable = lines.reject { |dp| untaxed?(dp) || net(dp).zero? }
      base = taxable.sum { |dp| net(dp) }
      shares = taxable.to_h { |dp| [dp, base.nonzero? ? (collected * net(dp) / base).round(2) : 0.to_d] }
      # Rounding lands on the home line.
      anchor = taxable.find(&:home_line_item?) || taxable.first
      shares[anchor] += collected - shares.values.sum if anchor
      ActiveRecord::Base.transaction do
        (lines - taxable).each { |dp| dp.update!(tax: 0) unless dp.tax.to_d.zero? }
        shares.each { |dp, amount| dp.update!(tax: amount) if dp.tax.to_d != amount }
        rates = tax[:rates] || {}
        collects = tax[:payer] == 'dealer_collects'
        @deal.update_columns(tax_amount: collected, total_tax_amount: collected,
                             state_tax_rate: collects ? rates[:state] : nil, county_tax_rate: collects ? rates[:county] : nil,
                             city_tax_rate: collects ? rates[:city] : nil,
                             value: @deal.deal_products.reload.sum(:total), updated_at: Time.current)
      end
      tax
    end

    # Marked not taxable in Products, the home included. Everything else on a
    # home sale is part of the taxed price, the way approval counts it.
    def untaxed?(dp) = dp.notes.to_s.include?('taxable:no')

    private

    def net(dp)
      subtotal = dp.quantity.to_i * dp.unit_price.to_d
      off = dp.discount_type == 'percentage' ? subtotal * dp.discount.to_d / 100 : dp.discount.to_d
      (subtotal - off).round(2)
    end
  end
end
