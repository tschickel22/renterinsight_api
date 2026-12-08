# frozen_string_literal: true

module CreditApplications
  # A lead who finishes a credit application is a buyer (Tom, 2026-12-08): the
  # lead is converted to a customer and contact, and the application moves to
  # them. Started but not finished stays a lead, since many never finish.
  #
  # Matching, with no one watching: an existing contact with the same email or
  # mobile is the same person, so their customer is joined and no second contact
  # is made. Otherwise a new customer is always made; conversion's usual join by
  # customer name is not used, as two families can share a name. No deal is
  # opened: pipeline stages are each dealer's own, so the rep opens one.
  class ConvertLead
    def self.call(agreement) = new(agreement).call

    def initialize(agreement)
      @agreement = agreement
      @company = agreement.company
      @lead = agreement.lead
    end

    # @return [Contact, nil] the applicant's contact, nil when nothing was done
    def call
      return nil unless @agreement.credit_application? && @agreement.status == Agreement::STATUS_COMPLETED
      return nil unless @lead && !@lead.is_converted && @lead.company_id == @company.id
      return nil if @lead.try(:is_deleted)

      contact = nil
      # The rep hears once that the lead is now a customer (notify), not also
      # that the new contact and account were assigned to them.
      Current.set(assignment_notice_covered_for: rep&.id) do
        ActiveRecord::Base.transaction do
          contact = convert!
          move_application!(contact)
        end
      end
      notify(contact)
      contact
    rescue StandardError => e
      # The buyer has signed; a failure here must not undo that. The rep can
      # still convert the lead by hand from its page.
      Rails.logger.error("[CreditApplications::ConvertLead] agreement #{@agreement.id}: #{e.class}: #{e.message}")
      Sentry.capture_exception(e) if defined?(Sentry)
      nil
    end

    private

    def applicant
      @applicant ||= @agreement.agreement_signers.order(:signing_order, :id).first
    end

    def co_signer
      @co_signer ||= @agreement.agreement_signers.where.not(id: applicant&.id).order(:signing_order, :id).first
    end

    def convert!
      existing = self.class.matching_contact(@company, email: applicant&.email.presence || @lead.email,
                                                       phone: applicant&.phone.presence || @lead.phone)
      converter = Leads::Converter.new(@lead, company: @company, user: @lead.owner)
      buyer = buyer_details
      co = co_details

      if existing
        result = @result = converter.call(account_mode: existing.account_id ? 'existing' : 'new', account_id: existing.account_id,
                                account_name: existing.account_id ? nil : person_name(existing),
                                # A string: the converter reads a bare false as "not given".
                                create_contact_param: 'false', co_buyer_details: co)
        existing.update!(account_id: result.account.id) if existing.account_id.nil?
        existing
      else
        result = @result = converter.call(account_mode: 'new', account_name: [buyer[:first_name], buyer[:last_name]].compact.join(' ').presence,
                                create_contact_param: true, buyer_details: buyer, co_buyer_details: co)
        result.contact
      end.tap { |c| @account_id = c&.account_id }
    end

    # The application, its people and the lead's other agreements go to the contact.
    def move_application!(contact)
      return unless contact

      @lead.agreements.where(contact_id: nil).update_all(contact_id: contact.id, account_id: contact.account_id, updated_at: Time.current)
      @agreement.reload
      applicant&.update!(signable: contact) if applicant&.signable_type.in?([nil, 'Lead'])

      return unless co_signer

      co_contact = co_signer.signable if co_signer.signable.is_a?(Contact)
      co_contact ||= @result&.co_applicant
      co_contact.update!(account_id: contact.account_id) if co_contact && co_contact.account_id.nil?
      co_signer.update!(signable: co_contact) if co_contact && co_signer.signable_type.nil?
    end

    # What they typed on the application wins over the lead (the person applying
    # is the one typing; a website form can match an older lead).
    def buyer_details
      first, last = split_name(applicant&.name)
      { first_name: first.presence || @lead.first_name, last_name: last.presence || @lead.last_name,
        email: applicant&.email.presence || @lead.email, phone: applicant&.phone.presence || @lead.phone }
    end

    # A co-applicant who is already a contact is not made again.
    def co_details
      return {} unless co_signer && co_signer.signable.nil?

      first, last = split_name(co_signer.name)
      { first_name: first, last_name: last, email: co_signer.email.presence, phone: co_signer.phone }
    end

    def split_name(name)
      parts = name.to_s.strip.split(/\s+/)
      [parts[0...-1].join(' ').presence || parts.first, parts.size > 1 ? parts.last : nil]
    end

    def person_name(contact) = [contact.first_name, contact.last_name].compact.join(' ')

    def rep
      @rep ||= @agreement.prepared_by || @lead.owner
    end

    def notify(contact)
      return unless rep && contact

      NotificationService.create(
        recipient: rep, notification_type: :credit_application_completed, notifiable: @agreement,
        message: "#{person_name(contact)} finished a credit application and is now a customer.",
        action_url: "/agreements/#{@agreement.id}", deliver_now: true,
        company_id: @company.id, location_id: @agreement.location_id
      )
    rescue StandardError => e
      Rails.logger.warn("[CreditApplications::ConvertLead] notice failed: #{e.class}: #{e.message}")
    end

    # Same person: an open contact with this email, else this mobile (last 10 digits).
    def self.matching_contact(company, email:, phone:)
      contacts = company.contacts.where(is_deleted: [false, nil])
      if email.present?
        found = contacts.where('LOWER(email) = ?', email.to_s.strip.downcase).order(:id).first
        return found if found
      end
      digits = phone.to_s.gsub(/\D/, '').last(10)
      return nil unless digits.length == 10

      contacts.where("RIGHT(REGEXP_REPLACE(COALESCE(phone, ''), '[^0-9]', '', 'g'), 10) = ?", digits).order(:id).first
    end
  end
end
