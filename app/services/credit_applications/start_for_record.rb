# frozen_string_literal: true

module CreditApplications
  # New application on a deal, an account, a contact or a lead (Tom, 2026-12-08;
  # leads and contacts from the Agreements page's New Application). The dealer picks
  # the person and either sends it (email and text with the link) or has them
  # fill it in right there (the page opens in a new tab and the code is texted
  # at once). Either way it is filed on the deal or account and its person.
  class StartForRecord
    class Problem < StandardError; end

    Result = Struct.new(:agreement, :signer, :signing_url, :sent, :co_signer, :co_signing_url, :co_sent, keyword_init: true)

    DELIVERIES = %w[send here].freeze

    # Credit application templates this dealer can use: the platform's standard
    # one, the ones their website forms open, and any of their own named so.
    def self.templates_for(company)
      form_template_ids = company.intake_forms.where.not(credit_application_template_id: nil).select(:credit_application_template_id)
      AgreementTemplate.available_for_company(company)
                       .where(form_number: StandardTemplate::FORM_NUMBER)
                       .or(AgreementTemplate.available_for_company(company).where(id: form_template_ids))
                       .or(AgreementTemplate.available_for_company(company).where('agreement_templates.name ILIKE ?', '%credit app%'))
                       .order(:name)
    end

    # The one to offer first: what the dealer's website form opens, else ours.
    def self.default_template(company, templates)
      form_id = company.intake_forms.where(is_active: true).where.not(credit_application_template_id: nil)
                       .order(:id).pick(:credit_application_template_id)
      templates.find { |t| t.id == form_id } || templates.find { |t| t.form_number == StandardTemplate::FORM_NUMBER } || templates.first
    end

    # Who on the record could apply, Buyer first.
    # @return [Array<Hash>] contact:, role:
    def self.people_for(record)
      case record
      when Deal
        listed = [{ contact: record.contact, role: 'Buyer' }, { contact: record.co_applicant_contact, role: 'Co-Buyer' }]
        listed += record.deal_people.map { |b| { contact: b.contact, role: b.role_label } }
        listed.select { |p| p[:contact] && p[:contact].company_id == record.company_id }.uniq { |p| p[:contact].id }
      when Account
        record.company.contacts.where(account_id: record.id, is_deleted: [false, nil]).order(:id).limit(25)
              .map { |c| { contact: c, role: nil } }
      # The person is the record itself. A lead is not a contact: the
      # application is filed on the lead, and finishing it converts them
      # (ConvertLead).
      when Contact then [{ contact: record, role: nil }]
      when Lead then [{ contact: record, role: 'Lead' }]
      else
        []
      end
    end

    def self.call(...) = new(...).call

    # Whether a co-applicant typed in becomes the record's Co-Buyer: only on a deal
    # that has none yet. New Application reads this so its note tells the truth.
    def self.makes_co_buyer?(record)
      record.is_a?(Deal) && record.co_applicant_contact_id.nil?
    end

    # A co-applicant typed in on New Application (Tom, 2026-12-08): saved as a
    # contact on the record's account, and as the deal's Co-Buyer when the deal
    # has none yet, so they are in the CRM like anyone else on the deal.
    # @return [Contact]
    def self.new_co_applicant!(record, first_name:, last_name:, phone:, email: nil)
      first = first_name.to_s.strip
      last = last_name.to_s.strip
      raise Problem, 'Enter the co-applicant’s first and last name.' if first.blank? || last.blank?
      raise Problem, 'Enter the co-applicant’s mobile number. We text them a code to open their part.' unless phone.to_s.gsub(/\D/, '').length.between?(10, 11)

      company = record.company
      account_id = record.is_a?(Account) ? record.id : record.try(:account_id)
      contact = company.contacts.create!(first_name: first, last_name: last, email: email.to_s.strip.presence, phone: phone.to_s.strip,
                                         account_id: account_id, location_id: record.try(:location_id))
      record.update!(co_applicant_contact_id: contact.id) if makes_co_buyer?(record)
      contact
    rescue ActiveRecord::RecordInvalid => e
      raise Problem, e.record.errors.full_messages.to_sentence
    end

    def initialize(record:, template:, contact:, delivery:, user:, co_contact: nil)
      @record = record
      @co_contact = co_contact
      @company = record.company
      @template = template
      @contact = contact
      @delivery = delivery
      @user = user
    end

    def call
      raise Problem, 'Choose send it or fill it in here.' unless DELIVERIES.include?(@delivery)

      name = [@contact.first_name, @contact.last_name].compact.join(' ').strip
      raise Problem, 'This person needs a first and last name first.' if name.blank?
      raise Problem, "Add a mobile number for #{name} first. We text a code to it so only they can open the application." if @contact.phone.blank?

      person = { name: name, first_name: @contact.first_name.presence, last_name: @contact.last_name.presence,
                 email: @contact.email.to_s.strip.downcase.presence, phone: @contact.phone }
      co_person = co_applicant_person
      deal = @record if @record.is_a?(Deal)
      account = @record.is_a?(Account) ? @record : (deal&.account || (@contact.account if @contact.is_a?(Contact)))
      agreement, signer = OpenApplication.call(
        company: @company, template: @template, person: person, owner: @record.try(:owner) || @user,
        links: { contact: (@contact if @contact.is_a?(Contact)), lead: (@contact if @contact.is_a?(Lead)), deal: deal, account: account },
        location_id: @record.try(:location_id) || @contact.location_id,
        metadata: { 'source' => (@delivery == 'send' ? 'sent' : 'in_office'), 'started_by_user_id' => @user.id },
        co_person: co_person
      )
      co_signer = agreement.agreement_signers.where.not(id: signer.id).first
      AgreementAuditLog.log!(agreement, AgreementAuditLog::ACTION_CREATED, performed_by: @user,
                                                                         metadata: { 'source' => agreement.metadata['source'] })

      if @delivery == 'send'
        sent = Messages.new(signer).invite![:sent]
        if sent.empty?
          agreement.destroy
          raise Problem, 'We could not send it. Check the email and mobile number and try again.'
        end
        co_sent = co_signer ? Messages.new(co_signer).co_invite!(signer.name)[:sent] : []

        Result.new(agreement: agreement, signer: signer, sent: sent, co_signer: co_signer, co_sent: co_sent)
      else
        # They are at the desk: Sign in Person opens it on the dealer's screen
        # without the code (staff are there, the screen is locked), so no code
        # is texted. Finish later, or any link opened elsewhere, asks for one.
        Result.new(agreement: agreement, signer: signer, sent: [], signing_url: OpenApplication.link_for(agreement, signer),
                   co_signer: co_signer, co_signing_url: co_signer && OpenApplication.link_for(agreement, co_signer), co_sent: [])
      end
    end

    private

    def co_applicant_person
      return nil unless @co_contact
      raise Problem, 'Choose two different people.' if @co_contact.id == @contact.id
      raise Problem, 'This application has no co-applicant part.' unless CoApplicant.slot?(@template)

      name = [@co_contact.first_name, @co_contact.last_name].compact.join(' ').strip
      raise Problem, "Add a mobile number for #{name} first. We text a code to it so only they can open their part." if @co_contact.phone.blank?

      { name: name, email: @co_contact.email, phone: @co_contact.phone, contact: @co_contact }
    end
  end
end
