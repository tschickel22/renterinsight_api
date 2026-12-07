# frozen_string_literal: true

module CreditApplications
  # The 6-digit code texted to a website credit application's signer before the
  # signing page shows or takes anything.
  #
  # Why: the signing link travels by email and text and can be forwarded, left
  # open on a shared computer or typed into the wrong inbox. The code goes to
  # the phone stored on the signer, so the link alone opens nothing, and a
  # "finish later" link can safely bring back answers saved part-way.
  #
  # Only a digest of the code is kept, and the text's saved copy has the code
  # blanked once it is sent. Passing the check gives the browser a pass for
  # PASS_HOURS (sent back as the X-Signer-Pass header).
  class PhoneCheck
    CODE_MINUTES = 10
    MAX_TRIES = 5
    RESEND_SECONDS = 30
    PASS_HOURS = 12
    PURPOSE = :credit_application_phone

    def initialize(signer)
      @signer = signer
      @agreement = signer.agreement
    end

    def self.masked(phone)
      digits = phone.to_s.gsub(/\D/, '')
      digits.length >= 4 ? "(***) ***-#{digits.last(4)}" : nil
    end

    # @return [Hash] { success: true } or { success: false, error: }
    def send_code!
      return { success: false, error: 'There is no mobile number on this application. Please call us.' } if @signer.phone.blank?
      if @signer.phone_code_sent_at&.after?(RESEND_SECONDS.seconds.ago)
        return { success: false, error: 'A code is on its way. Please wait a moment before asking for another.' }
      end

      code = format('%06d', SecureRandom.random_number(1_000_000))
      @signer.update!(phone_code_digest: digest(code), phone_code_sent_at: Time.current, phone_code_attempts: 0)

      company = @agreement.company
      text = "#{company.name}: your code to open your #{@agreement.title} is #{code}. It works for #{CODE_MINUTES} minutes. " \
             'If you did not ask for it, you can ignore this text.'
      result = CommunicationService.send_sms(
        communicable: @signer.signable || @agreement.contact || @agreement, to: @signer.phone, body: text,
        category: 'agreements', portal_visible: false, send_async: false, skip_preference_check: true,
        metadata: { 'agreement_id' => @agreement.id, 'signer_id' => @signer.id, 'type' => 'credit_application_code' }
      )
      result[:communication]&.update_columns(body: text.sub(code, '[code removed after sending]'))
      AgreementAuditLog.log!(@agreement, 'phone_code_sent', agreement_signer: @signer,
                                                            metadata: { 'sent' => result[:success] == true })
      result[:success] ? { success: true } : { success: false, error: 'We could not text your code. Please call us.' }
    rescue CommunicationService::OptOutError
      { success: false, error: 'This number has opted out of our texts. Reply START to us to turn them back on, or call us.' }
    end

    # @return [Hash] { success: true, pass: } or { success: false, error: }
    def verify!(code, ip: nil)
      if @signer.phone_code_digest.blank? || @signer.phone_code_sent_at.nil? ||
         @signer.phone_code_sent_at.before?(CODE_MINUTES.minutes.ago)
        return { success: false, error: 'That code has expired. Ask for a new one.' }
      end
      if @signer.phone_code_attempts >= MAX_TRIES
        return { success: false, error: 'Too many tries. Ask for a new code.' }
      end

      unless ActiveSupport::SecurityUtils.secure_compare(digest(code.to_s.gsub(/\D/, '')), @signer.phone_code_digest)
        @signer.increment!(:phone_code_attempts)
        return { success: false, error: 'That code is not right. Check the text and try again.' }
      end

      @signer.update!(phone_code_digest: nil, phone_verified_at: Time.current, phone_code_attempts: 0)
      AgreementAuditLog.log!(@agreement, 'phone_verified', agreement_signer: @signer, ip_address: ip)
      { success: true, pass: self.class.pass_for(@signer) }
    end

    def self.pass_for(signer)
      verifier.generate([signer.id, signer.access_token], expires_in: PASS_HOURS.hours, purpose: PURPOSE)
    end

    # Whether this browser may see and fill in the application.
    def self.passed?(signer, pass)
      return true unless signer.agreement.phone_check_required?
      return false if pass.blank?

      id, token = verifier.verified(pass, purpose: PURPOSE)
      id == signer.id && token.present? && ActiveSupport::SecurityUtils.secure_compare(token, signer.access_token)
    rescue StandardError
      false
    end

    def self.verifier
      Rails.application.message_verifier('credit_application_phone_check')
    end

    private

    def digest(code)
      OpenSSL::HMAC.hexdigest('SHA256', Rails.application.secret_key_base, "#{@signer.id}:#{code}")
    end
  end
end
