# frozen_string_literal: true

module CreditApplications
  # The co-applicant is the application's second signer (Tom, 2026-12-08): one
  # application, one PDF, each person filling in only their own part. The
  # credit application template already lays the co-applicant's questions out
  # for signer 2 (signerIndex 1), with their own required set.
  #
  # Added by the dealer (New Application with a Co-Buyer) or by the applicant
  # before they sign ("Is anyone applying with you?"). Either way the
  # co-applicant gets their own link and their own texted code, so neither
  # person sees the other's answers.
  class CoApplicant
    class Problem < StandardError; end

    INDEX = 1

    # Whether the application has a co-applicant part at all.
    # Takes an agreement or its template (both carry the two placement lists).
    def self.slot?(record)
      (Array(record.merge_field_placements) + Array(record.field_placements)).any? do |p|
        p = p.to_h.stringify_keys
        p['isSignerField'] && p['signerIndex'].to_i == INDEX
      end
    end

    def self.signers(agreement) = agreement.agreement_signers.order(:signing_order, :id).to_a

    # The applicant may still add one: there is a part for them, nobody is in
    # it yet, and nothing is signed.
    def self.can_add?(agreement, signer)
      agreement.phone_check_required? && slot?(agreement) &&
        signers(agreement).size == 1 && signers(agreement).first.id == signer.id &&
        signer.signed_at.nil? && agreement.status != Agreement::STATUS_COMPLETED
    end

    # @param person [Hash] name, email, phone
    # @return [AgreementSigner]
    def self.add!(agreement, person, signable: nil)
      name = person[:name].to_s.strip
      email = person[:email].to_s.strip.downcase.presence
      digits = person[:phone].to_s.gsub(/\D/, '')
      raise Problem, 'Enter their first and last name.' if name.split.size < 2
      raise Problem, 'Enter their mobile number. We text them a code to open their part.' unless digits.length == 10 || (digits.length == 11 && digits.start_with?('1'))
      raise Problem, 'That email does not look right.' if email && !email.match?(URI::MailTo::EMAIL_REGEXP)

      agreement.agreement_signers.create!(
        role: AgreementSigner::ROLE_SIGNER, signing_order: signers(agreement).size + 1,
        # The column is NOT NULL and the email is optional: store it blank (texted only).
        name: name, email: email.to_s, phone: person[:phone].to_s.strip, signable: signable
      )
    end
  end
end
