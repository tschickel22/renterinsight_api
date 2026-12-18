# frozen_string_literal: true

module InboundEmail
  # Notifies the right person when a reply to a tracked email comes in.
  #
  # Who is told:
  #   - A reply to a one to one email goes to the person who pressed Send (the
  #     callers stamp metadata['sender_user_id']), even if they don't own the record.
  #   - A reply to a CAMPAIGN goes to the record's owner, on purpose. A campaign is
  #     often sent as a shared address (info@) or the dealership, and the rep who
  #     owns the lead is the one who should answer. Campaign emails never carried a
  #     sender anyway, so this was already what happened; now it is the rule.
  #   - No owner (or a deactivated one): the person the dealer chose under Company
  #     Settings, Communications, Email ("Email replies nobody owns",
  #     UnownedReplyRouting). Nobody chosen: the company's admins. It used to be the
  #     first active user, which meant whoever happened to sort first.
  # Followers of the record are told as well.
  #
  # Fan-out matches the existing reply-tracking notifications: in-app bell, email
  # (with Reply-To = the replier so the rep can respond straight from their inbox),
  # SMS, and a real-time ActionCable toast. Used by both the standard reply-tracking
  # path and Campaigns::ReplyHandler so all reply types behave identically.
  class ReplyNotifier
    def self.notify(entity:, communication:, outbound_communication: nil)
      new(entity: entity, communication: communication, outbound_communication: outbound_communication).notify
    end

    def initialize(entity:, communication:, outbound_communication: nil)
      @entity = entity
      @communication = communication
      @outbound_communication = outbound_communication
    end

    def notify
      return unless @entity && @communication
      outbound = originating_outbound
      users = recipient_users(outbound)
      return if users.empty?

      users.each do |user|
        create_in_app_notification(user)
        send_email_notification(user, outbound)
        send_sms_notification(user)
        broadcast_toast(user)
      end

      # Followers hear about it too (backlog E86). Their copy goes to their own
      # address, not the mailbox the original email was sent from.
      follower_recipients(users).each do |follower|
        create_in_app_notification(follower)
        send_email_notification(follower, nil)
        send_sms_notification(follower)
        broadcast_toast(follower)
      end
    rescue => e
      Rails.logger.error "[ReplyNotifier] Failed: #{e.class}: #{e.message}"
      nil
    end

    private

    # The outbound email this is a reply to: the explicit one (campaigns) or the most
    # recent outbound to this entity. Drives BOTH who is notified (its sender) and where
    # the relay email goes (its from_address — the mailbox the rep actually sent from).
    def originating_outbound
      @originating_outbound ||=
        if @outbound_communication.is_a?(Communication)
          @outbound_communication
        else
          Communication
            .where(communicable_type: @entity.class.name, communicable_id: @entity.id, direction: 'outbound')
            .order(created_at: :desc).first
        end
    end

    # See the class comment for the order.
    def recipient_users(outbound)
      sender = campaign_email?(outbound) ? nil : sender_from(outbound)
      return [sender] if sender

      owner = record_owner
      return [owner] if owner && !owner.deactivated?

      unowned_recipients
    end

    def campaign_email?(outbound)
      return false unless outbound.is_a?(Communication)

      outbound.try(:campaign_send_id).present? || metadata_hash(outbound)['source'].to_s == 'campaign'
    end

    def metadata_hash(comm)
      m = comm.metadata
      m = (JSON.parse(m) rescue {}) if m.is_a?(String)
      m.is_a?(Hash) ? m.stringify_keys : {}
    end

    def unowned_recipients
      return [] unless company

      chosen = UnownedReplyRouting.new(company).user
      return [chosen] if chosen

      company.users.where(status: 'active').select(&:effective_admin?)
    end

    def sender_from(outbound)
      return nil unless outbound.is_a?(Communication)
      uid = sender_user_id_for(outbound)
      uid.present? ? User.find_by(id: uid.to_i) : nil
    end

    # Extract sender_user_id from metadata whether it's a Hash, a JSON string, or a
    # Ruby-inspect string (metadata serialization has varied historically).
    def sender_user_id_for(comm)
      m = comm.metadata
      if m.is_a?(Hash)
        m['sender_user_id'] || m[:sender_user_id]
      elsif m.is_a?(String) && m.present?
        parsed = (JSON.parse(m) rescue nil)
        if parsed.is_a?(Hash)
          parsed['sender_user_id']
        else
          md = m.match(/sender_user_id["']?\s*(?:=>|:)\s*["']?(\d+)/)
          md && md[1]
        end
      end
    end

    def follower_recipients(already)
      return [] unless @entity.respond_to?(:followers)

      told = Array(already).map(&:id)
      @entity.followers.select(&:active?).reject { |u| told.include?(u.id) }
    end

    def record_owner
      case @entity
      when Contact then @entity.try(:owner) || @entity.try(:account)&.try(:owner)
      else              @entity.try(:owner)
      end
    end

    def company
      @company ||= @entity.try(:company)
    end

    def entity_name
      if @entity.respond_to?(:first_name)
        [@entity.first_name, @entity.last_name].compact.join(' ').strip.presence || @entity.try(:email)
      else
        @entity.try(:name) || @entity.try(:email) || 'Unknown'
      end
    end

    def entity_type_slug
      @entity.class.name.downcase
    end

    # The Inbox conversation this reply landed in, so the rep reads and answers
    # it beside everything else they owe a reply (Tom, 2026-12-02). Read from
    # the database: the Inbox threads the email in an after-commit callback.
    # A reply that is not in a conversation opens the record instead, on its
    # Communication tab with the reply already open. The record pages live at
    # different roots, and the tab key is singular.
    def entity_link
      conversation_id = Communication.where(id: @communication.id).pick(:conversation_id)
      return "/inbox?c=#{conversation_id}" if conversation_id.present?

      root = case @entity
             when Lead    then '/crm/leads'
             when Contact then '/contacts'
             when Account then '/accounts'
             else              "/crm/#{entity_type_slug}s"
             end
      "#{root}/#{@entity.id}?tab=communication&comm=#{@communication.id}"
    end

    def preview
      strip(@communication.body)&.truncate(200)
    end

    def notification_settings(user)
      user.respond_to?(:notification_settings) ? (user.notification_settings || {}) : {}
    end

    def create_in_app_notification(user)
      return if notification_settings(user)['email_reply_in_app'] == false
      return if company.nil?
      Notification.create!(
        recipient: user, company_id: company.id,
        notification_type: 'email_reply_received',
        category: 'communications', priority: 'high',
        title: "Reply from #{entity_name}",
        message: "#{@communication.subject}: #{preview}".truncate(255),
        action_url: entity_link,
        metadata: {
          communication_id: @communication.id,
          entity_type: entity_type_slug, entity_id: @entity.id,
          from_address: @communication.from_address
        }
      )
    rescue => e
      Rails.logger.error "[ReplyNotifier] in-app notification failed: #{e.message}"
    end

    def send_email_notification(user, outbound)
      return if notification_settings(user)['email_reply_email'] == false
      relay_to = relay_address(user, outbound)
      return if relay_to.blank?
      NotificationMailer.email_reply(
        user: user,
        to_address: relay_to,
        entity_name: entity_name,
        entity_type: entity_type_slug,
        from_address: @communication.from_address,
        subject: @communication.subject,
        preview: preview,
        body_html: @communication.body.to_s, # full reply content to relay
        link: entity_link,
        reply_to_address: @communication.from_address # the replier — rep can respond directly
      ).deliver_later
    rescue => e
      Rails.logger.error "[ReplyNotifier] email notification failed: #{e.message}"
    end

    # The rep's own copy. The mailbox the original went out from, when it is
    # theirs, so they can answer in place. Automated mail (plays, follow-ups,
    # campaigns) often goes out from a shared address like info@, and a relay
    # sent there reaches whoever reads that box, not the rep who has the lead.
    def relay_address(user, outbound)
      from = outbound&.from_address.to_s.strip
      return from if from.present? && own_mailbox?(user, from)

      user.email.presence || from.presence
    end

    def own_mailbox?(user, address)
      address = address.downcase
      return true if user.email.to_s.strip.downcase == address

      UserEmailConnection.where(user_id: user.id).pluck(:email_address).any? { |a| a.to_s.strip.downcase == address }
    end

    def send_sms_notification(user)
      return if notification_settings(user)['email_reply_sms'] == false
      return if user.try(:phone).blank? || user.try(:text_alerts_allowed?) == false
      SmsService.new(company: company).send_sms(to: user.phone, body: sms_body)
    rescue => e
      Rails.logger.error "[ReplyNotifier] SMS notification failed: #{e.message}"
    end

    # What they wrote and a link straight to it. Plain text on purpose: one
    # emoji switches the whole message to UCS-2, which cuts a segment from 160
    # characters to 70 and roughly triples the cost of the same text.
    def sms_body
      reply_text = InboundEmail::ReplyBodyCleaner.split(@communication.body.to_s).reply
      snippet = strip(reply_text.presence || @communication.body)&.truncate(140)
      [
        "Email reply from #{entity_name}",
        (%("#{snippet}") if snippet.present?),
        # Sent from our number, so answering this text never reaches the customer.
        'Tap the link to answer. Replying to this text will not reach them.',
        "#{Brand.app_url}#{entity_link}"
      ].compact.join("\n")
    end

    def broadcast_toast(user)
      ActionCable.server.broadcast(
        "user_notifications_#{user.id}",
        {
          type: 'email_reply',
          communication: { id: @communication.id, from: @communication.from_address,
                           subject: @communication.subject, preview: strip(@communication.body)&.truncate(100) },
          entity: { type: entity_type_slug, id: @entity.id, name: entity_name },
          timestamp: Time.current.iso8601
        }
      )
    rescue => e
      Rails.logger.error "[ReplyNotifier] toast broadcast failed: #{e.message}"
    end

    def strip(html)
      return nil if html.blank?
      text = ActionView::Base.full_sanitizer.sanitize(html.to_s)
      text.to_s.gsub('&nbsp;', ' ').gsub('&amp;', '&').gsub('&lt;', '<').gsub('&gt;', '>')
          .gsub('&quot;', '"').gsub('&#39;', "'").gsub('&apos;', "'").gsub(/\s+/, ' ').strip
    end
  end
end
