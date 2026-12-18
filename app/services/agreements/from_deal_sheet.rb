# frozen_string_literal: true

module Agreements
  # Create agreement, from the Deal Sheet: the dealer's agreement package
  # rendered for this deal (PacketRenderer), stored as the agreement's
  # document, with its signing fields placed, the rep's fields to fill, and
  # the signers taken from the deal: the buyers, the rep, and the manager who
  # accepts it. A draft: the rep reviews it and sends it from the agreement.
  # It records the Deal Sheet version it was made from.
  class FromDealSheet
    class NotReady < StandardError; end

    def initialize(deal, user:)
      @deal = deal
      @company = deal.company
      @user = user
    end

    # The dealer's packages, newest first.
    def templates
      @company.agreement_templates.where(is_deleted: false, status: 'active').order(updated_at: :desc).select(&:packet?)
    end

    # Who can accept it for the dealer: the company's people, not removed.
    def managers
      @company.users.where(deleted_at: nil).where.not(status: %w[inactive suspended deactivated]).order(:first_name, :last_name)
              .map { |u| { id: u.id, name: u.full_name, email: u.email } }
    end

    # What stops it being sent, in words the rep acts on. Blocking items stop
    # Create; the rest are listed so the rep can fix them first or after.
    def check(manager: nil)
      blocking = []
      blocking << 'Start the Deal Sheet first' unless @deal.home_build
      blocking << 'Add the buyer to the deal' unless @deal.contact
      if (unpriced = @deal.home_build&.lines.to_a.select { |l| l.priced? && l.retail.nil? }).any?
        blocking << "No price yet: #{unpriced.map(&:label).to_sentence}. Type a price or mark it TBD"
      end
      blocking << 'Choose the manager who accepts the agreement' if manager_required? && manager.nil?
      blocking << package_missing if templates.empty?
      open = DealSaleDetails.new(@deal).missing.map { |m| "Deal Sheet: #{m}" }
      open += Truebuild::AgreementSheets.new(@deal.home_build).open_items if @deal.home_build
      buyers = @deal.agreement_buyers
      [[buyers[0], 'The buyer'], [buyers[1], 'Buyer 2']].each do |person, who|
        open << "#{who} has no email: add one to sign online, or sign on paper and upload the signed copy" if person && person.email.blank?
      end
      { blocking: blocking, open: open }
    end

    # A package is set up by the platform (Agreements::PackageInstaller), so
    # the dealer is told whom to ask rather than where to click.
    def package_missing
      brand = Brand.current(company: @company)
      contact = [brand.support_email, brand.support_phone].compact_blank.join(' or ')
      "Your agreement package is not set up yet. Contact #{brand.name} to set it up#{": #{contact}" if contact.present?}."
    end

    def create!(template:, manager: nil)
      problems = check(manager: manager)[:blocking]
      raise NotReady, problems.join('. ') if problems.any?
      raise NotReady, 'That is not an agreement package' unless template.packet?

      Agreement.transaction do
        agreement = @company.agreements.create!(
          title: "#{template.name}: #{@deal.name}".truncate(250), description: template.description,
          category: template.category, agreement_template: template, content_type: 'pdf_upload',
          deal: @deal, contact: @deal.contact, account: @deal.try(:account), location_id: @deal.location_id || Current.location_id,
          prepared_by: @user, expires_at: 30.days.from_now, signing_order: 'parallel', status: 'draft'
        )
        result = PacketRenderer.new(@deal, template, agreement_number: agreement.agreement_number).call
        key = "agreements/#{@company.id}/documents/#{agreement.agreement_number}-#{SecureRandom.hex(4)}.pdf"
        # An agreement's content_type is pdf_upload (a template's word is upload); the builder reads both fields.
        document = PrivateFiles.put(result.pdf, key: key, content_type: 'application/pdf')
        agreement.assign_attributes(document_url: document, document_urls: [document],
                                    field_placements: result.placements, merge_field_placements: [],
                                    custom_field_definitions: result.definitions)
        agreement.metadata = agreement.metadata.to_h.merge('packet' => { 'page_count' => result.page_count, 'signers' => result.signers })
        agreement.stamp_deal_sheet!
        agreement.save!
        # Every signer the package places fields for must be a person: one
        # skipped would hand the next one its fields (signerIndex is position).
        people = result.signers.map { |key_name| [key_name, person_for(key_name, manager)] }
        missing = people.select { |_, who| who.nil? }.map { |key_name, _| PacketRenderer::SIGNER_LABELS[key_name] || key_name }
        raise NotReady, "No one to sign as #{missing.join(', ')}" if missing.any?

        people.each { |_, who| add_signer(agreement, who) }
        agreement
      end
    end

    # A draft made by create!, drawn again from the deal as it is now. What the rep
    # filled in is kept, and so are the signers unless who signs has changed.
    def rebuild!(agreement, edited_by: {})
      agreement.with_lock do
        raise NotReady, 'Only a draft can be rebuilt. Void this one and make a new agreement.' unless agreement.status == Agreement::STATUS_DRAFT
        raise NotReady, 'This agreement was not made from the Deal Sheet' unless agreement.metadata.to_h['packet'].present?

        template = agreement.agreement_template
        raise NotReady, 'Its agreement package is gone. Make a new agreement from the Deal Sheet.' unless template&.packet?

        current = agreement.agreement_signers.where(role: 'signer').order(:signing_order, :id).to_a
        raise NotReady, 'Someone has already signed. Void this one and make a new agreement.' if current.any? { |s| s.status == AgreementSigner::STATUS_SIGNED }

        keys = Array(agreement.metadata.dig('packet', 'signers'))
        manager = manager_on(agreement, current, keys)
        problems = check(manager: manager)[:blocking]
        raise NotReady, problems.join('. ') if problems.any?

        result = PacketRenderer.new(@deal, template, agreement_number: agreement.agreement_number).call
        key = "agreements/#{@company.id}/documents/#{agreement.agreement_number}-#{SecureRandom.hex(4)}.pdf"
        document = PrivateFiles.put(result.pdf, key: key, content_type: 'application/pdf')
        agreement.assign_attributes(document_url: document, document_urls: [document], contact: @deal.contact,
                                    field_placements: result.placements, merge_field_placements: [],
                                    custom_field_definitions: result.definitions)
        agreement.metadata = agreement.metadata.to_h.merge(
          'packet' => { 'page_count' => result.page_count, 'signers' => result.signers },
          # A builder window still holding the old document is told to reload.
          'edit_version' => agreement.edit_version + 1, 'last_edited_by' => edited_by
        )
        agreement.stamp_deal_sheet!
        agreement.save!
        replace_signers(agreement, current, keys, result.signers, manager)
      end
      agreement
    end

    private

    # Fields point at signers by position, so a change in who signs replaces the list.
    def replace_signers(agreement, current, old_keys, new_keys, manager)
      people = new_keys.map { |key| [key, person_for(key, manager)] }
      missing = people.select { |_, who| who.nil? }.map { |key, _| PacketRenderer::SIGNER_LABELS[key] || key }
      raise NotReady, "No one to sign as #{missing.join(', ')}" if missing.any?
      return if old_keys == new_keys && current.size == people.size &&
                current.zip(people).all? { |signer, (_, who)| signs_as?(signer, who) }

      current.each(&:destroy!)
      people.each { |_, who| add_signer(agreement, who) }
    end

    # A signer retyped in the editor can lose their link to the person.
    def signs_as?(signer, who)
      return signer.signable == who if signer.signable

      (signer.email.present? && signer.email.casecmp?(who.email.to_s)) || signer.name.to_s.casecmp?(who.try(:full_name).to_s)
    end

    def manager_on(agreement, current, keys)
      index = keys.index('manager')
      signer = index && current[index]
      signer&.signable.is_a?(User) ? signer.signable : signer && @company.users.find_by(email: signer.email)
    end

    def manager_required? = templates.any? { |t| (Array(t.packet.to_h['signers']).presence || PacketRenderer::DEFAULT_SIGNERS).include?('manager') }

    def person_for(key, manager)
      case key
      when 'buyer_1' then @deal.agreement_buyers[0]
      when 'buyer_2' then @deal.agreement_buyers[1]
      when 'rep' then @deal.owner || @user
      when 'manager' then manager
      end
    end

    def add_signer(agreement, who)
      name = who.respond_to?(:full_name) && who.full_name.present? ? who.full_name : [who.try(:first_name), who.try(:last_name)].compact.join(' ')
      agreement.agreement_signers.create!(role: 'signer', signing_order: 1,
                                          name: name.presence || who.email, email: who.email.to_s, signable: who)
    end
  end
end
