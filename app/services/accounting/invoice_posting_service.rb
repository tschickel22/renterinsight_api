# frozen_string_literal: true

module Accounting
  class InvoicePostingService
    def initialize(invoice)
      @invoice = invoice
      @company = invoice.company
    end

    def post!
      # Carried over by a QuickBooks switch: the opening entry holds its AR.
      return if @invoice.try(:accounting_import_id).present?
      # A loan installment is not a sale: it is principal and interest on a
      # loan the loan module carries. Posting it as revenue would book the
      # principal as income on every installment.
      return if @invoice.try(:loan_id).present?
      return unless should_post?
      return if already_posted?
      # A deal's invoice is booked by the deal's closing entry (GL approval
      # debits AR and credits revenue for the sale). Approval then creates the
      # invoice as 'sent', which auto-posted it too, so every approved deal was
      # in AR and revenue twice. Payments on the invoice still post normally
      # and reduce the same AR.
      return if deal_invoice?

      settings = AccountingSettings.for_company(@company)
      ar_account = settings.default_ar_account
      tax_account = settings.default_sales_tax_payable_account

      unless ar_account
        @invoice.record_gl_post_failure!('No Accounts Receivable account is set in Accounting Settings')
        return
      end

      # Every GL line for this invoice must post to the invoice's own location.
      # Falling back to Current.location_id would silently attribute revenue to
      # whichever location the actor happens to have selected — wrong for reports.
      location_id = @invoice.location_id
      unless location_id.present?
        @invoice.record_gl_post_failure!('The invoice has no location')
        return
      end

      failure = nil
      ActiveRecord::Base.transaction do
        je = @company.journal_entries.build(
          entry_date: @invoice.invoice_date || @invoice.created_at.to_date,
          memo: "Invoice #{@invoice.invoice_number} — #{invoice_contact_name}",
          source_type: 'auto',
          source_entity: @invoice,
          posted_by_id: @invoice.try(:created_by_id)
        )

        subtotal = @invoice.subtotal || (@invoice.invoice_items.sum(:amount) rescue BigDecimal('0'))
        tax_amount = @invoice.tax_amount || BigDecimal('0')
        invoice_total = subtotal + tax_amount

        if invoice_total > 0
          je.journal_entry_lines.build(
            chart_of_account: ar_account,
            debit_amount: invoice_total,
            credit_amount: 0,
            memo: "Invoice #{@invoice.invoice_number}",
            location_id: location_id,
            contact_id: @invoice.try(:contact_id) || @invoice.try(:customer_id)
          )
        end

        revenue_lines = build_revenue_lines
        revenue_lines.each do |revenue_account_id, line_data|
          je.journal_entry_lines.build(
            chart_of_account_id: revenue_account_id,
            debit_amount: 0,
            credit_amount: line_data[:amount],
            memo: line_data[:memo],
            location_id: location_id,
            department: line_data[:department],
            deal_id: line_data[:deal_id],
            project_id: invoice_project_id,
            vehicle_id: line_data[:vehicle_id],
            contact_id: @invoice.try(:contact_id) || @invoice.try(:customer_id)
          )
        end

        # Prefer per-TaxCode credit lines so state/county/city/etc post to
        # their configured liability accounts. Falls back to a single lump
        # credit to the default tax-payable account when the invoice has no
        # snapshots (legacy tax_rate path or no TaxCodes configured).
        tax_buckets = tax_credit_buckets(default_account: tax_account)
        tax_buckets.each do |account, breakdown|
          je.journal_entry_lines.build(
            chart_of_account: account,
            debit_amount: 0,
            credit_amount: breakdown[:amount],
            memo: breakdown[:memo],
            location_id: location_id
          )
        end

        unless je.save
          failure = je.errors.full_messages.join(', ')
          raise ActiveRecord::Rollback
        end

        Rails.logger.info("[Accounting] Posted invoice #{@invoice.id} → JE #{je.entry_number}")
        je
      end.tap do |posted|
        # Recorded outside the rolled-back transaction so the reason survives.
        posted ? @invoice.clear_gl_post_failure! : @invoice.record_gl_post_failure!(failure || 'Journal entry was not created')
      end
    end

    private

    # The invoice for the deal's sale itself, which the closing entry books.
    # DealInvoiceService sets `source: deal` (so source_type reads 'Deal', not
    # 'deal_close') and the deal's deal_invoice_id. Other invoices merely linked
    # to a deal (extra work billed later) are not in the closing entry and post.
    def deal_invoice?
      return true if @invoice.source_type.to_s.in?(%w[Deal deal_close])
      return false if @invoice.deal_id.blank?

      Deal.where(id: @invoice.deal_id, deal_invoice_id: @invoice.id).exists?
    end

    # An invoice billed from a project (an installer billing its dealer for a
    # linked job, E68) puts its revenue on that project, so the job's revenue
    # sits beside its cost in the books. AR stays untagged, like AP on bills.
    def invoice_project_id
      @invoice.source_id if @invoice.source_type == 'Project'
    end

    def should_post?
      settings = AccountingSettings.for_company(@company)
      settings&.auto_post_invoices
    end

    def already_posted?
      @company.journal_entries.where(
        source_entity_type: 'Invoice',
        source_entity_id: @invoice.id,
        is_void: false
      ).exists?
    end

    def invoice_contact_name
      if @invoice.respond_to?(:contact) && @invoice.contact
        "#{@invoice.contact.try(:first_name)} #{@invoice.contact.try(:last_name)}".strip
      elsif @invoice.respond_to?(:customer_name)
        @invoice.customer_name
      else
        "Customer"
      end
    end

    # Groups tax credit lines by chart_of_account. When invoice line items
    # have TaxCode snapshots, each snapshot's tax_code.chart_of_account_id
    # decides the bucket; otherwise everything falls into a single bucket
    # against the company's default sales-tax-payable account.
    def tax_credit_buckets(default_account:)
      # A home sale taxed by the state's rules (E119): the state, county and
      # city amounts go to their own tax accounts, as a deal's would.
      slots = @invoice.try(:tax_detail).is_a?(Hash) ? @invoice.tax_detail['slots'] : nil
      if slots.is_a?(Hash)
        accounts = AccountingSettings.for_company(@invoice.company).tax_accounts
        buckets = {}
        %w[state county city].each do |slot|
          amount = BigDecimal(slots[slot].to_s.presence || '0')
          account = accounts[slot.to_sym] || default_account
          next unless amount.positive? && account

          b = buckets[account] ||= { amount: BigDecimal('0'), memo_parts: [] }
          b[:amount] += amount
          b[:memo_parts] << "#{slot} tax"
        end
        buckets.each_value { |b| b[:memo] = "Sales tax (#{b.delete(:memo_parts).join(', ')}): Invoice #{@invoice.invoice_number}" }
        return reconcile_to_invoice_tax(buckets) if buckets.any?
      end

      snapshots = InvoiceItemTax.includes(:tax_code)
                                .joins(:invoice_item)
                                .where(invoice_items: { invoice_id: @invoice.id })

      # No per-line snapshots — fall back to the invoice's aggregate tax_amount
      # posted to the default liability account.
      if snapshots.none?
        tax_amount = @invoice.tax_amount || BigDecimal('0')
        return {} unless tax_amount > 0 && default_account
        return {
          default_account => {
            amount: tax_amount,
            memo:   "Sales tax — Invoice #{@invoice.invoice_number}"
          }
        }
      end

      buckets = {}
      snapshots.each do |snap|
        account = snap.tax_code.chart_of_account || default_account
        next unless account

        buckets[account] ||= { amount: BigDecimal('0'), memo_parts: [] }
        buckets[account][:amount] += snap.computed_amount
        buckets[account][:memo_parts] << snap.tax_code.name
      end

      buckets.each_value do |b|
        b[:memo] = "Sales tax (#{b[:memo_parts].uniq.first(3).join(', ')}) — Invoice #{@invoice.invoice_number}"
        b.delete(:memo_parts)
      end

      buckets = buckets.reject { |_acct, b| b[:amount] <= 0 }
      reconcile_to_invoice_tax(buckets)
    end

    # The invoice's tax is rounded per line item; the snapshots are 4-decimal
    # amounts summed per liability account. Posted as-is they could differ by
    # a cent from the AR debit (subtotal + invoice tax), the entry failed to
    # balance, and the invoice never reached the ledger. Round each bucket to
    # cents and put any remaining cent on the largest one, so the tax credits
    # always add up to exactly the tax on the invoice.
    def reconcile_to_invoice_tax(buckets)
      return buckets if buckets.empty?

      buckets.each_value { |b| b[:amount] = b[:amount].round(2) }
      target = (@invoice.tax_amount || BigDecimal('0')).round(2)
      diff = target - buckets.values.sum { |b| b[:amount] }
      unless diff.zero?
        largest = buckets.max_by { |_acct, b| b[:amount] }.last
        largest[:amount] += diff
      end

      buckets.reject { |_acct, b| b[:amount] <= 0 }
    end

    # With no line or Location mapping, a line sold with a home (setup and
    # delivery, skirting, labor, land, a doc fee) goes to the revenue account
    # deal closing would credit for it, found by name the same way
    # (Accounting::SaleLineRevenue). Before this every stand-alone invoice
    # line landed on the default sales revenue account (Tom, 2026-12-09).
    # The home itself, a down payment and F&I products stay on the default.
    # Service ticket and warranty claim invoices are service revenue, not a
    # home sale, so they keep their mapping or the default.
    def sale_line_account(item)
      return nil if @invoice.source_type.to_s.in?(%w[ServiceTicket WarrantyClaim])
      return nil if item.try(:item_type).to_s.in?(%w[inventory down_payment])
      return nil if item.try(:category).to_s == 'home'
      return nil if item.try(:itemable_type).to_s.in?(%w[Vehicle Part])
      return nil if Accounting::SaleLineRevenue.fi_line?(name: item.try(:description), category: item.try(:category))

      Accounting::SaleLineRevenue.account_for(company: @company, name: item.try(:description), category: item.try(:category))
    end

    def build_revenue_lines
      settings = AccountingSettings.for_company(@company)
      default_revenue = settings.default_sales_revenue_account

      grouped = {}

      if @invoice.respond_to?(:invoice_items) && @invoice.invoice_items.any?
        @invoice.invoice_items.each do |item|
          entity = item.try(:vehicle) || item.try(:service_ticket) || item
          revenue_account = AccountLinkResolver.resolve(
            company: @company,
            entity: entity,
            purpose: 'revenue',
            location_id: @invoice.location_id
          ) || sale_line_account(item) || default_revenue

          next unless revenue_account

          account_id = revenue_account.id
          grouped[account_id] ||= { amount: BigDecimal('0'), memo: [], department: nil, deal_id: nil, vehicle_id: nil }
          grouped[account_id][:amount] += (item.try(:total) || item.try(:amount) || BigDecimal('0'))
          grouped[account_id][:memo] << item.try(:description)
          grouped[account_id][:deal_id] ||= item.try(:deal_id)
          grouped[account_id][:vehicle_id] ||= item.try(:vehicle_id)
        end
      else
        if default_revenue
          subtotal = @invoice.subtotal || @invoice.try(:total) || BigDecimal('0')
          tax = @invoice.try(:tax_amount) || BigDecimal('0')
          grouped[default_revenue.id] = {
            amount: subtotal - tax,
            memo: ["Invoice #{@invoice.invoice_number}"],
            department: nil,
            deal_id: @invoice.try(:deal_id),
            vehicle_id: @invoice.try(:vehicle_id)
          }
        end
      end

      grouped.each do |_id, data|
        data[:memo] = data[:memo].compact.uniq.first(3).join('; ')
      end

      grouped
    end
  end
end
