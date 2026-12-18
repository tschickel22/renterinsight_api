# frozen_string_literal: true

module Api
  module V1
    class ProjectsController < ApplicationController
      before_action :set_company_scope
      before_action :set_project, only: %i[show update destroy advance_phase undo_advance skip_phase set_phase_status toggle_task assign_phase_task_contractor unassign_phase_task_contractor assign_phase_task_user unassign_phase_task_user export_pdf flush_assignment_notifications pause_assignment_notifications resume_assignment_notifications skip_assignment_notification unskip_assignment_notification assign_phase assign_project dismiss_assignment_issues]

      # GET /api/v1/projects
      def index
        return unless authorize_action!('deals', 'read')

        projects = @company.projects.not_deleted

        # RBAC location filtering
        if current_user.uses_rbac?
          unless current_user.effective_admin?
            location_ids = permission_service.accessible_location_ids
            projects = location_ids.any? ?
              projects.where("location_id IN (?) OR location_id IS NULL", location_ids) :
              projects
          end
        end

        # Location selector filter — skip when all_locations=true (e.g. deal project lookup)
        unless params[:all_locations] == 'true'
          projects = projects.for_current_location
        end

        # Stats BEFORE search (for tiles)
        all_count = projects.count
        status_counts = {
          active: projects.where(status: 'active').count,
          completed: projects.where(status: 'completed').count,
          on_hold: projects.where(status: 'on_hold').count,
          cancelled: projects.where(status: 'cancelled').count
        }

        # Filters
        projects = projects.by_status(params[:status]) if params[:status].present?
        projects = projects.by_owner(params[:owner_id]) if params[:owner_id].present?
        projects = projects.by_deal(params[:deal_id]) if params[:deal_id].present?

        # Search
        if params[:search].present?
          search_term = "%#{params[:search]}%"
          projects = projects.where(
            "name ILIKE ? OR project_number ILIKE ? OR customer_name ILIKE ? OR home_make ILIKE ? OR home_model ILIKE ?",
            search_term, search_term, search_term, search_term, search_term
          )
        end

        # Sorting
        sort_by = params[:sort_by] || 'created_at'
        sort_order = params[:sort_order]&.downcase == 'asc' ? :asc : :desc
        allowed_sorts = %w[created_at updated_at name project_number status progress_percent customer_name]
        sort_by = 'created_at' unless allowed_sorts.include?(sort_by)
        projects = projects.order(sort_by => sort_order)

        # Count after filters (for pagination)
        filtered_count = projects.count

        # Paginate
        page = (params[:page] || 1).to_i
        per_page = [(params[:per_page] || 50).to_i, 200].min
        projects = projects.offset((page - 1) * per_page).limit(per_page)

        render json: {
          items: projects.as_json(
            only: %i[id name project_number status progress_percent phase_count completed_phase_count
                     customer_name customer_email customer_phone home_make home_model home_serial_number
                     delivery_street delivery_city delivery_state delivery_zip
                     started_at estimated_completion_date actual_completion_date
                     owner_id deal_id vehicle_id location_id current_phase_id
                     budget_amount actual_cost labor_cost materials_cost subcontractor_cost other_cost land_parcel_id
                     client_visible created_at updated_at],
            methods: [:current_phase_name, :progress_display, :home_display_name, :delivery_address_display]
          ),
          meta: {
            total: filtered_count,
            page: page,
            per_page: per_page,
            total_pages: (filtered_count.to_f / per_page).ceil,
            stats: status_counts.merge(total: all_count)
          }
        }
      end

      # GET /api/v1/projects/:id
      def show
        return unless authorize_action!('deals', 'read')

        # Phases a linked installer company is running (E68 step 5): their
        # status comes from the installer, so the page says who has them.
        linked = ProjectLinkPhase.joins(:project_link)
                                 .where(project_links: { dealer_project_id: @project.id, status: 'accepted' })
                                 .includes(project_link: :installer_company)
                                 .to_h { |lp| [lp.dealer_phase_id.to_s, lp.project_link.installer_company.name] }
        render json: {
          project: @project.as_json(
            only: %i[id name project_number description status progress_percent phase_count completed_phase_count
                     customer_name customer_email customer_phone home_make home_model home_serial_number
                     delivery_street delivery_city delivery_state delivery_zip
                     started_at estimated_completion_date actual_completion_date
                     owner_id deal_id vehicle_id location_id current_phase_id project_template_id
                     budget_amount actual_cost labor_cost materials_cost subcontractor_cost other_cost land_parcel_id
                     client_visible share_media_with_client client_access_token custom_field_values created_at updated_at
                     assigned_vendor_id assigned_to_id assignment_issues],
            methods: [:current_phase_name, :progress_display, :home_display_name, :delivery_address_display, :assigned_vendor_ids],
            include: {
              assigned_vendors: { only: %i[id name contact_name trade_type] },
              assigned_vendor: { only: %i[id name contact_name trade_type] },
              assigned_to: { only: %i[id first_name last_name email] }
            }
          ),
          phases: @project.project_phases.ordered.includes(:assigned_vendor, :assigned_to, project_phase_tasks: [:assigned_to, { contractor_assignments: :contractor }]).as_json(
            only: %i[id name description position status is_required
                     started_at completed_at estimated_start_date estimated_completion_date estimated_days
                     estimated_budget actual_cost
                     visible_to_client notify_client_on_start notify_client_on_complete client_notified_complete
                     share_media_with_client
                     notes client_notes icon color completed_by_id created_at updated_at
                     assigned_vendor_id assigned_to_id],
            methods: [:status_display, :overdue?, :duration_days, :task_progress_percent, :tasks_summary,
                      :computed_estimated_days, :computed_start_date, :computed_completion_date, :assigned_vendor_ids],
            include: {
              assigned_vendors: { only: %i[id name contact_name trade_type] },
              assigned_vendor: { only: %i[id name contact_name trade_type] },
              assigned_to: { only: %i[id first_name last_name email] },
              project_phase_tasks: {
                only: %i[id name position status is_required completed_at completed_by_id
                         assigned_to_id visible_to_client client_actionable client_acknowledged_at client_acknowledged_by
                         estimated_days estimated_start_date estimated_completion_date],
                methods: [:work_log_count],
                include: {
                  assigned_to: {
                    only: %i[id first_name last_name email]
                  },
                  contractor_assignments: {
                    only: %i[id status assigned_at notified_at notification_paused_at notification_skipped_at review_status submitted_for_review_at review_notified_at client_review_required client_review_status
                           accepted_at proposed_start_date proposed_work_days proposed_end_date proposed_for dates_status accept_notes],
                    include: {
                      contractor: {
                        only: %i[id name contact_name trade_type phone email]
                      }
                    }
                  }
                }
              }
            }
          ).each { |ph| ph['linked_installer_name'] = linked[ph['id'].to_s] }
        }
      end

      # GET /api/v1/projects/:id/export_pdf
      def export_pdf
        return unless authorize_action!('deals', 'read')

        sections = if params[:sections].present?
          params[:sections].split(',').map(&:strip)
        else
          nil
        end

        pdf_content = ProjectPdfGenerator.new(@project, sections: sections, company: @company).generate

        send_data pdf_content,
          filename: "Project-#{@project.project_number || @project.id}.pdf",
          type: 'application/pdf',
          disposition: params[:inline] == 'true' ? 'inline' : 'attachment'
      end

      # POST /api/v1/projects/:id/flush_assignment_notifications
      # Immediately flushes any pending batched contractor-assignment emails for this
      # project AND any pending dealer-review emails. Dispatches INLINE (not via the
      # debounced job) so the response only returns after emails are sent and
      # notified_at / review_notified_at have been stamped.
      def flush_assignment_notifications
        return unless authorize_action!('deals', 'update')

        # 1. Contractor assignment emails — find distinct contractors with pending rows.
        # Flush respects pause AND skip: if the user paused/skipped, that intent holds.
        contractor_ids = ContractorAssignment.joins(
          "INNER JOIN project_phase_tasks ON project_phase_tasks.id = contractor_assignments.assignable_id"
        ).joins(
          "INNER JOIN project_phases ON project_phases.id = project_phase_tasks.project_phase_id"
        ).where(
          contractor_assignments: {
            assignable_type: 'ProjectPhaseTask',
            notified_at: nil,
            notification_paused_at: nil,
            notification_skipped_at: nil
          },
          project_phases: { project_id: @project.id }
        ).distinct.pluck(:contractor_id)

        contractor_sent = 0
        # Who can't be reached, said out loud: an address that bounced before
        # used to fail here silently while the rows were marked sent (E87).
        undeliverable = []
        contractor_ids.each do |cid|
          problem = ProjectNotificationService.undeliverable_reason(::Vendor.find_by(id: cid), @company)
          undeliverable << problem if problem
          contractor_sent += ProjectNotificationService.dispatch_pending_assignments_for_contractor(cid)
        end

        # 2. Dealer review emails for this project (if flush is clicked from the Reviews UI)
        review_sent = ProjectNotificationService.dispatch_pending_reviews_for_project(@project.id)

        render json: {
          flushed: contractor_sent,
          contractor_ids: contractor_ids,
          reviews_flushed: review_sent,
          undeliverable: undeliverable
        }
      end

      # POST /api/v1/projects/:id/pause_assignment_notifications
      # Pauses the auto-send timer for all pending unsent assignments on this project.
      def pause_assignment_notifications
        return unless authorize_action!('deals', 'update')

        count = project_pending_assignments_scope
          .where(contractor_assignments: { notification_paused_at: nil })
          .update_all(notification_paused_at: Time.current)

        render json: { ok: true, paused: count }
      end

      # POST /api/v1/projects/:id/resume_assignment_notifications
      # Clears pause on all paused (still-pending) assignments for this project
      # and re-enqueues the debounced notifier job so the timer restarts.
      def resume_assignment_notifications
        return unless authorize_action!('deals', 'update')

        resumed_scope = project_pending_assignments_scope
          .where.not(contractor_assignments: { notification_paused_at: nil })

        contractor_ids = resumed_scope.distinct.pluck(:contractor_id)
        count = resumed_scope.update_all(notification_paused_at: nil)

        # Re-enqueue the debounced job per contractor so the timer restarts.
        delay = (ENV['CONTRACTOR_NOTIFICATION_DELAY_MINUTES'] || 10).to_i.minutes
        contractor_ids.each do |cid|
          ContractorAssignmentNotifierJob.set(wait: delay).perform_later(cid)
        end

        render json: { ok: true, resumed: count, contractor_ids: contractor_ids }
      end

      # POST /api/v1/projects/:id/skip_assignment_notification
      # Body: { assignment_id: <int> }
      # Marks a single pending assignment's notification as skipped (don't send this batch).
      def skip_assignment_notification
        return unless authorize_action!('deals', 'update')

        assignment = find_project_assignment(params[:assignment_id])
        return unless assignment

        if assignment.notified_at.present?
          return render json: { error: 'Cannot skip an already-sent notification' }, status: :unprocessable_entity
        end

        assignment.update!(notification_skipped_at: Time.current)
        render json: { ok: true, assignment: assignment_notification_state(assignment) }
      end

      # POST /api/v1/projects/:id/unskip_assignment_notification
      # Body: { assignment_id: <int> }
      def unskip_assignment_notification
        return unless authorize_action!('deals', 'update')

        assignment = find_project_assignment(params[:assignment_id])
        return unless assignment

        if assignment.notified_at.present?
          return render json: { error: 'Cannot modify an already-sent notification' }, status: :unprocessable_entity
        end

        assignment.update!(notification_skipped_at: nil)
        render json: { ok: true, assignment: assignment_notification_state(assignment) }
      end

      # POST /api/v1/projects
      def create
        return unless authorize_action!('deals', 'create')

        if params[:template_id].present? && params[:deal_id].present?
          # Create from template + deal
          create_from_template_and_deal
        elsif params[:template_id].present?
          # Create from template (standalone)
          create_from_template
        else
          # Manual creation
          create_manual
        end
      end

      # PATCH /api/v1/projects/:id
      def update
        return unless authorize_action!('deals', 'update')

        # Merge custom_field_values (Section 24 pattern)
        if params[:project][:custom_field_values].present?
          existing = @project.custom_field_values || {}
          merged = existing.merge(params[:project][:custom_field_values].to_unsafe_h)
          params[:project][:custom_field_values] = merged
        end

        if @project.update(project_params)
          render json: @project.as_json(
            only: %i[id name project_number description status progress_percent customer_name
                     estimated_completion_date owner_id client_visible
                     budget_amount actual_cost labor_cost materials_cost subcontractor_cost other_cost land_parcel_id
                     updated_at],
            methods: [:current_phase_name]
          )
        else
          render json: { errors: @project.errors.full_messages }, status: :unprocessable_entity
        end
      end

      # DELETE /api/v1/projects/:id
      def destroy
        return unless authorize_action!('deals', 'delete')

        @project.update!(is_deleted: true)
        render json: { message: 'Project deleted' }
      end

      # POST /api/v1/projects/:id/advance_phase
      def advance_phase
        return unless authorize_action!('deals', 'update')

        result = @project.advance_phase!(completed_by: current_user)

        if result[:error]
          render json: { error: result[:error] }, status: :unprocessable_entity
        else
          render json: {
            message: "Phase '#{result[:completed_phase].name}' completed",
            completed_phase: result[:completed_phase].as_json(only: %i[id name status completed_at]),
            next_phase: result[:next_phase]&.as_json(only: %i[id name status started_at]),
            project: @project.reload.as_json(
              only: %i[id status progress_percent completed_phase_count current_phase_id actual_completion_date],
              methods: [:current_phase_name]
            )
          }
        end
      end

      # POST /api/v1/projects/:id/set_phase_status
      def set_phase_status
        return unless authorize_action!('deals', 'update')

        phase = @project.project_phases.find_by(id: params[:phase_id])
        return render(json: { error: 'Phase not found' }, status: :not_found) unless phase

        new_status = params[:status]
        return render(json: { error: 'Status is required' }, status: :bad_request) if new_status.blank?

        result = @project.set_phase_status!(phase, new_status, changed_by: current_user,
                                            close_open_tasks: ActiveModel::Type::Boolean.new.cast(params[:close_open_tasks]))

        if result[:error]
          render json: { error: result[:error] }, status: :unprocessable_entity
        else
          render json: {
            message: "Phase '#{phase.name}' set to #{new_status.humanize}",
            phase: result[:phase].as_json(
              only: %i[id name position status started_at completed_at completed_by_id]
            ),
            project: @project.reload.as_json(
              only: %i[id status progress_percent completed_phase_count phase_count current_phase_id actual_completion_date],
              methods: [:current_phase_name]
            )
          }
        end
      end

      # POST /api/v1/projects/:id/undo_advance
      def undo_advance
        return unless authorize_action!('deals', 'update')

        result = @project.undo_last_advance!(undone_by: current_user)

        if result[:error]
          render json: { error: result[:error] }, status: :unprocessable_entity
        else
          render json: {
            message: "Phase '#{result[:restored_phase].name}' restored to in progress",
            restored_phase: result[:restored_phase].as_json(only: %i[id name status started_at]),
            reverted_phase: result[:reverted_phase]&.as_json(only: %i[id name status]),
            project: @project.reload.as_json(
              only: %i[id status progress_percent completed_phase_count current_phase_id actual_completion_date],
              methods: [:current_phase_name]
            )
          }
        end
      end

      # POST /api/v1/projects/:id/skip_phase
      def skip_phase
        return unless authorize_action!('deals', 'update')

        phase = @project.project_phases.find_by(id: params[:phase_id])
        return render(json: { error: 'Phase not found' }, status: :not_found) unless phase

        result = @project.skip_phase!(phase, skipped_by: current_user)

        if result[:error]
          render json: { error: result[:error] }, status: :unprocessable_entity
        else
          render json: {
            message: "Phase '#{result[:skipped_phase].name}' skipped",
            project: @project.reload.as_json(
              only: %i[id status progress_percent completed_phase_count current_phase_id],
              methods: [:current_phase_name]
            )
          }
        end
      end

      # POST /api/v1/projects/:id/toggle_task
      # Body: { phase_id: N, task_id: N }
      def toggle_task
        return unless authorize_action!('deals', 'update')

        phase = @project.project_phases.find_by(id: params[:phase_id])
        return render(json: { error: 'Phase not found' }, status: :not_found) unless phase

        task = phase.project_phase_tasks.find_by(id: params[:task_id])
        return render(json: { error: 'Task not found' }, status: :not_found) unless task

        # A phase run by a linked installer (E68) follows the installer's
        # copy, tasks included.
        if (installer = phase.linked_installer_name)
          return render json: { error: "#{phase.name} is run by #{installer}. Its tasks are ticked off there." }, status: :unprocessable_entity
        end

        # Ticking a task starts its phase, so a phase on a price hold
        # (E68 step 6) refuses before the task changes.
        if task.status != 'completed' && phase.status == 'not_started' && (held = phase.price_hold_message)
          return render json: { error: held }, status: :unprocessable_entity
        end

        if task.status == 'completed'
          task.reopen!
        else
          task.complete!(by: current_user)
          # Auto-advance phase to in_progress when first task is checked
          if phase.status == 'not_started'
            phase.update!(status: 'in_progress', started_at: phase.started_at || Time.current)
            @project.recalc_current_phase!
            @project.update_progress_cache!
            @project.save!
          end
        end

        render json: {
          task: task.as_json(only: %i[id name status completed_at]),
          phase: phase.reload.as_json(
            only: %i[id status started_at],
            methods: %i[task_progress_percent tasks_summary]
          ),
          project: @project.reload.as_json(
            only: %i[id progress_percent completed_phase_count current_phase_id]
          )
        }
      end

      # POST /api/v1/projects/:id/assign_phase_task_contractor
      # Body: { phase_id:, task_id:, contractor_id:, notes: }
      def assign_phase_task_contractor
        return unless authorize_action!('contractors', 'create')

        phase = @project.project_phases.find_by(id: params[:phase_id])
        return render(json: { error: 'Phase not found' }, status: :not_found) unless phase

        task = phase.project_phase_tasks.find_by(id: params[:task_id])
        return render(json: { error: 'Task not found' }, status: :not_found) unless task

        contractor = @company.vendors.not_deleted.find(params[:contractor_id])

        # Check if already assigned
        existing = task.contractor_assignments.find_by(contractor_id: contractor.id)
        if existing
          return render(json: { error: 'Contractor already assigned to this task' }, status: :unprocessable_entity)
        end

        assignment = task.contractor_assignments.build(
          contractor: contractor,
          company: @company,
          assigned_by: current_user,
          status: 'assigned',
          assigned_at: Time.current,
          notes: params[:notes]
        )

        if assignment.save
          render json: {
            message: 'Contractor assigned',
            assignment: {
              id: assignment.id,
              contractorId: contractor.id,
              contractorName: contractor.name,
              contactName: contractor.contact_name,
              tradeType: contractor.trade_type,
              status: assignment.status,
              assignedAt: assignment.assigned_at
            }
          }, status: :created
        else
          render json: { errors: assignment.errors.full_messages }, status: :unprocessable_entity
        end
      rescue ActiveRecord::RecordNotFound
        render json: { error: 'Contractor not found' }, status: :not_found
      end

      # DELETE /api/v1/projects/:id/unassign_phase_task_contractor
      # Body: { phase_id:, task_id:, contractor_id: }
      def unassign_phase_task_contractor
        return unless authorize_action!('contractors', 'delete')

        phase = @project.project_phases.find_by(id: params[:phase_id])
        return render(json: { error: 'Phase not found' }, status: :not_found) unless phase

        task = phase.project_phase_tasks.find_by(id: params[:task_id])
        return render(json: { error: 'Task not found' }, status: :not_found) unless task

        assignment = task.contractor_assignments.find_by!(contractor_id: params[:contractor_id])
        assignment.destroy
        head :no_content
      rescue ActiveRecord::RecordNotFound
        render json: { error: 'Assignment not found' }, status: :not_found
      end

      # POST /api/v1/projects/:id/assign_phase_task_user
      # Body: { phase_id:, task_id:, user_id: }
      def assign_phase_task_user
        return unless authorize_action!('deals', 'update')

        phase = @project.project_phases.find_by(id: params[:phase_id])
        return render(json: { error: 'Phase not found' }, status: :not_found) unless phase

        task = phase.project_phase_tasks.find_by(id: params[:task_id])
        return render(json: { error: 'Task not found' }, status: :not_found) unless task

        user = @company.users.find_by(id: params[:user_id])
        return render(json: { error: 'User not found' }, status: :not_found) unless user

        task.update!(assigned_to: user)

        render json: {
          message: 'User assigned',
          task: {
            id: task.id,
            name: task.name,
            assignedToId: user.id,
            assignedTo: {
              id: user.id,
              firstName: user.first_name,
              lastName: user.last_name,
              email: user.email
            }
          }
        }
      end

      # DELETE /api/v1/projects/:id/unassign_phase_task_user
      # Body: { phase_id:, task_id: }
      def unassign_phase_task_user
        return unless authorize_action!('deals', 'update')

        phase = @project.project_phases.find_by(id: params[:phase_id])
        return render(json: { error: 'Phase not found' }, status: :not_found) unless phase

        task = phase.project_phase_tasks.find_by(id: params[:task_id])
        return render(json: { error: 'Task not found' }, status: :not_found) unless task

        task.update!(assigned_to: nil)
        head :no_content
      end

      # POST /api/v1/projects/:id/assign_phase
      # Body: { phase_id:, assigned_vendor_ids?: [lead first], assigned_to_id?:, apply_to_tasks:, preview: }
      # A key left out is left alone; null clears it. apply_to_tasks hands the
      # phase's unstarted tasks to the new owner (ProjectAssignmentService).
      # preview reports what applying would change and writes nothing.
      def assign_phase
        return unless authorize_action!('deals', 'update')

        phase = @project.project_phases.find_by(id: params[:phase_id])
        return render(json: { error: 'Phase not found' }, status: :not_found) unless phase

        changes = assignment_changes
        return if performed?

        result = ProjectAssignmentService.new(@project, actor: current_user)
          .assign_phase(phase, changes, apply_to_tasks: truthy?(params[:apply_to_tasks]), preview: truthy?(params[:preview]))
        render json: { result: result, phase: phase.reload.as_json(only: %i[id assigned_vendor_id assigned_to_id], methods: [:assigned_vendor_ids]) }
      end

      # POST /api/v1/projects/:id/assign_project
      # Body: { assigned_vendor_ids?: [lead first], assigned_to_id?:, apply_to_phases:, preview: }
      def assign_project
        return unless authorize_action!('deals', 'update')

        changes = assignment_changes
        return if performed?

        result = ProjectAssignmentService.new(@project, actor: current_user)
          .assign_project(changes, apply_to_phases: truthy?(params[:apply_to_phases]), preview: truthy?(params[:preview]))
        render json: { result: result, project: @project.reload.as_json(only: %i[id assigned_vendor_id assigned_to_id], methods: [:assigned_vendor_ids]) }
      end

      # DELETE /api/v1/projects/:id/assignment_issues
      # The dealer has seen the "left unassigned" notice from the template build.
      def dismiss_assignment_issues
        return unless authorize_action!('deals', 'update')

        @project.update!(assignment_issues: [])
        head :no_content
      end

      # GET /api/v1/projects/grid
      # Template-aware grid for the Project Summary page
      def grid
        return unless authorize_action!('deals', 'read')

        template_id = params[:template_id]
        return render(json: { error: 'template_id is required' }, status: :bad_request) if template_id.blank?

        # 'none': projects not built from a template, above all an installer's
        # jobs from linked dealers (E87). Their phases come from the dealer, so
        # the columns are the phase names those projects actually have.
        #
        # 'dealer-<id>': an installer's jobs whose dealer project was built from
        # that dealer template. The columns are the dealer's steps, matched by
        # phase name (the installer's copies keep the dealer's names).
        untemplated = template_id == 'none'
        dealer_jobs = dealer_template_jobs
        by_name = untemplated || template_id.to_s.start_with?('dealer-')
        projects = @company.projects.not_deleted.includes(:project_phases, :location, deal: [:account, :contact])
        if untemplated
          projects = projects.where(project_template_id: nil).where.not(id: dealer_jobs.values.flatten)
        elsif template_id.to_s.start_with?('dealer-')
          tid = template_id.to_s.delete_prefix('dealer-').to_i
          template = ProjectTemplate.find_by(id: tid) if dealer_jobs.key?(tid)
          return render(json: { error: 'Template not found' }, status: :not_found) unless template

          projects = projects.where(id: dealer_jobs[tid])
        else
          template = @company.project_templates.active.find_by(id: template_id)
          return render(json: { error: 'Template not found' }, status: :not_found) unless template

          projects = projects.where(project_template_id: template_id)
        end

        # Active only leaves out finished jobs and cancelled ones (a job a
        # dealer took back stays as a cancelled copy).
        unless params[:include_completed] == 'true'
          projects = projects.where.not(status: %w[completed cancelled])
        end

        projects = projects.where(location_id: params[:location_id]) if params[:location_id].present?

        if current_user.uses_rbac? && !current_user.effective_admin?
          location_ids = permission_service.accessible_location_ids
          projects = location_ids.any? ? projects.where(location_id: location_ids) : projects.none
        end

        page        = (params[:page] || 1).to_i
        per_page    = [(params[:per_page] || 100).to_i, 500].min
        total_count = projects.count
        projects    = projects.order(created_at: :desc).offset((page - 1) * per_page).limit(per_page)

        # A column per template phase, keyed by position; untemplated projects
        # line up by phase name instead.
        template_phases = if untemplated
          names = projects.flat_map { |pr| pr.project_phases.sort_by(&:position).map(&:name) }.uniq.first(30)
          names.each_with_index.map { |name, i| ProjectTemplatePhase.new(id: -(i + 1), name: name, position: i) }
        else
          template.project_template_phases.order(:position).to_a
        end

        # An installer's copy of a dealer's job has no deal: its client is the
        # customer named on the project, and it says which dealer sent it.
        from_dealer = ProjectLink.where(installer_project_id: projects.map(&:id)).includes(:dealer_company)
                                 .to_h { |pl| [pl.installer_project_id, pl.dealer_company&.name] }

        project_rows = projects.map do |project|
          phase_map = {}
          project.project_phases.includes(:project_phase_tasks).each do |ph|
            task_pct = ph.task_progress_percent  # nil if no tasks, 0-100 if tasks exist
            pct = if ph.status == 'completed' || ph.status == 'skipped'
                    100
                  elsif task_pct.present?
                    # Use task completion % when tasks exist
                    task_pct
                  elsif ph.status == 'in_progress'
                    if ph.started_at && ph.estimated_days.to_i > 0
                      elapsed = ((Time.current - ph.started_at) / 1.day).round
                      [(elapsed.to_f / ph.estimated_days * 100).round, 99].min
                    else
                      50
                    end
                  else
                    0
                  end
            phase_map[by_name ? ph.name : ph.position] = { status: ph.status, progress_percent: pct }
          end

          deal = project.deal
          {
            id:                    project.id,
            project_number:        project.project_number,
            status:                project.status,
            progress_percent:      project.progress_percent,
            completed_phase_count: project.completed_phase_count,
            phase_count:           project.phase_count,
            current_phase_name:    project.current_phase_name,
            deal: deal ? { id: deal.id, name: deal.name, deal_number: deal.deal_number, value: deal.calculated_value } : nil,
            account: deal&.account ? { id: deal.account.id, name: deal.account.name } : nil,
            contact: deal&.contact ? { id: deal.contact.id, full_name: [deal.contact.first_name, deal.contact.last_name].compact.join(' ') } : nil,
            name:                  project.name,
            customer_name:         project.customer_name.presence,
            dealer_name:           from_dealer[project.id],
            location: project.location ? { id: project.location.id, name: project.location.name } : nil,
            phases: template_phases.map do |tp|
              pd = phase_map[by_name ? tp.name : tp.position] || {}
              { template_phase_id: tp.id, position: tp.position, status: pd[:status] || 'not_started', progress_percent: pd[:progress_percent] || 0 }
            end
          }
        end

        render json: {
          template: if untemplated
                      { id: 'none', name: 'No template', phases: template_phases.map { |tp| { id: tp.id, name: tp.name, position: tp.position, color: nil, icon: nil } } }
                    elsif by_name
                      { id: template_id, name: template.name, phases: template_phases.as_json(only: %i[id name position color icon]) }
                    else
                      { id: template.id, name: template.name, phases: template_phases.as_json(only: %i[id name position color icon]) }
                    end,
          projects: project_rows,
          # The dealer templates this company's jobs came from, for the picker.
          dealer_templates: dealer_template_options(dealer_jobs),
          meta: { total: total_count, page: page, per_page: per_page, total_pages: (total_count.to_f / per_page).ceil }
        }
      end

      # GET /api/v1/projects/summary
      def summary
        return unless authorize_action!('deals', 'read')

        projects = @company.projects.not_deleted

        # RBAC location filtering
        if current_user.uses_rbac?
          unless current_user.effective_admin?
            location_ids = permission_service.accessible_location_ids
            projects = location_ids.any? ?
              projects.where("location_id IN (?) OR location_id IS NULL", location_ids) :
              projects
          end
        end

        # Location selector filter
        projects = projects.for_current_location

        active_projects = projects.where(status: 'active')

        render json: {
          total: projects.count,
          active: active_projects.count,
          completed: projects.where(status: 'completed').count,
          on_hold: projects.where(status: 'on_hold').count,
          cancelled: projects.where(status: 'cancelled').count,
          avg_progress: active_projects.average(:progress_percent)&.round(1) || 0,
          overdue: active_projects.where("estimated_completion_date < ?", Date.current).count,
          recent: projects.order(created_at: :desc).limit(5).as_json(
            only: %i[id name project_number status progress_percent customer_name current_phase_id created_at],
            methods: [:current_phase_name, :home_display_name]
          )
        }
      end

      private

      # Installer side: { dealer template id => [installer project ids] } for
      # jobs handed over by linked dealers.
      def dealer_template_jobs
        ProjectLink.where(installer_company_id: @company.id).where.not(installer_project_id: nil)
                   .joins(:dealer_project).where.not(projects: { project_template_id: nil })
                   .pluck('projects.project_template_id', :installer_project_id)
                   .group_by(&:first).transform_values { |rows| rows.map(&:last) }
      end

      def dealer_template_options(dealer_jobs)
        return [] if dealer_jobs.empty?

        ProjectTemplate.where(id: dealer_jobs.keys).includes(:company).map do |t|
          { id: "dealer-#{t.id}", name: "#{t.company&.name}: #{t.name}" }
        end.sort_by { |o| o[:name] }
      end

      # Shared scope: pending, unsent contractor assignments on a ProjectPhaseTask
      # in the current @project. Used by pause/resume endpoints.
      def project_pending_assignments_scope
        ContractorAssignment.joins(
          "INNER JOIN project_phase_tasks ON project_phase_tasks.id = contractor_assignments.assignable_id"
        ).joins(
          "INNER JOIN project_phases ON project_phases.id = project_phase_tasks.project_phase_id"
        ).where(
          contractor_assignments: { assignable_type: 'ProjectPhaseTask', notified_at: nil },
          project_phases: { project_id: @project.id }
        )
      end

      # Loads an assignment by id scoped to the current project.
      # Renders a 404 and returns nil if not found.
      def find_project_assignment(assignment_id)
        assignment = ContractorAssignment.joins(
          "INNER JOIN project_phase_tasks ON project_phase_tasks.id = contractor_assignments.assignable_id"
        ).joins(
          "INNER JOIN project_phases ON project_phases.id = project_phase_tasks.project_phase_id"
        ).where(
          contractor_assignments: { assignable_type: 'ProjectPhaseTask' },
          project_phases: { project_id: @project.id }
        ).find_by(id: assignment_id)

        unless assignment
          render json: { error: 'Assignment not found for this project' }, status: :not_found
          return nil
        end

        assignment
      end

      def assignment_notification_state(assignment)
        {
          id: assignment.id,
          notified_at: assignment.notified_at,
          notification_paused_at: assignment.notification_paused_at,
          notification_skipped_at: assignment.notification_skipped_at
        }
      end

      # Default project owner waterfall (overridable via params[:owner_id]):
      # 1. Explicit owner_id in params
      # 2. Deal's account.owner (sales rep that owns the account)
      # 3. Deal's owner
      # 4. current_user
      # Contractor and employee from params, scoped to this company. Assigning
      # needs an active one; clearing (null) is always allowed.
      def assignment_changes
        changes = {}
        if params.key?(:assigned_vendor_ids)
          ids = VendorList.clean(params[:assigned_vendor_ids])
          found = @company.vendors.active.where(id: ids).index_by(&:id)
          if (ids - found.keys).any?
            return render(json: { error: 'Vendor not found or not active' }, status: :unprocessable_entity)
          end
          changes[:vendors] = ids.map { |id| found[id] }
        elsif params.key?(:assigned_vendor_id)
          if params[:assigned_vendor_id].present?
            vendor = @company.vendors.active.find_by(id: params[:assigned_vendor_id])
            return render(json: { error: 'Vendor not found or not active' }, status: :unprocessable_entity) unless vendor
            changes[:vendor] = vendor
          else
            changes[:vendor] = nil
          end
        end
        if params.key?(:assigned_to_id)
          if params[:assigned_to_id].present?
            user = @company.users.active.find_by(id: params[:assigned_to_id])
            return render(json: { error: 'Employee not found or not active' }, status: :unprocessable_entity) unless user
            changes[:user] = user
          else
            changes[:user] = nil
          end
        end
        changes
      end

      def truthy?(value)
        ActiveModel::Type::Boolean.new.cast(value) || false
      end

      def resolve_default_project_owner(deal = nil)
        if params[:owner_id].present?
          explicit = @company.users.find_by(id: params[:owner_id])
          return explicit if explicit
        end

        if deal
          account = deal.account rescue nil
          return account.owner if account&.respond_to?(:owner) && account.owner.present?
          return deal.owner if deal.respond_to?(:owner) && deal.owner.present?
        end

        current_user
      end

      def set_project
        @project = @company.projects.not_deleted.find(params[:id])
      rescue ActiveRecord::RecordNotFound
        render json: { error: 'Project not found' }, status: :not_found
      end

      def project_params
        params.require(:project).permit(
          :name, :description, :status, :owner_id, :location_id,
          :customer_name, :customer_email, :customer_phone,
          :home_make, :home_model, :home_serial_number, :vehicle_id,
          :delivery_street, :delivery_city, :delivery_state, :delivery_zip,
          :estimated_completion_date, :client_visible, :share_media_with_client,
          :budget_amount, :land_parcel_id,
          custom_field_values: {}
          # NEVER permit: :company_id (Section 16)
        )
      end

      def create_from_template_and_deal
        template = @company.project_templates.active.find_by(id: params[:template_id])
        return render(json: { error: 'Template not found' }, status: :not_found) unless template

        deal = @company.deals.find_by(id: params[:deal_id])
        return render(json: { error: 'Deal not found' }, status: :not_found) unless deal

        # Default project owner waterfall: explicit param → account owner → deal owner → current_user.
        # This lets a sales rep own the account/deal while a PM can be explicitly set as project owner.
        default_owner = resolve_default_project_owner(deal)

        project = template.create_project!(
          company: @company,
          deal: deal,
          name: params[:name],
          owner: default_owner,
          created_by: current_user
        )

        # Auto-start the project
        project.start!

        render json: {
          project: project.as_json(
            only: %i[id name project_number status progress_percent customer_name current_phase_id],
            methods: [:current_phase_name]
          ),
          phases: project.project_phases.ordered.as_json(
            only: %i[id name position status visible_to_client icon color]
          )
        }, status: :created

      rescue ActiveRecord::RecordInvalid => e
        render json: { errors: e.record.errors.full_messages }, status: :unprocessable_entity
      end

      def create_from_template
        template = @company.project_templates.active.find_by(id: params[:template_id])
        return render(json: { error: 'Template not found' }, status: :not_found) unless template

        project = template.create_project!(
          company: @company,
          name: params[:name],
          owner: current_user,
          created_by: current_user
        )

        project.start!

        render json: {
          project: project.as_json(
            only: %i[id name project_number status progress_percent current_phase_id],
            methods: [:current_phase_name]
          )
        }, status: :created

      rescue ActiveRecord::RecordInvalid => e
        render json: { errors: e.record.errors.full_messages }, status: :unprocessable_entity
      end

      def create_manual
        project = @company.projects.build(project_params)
        project.owner_id ||= current_user.id
        project.created_by_id = current_user.id
        project.location_id ||= Current.location_id if Current.location_id.present?

        if project.save
          render json: project.as_json(
            only: %i[id name project_number status created_at]
          ), status: :created
        else
          render json: { errors: project.errors.full_messages }, status: :unprocessable_entity
        end
      end
    end
  end
end
