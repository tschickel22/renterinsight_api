# frozen_string_literal: true

# Which revenue account a line sold with a home goes to, when no account
# mapping says otherwise. Deal closing (DealAccountingService) and stand-alone
# invoice posting (InvoicePostingService) both ask here, so a setup or a doc
# fee lands on the same account whether it was billed on the deal or on an
# invoice of its own.
#
# Accounts are found by name because account numbers differ between charts
# (4300 Delivery & Setup Income on the default chart, 4100 Setup & Delivery
# Revenue on others).
module Accounting
  module SaleLineRevenue
    module_function

    # A back-end F&I product: tagged category product (the deal sheet's
    # convention) or named like one.
    def fi_line?(name:, product_type: nil, category: nil)
      category = category.to_s.downcase.presence
      return true if category == 'product'
      return false if category.present?

      "#{product_type} #{name}" =~ /warranty|insurance|\bgap\b|service contract|reserve/i ? true : false
    end

    # Land, a doc fee, or anything else sold with the home (delivery and set,
    # skirting, a porch, labor). nil when the chart has no account by that
    # name; the caller then uses its default sales revenue account.
    def account_for(company:, name:, category: nil)
      name = name.to_s
      category = category.to_s.downcase.presence
      accounts = company.chart_of_accounts.where(account_type: 'revenue', is_active: [true, nil])
                        .where(is_header: [false, nil]).order(:account_number).to_a
      pick = ->(re) { accounts.detect { |a| a.name =~ re } }
      if category == 'land' || name =~ /\b(land|lot)\b/i
        pick.(/land|lot sales/i)
      elsif name =~ /\bdoc(ument)?\b.*fee|documentation/i
        pick.(/document/i)
      else
        pick.(/deliver|set ?up|setup/i)
      end
    end
  end
end
