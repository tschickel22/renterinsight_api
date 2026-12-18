# frozen_string_literal: true

module Concierge
  # Everything the concierge is allowed to know about a dealer.
  #
  # Assembled once per conversation and handed to both tiers: the deterministic
  # answers read fields off it, and the model is given it as the ONLY source it
  # may answer from. A concierge that answers from general knowledge will
  # eventually tell a buyer a manufactured home needs no permit, or quote a
  # finance term this dealer does not offer, under the dealer's own logo.
  class Knowledge
    # company is given directly for a demo, which has a bound inventory lot but
    # no Website of its own: the demo is a projection that never becomes rows
    # until someone commits it.
    # dealer_name: a shared demo's prospect ("TI Assets"). The demo answers
    # from a lot company's stock, so without it the chat introduced itself as
    # the lot ("Northern Mobile Homes DEMO") on another dealer's demo.
    # location: the lot this conversation belongs to, when the caller knows it.
    def initialize(website:, company: nil, dealer_name: nil, location: nil)
      @website = website
      @company = website&.company || company
      @dealer_name = dealer_name.presence
      @location = location if location.is_a?(Location)
    end

    def to_h
      {
        dealer_name: dealer_name,
        phone: contact[:phone],
        email: contact[:email],
        address: contact[:address],
        hours: hours,
        pages: page_summaries,
        inventory_count: inventory_count,
        price_range: price_range,
        manufacturers: manufacturers,
        profile: business_profile
      }
    end

    # The dealer's "About Your Business" card (Settings, General): what they
    # do, sell and where, in their own words. Written first for the AI that
    # drafts emails and posts; Quinn answers from it too, so a dealer tells
    # their story once. Target audience and brand voice are left out: they are
    # about who to write for, not facts to tell a buyer. A shared demo
    # (dealer_name given) answers as the prospect from the lot company's
    # stock, so the lot's own story is not theirs and is left out.
    PROFILE_FIELDS = {
      'business_description' => 'About us',
      'products_services' => 'Products and services',
      'geographic_market' => 'Area served',
      'key_differentiators' => 'Why buy from us'
    }.freeze
    PROFILE_FIELD_MAX = 1000

    def business_profile
      return {} if @dealer_name

      @business_profile ||= begin
        saved = Setting.get('Company', @company&.id, 'company_profile')
        saved = {} unless saved.is_a?(Hash)
        PROFILE_FIELDS.keys.each_with_object({}) do |key, out|
          text = saved[key].to_s.squish
          out[key] = text.truncate(PROFILE_FIELD_MAX) if text.present?
        end
      rescue StandardError
        {}
      end
    end

    # The profile as prompt lines, one labelled line per filled field.
    def profile_lines
      business_profile.map { |key, text| "#{PROFILE_FIELDS[key]}: #{text}" }.join("\n")
    end

    def dealer_name
      @dealer_name || brand['company_name'].presence || @company&.name.presence || @website&.name.to_s
    end

    def contact
      footer = @website&.site_footer.to_h
      {
        phone: (footer['phone'].presence || @company&.phone.presence || lot&.phone).to_s.presence,
        email: (footer['email'].presence || @company&.email).to_s.presence,
        address: address_line
      }
    end

    private

    def brand
      @brand ||= (@website&.brand.presence || {}).to_h
    end

    def address_line
      place = [@website&.location, @company, lot].find { |p| p&.address_line1.present? }
      return nil if place.nil? || place.try(:address_line1).blank?

      [place.try(:address_line1), place.try(:city), place.try(:state)].compact_blank.join(', ')
    end

    # Most dealers type their phone and address on a location and leave the
    # company record blank, so Quinn told Best Buy Homes' buyers neither (15
    # production companies had both blank, 2026-12-18). The conversation's own
    # lot first, else the only lot with an address. With several lots and none
    # named we stay quiet: a wrong address sends a buyer to the wrong town. A
    # shared demo answers as the prospect, so the lot company's is not theirs.
    def lot
      return nil if @dealer_name || @company.nil?
      return @lot if defined?(@lot)

      @lot = if @location&.company_id == @company.id && @location.address_line1.present?
               @location
             else
               addressed = @company.locations.active.where.not(address_line1: [nil, '']).order(:id).limit(2).to_a
               addressed.first if addressed.one?
             end
    end

    # Read from the dealer's own operating settings rather than invented. A
    # concierge guessing "we're open 9 to 5" sends buyers to a locked gate.
    def hours
      %w[operational_settings operational].each do |key|
        value = Setting.get('Company', @company&.id, key).to_h['business_hours']
        return value if value.present?
      end
      nil
    rescue StandardError
      nil
    end

    # Titles and first lines only. The model gets enough to say "we have a page
    # about land packages, here it is", without being handed the whole site.
    def page_summaries
      Array(@website&.website_pages&.where(is_deleted: [false, nil])&.order(:order)).first(12).map do |page|
        { title: page.title, path: page.path, summary: first_copy(page) }
      end
    end

    def first_copy(page)
      Array(page.blocks).each do |block|
        next unless block.is_a?(Hash)

        content = block['content'].is_a?(Hash) ? block['content'] : block
        text = %w[subtitle description body text].filter_map { |k| content[k] if content[k].is_a?(String) }.first
        return text.to_s.squish.truncate(200) if text.present?
      end
      nil
    end

    def sellable
      return Vehicle.none if @company.nil?

      @sellable ||= @company.vehicles.where(is_deleted: [false, nil],
                                            status: %w[available repo available_to_order])
    end

    def inventory_count
      sellable.count
    rescue StandardError
      0
    end

    # The actual range, so "what do you have" is answered with this dealer's
    # numbers rather than a category average.
    def price_range
      prices = sellable.where.not(sale_price: nil).where('sale_price > 0').pluck(:sale_price)
      return nil if prices.empty?

      { min: prices.min.to_i, max: prices.max.to_i }
    rescue StandardError
      nil
    end

    def manufacturers
      sellable.where.not(make: [nil, '']).distinct.pluck(:make).compact.sort.first(12)
    rescue StandardError
      []
    end
  end
end
