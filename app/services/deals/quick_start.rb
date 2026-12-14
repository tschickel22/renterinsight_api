# frozen_string_literal: true

module Deals
  # The walk-in (Tom, 2026-12-14). A buyer is sitting across the desk and the rep
  # needs a deal and a printed agreement now, not a lead to qualify and convert.
  # One save makes the customer, the contact, an optional co-buyer, the deal and
  # its home line, so the agreement's buyer blocks — contact.* for the name and
  # address, deal.agreement_buyers for Buyer 1 and Buyer 2 — have real records to
  # read. A deal carrying only customer_name prints a name over an empty address,
  # which is the whole reason this exists.
  #
  # No lead is made on purpose: the person is here and buying, so a lead row would
  # be a record nobody ever works. Walk-in traffic is counted off the deal's source.
  #
  # A contact already here by email or mobile is used instead of a second copy,
  # matched the same way New Application matches
  # (CreditApplications::ConvertLead.matching_contact), and their account is
  # joined rather than duplicated.
  #
  # Run inside a transaction: it raises, so a failure undoes the whole thing.
  class QuickStart
    Problem = Class.new(StandardError)

    Result = Struct.new(:account, :contact, :co_buyer, :deal, :reused_contact, :co_buyer_moved_from,
                        keyword_init: true)

    # location_id: where the new records belong. The controller works it out the
    # way a normal new deal does.
    def initialize(company:, user:, location_id: Current.location_id)
      @company = company
      @user = user
      @location_id = location_id
    end

    # buyer:    { first_name, last_name, email, phone, street, city, state, zip, country }
    # co_buyer: the same keys, optional. Saved as a second contact on the same
    #           account and pointed at by the deal's Co-Buyer slot. Address keys
    #           it leaves blank fall back to the buyer's (one household).
    # deal:     { name, stage, vehicle_id, value, down_payment, expected_close_date,
    #             source_id, delivery_* }
    # lines:    the items besides the home (see Deals::ExtraLines).
    def call(buyer:, co_buyer: nil, deal: {}, lines: [])
      person = values(buyer)
      raise Problem, 'Enter their first and last name.' if person[:first_name].blank? || person[:last_name].blank?

      # Where the home goes, as sent for the deal. The customer keeps it too:
      # agreements can print it from the contact.
      given = (deal.respond_to?(:to_unsafe_h) ? deal.to_unsafe_h : deal.to_h).stringify_keys
      @shipping = %w[street city state zip].to_h { |key| [key, given["delivery_#{key}"].to_s.strip.presence] }

      contact = self.class.matching_contact(@company, email: person[:email], phone: person[:phone])
      reused = contact.present?

      if reused
        account = contact.account || create_account(person)
        contact.update!(account_id: account.id) if contact.account_id.nil?
        backfill_contact(contact, person)
      else
        account = create_account(person)
        contact = create_contact(person, account, primary: true)
      end
      save_shipping(contact)

      co = build_co_buyer(co_buyer, person, account, buyer_contact: contact)
      record = create_deal(deal, account: account, contact: contact, co_buyer: co, person: person, lines: lines)

      Result.new(account: account, contact: contact, co_buyer: co, deal: record, reused_contact: reused,
                 co_buyer_moved_from: @co_buyer_moved_from)
    end

    # Same person: an open contact with this email, else this mobile. Delegates so
    # Quick Deal and New Application can never drift apart on what counts as a
    # duplicate.
    def self.matching_contact(company, email:, phone:)
      CreditApplications::ConvertLead.matching_contact(company, email: email, phone: phone)
    end

    private

    PERSON_KEYS = %i[first_name last_name email phone street city state zip country].freeze

    def values(given)
      raw = (given.respond_to?(:to_unsafe_h) ? given.to_unsafe_h : given.to_h).stringify_keys
      PERSON_KEYS.to_h { |key| [key, raw[key.to_s].to_s.strip.presence] }
          .tap { |h| h[:email] = h[:email]&.downcase }
    end

    def owner_id = @user&.id

    def create_account(person)
      @company.accounts.create!(
        name: "#{person[:first_name]} #{person[:last_name]}".squish,
        status: 'active',
        # They are here and buying, not a prospect.
        account_type: 'customer',
        email: person[:email],
        phone: person[:phone],
        owner_id: owner_id,
        location_id: @location_id,
        billing_street: person[:street],
        billing_city: person[:city],
        billing_state: person[:state],
        billing_postal_code: person[:zip],
        billing_country: person[:country],
        shipping_street: @shipping['street'],
        shipping_city: @shipping['city'],
        shipping_state: @shipping['state'],
        shipping_postal_code: @shipping['zip']
      )
    end

    def create_contact(person, account, primary:)
      @company.contacts.create!(
        first_name: person[:first_name],
        last_name: person[:last_name],
        email: person[:email],
        phone: person[:phone],
        account_id: account.id,
        owner_id: owner_id,
        location_id: @location_id,
        is_primary: primary,
        street: person[:street],
        city: person[:city],
        state: person[:state],
        zip: person[:zip],
        country: person[:country]
      )
    end

    # A contact we joined keeps everything it already holds; only blanks are
    # filled, so a rep retyping a half-remembered address cannot overwrite the
    # address on file.
    def backfill_contact(contact, person)
      fill = {}
      %i[email phone street city state zip country].each do |key|
        fill[key] = person[key] if contact.public_send(key).blank? && person[key].present?
      end
      contact.update!(fill) if fill.any?
    end

    # All of it or none: filling only the blanks would mix two addresses.
    def save_shipping(contact)
      return if @shipping.values.none? || contact.delivery_street.present? || contact.delivery_city.present?

      contact.update!(@shipping.transform_keys { |key| "delivery_#{key}" })
    end

    # The co-buyer shares the household address unless one was typed for them.
    def build_co_buyer(given, person, account, buyer_contact:)
      return nil if given.blank?

      co = values(given)
      return nil if co[:first_name].blank? && co[:last_name].blank?

      %i[street city state zip country].each { |key| co[key] ||= person[key] }
      co[:first_name] ||= @company.resolved_labels['co_buyer'].presence || 'Co-Buyer'

      existing = self.class.matching_contact(@company, email: co[:email], phone: co[:phone])
      # A couple often gives one phone or email, which matches the buyer. The
      # co-buyer is still a second person.
      existing = nil if existing == buyer_contact
      if existing
        # Already a customer on another account: they come across to the buyer's
        # (Tom, 2026-12-14), since a deal's co-buyer has to be on its account.
        # The rep is told where they came from. The buyer stays the primary.
        if existing.account_id != account.id
          @co_buyer_moved_from = existing.account&.name
          existing.update!(account_id: account.id, is_primary: false)
        end
        backfill_contact(existing, co)
        return existing
      end

      create_contact(co, account, primary: false)
    end

    def create_deal(given, account:, contact:, co_buyer:, person:, lines: [])
      attrs = (given.respond_to?(:to_unsafe_h) ? given.to_unsafe_h : given.to_h).stringify_keys
      requested = attrs['stage'].to_s.strip
      stage = @company.valid_pipeline_stage?(requested) ? requested.downcase : @company.default_deal_stage

      # The ids come from the browser, so both are looked up inside this company.
      # The deal copies the home's price and cost, so another dealer's id would
      # hand over their numbers.
      vehicle = find_own(@company.vehicles, attrs['vehicle_id'], 'That home is not in your inventory.')
      source = find_own(@company.sources, attrs['source_id'], 'That source is not on your list.')

      # A deal with lines is worth what its lines add up to, so a price typed
      # with no home to put it on would vanish.
      if vehicle.nil? && attrs['value'].to_d.positive? && lines.present?
        raise Problem, 'Pick the home that price is for, or clear the price and add it as an item.'
      end

      record = @company.deals.new(
        name: attrs['name'].to_s.strip.presence || "#{person[:first_name]} #{person[:last_name]}".squish,
        customer_name: "#{person[:first_name]} #{person[:last_name]}".squish,
        account_id: account.id,
        contact_id: contact.id,
        co_applicant_contact_id: co_buyer&.id,
        location_id: @location_id,
        stage: stage,
        value: attrs['value'].presence || 0,
        down_payment: attrs['down_payment'].presence,
        expected_close_date: attrs['expected_close_date'].presence,
        source_id: source&.id,
        owner_id: owner_id,
        user_id: owner_id,
        vehicle_id: vehicle&.id,
        description: 'Started at the counter',
        billing_street: person[:street],
        billing_city: person[:city],
        billing_state: person[:state],
        billing_zip: person[:zip],
        billing_country: person[:country],
        delivery_street: attrs['delivery_street'].presence,
        delivery_city: attrs['delivery_city'].presence,
        delivery_state: attrs['delivery_state'].presence,
        delivery_zip: attrs['delivery_zip'].presence
      )
      raise Problem, record.errors.full_messages.to_sentence unless record.save

      record.deal_stage_histories.create!(stage: record.stage, changed_by_id: owner_id, notes: 'Deal created')

      # The Buyers card is what agreement_buyers reads past the two pointer
      # columns; without this the card is empty until someone opens the deal.
      record.ensure_people_from_pointers!
      # Prices and taxes the home, then refreshes contract totals. Swallows its
      # own failures: the rep can still add the home by hand. The price typed at
      # the desk goes on the line, since the line is what the agreement prints and
      # what deal.value is worked out from.
      Deals::HomeLine.add(record, company: @company, price: attrs['value'].presence) if vehicle

      Deals::ExtraLines.add(record, company: @company, lines: lines)

      # selling_price copies the home line when the deal saves, and the line was
      # added after the last save: without this it keeps the list price.
      record.reload.save! if vehicle
      record.reload
    end

    def find_own(scope, id, message)
      return nil if id.blank?

      scope.find_by(id: id) || raise(Problem, message)
    end
  end
end
