# frozen_string_literal: true

# Whole-project and whole-phase assignment (E69).
#
# A project or phase can have several contractors (assigned_vendor_ids, the lead
# in assigned_vendor_id) and an employee (assigned_to_id). The work itself still happens task by task: a contractor's
# tasks are ContractorAssignment rows on ProjectPhaseTask, which is what the
# contractor portal, review and notifications already run on. Assigning a phase
# hands its unstarted tasks to the new owner.
#
# A task follows its phase only while it is still following it: no contractor
# yet, or the phase's previous contractor. A task someone gave to a different
# contractor on purpose keeps that contractor. Employees work the same way.
class ProjectAssignmentService
  Result = Struct.new(:tasks_updated, :tasks_kept, :tasks_started, :phases_updated, keyword_init: true) do
    def as_json(*)
      { tasksUpdated: tasks_updated, tasksKept: tasks_kept, tasksStarted: tasks_started, phasesUpdated: phases_updated }
    end
  end

  # Assignments past this point mean the contractor has started the task.
  STARTED_ASSIGNMENT_STATUSES = %w[accepted in_progress completed].freeze

  def initialize(project, actor:)
    @project = project
    @company = project.company
    @actor = actor
    @owner_notices = []
    @user_notices = []
    @task_assigned_vendor_ids = Set.new
  end

  # changes: a key that is absent is left alone.
  #   vendors: [Vendor, ...]  everyone on it, lead first; [] clears them
  #   vendor: Vendor|nil      swaps the lead vendor only, the others stay
  #                           (awarding a bid, and callers that know one vendor)
  #   user: User|nil
  # preview: run everything, report the counts, write nothing (and notify no one).
  def assign_phase(phase, changes, apply_to_tasks:, preview: false)
    run(preview) do |result|
      assign_phase!(phase, changes, apply_to_tasks, result)
    end
  end

  # apply_to_phases: phases still following the project (no owner, or the
  # project's previous owner) take the new owner, and so do their unstarted tasks.
  def assign_project(changes, apply_to_phases:, preview: false)
    run(preview) do |result|
      old_vendor_ids = @project.assigned_vendor_ids
      old_user_id = @project.assigned_to_id
      new_vendor_ids = new_vendor_ids_for(@project, changes)
      attrs = {}
      attrs[:assigned_vendor_ids] = new_vendor_ids if new_vendor_ids
      attrs[:assigned_to_id] = changes[:user]&.id if changes.key?(:user)
      @project.update!(attrs) if attrs.any?
      note_owners(new_vendor_ids, old_vendor_ids, nil)
      note_user(changes[:user], old_user_id, nil) if changes.key?(:user)

      if apply_to_phases
        @project.project_phases.where.not(status: %w[completed skipped]).ordered.each do |phase|
          phase_changes = {}
          if new_vendor_ids && (target = following_vendors(phase.assigned_vendor_ids, old_vendor_ids, new_vendor_ids))
            phase_changes[:vendor_ids] = target
          end
          if changes.key?(:user) && phase.assigned_to_id.in?([nil, old_user_id])
            phase_changes[:user] = changes[:user]
          end
          next if phase_changes.empty?

          result.phases_updated += 1
          assign_phase!(phase, phase_changes, true, result)
        end
      end
    end
  end

  # A task added to a live phase starts with the phase's owners.
  def inherit_for_new_task!(task)
    phase = task.project_phase
    task.update!(assigned_to_id: phase.assigned_to_id) if task.assigned_to_id.nil? && phase.assigned_to_id
    ids = phase.assigned_vendor_ids
    return if ids.empty? || task.contractor_assignments.any?

    # A phase a linked installer runs: they hear about a new task only when the
    # dealer sends it (E106), not through a portal assignment as well.
    ids -= [ProjectLinkScope.map_for(phase)&.project_link&.company_link&.dealer_vendor_id]
    active = @company.vendors.active.where(id: ids).index_by(&:id)
    ids.filter_map { |id| active[id] }.each { |vendor| assign_contractor!(task, vendor) }
  end

  private

  def run(preview)
    result = Result.new(tasks_updated: 0, tasks_kept: 0, tasks_started: 0, phases_updated: 0)
    ActiveRecord::Base.transaction do
      yield result
      # Rolling back also drops the after_commit notifications, so a preview
      # never emails a contractor.
      raise ActiveRecord::Rollback if preview
    end
    unless preview
      send_owner_notices
      tell_linked_installers
      ProjectNotices.employee_assigned(@project, @user_notices, actor: @actor)
    end
    result
  end

  # A new project or phase owner hears about it through their task emails. One
  # who got no tasks out of it (a phase with no tasks yet, or tasks all taken)
  # gets one notice per change instead.
  def note_owners(new_ids, old_ids, phase)
    (Array(new_ids) - old_ids).each { |id| @owner_notices << [vendor(id), phase] if vendor(id) }
  end

  # The full list a change leaves on a project or phase, or nil when the change
  # says nothing about vendors.
  def new_vendor_ids_for(record, changes)
    if changes.key?(:vendor_ids)
      changes[:vendor_ids]
    elsif changes.key?(:vendors)
      Array(changes[:vendors]).compact.each { |v| remember(v) }.map(&:id).uniq
    elsif changes.key?(:vendor)
      remember(changes[:vendor]) if changes[:vendor]
      [changes[:vendor]&.id, *(record.assigned_vendor_ids - [record.assigned_vendor_id])].compact.uniq
    end
  end

  # The vendors something below should have after its owner went from old_ids
  # to new_ids, or nil when it is not following: someone outside the old list
  # was put on it on purpose. One narrowed to part of the list keeps that part,
  # less anyone taken off, and takes the new list only if nobody is left.
  def following_vendors(current, old_ids, new_ids)
    return nil if (current - old_ids).any?
    return new_ids if current.empty? || current.to_set == old_ids.to_set

    (current & new_ids).presence || new_ids
  end

  def remember(vendor)
    (@vendors ||= {})[vendor.id] = vendor
  end

  # Active only: one made inactive since is never handed work.
  def vendor(id)
    (@vendors ||= {})[id] ||= @company.vendors.active.find_by(id: id)
  end

  # An employee given the project or a phase hears about it (E87): one notice
  # per person listing what they got.
  def note_user(user, old_user_id, phase)
    return if user.nil? || user.id == old_user_id

    @user_notices << [user, phase]
  end

  def send_owner_notices
    @owner_notices.reject { |vendor, _| @task_assigned_vendor_ids.include?(vendor.id) }
                  .uniq { |vendor, _| vendor.id }
                  .each do |vendor, phase|
      ProjectNotificationService.notify_contractor_owner_assigned(vendor, @project, phase: phase)
    end
  end

  # A vendor that is a linked installer company has its own DealerTide users.
  # The vendor record rarely has text consent, so the email to it was all they
  # got (E87 retest): its admins hear as users too, email and text by their
  # own switches.
  def tell_linked_installers
    @owner_notices.group_by(&:first).each do |vendor, rows|
      link = CompanyLink.active.where(dealer_vendor_id: vendor.id).where.not(installer_company_id: nil).first
      CompanyLinkNotifier.vendor_assigned(link, @project, rows.map(&:last), actor: @actor) if link
    end
  end

  def assign_phase!(phase, changes, apply_to_tasks, result)
    old_vendor_ids = phase.assigned_vendor_ids
    old_user_id = phase.assigned_to_id
    new_vendor_ids = new_vendor_ids_for(phase, changes)
    attrs = {}
    attrs[:assigned_vendor_ids] = new_vendor_ids if new_vendor_ids
    attrs[:assigned_to_id] = changes[:user]&.id if changes.key?(:user)
    phase.update!(attrs) if attrs.any?
    note_owners(new_vendor_ids, old_vendor_ids, phase)
    note_user(changes[:user], old_user_id, phase) if changes.key?(:user)
    return unless apply_to_tasks

    phase.project_phase_tasks.includes(:contractor_assignments).each do |task|
      if started?(task)
        result.tasks_started += 1
        next
      end

      changed = false
      kept = false

      if new_vendor_ids
        case apply_contractors(task, old_vendor_ids, new_vendor_ids)
        when :changed then changed = true
        when :kept then kept = true
        end
      end

      if changes.key?(:user)
        new_user_id = changes[:user]&.id
        if task.assigned_to_id == new_user_id
          # already right
        elsif task.assigned_to_id.in?([nil, old_user_id])
          task.update!(assigned_to_id: new_user_id)
          sync_rich_task_user(phase, task, old_user_id, new_user_id)
          changed = true
        else
          kept = true
        end
      end

      if changed
        result.tasks_updated += 1
      elsif kept
        result.tasks_kept += 1
      end
    end
  end

  # :changed, :kept (another contractor was put on it on purpose) or :same.
  def apply_contractors(task, old_ids, new_ids)
    assignments = task.contractor_assignments.to_a
    current = assignments.map(&:vendor_id).uniq
    # Already exactly right, or already with the one vendor it would be given.
    return :same if current.to_set == new_ids.to_set || (new_ids.one? && current.include?(new_ids.first))

    target = following_vendors(current, old_ids, new_ids)
    return :kept if target.nil?
    return :same if target.to_set == current.to_set

    assignments.reject { |a| target.include?(a.vendor_id) }.each(&:destroy!)
    (target - current).each { |id| assign_contractor!(task, vendor(id)) if vendor(id) }
    :changed
  end

  def assign_contractor!(task, vendor)
    @task_assigned_vendor_ids << vendor.id
    task.contractor_assignments.create!(
      contractor: vendor,
      company: @company,
      assigned_by: @actor,
      status: 'assigned',
      assigned_at: Time.current
    )
  end

  def started?(task)
    task.status == 'completed' ||
      task.contractor_assignments.any? { |a| a.status.in?(STARTED_ASSIGNMENT_STATUSES) || a.review_status.present? }
  end

  # Template builds make a ProjectTask beside each ProjectPhaseTask with the same
  # title. There is no key between them, so match on phase and title.
  def sync_rich_task_user(phase, task, old_user_id, new_user_id)
    phase.tasks.where(title: task.name, status: 'pending', assigned_to_id: [nil, old_user_id].uniq)
         .update_all(assigned_to_id: new_user_id, updated_at: Time.current)
  end
end
