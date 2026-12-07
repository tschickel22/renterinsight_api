# frozen_string_literal: true

module Websites
  # How a company has chosen to present its inventory listings.
  #
  # These values already existed on Company#public_inventory_settings and were
  # already honoured by the public inventory embed, but nothing carried them to
  # a website's inventory block. The block fell back to whatever the template
  # author happened to type — so a dealer who had set list layout, 24 per page
  # and hidden pricing saw a 6-up grid with prices on every design we showed
  # them, and again on the site once it was built.
  #
  # Emitted alongside the embed token so every inventory surface (design
  # showcase, shared demo preview, live site) renders the same card the dealer
  # configured.
  #
  # Keys are camelCase: the renderer consumes them directly.
  class InventoryCardSettings
    DEFAULT_CONTACT_TEXT = 'Request Info'
    DEFAULT_PER_PAGE = 12
    MAX_PER_PAGE = 48

    def self.for(company)
      new(company).to_h
    end

    def initialize(company)
      @company = company
    end

    def to_h
      return {} if @company.nil?

      {
        layout: layout,
        perPage: per_page,
        # Opt-out, matching the public embed: an untouched setting shows prices.
        showPricing: setting(:show_pricing) != false,
        showFilters: setting(:show_filters) != false,
        showContactButton: setting(:show_contact_button) != false,
        contactButtonText: setting(:contact_button_text).presence || DEFAULT_CONTACT_TEXT,
        # Empty means "whatever the embed defaults to" rather than "show none",
        # so an unset value must not be sent as an empty allowlist.
        statuses: statuses
      }.merge(sort_settings)
    end

    # The order homes first appear in, chosen once in Share & Embed and used by
    # the embed and every site's inventory block alike. A visitor can still
    # re-sort; in_stock_first keeps In Stock homes on top whatever they pick.
    # Sent only when chosen, so a block falls back to its own default.
    SORT_KEYS = %w[newest oldest price_low price_high sqft_high sqft_low year_new beds_high].freeze

    private

    def setting(key)
      @company.try(key)
    end

    def layout
      value = setting(:default_layout).to_s.downcase
      %w[grid list].include?(value) ? value : 'grid'
    end

    # Clamped: a dealer who typed 500 would render a listing page that never
    # finishes painting on a phone.
    def per_page
      value = setting(:items_per_page).to_i
      return DEFAULT_PER_PAGE unless value.positive?

      [value, MAX_PER_PAGE].min
    end

    def sort_settings
      saved = embed_config
      out = {}
      sort = saved['defaultSort'].to_s
      out[:defaultSort] = sort if SORT_KEYS.include?(sort)
      out[:inStockFirst] = true if ActiveModel::Type::Boolean.new.cast(saved['inStockFirst'])
      out
    end

    # Share & Embed's saved choices (Setting embed_inventory_config).
    def embed_config
      id = @company.try(:id)
      return {} if id.blank?

      saved = Setting.get('Company', id, 'embed_inventory_config')
      saved.is_a?(Hash) ? saved : {}
    end

    def statuses
      Array(setting(:public_statuses)).map(&:to_s).reject(&:blank?).presence
    end
  end
end
