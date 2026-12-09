# frozen_string_literal: true

module Tax
  # Sales tax on a home sale, by the rules of the state that taxes it
  # (backlog E45, fixes B28). Used by the deal sheet and by GL posting, so the
  # tax a buyer is quoted is the tax that posts.
  #
  # A state's rules: what percent of the price is taxed, who pays (the dealer
  # collects it from the buyer, the dealer owes use tax on its own cost, or
  # the buyer pays when the home is titled), whether a trade-in reduces the
  # base, whether a pre-owned home is exempt, and the wording agreements
  # print. Defaults below; a dealer overrides any of them per state in
  # Accounting settings (tax_rates_by_state[state]['rules']).
  class DealTax
    PAYERS = %w[dealer_collects dealer_use_tax buyer_at_titling].freeze

    # Any state not listed: today's behavior, the whole price at the combined
    # rate, collected by the dealer, trade not deducted.
    #
    # County tax (backlog E119): county_rates is the dealer's table for the
    # state ([{ 'county', 'rate', 'ends_on' }]); when it has rows, the deal's
    # county picks the county rate in place of the flat County % above.
    # county_cap taxes only the first that many dollars at the county rate
    # (Florida's surtax: the first 5,000). home_type_rates sets the state rate
    # by the kind of home ({ 'modular' => 6 }), and no_tax_items names the
    # add-ons a new line starts untaxed for (matched inside the line's name).
    DEFAULT_RULES = {
      'taxable_pct' => 100, 'payer' => 'dealer_collects', 'trade_reduces' => false, 'used_exempt' => false,
      'use_tax_rate' => nil, 'use_tax_includes_freight' => true, 'disclosure' => nil,
      'county_rates' => [], 'county_cap' => nil, 'home_type_rates' => {}, 'no_tax_items' => [],
      # Which address's ZIP finds the county (Tax::CountyLookup): where the
      # home goes, or the buyer's home address.
      'county_from' => 'homesite'
    }.freeze

    # The kinds of home a state can rate apart: HUD code, modular, park model,
    # and a modular home the dealer installs (modular_installed), which the
    # rep marks on the deal (sale_details['modular_installed']).
    HOME_TYPES = %w[hud modular modular_installed park_model].freeze

    # From Factory Direct's own quote desk (2026). Not tax advice: a dealer
    # confirms these with their accountant, and can change any of them.
    STATE_RULES = {
      'IN' => { 'taxable_pct' => 65, 'trade_reduces' => true, 'used_exempt' => true, 'state_rate' => 7.0,
                'disclosure' => 'Per IC 6-2.5-5-29 and DOR Bulletin #65. The selling price includes delivery, set-up and ' \
                                'utility connections sold by the dealer.' },
      'OH' => { 'payer' => 'dealer_use_tax', 'use_tax_rate' => 7.25, 'disclosure' => nil },
      'MI' => { 'payer' => 'buyer_at_titling', 'state_rate' => 6.0, 'disclosure' => nil },
      # From Easy Homesource's accountant (2026-11-24): the county surtax is on
      # the first 5,000 of the price, and a modular home sold without
      # installation or a park model is taxed at 6%. The county table is the
      # dealer's, from Form DR-15DSS each January.
      # A modular home the dealer installs is an improvement to the buyer's
      # land, not a sale of goods, so no sales tax is charged on it
      # (Easy Homesource, 2026-12-09).
      'FL' => { 'county_cap' => 5000, 'home_type_rates' => { 'modular' => 6.0, 'modular_installed' => 0.0, 'park_model' => 6.0 },
                'county_from' => 'buyer_home' }
    }.freeze

    HOME_TYPE_WORDS = { 'hud' => 'A HUD-code home', 'modular' => 'A modular home', 'park_model' => 'A park model',
                        'modular_installed' => 'A modular home installed by the dealer' }.freeze

    def self.state_code(value)
      Truebuild::DealerFactories.state(value).presence
    end

    # The dealer delivers: the homesite's state. The buyer picks up at the
    # lot: the lot's state.
    def self.taxing_state(deal)
      raw = if deal.try(:delivery_point) == 'lot'
              deal.location&.state.presence || deal.company&.state
            else
              deal.delivery_state.presence || deal.try(:billing_state).presence || deal.location&.state.presence
            end
      state_code(raw)
    end

    # These rules are for selling a manufactured home. A deal for a part, an
    # installation or anything else (and every invoice) is taxed the usual way.
    def self.home_sale?(deal)
      return false unless deal.company&.industry.to_s == 'manufactured_housing'

      deal.try(:home_build).present? || deal.try(:home_line_item).present?
    end

    def self.rules_for(company, state, home_sale: true)
      return DEFAULT_RULES unless home_sale

      settings = AccountingSettings.for_company(company)
      custom = (settings.tax_rates_by_state || {}).dig(state.to_s, 'rules') || {}
      DEFAULT_RULES.merge(STATE_RULES.fetch(state.to_s, {})).merge(custom.to_h.deep_stringify_keys.compact)
    end

    # HUD, modular or park model, from the building code (ANSI A119.5 is a
    # park model), else from the words the dealer typed. nil when unknown.
    def self.home_type_of(home)
      return nil unless home

      code = home.try(:building_code).to_s.upcase
      return 'hud' if code == 'HUD'
      return 'modular' if code == 'MOD'
      return 'park_model' if code == 'ANSI'

      text = [home.try(:home_type), home.try(:dwelling_type)].join(' ').downcase
      return 'park_model' if text.match?(/park/)
      return 'hud' if text.match?(/hud|manufactured|mobile|single|double|triple/)
      return 'modular' if text.match?(/modular|\bmod\b/)

      nil
    end

    # The kind of home a deal sells, with the rep's "installed by dealer"
    # choice on a modular home.
    def self.home_type_for(deal)
      type = home_type_of(home_of(deal))
      type == 'modular' && modular_installed?(deal) ? 'modular_installed' : type
    end

    def self.modular_installed?(deal)
      deal.respond_to?(:sale_details) && ActiveModel::Type::Boolean.new.cast(deal.sale_details.to_h['modular_installed']) == true
    end

    # The state rate for a kind of home, or nil for the state's own rate. A
    # modular home the dealer installs takes its own rate when the dealer set
    # one, else the state's default for it (Florida: 0), else the modular rate.
    def self.type_rate(rules, state, type)
      return nil if type.blank?

      rates = rules['home_type_rates'].to_h.stringify_keys
      own = rates[type]
      return own.to_d unless own.nil? || own.to_s.strip.empty?
      return nil unless type == 'modular_installed'

      default = STATE_RULES.dig(state.to_s, 'home_type_rates', 'modular_installed')
      return default.to_d unless default.nil?

      modular = rates['modular']
      modular.nil? || modular.to_s.strip.empty? ? nil : modular.to_d
    end

    # The home a deal sells: the LIVE sheet's (its lot home, else the model's
    # building code), else the deal's home.
    def self.home_of(deal)
      build = deal.try(:home_build)
      build&.vehicle || build&.variant || deal.try(:vehicle)
    end

    def self.normalize_county(name)
      name.to_s.downcase.sub(/\s+county\z/, '').squish
    end

    # The state's county table, today's rows only (a surtax that ended drops off).
    def self.county_rows(rules, on: Date.current)
      Array(rules['county_rates']).filter_map do |row|
        row = row.to_h.stringify_keys
        next if row['county'].blank?

        ends = (Date.parse(row['ends_on'].to_s) rescue nil) if row['ends_on'].present?
        next if ends && ends < on

        # A row's own "applies to the first" amount (blank: the whole taxed
        # price); a row saved before rows had one takes the state's county_cap.
        { county: row['county'].to_s.squish, rate: row['rate'].to_d, cap: row['cap'].presence&.to_d, cap_set: row.key?('cap') }
      end
    end

    # Whether a new line by this name starts untaxed in this state (the
    # forgiving match is Tax::NoTaxList's).
    def self.no_tax_item?(company, state, name)
      return false if state.blank? || name.blank?

      Tax::NoTaxList.listed?(company, state, name)
    end

    # selling_price: after discounts. trade: the trade-in allowance.
    # cost_basis / freight_cost: the dealer's cost, for use-tax states.
    # home_sale: nil works it out from the deal (self.home_sale?).
    # deal is a deal, or a quote (state:, county: and home_type: then say
    # what the quote says). county: the buyer's county; home_type: see
    # HOME_TYPES. Each defaults to the deal's.
    def initialize(deal:, selling_price:, trade: 0, cost_basis: 0, freight_cost: 0, used: false, home_sale: nil,
                   state: nil, county: nil, home_type: nil)
      @deal = deal
      @home_sale = home_sale.nil? ? self.class.home_sale?(deal) : home_sale
      @state = state
      @county = county.nil? ? deal.try(:tax_county) : county
      @home_type = home_type.nil? ? self.class.home_type_for(deal) : home_type.presence
      @price = selling_price.to_d
      @trade = trade.to_d
      @cost_basis = cost_basis.to_d
      @freight_cost = freight_cost.to_d
      @used = used
    end

    def call
      state = @state.presence || self.class.taxing_state(@deal)
      return blank(state, 'No delivery state yet: choose where the home goes to work out tax.') unless state

      rules = self.class.rules_for(@deal.company, state, home_sale: @home_sale)
      settings = AccountingSettings.for_company(@deal.company)
      rates = settings.combined_tax_rate(state)
      notes = []
      # A state the dealer never set up taxes at the company's default rates,
      # which is likely wrong for a home delivered over a state line: say so.
      if @home_sale && !(settings.tax_rates_by_state || {}).key?(state) && !rules['state_rate']
        notes << "#{state} isn't set up in Accounting settings, Sales tax: check its tax before sending the contract."
      end
      # No rate set up for this state yet: its standard state rate, said so.
      if rates[:combined].to_d.zero? && rules['state_rate']
        r = rules['state_rate'].to_d
        rates = { state: r, county: 0.to_d, city: 0.to_d, combined: r }
        notes << "Using #{state}'s #{number(r)}% state rate. Set your rates in Accounting settings, Sales tax."
      end
      # The kind of home sets the state rate where the state says so.
      type_rate = self.class.type_rate(rules, state, @home_type)
      rates = rates.merge(state: type_rate) if type_rate
      # A kind of home the state does not tax (a rate of 0, like a modular
      # home the dealer installs in Florida) pays no county tax either.
      untaxed_kind = type_rate&.zero?
      # The county table, when the dealer keeps one, replaces the flat County %.
      rows = @home_sale ? self.class.county_rows(rules) : []
      county = nil
      # The state's County % (the rates table): every county's rate unless
      # the dealer gave that county a row of its own.
      @state_county_rate = rates[:county].to_d
      if rows.any?
        county = rows.find { |row| self.class.normalize_county(row[:county]) == self.class.normalize_county(@county) } if @county.present?
        rates = rates.merge(county: county[:rate]) if county
        if @county.blank?
          notes << "Choose the buyer's county for #{state} county tax."
        elsif county.nil?
          notes << "#{@county} has no rate of its own: #{state}'s county rate of #{number(@state_county_rate)}% applies."
        end
      end
      if untaxed_kind
        rates = rates.merge(county: 0.to_d, city: 0.to_d)
        notes << "#{HOME_TYPE_WORDS[@home_type] || 'This kind of home'} is not taxed in #{state} (Accounting settings, Home sale tax rules)."
      end
      rates = rates.merge(combined: rates[:state].to_d + rates[:county].to_d + rates[:city].to_d)
      rate = rates[:combined].to_d
      after_trade = [@price - @trade, 0].max
      base = rules['trade_reduces'] ? after_trade : @price
      base = (base * rules['taxable_pct'].to_d / 100).round(2)
      exempt = @used && rules['used_exempt']
      base = 0.to_d if exempt
      cap = if !@home_sale then nil
            elsif county&.dig(:cap_set) then county[:cap]
            elsif rules['county_cap'].present? then rules['county_cap'].to_d
            end
      county_base = cap ? [base, cap].min : base
      amounts = { state: (base * rates[:state].to_d / 100).round(2), county: (county_base * rates[:county].to_d / 100).round(2),
                  city: (base * rates[:city].to_d / 100).round(2) }
      tax = amounts.values.sum

      use_basis = @cost_basis + (rules['use_tax_includes_freight'] ? @freight_cost : 0)
      use_tax = rules['payer'] == 'dealer_use_tax' ? (use_basis * rules['use_tax_rate'].to_d / 100).round(2) : 0.to_d
      collects = rules['payer'] == 'dealer_collects'
      collected = collects ? tax : 0.to_d
      {
        state: state, rules: rules, payer: rules['payer'], exempt: exempt,
        rates: rates.transform_values(&:to_f), rate: rate.to_f,
        base: base.to_f, collected: collected.to_f, at_titling: (rules['payer'] == 'buyer_at_titling' ? tax : 0).to_f,
        use_tax: use_tax.to_f, after_trade: after_trade.to_f,
        effective_pct: @price.positive? ? (collected / @price * 100).round(2).to_f : 0.0,
        slots: amounts.transform_values { |v| collects ? v.to_f : 0.0 },
        taxable_pct: rules['taxable_pct'].to_f, trade_reduces: rules['trade_reduces'], home_sale: @home_sale,
        home_type: @home_type, home_type_rate: type_rate&.to_f,
        county: county_detail(state, rows, county, cap, county_base, amounts[:county]),
        disclosure: [explain(state, rules, rows.any? || cap ? rate - rates[:county].to_d : rate, exempt),
                     county_sentence(rows, county, rates[:county].to_d, cap, exempt, collects)].compact.join(' ').presence,
        note: notes.join(' ').presence
      }
    end

    # "Pasco County tax of 1% on the first $5,000 of the price."
    def county_sentence(rows, row, rate, cap, exempt, collects)
      return nil if exempt || !collects || (rows.empty? && (cap.nil? || rate.zero?))

      name = row ? row[:county] : @county.presence
      who = name ? "#{name.sub(/\s+county\z/i, '')} County" : 'County'
      return "#{who} tax: none." if rate.zero? && row
      return nil if rate.zero?

      "#{who} tax of #{number(rate)}%#{cap ? " on the first $#{ActiveSupport::NumberHelper.number_to_delimited(number(cap))} of the price" : ''}."
    end

    # The county line: which county, its rate, and the cap. Nil when the state
    # keeps no county table (a flat County % then shows in the rates).
    # choices: every county in the state (UsCounties) plus any the dealer's
    # table names that the list spells differently, A to Z; choice_rates: the
    # rate each county gets: its own row's, else the state's County % when
    # that is more than 0.
    def county_detail(state, rows, row, cap, county_base, amount)
      return nil if rows.empty?

      rates = rows.to_h { |r| [r[:county], r[:rate].to_f] }
      fallback = @state_county_rate.to_d.positive? ? @state_county_rate.to_f : nil
      known = UsCounties.for(state)
      extra = rows.map { |r| r[:county] }.reject { |c| UsCounties.include?(state, c) }
      { name: row&.dig(:county) || @county.presence, rate: row ? row[:rate].to_f : 0.0, cap: cap&.to_f,
        base: county_base.to_f, amount: amount.to_f, choices: (known + extra).uniq.sort_by(&:downcase),
        choice_rates: known.to_h { |c| [c, rates.find { |k, _| self.class.normalize_county(k) == self.class.normalize_county(c) }&.last || fallback] }
                           .merge(extra.to_h { |c| [c, rates[c]] }).compact }
    end

    # The tax treatment in a sentence, the way Factory Direct's sheet prints it:
    # "Tax on 65% of the selling price after trade-in at 7%. Per IC 6-2.5-5-29..."
    def explain(state, rules, rate, exempt)
      pct = number(rules['taxable_pct'])
      sentence =
        case rules['payer']
        when 'dealer_use_tax'
          "The dealer pays #{number(rules['use_tax_rate'])}% #{state} use tax on its cost" \
            "#{rules['use_tax_includes_freight'] ? ', freight included' : ''}. No sales tax is charged to the buyer."
        when 'buyer_at_titling'
          "The buyer pays #{state} tax of #{number(rate)}% when the home is titled. It is not collected here."
        else
          exempt ? "A pre-owned home is exempt from #{state} sales tax." :
            "Tax on #{pct}% of the selling price#{rules['trade_reduces'] ? ' after trade-in' : ''} at #{number(rate)}%."
        end
      [sentence, rules['disclosure'].presence].compact.join(' ')
    end

    def number(value)
      d = value.to_d
      d.frac.zero? ? d.to_i.to_s : d.round(3).to_s('F')
    end

    private

    def blank(state, note)
      { state: state, rules: DEFAULT_RULES, payer: nil, exempt: false, rates: {}, rate: 0.0, base: 0.0, collected: 0.0,
        at_titling: 0.0, use_tax: 0.0, after_trade: [@price - @trade, 0].max.to_f, effective_pct: 0.0,
        slots: { state: 0.0, county: 0.0, city: 0.0 }, taxable_pct: 100.0, trade_reduces: false, home_sale: @home_sale,
        home_type: @home_type, home_type_rate: nil, county: nil, disclosure: nil, note: note }
    end
  end
end
