# frozen_string_literal: true

# Copies an address saved on a contact or an account onto the records that
# belong with it: the open deals, the account, and the account's other
# contacts. An address is copied once when a lead converts
# (PipelineCopyService) and never again, so an address added or corrected
# later stayed on the one record it was typed into.
#
# Two addresses travel separately:
#   billing:  contact street/city/state/zip, account billing_*, deal billing_*
#   delivery: contact delivery_*, account shipping_*, deal delivery_* (the homesite)
# "Same as billing" sends the billing address into the delivery fields too, for
# a buyer who lives where the home is going.
#
# Closed deals (won or lost) are never offered: their address is on signed
# paperwork. The person picks which records change; nothing is automatic.
class AddressSpreadService
  PARTS = %i[street city state zip].freeze

  FIELDS = {
    'Contact' => {
      billing: { street: :street, city: :city, state: :state, zip: :zip },
      delivery: { street: :delivery_street, city: :delivery_city, state: :delivery_state, zip: :delivery_zip }
    },
    'Account' => {
      billing: { street: :billing_street, city: :billing_city, state: :billing_state, zip: :billing_postal_code },
      delivery: { street: :shipping_street, city: :shipping_city, state: :shipping_state, zip: :shipping_postal_code }
    },
    'Deal' => {
      billing: { street: :billing_street, city: :billing_city, state: :billing_state, zip: :billing_zip },
      delivery: { street: :delivery_street, city: :delivery_city, state: :delivery_state, zip: :delivery_zip }
    }
  }.freeze

  class Error < StandardError; end

  # deal_scope: the deals this person may see (location limits already applied).
  def initialize(company, source, deal_scope: nil)
    @company = company
    @source = source
    @deal_scope = deal_scope || company.deals
  end

  def self.address_of(record, kind)
    FIELDS.fetch(record.class.name).fetch(kind).transform_values { |col| record.public_send(col).to_s.strip.presence }
  end

  def self.blank_address?(addr)
    addr.values.all?(&:nil?)
  end

  def self.same_address?(a, b)
    PARTS.all? { |p| a[p].to_s.downcase.squish == b[p].to_s.downcase.squish }
  end

  def source_addresses
    { billing: self.class.address_of(@source, :billing), delivery: self.class.address_of(@source, :delivery) }
  end

  # Every record the address could go to, with what it holds now.
  def targets
    deals.map { |d| target_json(d, 'deal', d.deal_number.presence ? "#{d.deal_number} #{d.name}" : d.name) } +
      accounts.map { |a| target_json(a, 'account', a.name) } +
      contacts.map { |c| target_json(c, 'contact', [c.first_name, c.last_name].compact.join(' ')) }
  end

  # selections: [{ type: 'deal', id: 5 }, ...]. billing/delivery: true to copy
  # that address. same_as_billing: the billing address goes into the delivery
  # fields of each picked record. Returns { changed: [...], failed: [{record, error}] };
  # one record failing its own checks does not stop the others.
  def apply!(selections:, billing:, delivery:, same_as_billing: false)
    addrs = source_addresses
    delivery_from = same_as_billing ? addrs[:billing] : addrs[:delivery]
    copy_billing = billing && !self.class.blank_address?(addrs[:billing])
    copy_delivery = (delivery || same_as_billing) && !self.class.blank_address?(delivery_from)
    raise Error, 'There is no address on this record to copy' unless copy_billing || copy_delivery

    allowed = { 'deal' => deals.index_by(&:id), 'account' => accounts.index_by(&:id), 'contact' => contacts.index_by(&:id) }
    picked = Array(selections).filter_map do |s|
      s = s.to_h.with_indifferent_access
      allowed[s[:type].to_s]&.[](s[:id].to_i)
    end
    raise Error, 'Pick at least one record' if picked.empty?

    changed = []
    failed = []
    picked.each do |record|
      attrs = {}
      attrs.merge!(columns_for(record, :billing, addrs[:billing])) if copy_billing
      attrs.merge!(columns_for(record, :delivery, delivery_from)) if copy_delivery
      record.assign_attributes(attrs)
      next unless record.changed?

      if record.save
        changed << record
      else
        failed << { record: record, error: record.errors.full_messages.to_sentence }
      end
    end
    # Same as billing is true of the source too, so it reads the same everywhere.
    if same_as_billing && copy_delivery
      @source.assign_attributes(columns_for(@source, :delivery, delivery_from))
      @source.save if @source.changed?
    end
    { changed: changed, failed: failed }
  end

  private

  def columns_for(record, kind, addr)
    FIELDS.fetch(record.class.name).fetch(kind).each_with_object({}) { |(part, col), h| h[col] = addr[part] }
  end

  def account
    @account ||= @source.is_a?(Account) ? @source : (@source.account_id && @company.accounts.find_by(id: @source.account_id))
  end

  def deals
    @deals ||= begin
      scope = @deal_scope.where(company_id: @company.id).where(deleted_at: nil).open_for(@company)
      scope = if @source.is_a?(Contact)
                scope.where('deals.contact_id = :id OR deals.co_applicant_contact_id = :id', id: @source.id)
              else
                scope.where(account_id: @source.id)
              end
      scope.order(:id).to_a
    end
  end

  def accounts
    @accounts ||= @source.is_a?(Contact) && account && !account.is_deleted ? [account] : []
  end

  def contacts
    @contacts ||= if account
                    @company.contacts.where(account_id: account.id, is_deleted: false)
                            .where.not(id: @source.is_a?(Contact) ? @source.id : nil).order(:id).to_a
                  else
                    []
                  end
  end

  def target_json(record, type, label)
    billing = self.class.address_of(record, :billing)
    delivery = self.class.address_of(record, :delivery)
    { type: type, id: record.id, label: label.to_s.strip.presence || "#{type.capitalize} #{record.id}",
      billing: billing, delivery: delivery }
  end
end
