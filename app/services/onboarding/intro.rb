# frozen_string_literal: true

module Onboarding
  # The intro to a client's onboarding plan (backlog E97): an email, and a
  # text from our own number, telling the client's people we built their
  # setup plan and where to find it (Getting started, Your project). Sent
  # when we start the client, or later from their page if we held it back.
  # What was sent, when and by whom is kept in a company setting.
  module Intro
    module_function

    KEY = 'onboarding_intro'

    # Who gets it unless we pick: the client's admins and followers.
    # Invited people count: an owner added with the tenant has not signed in
    # yet, and the intro is how they hear about the plan.
    def default_people(company) = Checklist.client_people(company, include_invited: true)

    def status(company)
      s = Setting.get('Company', company.id, KEY, nil)
      s.is_a?(Hash) && s['sent_at'].present? ? s.slice('sent_at', 'by', 'to', 'emails', 'texts') : nil
    end

    # @return [Hash] emails: n, texts: n, skipped_texts: [names without a mobile number]
    def send!(company, actor:, user_ids:, email: true, sms: true, note: nil)
      people = User.where(company_id: company.id, id: Array(user_ids)).select { |u| u.active? || u.status == 'invited' }
      raise Checklist::Invalid, 'Pick at least one person' if people.empty?
      raise Checklist::Invalid, 'Pick email, text or both' unless email || sms

      note = note.to_s.strip.first(1000).presence
      url = link
      emails = 0
      texts = 0
      no_phone = []
      people.each do |u|
        # Someone still invited cannot sign in yet: they get a fresh link to
        # accept their invitation in place of the link to the plan.
        accept_url = u.status == 'invited' ? accept_link(u, actor) : nil
        if email && u.email.present?
          OnboardingMailer.intro(u, company, actor, note, accept_url).deliver_now
          emails += 1
        end
        next unless sms

        if u.phone.blank?
          no_phone << u.full_name
          next
        end
        result = TwilioSmsService.send_via_master(to: u.phone, body: text(u, company, accept_url || url, invited: accept_url.present?))
        result[:success] ? texts += 1 : Rails.logger.warn("[Onboarding::Intro] text to user #{u.id} failed: #{result[:error]}")
      end

      Setting.set('Company', company.id, KEY, {
        'sent_at' => Time.current.iso8601, 'by' => actor&.full_name, 'to' => people.map(&:full_name),
        'emails' => emails, 'texts' => texts
      })
      { emails: emails, texts: texts, skipped_texts: no_phone }
    end

    def link = "#{Brand.current.app_url.to_s.chomp('/')}/?getting_started=1"

    def text(user, company, url, invited: false)
      brand = Brand.current.name
      hi = "#{brand}: Hi #{user.first_name.presence || 'there'}, we built a setup plan for #{company.name}. "
      where = "click Getting started (the compass button at the top of the screen), then Your project."
      return "#{hi}Accept your invitation and choose a password here: #{url} Then in #{brand}, #{where}" if invited

      "#{hi}In #{brand}, #{where} #{url}"
    end

    # A new link to accept the person's pending invitation. Only the newest
    # link works, the same as Resend; nil when they have none to accept.
    def accept_link(user, actor)
      invitation = Invitation.where(company_id: user.company_id, status: 'pending')
                             .where('LOWER(email) = ?', user.email.to_s.downcase).order(created_at: :desc).first
      invitation ||= Invitation.find_by(id: user.invitation_id, status: 'pending')
      return nil unless invitation

      InvitationService.new(invited_by: actor, company: user.company).fresh_link!(invitation)
    end
  end
end
