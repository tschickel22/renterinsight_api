# app/models/notification.rb
class Notification < ApplicationRecord
  # Active Storage attachments
  has_many_attached :attachments
  
  # Polymorphic associations
  belongs_to :recipient, polymorphic: true
  belongs_to :notifiable, polymorphic: true, optional: true
  belongs_to :actor, polymorphic: true, optional: true
  
  # Tenant scoping
  belongs_to :company
  belongs_to :location, optional: true

  # Mobile push hangs off the model, not off NotificationService.
  #
  # Three call sites build notifications directly (the inbound email reply
  # notifier, the AI digest, the social comment sync), and a customer reply
  # that reaches the bell but never the phone is exactly the case push was
  # built for. Hooking the model means a new call site cannot forget.
  #
  # Callers that deliver push themselves, or deliberately suppress it, set
  # skip_push before save. NotificationService#broadcast does both.
  attr_accessor :skip_push

  after_commit :deliver_push_notification, on: :create
  
  # Scopes
  scope :unread, -> { where(read: false) }
  scope :read, -> { where(read: true) }
  scope :by_category, ->(category) { where(category: category) }
  scope :by_type, ->(type) { where(notification_type: type) }
  scope :priority_order, -> { order(Arel.sql("CASE priority WHEN 'urgent' THEN 1 WHEN 'high' THEN 2 WHEN 'normal' THEN 3 WHEN 'low' THEN 4 END"), created_at: :desc) }
  scope :recent, -> { order(created_at: :desc) }
  
  # Validations
  validates :recipient_type, :recipient_id, :notification_type, :category, :title, :message, presence: true
  validates :priority, inclusion: { in: %w[urgent high normal low] }
  validates :category, inclusion: { in: %w[service crm sales finance system broadcast communications ai projects] }
  
  # Notification types with their default settings
  TYPES = {
    # Service notifications
    service_ticket_assigned: { category: 'service', priority: 'high', title: 'Service Ticket Assigned' },
    service_ticket_updated: { category: 'service', priority: 'normal', title: 'Service Ticket Updated' },
    service_ticket_completed: { category: 'service', priority: 'normal', title: 'Service Ticket Completed' },
    
    # Warranty Claim notifications
    warranty_claim_assigned: { category: 'service', priority: 'normal', title: 'Warranty Claim Assigned' },
    warranty_claim_status_changed: { category: 'service', priority: 'normal', title: 'Warranty Claim Status Update' },
    
    # CRM notifications
    lead_assigned: { category: 'crm', priority: 'high', title: 'Lead Assigned to You' },
    deal_sheet_buyer_design: { category: 'crm', priority: 'normal', title: 'A buyer saved a design' },
    contact_assigned: { category: 'crm', priority: 'normal', title: 'Contact Assigned to You' },
    account_assigned: { category: 'crm', priority: 'normal', title: 'Account Assigned to You' },
    contact_updated: { category: 'crm', priority: 'low', title: 'Contact Information Updated' },
    task_assigned: { category: 'crm', priority: 'high', title: 'Task Assigned to You' },
    appointment_assigned: { category: 'crm', priority: 'high', title: 'Appointment Assigned to You' },
    task_due_soon: { category: 'crm', priority: 'high', title: 'Task Due Soon' },
    task_overdue: { category: 'crm', priority: 'urgent', title: 'Task Overdue' },
    activity_reminder: { category: 'crm', priority: 'normal', title: 'Activity Reminder' },
    # Followers (backlog E86)
    follower_added: { category: 'crm', priority: 'normal', title: 'You Are Now a Follower' },
    followed_record_assigned: { category: 'crm', priority: 'normal', title: 'A Record You Follow Was Reassigned' },
    lead_status_changed: { category: 'crm', priority: 'normal', title: 'Lead Status Changed' },
    followed_record_activity: { category: 'crm', priority: 'high', title: 'Activity on a Record You Follow' },
    
    # Sales notifications
    deal_assigned: { category: 'sales', priority: 'high', title: 'Deal Assigned to You' },
    quote_accepted: { category: 'sales', priority: 'high', title: 'Quote Accepted' },
    quote_rejected: { category: 'sales', priority: 'normal', title: 'Quote Rejected' },
    deal_stage_changed: { category: 'sales', priority: 'normal', title: 'Deal Stage Changed' },
    deal_won: { category: 'sales', priority: 'high', title: 'Deal Won!' },
    deal_lost: { category: 'sales', priority: 'normal', title: 'Deal Lost' },
    home_sold_choose_new_home: { category: 'sales', priority: 'high', title: 'Home Sold — Choose a New Home' },
    
    # Finance notifications
    payment_received: { category: 'finance', priority: 'normal', title: 'Payment Received' },
    payment_failed: { category: 'finance', priority: 'high', title: 'Payment Failed' },
    invoice_sent: { category: 'finance', priority: 'normal', title: 'Invoice Sent' },
    invoice_overdue: { category: 'finance', priority: 'high', title: 'Invoice Overdue' },
    
    # System notifications
    message_received: { category: 'system', priority: 'normal', title: 'New Message' },
    mention_received: { category: 'system', priority: 'normal', title: 'You Were Mentioned' },
    approval_required: { category: 'system', priority: 'high', title: 'Approval Required' },
    approval_completed: { category: 'system', priority: 'normal', title: 'Approval Completed' },
    truebuild_price_update: { category: 'sales', priority: 'normal', title: 'New Factory Prices' },
    truebuild_price_request: { category: 'sales', priority: 'normal', title: 'Price Book Correction' },
    truebuild_factory_run: { category: 'system', priority: 'normal', title: 'TrueView Factory Run' },
    new_homes_digest: { category: 'system', priority: 'normal', title: 'New Homes From the Feeds' },
    truebuild_catalog_review: { category: 'system', priority: 'high', title: 'New Homes and Catalog Changes' },
    onboarding_update: { category: 'system', priority: 'normal', title: 'Onboarding Checklist' },
    # A dealer's own texting registration needs DealerTide (E96 phase 4).
    texting_registration: { category: 'system', priority: 'high', title: 'Texting Registration' },
    
    # Broadcast notifications
    broadcast_message: { category: 'broadcast', priority: 'normal', title: 'Company Announcement' },
    system_alert: { category: 'broadcast', priority: 'urgent', title: 'System Alert' },

    # SMS / Communications notifications
    sms_reply_received: { category: 'communications', priority: 'high', title: 'SMS Reply Received' },
    # Lead Assistant (E96) passed a conversation to a person.
    assistant_handoff: { category: 'communications', priority: 'high', title: 'Lead Assistant Needs You' },
    # Quinn AI wrote an email reply a rep approves before it goes (E96).
    assistant_draft: { category: 'communications', priority: 'high', title: 'Quinn AI Reply to Approve' },
    # Quinn AI booked, moved or cancelled a visit with this rep (E96 phase 2).
    assistant_booking: { category: 'crm', priority: 'high', title: 'Quinn AI Booked a Visit' },
    # Thirty minutes after a visit started with nothing marked (E96 phase 2).
    visit_check_in: { category: 'crm', priority: 'normal', title: 'Did They Make the Visit?' },
    # A text from someone not in the CRM became a lead (ColdTextHandler).
    sms_new_lead: { category: 'crm', priority: 'high', title: 'New Lead by Text' },
    # A call from someone in the CRM went unanswered (PhoneCalls::Recorder, 3CX).
    missed_call: { category: 'communications', priority: 'high', title: 'Missed Call' },
    email_reply_received: { category: 'communications', priority: 'high', title: 'Email Reply Received' },
    # A website chat visitor wrote in a chat a person has (E96).
    chat_message_received: { category: 'communications', priority: 'high', title: 'New Website Chat Message' },
    sms_cap_alert: { category: 'system', priority: 'normal', title: 'SMS Usage Alert' },
    email_cap_alert: { category: 'system', priority: 'normal', title: 'Email Usage Alert' },
    email_connection_broken: { category: 'communications', priority: 'urgent', title: 'Email Connection Needs Reconnection' },
    campaign_paused_sender: { category: 'communications', priority: 'urgent', title: 'Campaign Paused: Sender Needs Attention' },

    # Project / Contractor / Installer notifications. Their own group in
    # Notification Center (E87), so a dealer or installer can choose email and
    # text for each without wading through service tickets.
    contractor_review_submitted: { category: 'projects', priority: 'high', title: 'Contractor Submitted for Review' },
    contractor_review_approved: { category: 'projects', priority: 'normal', title: 'Work Approved' },
    contractor_review_revision: { category: 'projects', priority: 'high', title: 'Revision Requested' },
    contractor_review_rejected: { category: 'projects', priority: 'normal', title: 'Work Rejected' },
    contractor_task_assigned: { category: 'projects', priority: 'high', title: 'New Task Assignment' },
    project_phase_completed: { category: 'projects', priority: 'normal', title: 'Project Phase Completed' },
    contractor_work_log_added: { category: 'projects', priority: 'low', title: 'Work Log Entry Added' },
    contractor_invoice_submitted: { category: 'projects', priority: 'high', title: 'Contractor Invoice Submitted' },
    project_bid_submitted: { category: 'projects', priority: 'high', title: 'Bid Received' },
    project_assigned: { category: 'projects', priority: 'high', title: 'Project Work Assigned to You' },
    project_link_request: { category: 'projects', priority: 'high', title: 'Link Request From a Dealer' },
    project_job_offered: { category: 'projects', priority: 'high', title: 'New Job From a Dealer' },
    project_job_answered: { category: 'projects', priority: 'high', title: 'Installer Accepted or Declined a Job' },
    project_job_taken_back: { category: 'projects', priority: 'high', title: 'Job Taken Back' },
    project_installer_bill: { category: 'projects', priority: 'high', title: 'Bill From Your Installer' },
    project_rate_card: { category: 'projects', priority: 'high', title: 'Rate Card to Review' },
    project_rate_card_decided: { category: 'projects', priority: 'normal', title: 'Your Rate Card Was Decided' },
    project_change_order: { category: 'projects', priority: 'high', title: 'Change Order or Quote to Approve' },
    project_change_decided: { category: 'projects', priority: 'normal', title: 'Your Change Order Was Decided' },
    project_review_nudge: { category: 'projects', priority: 'normal', title: 'Project Items Still Waiting' },
    project_date_changed: { category: 'projects', priority: 'normal', title: 'Install Date Changed' },
    project_contractor_dates: { category: 'projects', priority: 'normal', title: 'Contractor Dates' },
    project_scope_changed: { category: 'projects', priority: 'high', title: 'Dealer Changed the Scope' },
    project_scope_answered: { category: 'projects', priority: 'normal', title: 'Scope Change Answered' },
    project_phase_open_tasks: { category: 'projects', priority: 'normal', title: 'Phase Closed With Open Steps' },
    company_link: { category: 'projects', priority: 'high', title: 'Linked Company' },
    project_link: { category: 'projects', priority: 'high', title: 'Linked Job' },

    # AI connector oversight (backlog E53): an AI app hit the daily record
    # limit, or kept being refused. In-app only; not push eligible.
    ai_connector_alert: { category: 'ai', priority: 'high', title: 'AI app activity to review' },

    # Credit applications (Tom, 2026-12-08): a lead finished one and is now a
    # customer; or a website application could not text its code, so the buyer
    # is waiting on the dealership.
    credit_application_completed: { category: 'sales', priority: 'high', title: 'Credit Application Finished' },
    credit_application_code_failed: { category: 'sales', priority: 'high', title: 'Credit Application Needs You' }
  }.freeze

  # Types that are allowed to reach a phone at all.
  #
  # The notification center carries everything in TYPES; a push interrupts
  # someone, so the list is deliberately short and covers only the things a rep
  # would want to be pulled out of what they are doing for. Anything not named
  # here is in-app only and never offers a push toggle in preferences. Being
  # listed here is permission, not consent: NotificationPreference decides which
  # of these default to on.
  PUSH_ELIGIBLE_TYPES = %w[
    lead_assigned
    credit_application_completed
    credit_application_code_failed
    task_assigned
    appointment_assigned
    task_due_soon
    task_overdue
    activity_reminder
    deal_assigned
    quote_accepted
    deal_won
    home_sold_choose_new_home
    service_ticket_assigned
    warranty_claim_assigned
    payment_failed
    invoice_overdue
    mention_received
    approval_required
    sms_reply_received
    assistant_handoff
    assistant_draft
    assistant_booking
    visit_check_in
    texting_registration
    sms_new_lead
    missed_call
    email_reply_received
    chat_message_received
    email_connection_broken
    campaign_paused_sender
    system_alert
    broadcast_message
    contractor_task_assigned
    contractor_review_submitted
    contractor_review_revision
    project_assigned
    project_job_offered
  ].freeze

  def self.push_eligible?(notification_type)
    PUSH_ELIGIBLE_TYPES.include?(notification_type.to_s)
  end

  def push_eligible?
    self.class.push_eligible?(notification_type)
  end

  # Groups repeat notifications about the same record into one tray entry, so
  # three updates on one deal replace each other instead of stacking.
  def push_collapse_id
    return "#{notification_type}:#{id}" if notifiable_type.blank?

    "#{notification_type}:#{notifiable_type}:#{notifiable_id}"
  end

  # Mark notification as read
  def mark_as_read!
    update!(read: true, read_at: Time.current)
  end
  
  # Mark notification as unread
  def mark_as_unread!
    update!(read: false, read_at: nil)
  end
  
  # Compute action URL if not explicitly set
  def computed_action_url
    return action_url if action_url.present?
    return nil unless notifiable.present?
    
    case notifiable_type
    when 'ServiceTicket'
      "/service/tickets/#{notifiable_id}"
    when 'WarrantyClaim'
      "/warranty/claims/#{notifiable_id}"
    when 'Lead'
      # Lead/Contact/Account land on Overview so the rep sees the contact info
      # first (a new-lead email opened on a phone used to drop them on
      # Activities). Reminders that want Activities set their own action_url.
      "/crm/leads/#{notifiable_id}"
    when 'Contact'
      "/contacts/#{notifiable_id}"
    when 'Account'
      "/accounts/#{notifiable_id}"
    when 'Deal'
      "/deals/#{notifiable_id}"
    when 'Quote'
      "/quotes/#{notifiable_id}"
    when 'Payment'
      "/finance/payments/#{notifiable_id}"
    when 'Invoice'
      "/finance/invoices/#{notifiable_id}"
    when 'Task'
      "/tasks/#{notifiable_id}"
    when 'Communication'
      # A message in an Inbox conversation opens that conversation, where the
      # rep answers it (Tom, 2026-12-02).
      return "/inbox?c=#{notifiable.conversation_id}" if notifiable.try(:conversation_id).present?

      # A staff notification about a message belongs on the record it was sent
      # against, not on the customer portal's message list, which a rep cannot
      # reach. Falls through to nil when the parent is something without a page.
      # The tab key is singular, and comm= opens this message in the viewer.
      comm_tab = "tab=communication&comm=#{notifiable_id}"
      case notifiable.try(:communicable_type)
      when 'Lead'    then "/crm/leads/#{notifiable.communicable_id}?#{comm_tab}"
      when 'Contact' then "/contacts/#{notifiable.communicable_id}?#{comm_tab}"
      when 'Account' then "/accounts/#{notifiable.communicable_id}?#{comm_tab}"
      when 'Deal'    then "/deals/#{notifiable.communicable_id}"
      end
    when 'ContractorAssignment'
      "/projects/reviews"
    when 'Bill'
      # A contractor's portal invoice waits as a draft bill (E68).
      "/accounting/bills?billId=#{notifiable_id}"
    when 'ProjectBid'
      # Bids live on the deal's Progress tab, beside the project's phases.
      deal_id = notifiable.project_bid_request&.project&.deal_id
      deal_id ? "/deals/#{deal_id}?tab=progress&projectTab=bids" : nil
    when 'CompanyLink', 'LinkRateCard'
      '/linked-companies?view=links'
    when 'ProjectLink', 'ProjectLinkChange'
      # The same job opens differently on each side of the link. A price
      # request or change order opens its job.
      pl = notifiable_type == 'ProjectLink' ? notifiable : notifiable.project_link
      if company_id == pl.installer_company_id
        '/linked-companies?view=jobs'
      else
        deal_id = pl.dealer_project&.deal_id
        deal_id ? "/deals/#{deal_id}?tab=progress" : "/deals/projects/#{pl.dealer_project_id}"
      end
    when 'Note'
      # Try to get parent URL
      if notifiable.notable_type == 'Lead'
        "/crm/leads/#{notifiable.notable_id}"
      elsif notifiable.notable_type == 'Deal'
        "/deals/#{notifiable.notable_id}"
      elsif notifiable.notable_type == 'Contact'
        "/contacts/#{notifiable.notable_id}"
      elsif notifiable.notable_type == 'Account'
        "/accounts/#{notifiable.notable_id}"
      end
    else
      nil
    end
  end
  
  # Compute action text if not explicitly set
  def computed_action_text
    return action_text if action_text.present?
    return nil unless notifiable.present?
    
    case notifiable_type
    when 'ServiceTicket'
      'View Ticket'
    when 'WarrantyClaim'
      'View Claim'
    when 'Lead'
      'View Lead'
    when 'Contact'
      'View Contact'
    when 'Account'
      'View Account'
    when 'Deal'
      'View Deal'
    when 'Quote'
      'View Quote'
    when 'Payment'
      'View Payment'
    when 'Invoice'
      'View Invoice'
    when 'Task'
      'View Task'
    when 'Communication'
      'View Message'
    when 'ContractorAssignment'
      'Review Now'
    when 'Note'
      'View Note'
    else
      'View Details'
    end
  end
  
  # Get actor display name
  def actor_name
    return nil unless actor.present?
    
    if actor.respond_to?(:name)
      actor.name
    elsif actor.respond_to?(:full_name)
      actor.full_name
    elsif actor.respond_to?(:email)
      actor.email
    else
      "User ##{actor_id}"
    end
  end
  
  # Get notifiable display name
  def notifiable_display
    return nil unless notifiable.present?
    
    if notifiable.respond_to?(:display_name)
      notifiable.display_name
    elsif notifiable.respond_to?(:name)
      notifiable.name
    elsif notifiable.respond_to?(:title)
      notifiable.title
    elsif notifiable.respond_to?(:subject)
      notifiable.subject
    else
      "#{notifiable_type} ##{notifiable_id}"
    end
  end
  
  # Time ago helper
  def time_ago
    seconds = Time.current - created_at
    
    if seconds < 60
      'Just now'
    elsif seconds < 3600
      "#{(seconds / 60).to_i}m ago"
    elsif seconds < 86400
      "#{(seconds / 3600).to_i}h ago"
    elsif seconds < 604800
      "#{(seconds / 86400).to_i}d ago"
    else
      "#{(seconds / 604800).to_i}w ago"
    end
  end
  
  # JSON representation with computed fields
  def as_json_with_details
    json = as_json(
      methods: [:computed_action_url, :computed_action_text, :actor_name, :notifiable_display, :time_ago],
      except: [:metadata, :action_data]
    )
    
    # Add attachment info if present
    if attachments.attached?
      json['attachments'] = attachments.map do |attachment|
        {
          id: attachment.id,
          filename: attachment.filename.to_s,
          content_type: attachment.content_type,
          byte_size: attachment.byte_size,
          # Use notification attachment download endpoint
          url: "/api/v1/notifications/#{id}/attachments/#{attachment.id}"
        }
      end
    end
    
    json
  end

  private

  def deliver_push_notification
    return if skip_push

    PushNotificationService.deliver(self)
  rescue StandardError => e
    # Never let push take down the notification that was just written.
    Rails.logger.error("[Push] deliver hook failed for notification #{id}: #{e.message}")
  end
end
