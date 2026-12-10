# frozen_string_literal: true

module Deals
  # The contract total and unpaid balance of a deal with no Deal Sheet
  # (Coastal Breeze, 2026-12-10). A Deal Sheet writes both from its totals;
  # without one they stayed 0, so a $165,000 home less a $20,000 trade read
  # $0 owed on the deal while the purchase agreement printed $149,950.
  #
  # The same figures the sheet and the Form 500 work out:
  #   contract total = the lines with their tax, less the trade allowance,
  #                    plus the payoff still owed on the trade
  #   unpaid balance = contract total, less the contract's down payment and
  #                    any additional payment (never the deposit)
  #
  # A deal with a LIVE Deal Sheet is the sheet's to write, and a won or posted
  # deal keeps what it closed with.
  class ContractTotals
    def self.refresh!(deal)
      new(deal).refresh!
    rescue StandardError => e
      Rails.logger.error("[Deals::ContractTotals] deal #{deal.id}: #{e.class} #{e.message}")
      nil
    end

    def initialize(deal)
      @deal = deal
    end

    # A deal with no lines has nothing to work it out from: demo and imported deals
    # carry a total typed or loaded on the deal itself, which is kept.
    def applies?
      @deal.home_build.nil? && !@deal.cost_snapshotted? && !@deal.gl_posted? && @deal.deal_products.exists?
    end

    def figures
      lines = @deal.deal_products.reload.sum(:total).to_d
      contract = [lines - @deal.trade_allowance.to_d + @deal.trade_payoff.to_d, 0].max.round(2)
      unpaid = (contract - @deal.contract_down_payment.to_d - @deal.try(:additional_payment).to_d).round(2)
      { total_amount: contract, unpaid_balance: unpaid }
    end

    def refresh!
      return nil unless applies?

      f = figures
      return f if @deal.total_amount.to_d == f[:total_amount] && @deal.unpaid_balance.to_d == f[:unpaid_balance]

      @deal.update_columns(f.merge(updated_at: Time.current))
      f
    end
  end
end
