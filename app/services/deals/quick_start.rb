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
  # Someone already here is the rep's call (Tom, 2026-12-14). Each person can come
  # with a match:
  #   { mode: 'ask' }             raises AlreadyHere with who was found
  #   { mode: 'use', type:, id: } that contact, lead or account. A lead is
  #                               converted here, and its salesperson keeps the deal
  #   { mode: 'separate' }        a new person, whoever shares the phone
  # With no match at all, a matching contact is used as before.
  #
  # Run inside a transaction: it raises, so a failure undoes the whole thing. Call
  # notify_reps after it commits.
  class QuickStart
    Problem = Class.new(StandardError)

    class AlreadyHere < StandardError
      attr_reader :who, :people

      def initialize(who, people)
        @who = who
        @people = people
        super('This person may already be here. Choose who they are to continue.')
      end
    end

    Result = Struct.new(:account, :contact, :co_buyer, :deal, :reused_contact, :co_buyer_moved_from, :lead,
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
    # deal:     { name, stage, vehicle_id, value, down_payment, trade_allowance,
    #             trade_payoff, expected_close_date, source_id, delivery_* }
    # lines:    the items besides the home (see Deals::ExtraLines).
    def call(buyer:, co_buyer: nil, deal: {}, lines: [], buyer_match: nil, co_buyer_match: nil)
      person = values(buyer)
      raise Problem, 'Enter their first and last name.' if person[:first_name].blank? || person[:last_name].blank?

      # Where the home goes, as sent for the deal. The customer keeps it too:
      # agreements can print it from the contact.
      given = (deal.respond_to?(:to_unsafe_h) ? deal.to_unsafe_h : deal.to_h).stringify_keys
      @shipping = %w[street city state zip].to_h { |key| [key, given["delivery_#{key}"].to_s.strip.presence] }

      # Both are looked up before anything is made, or a couple's shared phone
      # would match the buyer just created.
      found = whoever(person, buyer_match, who: 'buyer')
      co_person = values(co_buyer) if co_buyer.present?
      co_person = nil if co_person && co_person[:first_name].blank? && co_person[:last_name].blank?
      co_found = co_person && whoever(co_person, co_buyer_match, who: 'co_buyer', besides: found)

      contact = found&.contact
      reused = contact.present?

      if found&.lead
        contact, account = convert(found, person)
      elsif found&.account
        account = found.account
        contact = create_contact(person, account, primary: account.contacts.none?)
      elsif reused
        account = contact.account || create_account(person)
        contact.update!(account_id: account.id) if contact.account_id.nil?
        keep_typed(contact, person, buyer_match)
      else
        account = create_account(person)
        contact = create_contact(person, account, primary: true)
      end
      save_shipping(contact)

      co = build_co_buyer(co_person, co_found, person, account, buyer_contact: contact, match: co_buyer_match)
      record = create_deal(deal, account: account, contact: contact, co_buyer: co, person: person, lines: lines,
                                 found: found)
      tell(found, record)
      tell(co_found, record, name: [co.first_name, co.last_name].compact.join(' ')) if co_found

      Result.new(account: account, contact: contact, co_buyer: co, deal: record, reused_contact: reused,
                 co_buyer_moved_from: @co_buyer_moved_from, lead: found&.lead)
    end

    # The rep whose lead or customer this was hears about it once.
    def notify_reps
      Array(@notices).each do |notice|
        NotificationService.create(notification_type: :deal_assigned, actor: @user, deliver_now: true,
                                   company_id: @company.id, **notice)
      end
    rescue StandardError => e
      Rails.logger.error("[Deals::QuickStart] notice failed: #{e.class}: #{e.message}")
    end

    # A trade-in amount as typed: blank is none, and one that is not a number is refused
    # rather than saved as 0.
    def self.trade_amount(raw, label)
      return 0.to_d if raw.to_s.strip.empty?

      amount = BigDecimal(raw.to_s.delete('$,').strip)
      raise Problem, "#{label} cannot be less than 0." if amount.negative?

      amount.round(2)
    rescue ArgumentError
      raise Problem, "Enter a number for the #{label.downcase}."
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

    def people = (@people ||= WalkInPeople.new(company: @company, user: @user))

    # Who this is, as a WalkInPeople::Person, or nil for someone new.
    # besides: the buyer, when looking up their co-buyer.
    def whoever(person, match, who:, besides: nil)
      match = (match.respond_to?(:to_unsafe_h) ? match.to_unsafe_h : match.to_h).stringify_keys
      case match['mode']
      when 'separate' then nil
      when 'use'
        found = people.find(match['type'], match['id'], email: person[:email], phone: person[:phone])
        raise Problem, 'That person was not found. Search for them again, or enter them as someone new.' unless found
        raise Problem, 'The co-buyer is the same person as the buyer.' if found.same?(besides)

        found
      when 'ask'
        others = people.matching(email: person[:email], phone: person[:phone]).reject { |p| p.same?(besides) }
        others.reject! { |p| p.type == 'account' } if who == 'co_buyer'
        raise AlreadyHere.new(who, others) if others.any?
      else
        contact = self.class.matching_contact(@company, email: person[:email], phone: person[:phone])
        contact = nil if contact && contact == besides&.contact
        contact && WalkInPeople::Person.new(contact: contact)
      end
    end

    # The lead becomes this buyer through the usual conversion, so its notes, tags,
    # follow-ups, consent and followers come too. A contact who is the same person
    # is joined, not copied (as CreditApplications::ConvertLead does).
    # Returns [contact, account].
    def convert(found, person, onto: nil)
      lead = found.lead
      contact = found.contact
      account_id = onto&.id || contact&.account_id
      typed = person.compact
      details = %i[first_name last_name email phone].to_h { |key| [key, typed[key] || lead.public_send(key)] }
      result = nil
      # One notice about the deal, not three about its records.
      Current.set(assignment_notice_covered_for: lead.owner_id) do
        result = Leads::Converter.new(lead, company: @company, user: @user).call(
          account_name: "#{details[:first_name]} #{details[:last_name]}".squish,
          account_mode: account_id ? 'existing' : 'new', account_id: account_id,
          # A string: the converter reads a bare false as "not given".
          create_contact_param: contact ? 'false' : 'true',
          buyer_details: details,
          # A co-buyer's details never go on the buyer's account.
          account_details: (onto ? PERSON_KEYS.to_h { |key| [key, nil] } : typed).slice(:email, :phone, :street, :city, :state, :zip, :country),
          # The co-buyer is on the Quick Deal form, filled in from the lead.
          co_buyer_details: { first_name: nil, last_name: nil, email: nil, phone: nil }
        )
      end
      account = result.account
      account.update!(account_type: 'customer') if account.account_type == 'converted_lead'
      if contact
        contact.update!(account_id: account.id) if contact.account_id.nil?
        lead.agreements.where(contact_id: nil).update_all(contact_id: contact.id, account_id: account.id, updated_at: Time.current)
        MarketingConsentTransfer.call(from: lead, to: contact)
        InquiryTextConsent.carry!(lead, to: contact)
      end
      contact ||= result.contact
      raise Problem, 'Their email or phone could not be saved. Check both and try again.' unless contact

      people.can_open?(lead) ? overwrite(contact, person) : backfill_contact(contact, person)
      [contact, account]
    end

    # Picked from the list, the form was filled in from their record, so what the
    # rep changed there is a correction. Otherwise only blanks are filled.
    def keep_typed(contact, person, match)
      picked = match.present? && match[:mode].to_s == 'use'
      picked && people.can_open?(contact) ? overwrite(contact, person) : backfill_contact(contact, person)
    end

    def overwrite(contact, person) = contact.update!(person.compact)

    # One notice to the rep this person belonged to, when that is someone else.
    def tell(found, deal, name: deal.customer_name)
      rep = found&.owner
      return if rep.nil? || rep.id == owner_id || rep.deactivated?

      message = "#{@user.name} started a deal with your #{found.lead ? 'lead' : 'customer'} #{name}."
      message += ' The deal is yours.' if deal.owner_id == rep.id
      (@notices ||= []) << { recipient: rep, notifiable: deal, message: message, location_id: deal.location_id,
                             title: found.lead ? 'Deal started with your lead' : 'Deal started with your customer' }
    end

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
    def build_co_buyer(given, found, person, account, buyer_contact:, match:)
      return nil if given.nil?

      co = given.dup
      %i[street city state zip country].each { |key| co[key] ||= person[key] }
      co[:first_name] ||= @company.resolved_labels['co_buyer'].presence || 'Co-Buyer'

      if found&.lead
        # A lead who is not a contact yet becomes one on the buyer's account.
        @co_buyer_moved_from = found.contact.account&.name if found.contact && found.contact.account_id != account.id
        found.contact&.update!(account_id: account.id, is_primary: false)
        contact, = convert(found, given, onto: account)
        contact.update!(is_primary: false)
        backfill_contact(contact, co)
        return contact
      end

      existing = found&.contact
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
        keep_typed(existing, given, match)
        backfill_contact(existing, co)
        return existing
      end

      create_contact(co, account, primary: false)
    end

    def create_deal(given, account:, contact:, co_buyer:, person:, lines: [], found: nil)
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

      lead = found&.lead
      # The lead's salesperson keeps the deal (Tom, 2026-12-14): the counter is not
      # a way to take someone's lead.
      owner = people.deal_owner(found) || @user

      record = @company.deals.new(
        name: attrs['name'].to_s.strip.presence || "#{person[:first_name]} #{person[:last_name]}".squish,
        customer_name: "#{person[:first_name]} #{person[:last_name]}".squish,
        account_id: account.id,
        contact_id: contact.id,
        co_applicant_contact_id: co_buyer&.id,
        location_id: @location_id || lead&.location_id || contact.location_id,
        stage: stage,
        value: attrs['value'].presence || 0,
        down_payment: attrs['down_payment'].presence,
        # Set before the lines are added: some states tax the price less the trade.
        trade_allowance: self.class.trade_amount(attrs['trade_allowance'], 'Trade-in allowance'),
        trade_payoff: self.class.trade_amount(attrs['trade_payoff'], 'Payoff owed on the trade'),
        expected_close_date: attrs['expected_close_date'].presence,
        source_id: source&.id || lead&.source_id,
        owner_id: owner&.id,
        user_id: owner&.id,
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
      record.skip_notifications = owner&.id != owner_id # notify_reps says it better
      raise Problem, record.errors.full_messages.to_sentence unless record.save

      record.skip_notifications = false
      # The rep at the desk can still open, and is told about, a deal that isn't theirs.
      record.add_followers!([owner_id, *lead&.follower_ids_list], by: @user)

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
      carry_lead_to_deal(lead, record, contact, account) if lead
      record.reload
    end

    # What conversion puts on a deal. A home the buyer designed starts the deal only
    # when the rep put nothing on it themselves.
    def carry_lead_to_deal(lead, deal, contact, account)
      CustomFieldMigrationService.copy_values(lead, deal: deal)
      if deal.vehicle_id.nil? && deal.deal_products.none? && deal.value.to_d.zero?
        Truebuild::ConversionCarry.call(lead: lead, contact: contact, account: account, deal: deal)
      else
        TruebuildDesign.where(company_id: @company.id, lead_id: lead.id)
                       .update_all(contact_id: contact.id, deal_id: deal.id, updated_at: Time.current)
      end
    end

    def find_own(scope, id, message)
      return nil if id.blank?

      scope.find_by(id: id) || raise(Problem, message)
    end
  end
end
