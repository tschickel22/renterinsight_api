# frozen_string_literal: true

class Project < ApplicationRecord
  include LocationAware

  STATUSES = %w[active completed on_hold cancelled].freeze

  belongs_to :company
  belongs_to :location, optional: true
  belongs_to :deal, optional: true
  belongs_to :project_template, optional: true
  belongs_to :vehicle, optional: true
  belongs_to :land_parcel, optional: true
  belongs_to :owner, class_name: 'User', foreign_key: 'owner_id', optional: true
  belongs_to :created_by, class_name: 'User', foreign_key: 'created_by_id', optional: true
  # Whole-project owners (E69); phases and tasks inherit them. See ProjectAssignmentService.
  belongs_to :assigned_vendor, class_name: 'Vendor', optional: true
  include VendorList
  vendor_list :assigned_vendor_ids, lead: :assigned_vendor_id
  belongs_to :assigned_to, class_name: 'User', optional: true

  has_many :project_phases, -> { order(:position) }, dependent: :destroy
  has_many :tasks, class_name: 'ProjectTask', dependent: :destroy
  has_many :notification_preferences, class_name: 'ProjectNotificationPreference', dependent: :destroy
  has_many :project_cost_items, dependent: :destroy
  has_many :project_bid_requests, dependent: :destroy
  has_many :project_material_usages, dependent: :destroy
  has_many :project_documents, dependent: :destroy

  # Validations
  validates :name, presence: true
  validates :status, presence: true, inclusion: { in: STATUSES }
  validates :project_number, uniqueness: { scope: :company_id }, allow_nil: true

  # Scopes
  scope :active_projects, -> { where(status: 'active', is_deleted: [false, nil]) }
  scope :not_deleted, -> { where(is_deleted: [false, nil]) }
  scope :by_status, ->(status) { where(status: status) if status.present? }
  scope :by_owner, ->(user_id) { where(owner_id: user_id) if user_id.present? }
  scope :by_deal, ->(deal_id) { where(deal_id: deal_id) if deal_id.present? }

  # Callbacks
  before_create :generate_project_number
  before_create :generate_client_access_token
  before_create :set_started_at

  # ============================================================================
  # PHASE MANAGEMENT
  # ============================================================================

  # Get the current active phase
  def current_phase
    return nil if current_phase_id.nil?
    project_phases.find_by(id: current_phase_id)
  end

  # Advance to the next phase (mark current complete, start next)
  def advance_phase!(completed_by: nil)
    current = current_phase
    return { error: 'No current phase set' } unless current
    return { error: 'Current phase is already completed' } if current.status == 'completed'
    return linked_phase_error(current) if linked_phase_error(current)
    return { error: current.price_hold_message } if current.status == 'not_started' && current.price_hold_message

    # Complete the current phase
    current.mark_complete!(completed_by: completed_by)

    # Find the next phase
    next_phase = project_phases.where('position > ?', current.position)
                               .where.not(status: 'skipped')
                               .order(:position)
                               .first

    if next_phase
      next_phase.mark_in_progress! unless next_phase.price_hold_message
      self.current_phase_id = next_phase.id
    else
      # All phases done — project is complete
      self.status = 'completed'
      self.actual_completion_date = Date.current
      self.current_phase_id = nil
    end

    update_progress_cache!
    save!

    { success: true, completed_phase: current, next_phase: next_phase }
  end

  # Set a specific phase to a given status (manual control)
  # close_open_tasks: completing the phase also ticks off its open tasks
  # (E87), which the person closing it is asked about.
  def set_phase_status!(phase, new_status, changed_by: nil, close_open_tasks: false)
    return { error: 'Phase not found in this project' } unless phase.project_id == id
    return { error: 'Invalid status' } unless ProjectPhase::STATUSES.include?(new_status)
    return linked_phase_error(phase) if linked_phase_error(phase)
    if phase.status == 'not_started' && new_status.in?(%w[in_progress completed]) && (held = phase.price_hold_message)
      return { error: held }
    end

    old_status = phase.status

    # One clock reading: completed_at and started_at were each read from
    # Time.current, so a phase completed straight from not started showed
    # its completion a few microseconds before its start.
    now = Time.current

    ActiveRecord::Base.transaction do
      case new_status
      when 'completed'
        phase.update!(
          status: 'completed',
          completed_at: now,
          completed_by_id: changed_by&.id,
          started_at: phase.started_at || now
        )
        if close_open_tasks
          phase.project_phase_tasks.where.not(status: 'completed').find_each { |task| task.complete!(by: changed_by) }
        end
      when 'in_progress'
        phase.update!(
          status: 'in_progress',
          started_at: phase.started_at || now,
          completed_at: nil,
          completed_by_id: nil
        )
      when 'not_started'
        phase.update!(
          status: 'not_started',
          started_at: nil,
          completed_at: nil,
          completed_by_id: nil
        )
      end

      # Recalculate current_phase_id: prefer in_progress, else first not_started
      recalc_current_phase!

      # If all phases done, mark project complete
      remaining = project_phases.where.not(status: %w[completed skipped]).count
      if remaining == 0
        self.status = 'completed'
        self.actual_completion_date = Date.current
      elsif status == 'completed'
        self.status = 'active'
        self.actual_completion_date = nil
      end

      update_progress_cache!
      save!
    end

    note_open_tasks(phase, new_status, changed_by) unless Current.project_link_sync

    { success: true, phase: phase.reload, old_status: old_status }
  end

  # A phase closed with steps still open goes to Review Updates for the
  # phase's person and the project owner (E87), and comes off once the steps
  # are ticked (ProjectPhaseTask) or the phase is reopened.
  def note_open_tasks(phase, new_status, changed_by)
    if new_status != 'completed'
      ProjectNotices.close!(subject: phase, kinds: 'phase_open_tasks', resolution: 'reopened', by: changed_by)
      return
    end
    left = phase.project_phase_tasks.pending.count
    return if left.zero?

    steps = "#{left} open #{'step'.pluralize(left)}"
    by = changed_by ? " by #{changed_by.full_name.presence || changed_by.email}" : ''
    title = "#{phase.name} closed with #{steps}"
    text = "#{phase.name} on #{name} was marked complete#{by} with #{steps}. Tick them off or reopen the phase."
    people = [phase.assigned_to, owner].compact.uniq.reject { |u| changed_by && u.id == changed_by.id }
    url = deal_id ? "/deals/#{deal_id}?tab=progress" : "/deals/projects/#{id}"
    ProjectNotices.deliver(users: people, company: company, type: :project_phase_open_tasks, notifiable: phase,
                           title: title, message: text, action_url: url,
                           item: { kind: 'phase_open_tasks', subject: phase, title: "#{title}, #{name}", detail: text,
                                   from_name: changed_by&.full_name, project: self, phase: phase,
                                   assigned_user: phase.assigned_to || owner, metadata: { open_tasks: left } })
  rescue => e
    Rails.logger.error("[Project] open tasks note for phase #{phase&.id}: #{e.class}: #{e.message}")
  end

  # Recalculate current_phase_id based on phase statuses
  def recalc_current_phase!
    in_progress = project_phases.find_by(status: 'in_progress')
    if in_progress
      self.current_phase_id = in_progress.id
    else
      first_pending = project_phases.where(status: 'not_started').order(:position).first
      self.current_phase_id = first_pending&.id
    end
  end

  # Undo the last phase advancement (revert most recently completed phase)
  def undo_last_advance!(undone_by: nil)
    phases = project_phases.order(:position)

    # Find the most recently completed phase
    last_completed = phases.where(status: 'completed').order(completed_at: :desc).first
    return { error: 'No completed phases to undo' } unless last_completed
    return linked_phase_error(last_completed) if linked_phase_error(last_completed)

    # Find the current in-progress phase (the one that was started after the completion)
    current_in_progress = phases.find_by(status: 'in_progress')

    ActiveRecord::Base.transaction do
      # Reset the current in-progress phase back to not_started (if there is one)
      if current_in_progress
        current_in_progress.update!(
          status: 'not_started',
          started_at: nil
        )
      end

      # Revert the last completed phase back to in_progress
      last_completed.update!(
        status: 'in_progress',
        completed_at: nil,
        completed_by_id: nil
      )

      # Restore project status if it was marked completed
      if status == 'completed'
        self.status = 'active'
        self.actual_completion_date = nil
      end

      self.current_phase_id = last_completed.id
      update_progress_cache!
      save!
    end

    { success: true, restored_phase: last_completed, reverted_phase: current_in_progress }
  end

  # Skip a phase (mark as skipped, don't advance)
  def skip_phase!(phase, skipped_by: nil)
    return { error: 'Phase not found in this project' } unless phase.project_id == id
    return { error: 'Cannot skip a required phase' } if phase.is_required?
    return linked_phase_error(phase) if linked_phase_error(phase)
    return { error: 'Phase is already completed' } if phase.status == 'completed'

    phase.update!(
      status: 'skipped',
      completed_by_id: skipped_by&.id,
      completed_at: Time.current
    )

    # If the skipped phase was the current phase, advance to next
    if current_phase_id == phase.id
      next_phase = project_phases.where('position > ?', phase.position)
                                 .where.not(status: 'skipped')
                                 .order(:position)
                                 .first
      if next_phase
        next_phase.mark_in_progress! unless next_phase.price_hold_message
        update!(current_phase_id: next_phase.id)
      else
        update!(status: 'completed', actual_completion_date: Date.current, current_phase_id: nil)
      end
    end

    update_progress_cache!
    { success: true, skipped_phase: phase }
  end

  # Recalculate cached progress fields
  def update_progress_cache!
    phases = project_phases.reload
    total = phases.count
    completed = phases.where(status: %w[completed skipped]).count
    pct = total > 0 ? ((completed.to_f / total) * 100).round : 0

    # Set current phase if not set
    current = phases.find_by(status: 'in_progress') || phases.where(status: 'not_started').order(:position).first

    update_columns(
      phase_count: total,
      completed_phase_count: completed,
      progress_percent: pct,
      current_phase_id: current&.id
    )
  end

  # Phase 2A: Called by ProjectTask after_save to update project progress
  # Delegates to update_progress_cache! which counts completed phases
  def recalculate_completion!
    update_progress_cache!
  end

  def start!
    first_phase = project_phases.order(:position).first
    return unless first_phase && first_phase.status == 'not_started' && first_phase.price_hold_message.nil?

    first_phase.mark_in_progress!
    update!(current_phase_id: first_phase.id, started_at: Date.current)
    update_progress_cache!
  end

  # ============================================================================
  # DISPLAY HELPERS
  # ============================================================================

  def current_phase_name
    current_phase&.name || (status == 'completed' ? 'Completed' : 'Not Started')
  end

  def progress_display
    "#{completed_phase_count}/#{phase_count}"
  end

  # A phase a linked installer company is running takes its status from them
  # (E68 step 5d); only the sync may change it here.
  def linked_phase_error(phase)
    return nil if Current.project_link_sync

    name = phase.linked_installer_name
    name && { error: "#{phase.name} is run by #{name}. Its status comes from them." }
  end

  def customer_display_name
    customer_name.presence || deal&.customer_display_name || 'Unknown'
  end

  def home_display_name
    parts = [home_make, home_model].compact.reject(&:blank?)
    parts.any? ? parts.join(' ') : vehicle&.display_name
  end

  def delivery_address_display
    parts = [delivery_street, delivery_city, delivery_state, delivery_zip].compact.reject(&:blank?)
    parts.join(', ')
  end

  # ============================================================================
  # COST TRACKING
  # ============================================================================

  # Actual cost is what has been incurred: approved, paid or disputed lines.
  # Pending lines (an awarded bid, a linked installer's fee) are committed
  # but not yet spent, and are reported apart (committed_cost).
  def recalculate_costs!
    items = project_cost_items.not_deleted.where.not(status: 'pending')
    totals = items.group(:cost_type).sum(:amount)

    update_columns(
      labor_cost: totals['labor'] || 0,
      materials_cost: totals['materials'] || 0,
      subcontractor_cost: totals['subcontractor'] || 0,
      other_cost: (totals.except('labor', 'materials', 'subcontractor').values.sum),
      actual_cost: items.sum(:amount)
    )
  end

  # Awarded but not yet billed.
  def committed_cost
    project_cost_items.not_deleted.where(status: 'pending').sum(:amount)
  end

  # What the job will cost once everything committed is billed.
  def projected_cost
    (actual_cost || 0) + committed_cost
  end

  # Budget left after what is spent and what is committed.
  def budget_variance
    return nil unless budget_amount
    budget_amount - projected_cost
  end

  def budget_variance_percentage
    return nil unless budget_amount && budget_amount > 0
    ((budget_variance / budget_amount) * 100).round(1)
  end

  def over_budget?
    return false unless budget_amount
    projected_cost > budget_amount
  end

  private

  # Auto-generate unique project number per company: P-000001
  def generate_project_number
    return if project_number.present?

    last_num = 0
    if company_id.present?
      result = self.class.connection.select_value(
        "SELECT MAX(CAST(SUBSTRING(project_number FROM 3) AS INTEGER)) FROM projects " \
        "WHERE company_id = #{company_id} AND project_number ~ '^P-[0-9]+$'"
      )
      last_num = result.to_i
    end

    self.project_number = "P-#{(last_num + 1).to_s.rjust(6, '0')}"
  end

  def generate_client_access_token
    return if client_access_token.present?
    self.client_access_token = SecureRandom.urlsafe_base64(32)
  end

  def set_started_at
    self.started_at ||= Date.current
  end
end
