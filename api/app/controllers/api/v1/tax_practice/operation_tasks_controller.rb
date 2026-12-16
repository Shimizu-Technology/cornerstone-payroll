# frozen_string_literal: true

module Api
  module V1
    module TaxPractice
      # Operations Board tasks (#977), for every Tax staff role: the board
      # across cycles ("my tasks" or the firm's), edits, completion and
      # reopening. Every write locks the cycle's tasks in ID order, so
      # concurrent completions and reopens see each other and never deadlock.
      #
      # - complete: every dependency must be done (422
      #   dependencies_incomplete); a task that needs evidence takes an
      #   evidence_note or an https proof_url (422 evidence_required).
      # - reopen: refused while a task that depends on it is done (422
      #   dependents_done); reopen that one first.
      # - Migrated history (legacy_readonly) is read-only (422
      #   legacy_readonly); its time-entry links stay readable.
      #
      # The database enforces the same rules (PracticeOperationsGuards).
      class OperationTasksController < BaseController
        include TaxPracticeOperationsSupport

        EDITABLE = %i[assigned_to_id due_on notes status].freeze
        EDITABLE_STATUSES = %w[not_started in_progress blocked].freeze

        before_action :set_task, only: %i[update complete reopen]
        before_action :refuse_legacy_task!, only: %i[update complete reopen]

        # GET /api/v1/tax_practice/operation_tasks
        # assignee: "me", "unassigned" or a user ID; status, category,
        # practice_operation_cycle_id, tax_client_id, due_from, due_to.
        def index
          scope = filtered_scope
          return unless scope

          page, per_page = page_params
          total = scope.count
          tasks = scope.order(Arel.sql("practice_operation_tasks.due_on ASC NULLS LAST"), :position, :id)
            .offset((page - 1) * per_page).limit(per_page).to_a
          tax_audit("read", resource_type: "PracticeOperationTask",
            metadata: { result_count: tasks.size, total: total, assignee: assignee_filter_label })
          render json: { operation_tasks: tasks.map { |task| PracticeOperationsPayload.task(task) },
            meta: { page: page, per_page: per_page, total: total } }
        end

        # PATCH /api/v1/tax_practice/operation_tasks/:id
        # Moves between not_started, in_progress and blocked; done is reached
        # through complete and left through reopen.
        def update
          body = params.require(:operation_task)
          guard = lambda do |task|
            next unless body.key?(:status) && (!EDITABLE_STATUSES.include?(body[:status]) || task.done?)

            [ :refuse, "use_complete_or_reopen", "Complete a task with POST /complete and reopen it with POST /reopen" ]
          end
          change_task!(guard) { @task.assign_attributes(body.permit(*EDITABLE)) }
        end

        # POST /api/v1/tax_practice/operation_tasks/:id/complete
        # { evidence_note, proof_url }
        def complete
          guard = ->(task) { [ :unchanged, { already_done: true } ] if task.done? }
          change_task!(guard) do
            @task.assign_attributes(params.fetch(:operation_task, {}).permit(:evidence_note, :proof_url))
            @task.status = "done"
            @task.completed_by = current_user
          end
        end

        # POST /api/v1/tax_practice/operation_tasks/:id/reopen
        def reopen
          guard = ->(task) { [ :unchanged, { already_open: true } ] unless task.done? }
          change_task!(guard) { @task.status = "not_started" }
        end

        private

        def set_task
          @task = find_tax_record!(PracticeOperationTask, params[:id])
          @cycle = @task&.cycle
          @tax_audit_tax_client_id = @cycle&.tax_client_id
        end

        def refuse_legacy_task!
          render_legacy_refused(@task) if @task.legacy_readonly || @cycle.legacy_readonly
        end

        # Locks the cycle's tasks in ID order (the same order every writer
        # uses), reloads the task under that lock, then asks the guard (which
        # sees the locked, current task) whether to refuse or to answer as
        # unchanged; otherwise applies the change, saves, refreshes the cycle's
        # status and logs it. Refusals are logged 422s; an edit that changes
        # nothing is a logged read.
        def change_task!(guard = nil)
          outcome = nil
          PracticeOperationTask.transaction do
            @cycle.lock!
            locked = @cycle.tasks.order(:id).lock.to_a.index_by(&:id)
            @task = locked.fetch(@task.id)
            outcome = guard&.call(@task)
            next if outcome

            yield
            @task.save!
            next unless @task.saved_changes?

            @cycle.refresh_status!
            record_tax_audit!("mutation", resource: @task, metadata: { changed_fields: changed_fields(@task),
              status: @task.status, cycle_id: @cycle.id, evidence_given: (@task.evidence_note.present? || @task.proof_url.present? if @task.done?) }.compact)
          end
          if outcome&.first == :refuse
            return render_tax_refused(code: outcome[1], resource_type: "PracticeOperationTask", error: outcome[2],
              metadata: { task_id: @task.id })
          end

          if outcome
            tax_audit("read", resource: @task, metadata: outcome[1])
          elsif !@task.saved_changes?
            tax_audit("read", resource: @task, metadata: { unchanged: true })
          end
          render json: { operation_task: PracticeOperationsPayload.task(@task), cycle_status: @cycle.status }
        rescue ActiveRecord::RecordInvalid
          render_tax_refused(code: refusal_code, record: @task)
        rescue ActiveRecord::StatementInvalid => error
          render_database_refusal(error, resource_type: "PracticeOperationTask", message: "The task change was refused",
            metadata: { task_id: @task.id })
        end

        def refusal_code
          return "dependencies_incomplete" if @task.dependencies_refused?
          return "dependents_done" if @task.dependents_refused?
          return "evidence_required" if @task.evidence_refused?

          "operation_task_invalid"
        end

        def filtered_scope
          scope = PracticeOperationTask.for_organization(tax_organization)
            .joins(:cycle).merge(PracticeOperationCycle.for_organization(tax_organization))
          case (assignee = params[:assignee].to_s)
          when "" then nil
          when "me" then scope = scope.where(assigned_to_id: current_user.id)
          when "unassigned" then scope = scope.where(assigned_to_id: nil)
          else
            id = tax_record_id(assignee)
            return refuse_filter(:assignee) unless id

            scope = scope.where(assigned_to_id: id)
          end
          if params[:status].present?
            statuses = params[:status] == "open" ? PracticeOperationTask::STATUSES - [ "done" ] : [ params[:status] ]
            return refuse_filter(:status) unless (statuses - PracticeOperationTask::STATUSES).empty?

            scope = scope.where(status: statuses)
          end
          if params[:category].present?
            return refuse_filter(:category) unless PracticeOperationRecord::CATEGORIES.include?(params[:category])

            scope = scope.where(practice_operation_cycles: { category: params[:category] })
          end
          { practice_operation_cycle_id: :practice_operation_tasks, tax_client_id: :practice_operation_cycles }.each do |key, table|
            next if params[key].blank?

            id = tax_record_id(params[key])
            return refuse_filter(key) unless id

            scope = scope.where(table => { key => id })
          end
          { due_from: "practice_operation_tasks.due_on >= ?", due_to: "practice_operation_tasks.due_on <= ?" }.each do |key, condition|
            next if params[key].blank?

            date = iso_date(params[key])
            return refuse_filter(key) unless date

            scope = scope.where(condition, date)
          end
          scope
        end

        def assignee_filter_label
          assignee = params[:assignee].to_s
          %w[me unassigned].include?(assignee) ? assignee : (assignee.present? ? "user" : "firm")
        end
      end
    end
  end
end
