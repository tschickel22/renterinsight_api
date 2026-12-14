# frozen_string_literal: true

module Accounting
  class DealAccountingService
    def initialize(deal)
      @deal = deal
      @company = deal.company
    end

    def calculate_profitability!
      # GP figures come from the single canonical method (Deal#front_gross), which sources
      # cost from the vehicle (live while open, snapshot once closed). We persist only the
      # derived totals used by raw-column readers; front/total gross themselves are always
      # recomputed by the model methods. Net = total gross − commission − carrying costs
      # (floor-plan interest + delivery), which are period costs that reduce net, not gross.
      total_gross = @deal.total_gross
      @deal.net_deal_profit = total_gross - (@deal.commission_amount || 0) - @deal.carrying_costs
      @deal.save!

      profitability_summary
    end

    def post_closing_entries!(user: nil)
      return { error: 'Deal is not closed/won' } unless deal_is_closed?
      return { error: 'Already posted to GL' } if @deal.gl_posted?
      if (problem = missing_cost_problem)
        return { error: problem, code: 'cost_not_entered' }
      end
      if (problem = missing_trade_account_problem)
        return { error: problem, code: 'trade_account_missing' }
      end

      posting_service = ManualPostingService.new(@company)

      ActiveRecord::Base.transaction do
        lines = closing_lines
        if lines.any?
          je = posting_service.post_complex!(
            lines: lines,
            memo: "Deal closing — #{deal_description}",
            entry_date: deal_close_date,
            source_entity: @deal,
            posted_by: user
          )

          if je
            @deal.update!(gl_posted: true, gl_posted_at: Time.current, gl_journal_entry_id: je.id)
            tax_result = post_sales_tax_entries!(user: user)
            { success: true, journal_entry: je, lines_count: lines.count, tax: tax_result }
          else
            raise ActiveRecord::Rollback, "Failed to create journal entry"
          end
        else
          { success: true, message: 'No GL lines to post (missing account configuration)' }
        end
      end
    end

    # A home sold with no cost behind it would post revenue with no COGS line,
    # leave the unit in inventory, and pay commission on the whole selling price.
    # The first two can be fixed by a journal entry later; the commission cannot.
    # So every posting path (approval, Post to GL, auto-post on close) refuses it
    # here, and the approvals queue shows this same sentence on the deal's row.
    # nil when the deal is fine to post.
    def missing_cost_problem
      return nil unless deal_selling_price > 0
      return nil if @deal.cost_entered?

      'This deal has a selling price but no home cost. Enter the cost on the ' \
        "deal's home line or on the home in inventory, then post it. Posting " \
        'without one would record no cost of goods and pay commission on the full price.'
    end

    # Why this deal cannot post as it stands, for the approvals queue, or nil.
    def posting_problem = missing_cost_problem || missing_trade_account_problem

    # A trade with nowhere to go would bill the buyer the full price again.
    def missing_trade_account_problem
      return nil unless AccountingSettings.for_company(@company).default_ar_account
      if trade_allowance.positive? && trade_inventory_account.nil?
        return 'This deal has a trade-in, but there is no home inventory account to put it in. ' \
               'Choose one in Accounting settings, then post it.'
      end
      return nil unless trade_payoff.positive? && TradeInAccounts.payoff(@company).nil?

      'This deal pays off a loan on the trade-in, but there is no accounts payable account to owe it from. ' \
        'Choose one in Accounting settings, then post it.'
    end

    # What the trade takes off what the buyer owes: the allowance, less the loan
    # the dealer pays off. Below 0 when they owe more on it than it is worth.
    def trade_credit = trade_allowance - trade_payoff

    # The lines the closing entry posts for the deal as it stands: revenue, COGS
    # and inventory relief, reconditioning, the trade-in and the deal's other
    # line items. Posts nothing; post_closing_entries! posts them
    # and post_change_adjustment! posts the difference a change makes to them.
    def closing_lines
      settings = AccountingSettings.for_company(@company)
      ar_account = settings.default_ar_account
      lines = []
      deal_location_id = @deal.try(:location_id)

      selling_price = deal_selling_price
      # PRODUCT cost relieved to COGS = vehicle structured cost (close-time snapshot) +
      # reconditioning, from the SAME snapshot GP uses, so the COGS product cost and GP's
      # product component can never drift. Floor-plan interest and delivery/setup are
      # PERIOD costs — included in the GP margin view but NEVER posted to COGS/inventory.
      home_cost = (@deal.vehicle_landed_cost || @deal.home_cost || BigDecimal('0')).to_d
      recon_cost = (@deal.reconditioning_cost || BigDecimal('0')).to_d
      recon_cogs = @company.chart_of_accounts.find_by(account_number: '5110')
      recon_wip  = @company.chart_of_accounts.find_by(account_number: '1240')
      # Reconditioning relieves its own WIP account when that pair is configured;
      # otherwise it was capitalized into the unit's inventory value, so fold it into the
      # main COGS/inventory relief. Either path keeps the COGS debit == vehicle + recon —
      # recon is never silently dropped from COGS.
      recon_dedicated = recon_cost > 0 && recon_cogs && recon_wip
      folded_recon = recon_dedicated ? BigDecimal('0') : recon_cost

      revenue_account = AccountLinkResolver.resolve(company: @company, entity: @deal, purpose: 'revenue',
                                                    location_id: deal_location_id) ||
                        settings.default_sales_revenue_account

      if selling_price > 0
        if revenue_account && ar_account
          lines << { chart_of_account_id: ar_account.id, debit_amount: selling_price, credit_amount: 0,
                     memo: "Deal revenue — #{deal_description}", location_id: deal_location_id,
                     department: deal_department, deal_id: @deal.id,
                     vehicle_id: @deal.try(:vehicle_id), contact_id: @deal.try(:contact_id) || @deal.try(:lead_id) }
          lines << { chart_of_account_id: revenue_account.id, debit_amount: 0, credit_amount: selling_price,
                     memo: "Deal revenue — #{deal_description}", location_id: deal_location_id,
                     department: deal_department, deal_id: @deal.id,
                     vehicle_id: @deal.try(:vehicle_id) }
        end
      end

      cogs_relief = home_cost + folded_recon
      if cogs_relief > 0
        cogs_account = AccountLinkResolver.resolve(company: @company, entity: @deal, purpose: 'cogs',
                                                   location_id: deal_location_id) ||
                       settings.default_cogs_account
        inventory_account = TradeInAccounts.home_inventory(@company, used: @deal.try(:vehicle)&.condition.to_s.casecmp?('used'))

        if cogs_account && inventory_account
          lines << { chart_of_account_id: cogs_account.id, debit_amount: cogs_relief, credit_amount: 0,
                     memo: "COGS — #{deal_description}", location_id: deal_location_id,
                     department: deal_department, deal_id: @deal.id,
                     vehicle_id: @deal.try(:vehicle_id) }
          lines << { chart_of_account_id: inventory_account.id, debit_amount: 0, credit_amount: cogs_relief,
                     memo: "Inventory relief — #{deal_description}", location_id: deal_location_id,
                     department: deal_department, deal_id: @deal.id,
                     vehicle_id: @deal.try(:vehicle_id) }
        end
      end

      if recon_dedicated
        lines << { chart_of_account_id: recon_cogs.id, debit_amount: recon_cost, credit_amount: 0,
                   memo: "Reconditioning — #{deal_description}", location_id: deal_location_id,
                   department: deal_department, deal_id: @deal.id }
        lines << { chart_of_account_id: recon_wip.id, debit_amount: 0, credit_amount: recon_cost,
                   memo: "Reconditioning — #{deal_description}", location_id: deal_location_id,
                   department: deal_department, deal_id: @deal.id }
      end

      # No floor plan payoff here. The lender's advance is never booked to the
      # floor plan liability, and the payoff leaves the bank as a line in the
      # bank feed, so booking it at approval would drive 2110 negative and
      # count the cash twice once that line is categorized. The dealer books
      # it by categorizing the payoff bank line to the floor plan account
      # (Tom, 2026-11-24). Interest already stops when the home is sold.

      # The deal's other line items. The home line is the selling price posted
      # above, so it is left out here, and each line counts before tax: the
      # sales tax entries post the tax.
      fi_products = (@deal.try(:deal_products) || []).reject(&:home_line_item?)
      fi_products.each do |product|
        product_revenue = pre_tax(product)
        # A negative line is a discount or credit on the sale: it comes back off
        # revenue and off what the buyer owes, so the books match the deal.
        if product_revenue.negative?
          if revenue_account && ar_account
            credit = -product_revenue
            memo = "Discount: #{product.try(:product_name) || product.try(:name)}, #{deal_description}"
            lines << { chart_of_account_id: revenue_account.id, debit_amount: credit, credit_amount: 0, memo: memo,
                       location_id: deal_location_id, department: deal_department, deal_id: @deal.id,
                       vehicle_id: @deal.try(:vehicle_id) }
            lines << { chart_of_account_id: ar_account.id, debit_amount: 0, credit_amount: credit, memo: memo,
                       location_id: deal_location_id, department: deal_department, deal_id: @deal.id,
                       vehicle_id: @deal.try(:vehicle_id), contact_id: @deal.try(:contact_id) || @deal.try(:lead_id) }
          end
          next
        end
        next if product_revenue.zero?

        # F&I products go to their F&I accounts. Everything else the buyer pays
        # for with the home (delivery and set, skirting, a porch, a doc fee,
        # land) is part of the sale, not F&I: it used to fall through to 4110
        # Extended Warranty Revenue and be marked department fi (E99 video
        # click-through, 2026-11-10; no production deal had posted one yet).
        fi = fi_line?(product)
        line_account = fi ? (resolve_fi_account(product) || @company.chart_of_accounts.find_by(account_number: '4110'))
                          : (sale_line_revenue_account(product) || revenue_account)
        label = product.try(:name) || product.try(:product_name) || product.try(:product_type)
        line_memo = fi ? "F&I: #{label} — #{deal_description}" : "#{label} — #{deal_description}"
        department = fi ? 'fi' : deal_department

        if line_account && ar_account
          lines << { chart_of_account_id: ar_account.id, debit_amount: product_revenue, credit_amount: 0,
                     memo: line_memo, location_id: deal_location_id, department: department, deal_id: @deal.id }
          lines << { chart_of_account_id: line_account.id, debit_amount: 0, credit_amount: product_revenue,
                     memo: line_memo, location_id: deal_location_id, department: department, deal_id: @deal.id }
        end
      end

      lines.concat(trade_lines(ar_account, deal_location_id))

      # Commission is not in the closing entry. It is booked once, right
      # after approval, from what the deal's commission payments add up to
      # (Accounting::DealCommissionAccrual). Booking it here too counted it
      # twice whenever the deal already had a commission amount.
      lines
    end

    def post_sales_tax_entries!(user: nil)
      plan = sales_tax_plan
      return { success: true, skipped: plan[:skipped], entries: [], total_tax: BigDecimal('0') } if plan[:skipped]

      posting_service = ManualPostingService.new(@company)
      entries = []
      je_ids = []
      total_tax = BigDecimal('0')

      plan[:slots].each do |slot|
        je = posting_service.post_simple!(
          debit_account: plan[:ar_account],
          credit_account: slot[:account],
          amount: slot[:amount],
          memo: "Sales tax (#{slot[:slot].to_s.capitalize}) — #{deal_description}",
          entry_date: deal_close_date,
          source_entity: @deal,
          location_id: @deal.try(:location_id),
          department: deal_department,
          contact_id: @deal.try(:contact_id) || @deal.try(:lead_id),
          deal_id: @deal.id,
          vehicle_id: @deal.try(:vehicle_id),
          posted_by: user
        )

        next unless je

        entries << { jurisdiction: slot[:slot], rate: slot[:rate], amount: slot[:amount], journal_entry_id: je.id }
        je_ids << je.id
        total_tax += slot[:amount]
      end

      rates = plan[:rates]
      @deal.update!(
        delivery_state: plan[:state_code],
        state_tax_rate: rates[:state],
        county_tax_rate: rates[:county],
        city_tax_rate: rates[:city],
        total_tax_amount: total_tax,
        tax_posted: entries.any?,
        tax_journal_entry_ids: ((@deal.tax_journal_entry_ids || []) + je_ids).uniq
      )

      { success: true, entries: entries, total_tax: total_tax }
    end

    # The sales tax lines post_sales_tax_entries! posts, as closing_lines gives them.
    # The sales tax approval will post, for the approval screen's preview: the
    # state it is taxed in, each slot's rate and amount, or why none posts.
    def sales_tax_preview
      plan = sales_tax_plan
      if plan[:skipped]
        # Nothing taxed because everything is marked not taxable: still show the approver why.
        shown = plan[:skipped] == 'no_selling_price' ? untaxed_lines : []
        return { skipped: plan[:skipped], state_code: deal_state_code, slots: [], total: 0.0, untaxed_lines: shown }
      end

      slots = plan[:slots].map { |s| { slot: s[:slot], rate: s[:rate].to_f, amount: s[:amount].to_f } }
      { skipped: nil, state_code: plan[:state_code], rates: plan[:rates].transform_values(&:to_f),
        slots: slots, total: slots.sum { |s| s[:amount] }.round(2), untaxed_lines: untaxed_lines }
    end

    # Lines the approver should look at before tax posts: a discount or other
    # line with no tax on it, and a home marked not taxable (no tax posts on
    # it). A document fee is left out: it is routinely untaxed.
    def untaxed_lines
      (@deal.try(:deal_products) || []).filter_map do |product|
        amount = pre_tax(product)
        home = product.home_line_item?
        flagged = home ? product.notes.to_s.include?('taxable:no') : (product.tax.to_d.zero? && !amount.zero? && !Deal.doc_fee_name?(product.product_name))
        next unless flagged

        { name: product.product_name, amount: amount.to_f, kind: home ? 'home' : (amount.negative? ? 'discount' : 'line') }
      end
    end

    def sales_tax_lines
      plan = sales_tax_plan
      return [] if plan[:skipped]

      plan[:slots].flat_map do |slot|
        line = { location_id: @deal.try(:location_id), department: deal_department, deal_id: @deal.id,
                 vehicle_id: @deal.try(:vehicle_id), memo: "Sales tax (#{slot[:slot].to_s.capitalize}) — #{deal_description}" }
        [line.merge(chart_of_account_id: plan[:ar_account].id, debit_amount: slot[:amount], credit_amount: 0),
         line.merge(chart_of_account_id: slot[:account].id, debit_amount: 0, credit_amount: slot[:amount])]
      end
    end

    # A change the buyers signed after the deal was posted (a Deal Sheet change
    # order). `before` is posting_lines from before the change; this posts the
    # difference to what the deal posts now, dated today, so the GL follows the
    # deal without reopening the closed entry. Nil when nothing moved.
    def post_change_adjustment!(before:, memo:, user: nil)
      return nil unless @deal.gl_posted?

      delta = Hash.new(0.to_d)
      sample = {}
      [[before, -1], [posting_lines, 1]].each do |lines, sign|
        lines.each do |l|
          key = [l[:chart_of_account_id], l[:department], l[:location_id]]
          delta[key] += sign * (l[:debit_amount].to_d - l[:credit_amount].to_d)
          sample[key] ||= l
        end
      end
      now = posting_lines
      lines = delta.reject { |_, amount| amount.round(2).zero? }.map do |key, amount|
        amount = amount.round(2)
        sample[key].slice(:chart_of_account_id, :location_id, :department, :deal_id, :vehicle_id)
                   .merge(debit_amount: [amount, 0].max, credit_amount: [-amount, 0].max, memo: "#{memo}: #{deal_description}")
      end
      return nil if lines.empty?

      je = ManualPostingService.new(@company).post_complex!(lines: lines, memo: "#{memo}: #{deal_description}",
                                                             entry_date: Date.current, source_entity: @deal, posted_by: user)
      raise ActiveRecord::RecordInvalid.new(@deal), 'The change could not be posted to the GL' unless je

      # The invoice bills total_tax_amount: when the tax moved, it follows the books.
      tax_now = tax_in(now)
      @deal.update_columns(total_tax_amount: tax_now, tax_posted: tax_now.positive?) unless tax_now == tax_in(before)

      je
    end

    # Everything the deal posts: the closing entry and its sales tax.
    def posting_lines
      closing_lines + sales_tax_lines
    end

    def profitability_summary
      selling_price = @deal.try(:selling_price) || @deal.try(:amount) || @deal.try(:total_amount) || BigDecimal('0')
      vehicle = @deal.try(:vehicle)
      owner = @deal.try(:owner) || @deal.try(:user)

      # Delegate to the SINGLE canonical method. Front gross sources cost from the vehicle
      # (live while open, snapshot once closed) and excludes pack (a holdback, not a cost).
      # nil when no cost has been entered — surfaced as a flag rather than a guessed margin.
      landed_cost = @deal.landed_cost
      cost_entered = !landed_cost.nil?
      front_gross = @deal.front_gross

      # Delegate to the canonical model method — back gross is finance_reserve +
      # product_margin (margin), the SAME definition the commission engine and the deal
      # serializer use. Do NOT sum deal_products revenue here (that diverged from canonical).
      back_gross = @deal.back_gross

      # Front side stays nil/flagged when cost isn't entered; otherwise total ties to the
      # canonical Deal#total_gross (= front_gross + back_gross).
      total_gross = cost_entered ? @deal.total_gross : nil

      commission = @deal.try(:commission_amount) || BigDecimal('0')
      # Carrying / period costs (floor-plan interest + delivery) reduce NET profit but not
      # front/total gross — they're costs of holding + delivering the unit, not of selling
      # it, and the GL books them as period expenses (not COGS).
      carrying_costs = @deal.carrying_costs
      net_profit = total_gross.nil? ? nil : (total_gross - commission - carrying_costs)

      {
        deal_id: @deal.id,
        deal_title: @deal.try(:title) || @deal.try(:name),
        deal_number: @deal.try(:deal_number),
        vehicle: vehicle ? {
          id: vehicle.id,
          year: vehicle.try(:year),
          make: vehicle.try(:make),
          model: vehicle.try(:model),
          vin: vehicle.try(:vin),
          stock_number: vehicle.try(:stock_number)
        } : nil,
        salesperson: owner ? {
          id: owner.id,
          name: [owner.try(:first_name), owner.try(:last_name)].compact.join(' ').presence || owner.try(:email)
        } : nil,
        selling_price: selling_price,
        landed_cost: landed_cost,
        cost_entered: cost_entered,
        cost_flag: cost_entered ? nil : 'cost_not_entered',
        front_gross: front_gross,
        commissionable_front_gross: @deal.commissionable_front_gross,
        back_gross: back_gross,
        total_gross: total_gross,
        commission: commission,
        carrying_costs: carrying_costs,
        net_profit: net_profit,
        front_detail: {
          vehicle_cost: @deal.vehicle_landed_cost,
          recon: @deal.reconditioning_cost || 0,
          addon_margin: @deal.front_end_addon_margin,
          pack: @deal.effective_pack_amount # separate holdback, NOT part of front cost
        },
        # Carrying costs detail (reconciles to carrying_costs) — reduces net, not gross.
        carrying_detail: [
          { name: 'Floor Plan Interest', amount: @deal.floor_plan_interest || 0 },
          { name: 'Delivery & Setup',    amount: @deal.delivery_setup_cost || 0 }
        ],
        # Components of back_gross (reconciles to it): finance reserve + product margin.
        back_detail: [
          { name: 'Finance Reserve', amount: @deal.finance_reserve || 0 },
          { name: 'Product Margin',  amount: @deal.product_margin || 0 }
        ],
        gl_posted: @deal.gl_posted?,
        tax: tax_summary
      }
    end

    def tax_summary
      {
        state_rate: @deal.try(:state_tax_rate),
        county_rate: @deal.try(:county_tax_rate),
        city_rate: @deal.try(:city_tax_rate),
        total_tax: @deal.try(:total_tax_amount) || BigDecimal('0'),
        posted: @deal.try(:tax_posted) || false
      }
    end

    private

    # The buyer's trade (Tom, 2026-12-14). They pay part of the price with it, so it
    # comes off what they owe and goes into used home inventory at its allowance.
    # A loan the dealer pays off for them goes back on what they owe, and is owed to
    # their lender until the dealer pays it. Revenue stays the full price. Before
    # this the books and the invoice asked the buyer for the price with no trade off.
    def trade_lines(ar_account, location_id)
      return [] unless ar_account

      trade_pair(trade_inventory_account, ar_account, trade_allowance, 'Trade-in allowance', location_id) +
        trade_pair(ar_account, TradeInAccounts.payoff(@company), trade_payoff, 'Payoff owed on the trade-in', location_id)
    end

    # The traded home is not the home sold, so these lines name no vehicle.
    def trade_pair(debit, credit, amount, memo, location_id)
      return [] unless amount.positive? && debit && credit

      line = { memo: "#{memo}: #{deal_description}", location_id: location_id, department: deal_department, deal_id: @deal.id,
               contact_id: @deal.try(:contact_id) || @deal.try(:lead_id) }
      [line.merge(chart_of_account_id: debit.id, debit_amount: amount, credit_amount: 0),
       line.merge(chart_of_account_id: credit.id, debit_amount: 0, credit_amount: amount)]
    end

    def trade_allowance = @deal.try(:trade_allowance).to_d

    def trade_payoff = @deal.try(:trade_payoff).to_d

    def trade_inventory_account = TradeInAccounts.home_inventory(@company, used: true)

    def deal_selling_price
      @deal.try(:selling_price) || @deal.try(:amount) || @deal.try(:total_amount) || BigDecimal('0')
    end

    # What the deal owes in sales tax and where it posts: { skipped: reason }
    # when it posts none, otherwise the AR account, rates and one slot per
    # jurisdiction ({ slot:, rate:, account:, amount: }).
    def sales_tax_plan
      settings = AccountingSettings.for_company(@company)
      return { skipped: 'sales_tax_disabled' } unless settings.sales_tax_enabled

      state_code = deal_state_code
      return { skipped: 'no_state_code' } if state_code.blank?

      ar_account = settings.default_ar_account
      return { skipped: 'missing_ar_account' } unless ar_account

      selling_price = BigDecimal((@deal.try(:selling_price) || @deal.try(:amount) || @deal.try(:total_amount) || 0).to_s)
      # A home marked not taxable is not taxed (Tom, 2026-12-08: Easy Homesource's
      # sales to Freedom Capital Alliance, D-000008 and D-000009). It used to be
      # taxed anyway with only a warning to the approver.
      selling_price = BigDecimal('0') if home_marked_untaxed?
      taxed_price = selling_price + taxed_other_lines
      return { skipped: 'no_selling_price' } if taxed_price <= 0

      # The taxing state's rules (Tax::DealTax, backlog E45): Indiana taxes 65% of
      # the price after trade, Michigan collects at titling, Ohio has the dealer
      # owe use tax instead. Other states: the whole price, as before.
      tax = Tax::DealTax.new(deal: @deal, selling_price: taxed_price, trade: @deal.try(:trade_allowance) || 0,
                             cost_basis: @deal.landed_cost || 0, used: @deal.try(:vehicle)&.condition.to_s.casecmp?('used')).call
      return { skipped: "not_collected_in_#{tax[:state]}" } if tax[:payer] && tax[:payer] != 'dealer_collects'

      state_code = tax[:state] || state_code
      rates = tax[:rates].present? ? tax[:rates].transform_values { |v| BigDecimal(v.to_s) } : settings.combined_tax_rate(state_code)
      accounts = settings.tax_accounts
      slots = %i[state county city].filter_map do |slot|
        rate = rates[slot] || BigDecimal('0')
        account = accounts[slot]
        next if rate <= 0 || account.nil?

        amount = BigDecimal(tax[:slots][slot].to_s)
        next if amount <= 0

        { slot: slot, rate: rate, account: account, amount: amount }
      end
      { ar_account: ar_account, state_code: state_code, rates: rates, slots: slots }
    end

    def deal_is_closed?
      # Legacy fallbacks (closed/completed) kept alongside tenant-resolved keys
      # for edge cases where deal.status carries a coarser value than deal.stage.
      closed_keys = (@deal.company&.won_stage_keys || %w[closed_won]) | %w[closed completed]
      @deal.try(:status)&.downcase&.in?(closed_keys) ||
        @deal.try(:stage)&.downcase&.in?(closed_keys)
    end

    # The day the deal closed, as the dealer counts days. The close date is a
    # calendar day already; a timestamp is read in the dealer's time zone, or
    # one after 5 PM in Denver lands on the next UTC day.
    def deal_close_date
      return @deal.actual_close_date if @deal.try(:actual_close_date).present?

      zone = ActiveSupport::TimeZone[@company.try(:time_zone).to_s] || Time.zone
      stamp = @deal.try(:closed_at) || @deal.try(:won_at)
      stamp ? stamp.in_time_zone(zone).to_date : (@company.try(:today) || Date.current)
    end

    def deal_department
      if @deal.try(:deal_type)&.downcase&.include?('used')
        'used_sales'
      else
        'new_sales'
      end
    end

    def deal_description
      vehicle = @deal.try(:vehicle)
      title = @deal.try(:title) || @deal.try(:name)
      if vehicle
        "#{vehicle.try(:year)} #{vehicle.try(:make)} #{vehicle.try(:model)} — #{title}"
      else
        title || "Deal ##{@deal.id}"
      end
    end

    def deal_state_code
      raw = @deal.try(:delivery_state).presence ||
            @deal.try(:state).presence ||
            @deal.try(:billing_state).presence ||
            @deal.try(:location)&.try(:state).presence
      raw&.to_s&.strip&.upcase.presence
    end

    def tax_in(lines)
      accounts = AccountingSettings.for_company(@company).tax_accounts.values.compact.map(&:id)
      lines.select { |l| accounts.include?(l[:chart_of_account_id]) }
           .sum(0.to_d) { |l| l[:credit_amount].to_d - l[:debit_amount].to_d }.round(2)
    end

    # The deal's other lines that carry tax on the deal screen: taxable fees and
    # accessories raise the taxed price, taxable discounts lower it. A line with no
    # tax on it (marked not taxable, or no rate) leaves the price alone.
    def home_marked_untaxed?
      home = @deal.try(:home_line_item)
      home.present? && home.notes.to_s.include?('taxable:no')
    end

    def taxed_other_lines
      (@deal.try(:deal_products) || []).reject(&:home_line_item?)
            .reject { |p| p.tax.to_d.zero? }
            .sum(0.to_d) { |p| pre_tax(p) }
    end

    def pre_tax(product)
      subtotal = product.quantity.to_i * product.unit_price.to_d
      off = product.discount_type == 'percentage' ? subtotal * product.discount.to_d / 100 : product.discount.to_d
      (subtotal - off).round(2)
    end

    # A back-end F&I product: tagged category:product on the line (the deal
    # sheet's convention) or named like one. Shared with invoice posting.
    def fi_line?(product)
      Accounting::SaleLineRevenue.fi_line?(
        name: product.try(:product_name), product_type: product.try(:product_type),
        category: product.try(:notes).to_s[/category:\s*([a-z_]+)/i, 1]
      )
    end

    # The revenue account for a non-F&I line (Accounting::SaleLineRevenue,
    # which stand-alone invoices use too). nil = home sales.
    def sale_line_revenue_account(product)
      Accounting::SaleLineRevenue.account_for(
        company: @company, name: product.try(:product_name),
        category: product.try(:notes).to_s[/category:\s*([a-z_]+)/i, 1]
      )
    end

    def resolve_fi_account(product)
      product_type = product.try(:product_type)&.downcase || ''
      case product_type
      when /warranty/, /extended/ then @company.chart_of_accounts.find_by(account_number: '4110')
      when /insurance/ then @company.chart_of_accounts.find_by(account_number: '4120')
      when /gap/ then @company.chart_of_accounts.find_by(account_number: '4130')
      when /finance/, /reserve/, /participation/ then @company.chart_of_accounts.find_by(account_number: '4140')
      else @company.chart_of_accounts.find_by(account_number: '4110')
      end
    end
  end
end
