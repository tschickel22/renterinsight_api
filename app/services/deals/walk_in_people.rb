# frozen_string_literal: true

module Deals
  # Who is already here, for Quick Deal (Tom, 2026-12-14). A rep with a buyer at
  # the desk finds them by name, or is shown them when the phone or email they
  # type belongs to someone, and always has a way to carry on.
  #
  # A contact and an open lead for the same person are one Person, so using the
  # contact closes the lead too instead of leaving it to be followed up.
  #
  # Someone the rep cannot open still comes back when the phone or email matches,
  # but only as "already here": no name or details, just the rep they belong to.
  class WalkInPeople
    LIMIT = 8
    TYPES = %w[contact lead account].freeze

    Person = Struct.new(:contact, :lead, :account, :matched, keyword_init: true) do
      def record = contact || lead || account
      def type = record.class.name.downcase
      def owner = lead&.owner || contact&.owner || contact&.account&.owner || account&.owner

      def same?(other) = other.present? && type == other.type && record.id == other.record.id
    end

    def initialize(company:, user:, permissions: PermissionService.new(user))
      @company = company
      @user = user
      @permissions = permissions
    end

    # By name, phone or email. Only people the rep can open.
    def search(text)
      text = text.to_s.strip
      return [] if text.length < 2

      like = "%#{ActiveRecord::Base.sanitize_sql_like(text)}%"
      digits = digits_of(text)
      people = [contacts, leads].flat_map do |scope|
        table = scope.klass.table_name
        sql = "#{table}.email ILIKE :q OR CONCAT_WS(' ', #{table}.first_name, #{table}.last_name) ILIKE :q " \
              "OR CONCAT_WS(' ', #{table}.last_name, #{table}.first_name) ILIKE :q"
        sql += " OR #{digits_sql(table)} LIKE :digits" if digits.length >= 4
        openable(scope).where(sql, q: like, digits: "%#{digits}%").order(updated_at: :desc).limit(LIMIT).to_a
      end
      pair(people).first(LIMIT)
    end

    # Whoever this email or phone already belongs to, email matches first.
    def matching(email:, phone:)
      email = email.to_s.strip.downcase.presence
      phone = digits_of(phone).last(10)
      phone = nil unless phone.length == 10
      return [] unless email || phone

      found = [contacts, leads, accounts].flat_map { |scope| matches_in(scope, email, phone) }
      people = pair(found)
      # A customer record is only news when nobody on it was found.
      taken = people.filter_map { |p| p.contact&.account_id }
      people.reject! { |p| p.type == 'account' && taken.include?(p.account.id) }
      people.each { |p| p.matched = email && p.record.email.to_s.downcase == email ? 'email' : 'phone' }
      people.sort_by { |p| p.matched == 'email' ? 0 : 1 }.first(LIMIT)
    end

    # The person the rep picked. Someone they cannot open is theirs to use only
    # when the phone or email they typed is that person's.
    def find(type, id, email: nil, phone: nil)
      return nil unless TYPES.include?(type.to_s) && id.present?

      record = { 'contact' => contacts, 'lead' => leads, 'account' => accounts }[type.to_s].find_by(id: id)
      return nil unless record

      person = pair([record]).first
      return person if can_open?(record)

      person if matching(email: email, phone: phone).any? { |p| p.same?(person) }
    end

    def can_open?(record)
      return true if sees_all?
      return false unless reads?(record.class)
      # Every lead is listed to anyone who can read leads (LeadsController#base_leads_scope).
      return true if record.is_a?(Lead) || location_ids.none? || location_ids.include?(record.location_id)

      record.class.where(id: record.id).followed_by(@user.id).exists?
    end

    # The lead's salesperson keeps the deal. Otherwise it is the rep's own.
    def deal_owner(person)
      owner = person&.lead&.owner
      owner && !owner.deactivated? ? owner : @user
    end

    def as_json_for(person)
      record = person.record
      open = can_open?(record)
      json = { type: person.type, id: record.id, matchedField: person.matched, canOpen: open, isLead: person.lead.present?,
               owner: rep_json(person.owner), dealOwner: rep_json(deal_owner(person)), openDeals: open_deals(person) }
      open ? json.merge(details(person)) : json
    end

    private

    def contacts = @company.contacts.where(is_deleted: [false, nil])
    def leads = @company.leads.active
    def accounts = @company.accounts.where(is_deleted: [false, nil])

    def matches_in(scope, email, phone)
      by_email = email ? scope.where('LOWER(email) = ?', email).order(:id).limit(LIMIT).to_a : []
      by_phone = phone ? scope.where("RIGHT(#{digits_sql(scope.klass.table_name)}, 10) = ?", phone).order(:id).limit(LIMIT).to_a : []
      (by_email + by_phone).uniq
    end

    # One Person per human: an open lead joins the contact who is the same person,
    # whichever of the two was found.
    def pair(records)
      people = records.map do |record|
        case record
        when Contact then Person.new(contact: record, lead: twin(record, leads))
        when Lead then Person.new(contact: twin(record, contacts), lead: record)
        else Person.new(account: record)
        end
      end
      people.uniq { |p| [p.type, p.record.id] }
    end

    # The same email, or the same phone and the same name. A couple shares a phone.
    def twin(record, scope)
      email = record.email.to_s.strip.downcase.presence
      phone = digits_of(record.phone).last(10)
      matches_in(scope, email, (phone if phone.length == 10)).find do |other|
        (email && other.email.to_s.strip.downcase == email) || name_of(other).casecmp?(name_of(record))
      end
    end

    def openable(scope)
      return scope if sees_all?
      return scope.none unless reads?(scope.klass)
      return scope if scope.klass == Lead || location_ids.none?

      scope.where(location_id: location_ids).or(scope.followed_by(@user.id))
    end

    def sees_all? = !@user.uses_rbac? || @user.effective_admin?

    RESOURCES = { 'Lead' => 'leads', 'Contact' => 'crm', 'Account' => 'crm', 'Deal' => 'deals' }.freeze
    def reads?(klass) = (@reads ||= {}).fetch(klass.name) { |name| @reads[name] = @permissions.can?(RESOURCES.fetch(name), 'read') }
    def location_ids = (@location_ids ||= @permissions.accessible_location_ids)

    def details(person)
      record = person.record
      account = person.contact&.account || person.account
      address = person.account ? account_address(person.account) : %w[street city state zip].to_h { |k| [k, record.try(k)] }
      lead = person.lead
      {
        name: person.account ? person.account.name : name_of(record),
        firstName: record.try(:first_name), lastName: record.try(:last_name), email: record.email, phone: record.phone,
        address: address,
        shipping: person.contact ? %w[street city state zip].to_h { |k| [k, person.contact.public_send("delivery_#{k}")] } : nil,
        accountName: account&.name,
        lastActivityAt: lead&.last_activity_at,
        deposit: lead&.deposit_amount,
        coBuyer: if lead&.co_applicant_first_name.present?
                   { firstName: lead.co_applicant_first_name, lastName: lead.co_applicant_last_name,
                     email: lead.co_applicant_email, phone: lead.co_applicant_phone }
                 end
      }
    end

    def account_address(account)
      { 'street' => account.billing_street, 'city' => account.billing_city, 'state' => account.billing_state,
        'zip' => account.billing_postal_code }
    end

    def open_deals(person)
      deals = @company.deals.active.open_for(@company)
      account_id = person.contact&.account_id || person.account&.id
      mine = person.contact ? deals.where(contact_id: person.contact.id).or(deals.where(co_applicant_contact_id: person.contact.id)) : deals.none
      mine = mine.or(deals.where(account_id: account_id)) if account_id
      mine.order(updated_at: :desc).limit(3).map do |deal|
        open = can_open?(deal)
        { id: deal.id, canOpen: open, name: (deal.name if open), dealNumber: (deal.deal_number if open), owner: rep_json(deal.owner) }
      end
    end

    def rep_json(user)
      return nil unless user

      { id: user.id, name: user.name, email: user.email, phone: user.customer_facing_phone, isMe: user.id == @user.id,
        active: !user.deactivated? }
    end

    def name_of(record) = [record.first_name, record.last_name].compact_blank.join(' ').squish
    def digits_of(text) = text.to_s.gsub(/\D/, '')
    def digits_sql(table) = "REGEXP_REPLACE(COALESCE(#{table}.phone, ''), '[^0-9]', '', 'g')"
  end
end
