# frozen_string_literal: true

module Api
  module V1
    module TaxPractice
      # The Daily Task Board (#977), for every Tax staff role. A task belongs
      # to one ChST date and may link a tax client, service type or tax
      # return of the same organization.
      #
      # - index: one date (default today) or a range of up to MAX_RANGE_DAYS;
      #   scope "mine" or "firm"; status (or "open"/"done"), priority,
      #   assigned_to_id, tax_client_id, tax_return_id.
      # - reorder: task_ids lists every task of the date once.
      #
      # Every write takes the organization's lock first and then locks rows in
      # ID order, so concurrent board edits serialize and never deadlock.
      # - bulk_create: up to MAX_BULK tasks for one date, all or none.
      # - copy_to_date: up to MAX_COPY tasks to another date, appended in
      #   order, reset to not_started. A task already copied to that date is
      #   skipped, so copying again adds nothing; an assignee who no longer
      #   holds a Tax grant is left off the copy.
      # - No way of adding a task takes a date past
      #   PracticeDailyTask::MAX_PER_DATE (422 daily_task_date_full).
      #
      # Spreadsheet import is DailyTaskImportsController.
      class DailyTasksController < BaseController
        include TaxPracticeOperationsSupport

        PERMITTED = %i[
          title description priority status due_on assigned_to_id tax_client_id practice_service_type_id tax_return_id
        ].freeze
        ID_FIELDS = %w[assigned_to_id tax_client_id practice_service_type_id tax_return_id].freeze
        ID_FILTERS = %i[assigned_to_id tax_client_id tax_return_id].freeze
        MAX_RANGE_DAYS = 62
        MAX_BULK = 100
        MAX_COPY = 200
        MAX_PER_DATE = PracticeDailyTask::MAX_PER_DATE
        DATE_FULL = "A date can hold at most #{MAX_PER_DATE} tasks".freeze

        class DateFull < StandardError; end

        before_action :set_task, only: %i[show update destroy]

        # GET /api/v1/tax_practice/daily_tasks
        def index
          scope = filtered_scope
          return unless scope

          tasks = scope.includes(:tax_client).order(:task_date, :position, :id).limit(MAX_PER_DATE).to_a
          tax_audit("read", resource_type: "PracticeDailyTask", metadata: { result_count: tasks.size,
            from: @from.iso8601, to: @to.iso8601, scope: board_scope })
          render json: {
            daily_tasks: serialize_daily_tasks(tasks),
            staff_members: active_staff_members,
            meta: { from: @from, to: @to, scope: board_scope, today: PayrollBusinessClock.today },
            statuses: PracticeDailyTask::STATUSES, done_statuses: PracticeDailyTask::DONE_STATUSES,
            priorities: PracticeDailyTask::PRIORITIES
          }
        end

        # GET /api/v1/tax_practice/daily_tasks/:id
        def show
          tax_audit("read", resource: @task)
          render json: { daily_task: serialize_daily_task(@task) }
        end

        # POST /api/v1/tax_practice/daily_tasks
        def create
          return unless valid_reference_ids?(params[:daily_task])

          date = task_date_param(params.dig(:daily_task, :task_date))
          return unless date

          task = build_task(task_params, date)
          save_tasks!([ task ], date, created: true) { |tasks| append_positions!(tasks, date) }
          render json: { daily_task: serialize_daily_task(task) }, status: :created unless performed?
        end

        # PATCH /api/v1/tax_practice/daily_tasks/:id
        # Moving a task to another date appends it to that date.
        def update
          return unless valid_reference_ids?(params[:daily_task])

          body = params.require(:daily_task)
          date = body.key?(:task_date) ? task_date_param(body[:task_date]) : @task.task_date
          return unless date

          save_tasks!([ @task ], date) do
            @task.lock!
            @task.assign_attributes(task_params)
            @task.completed_by = current_user if @task.done? && @task.will_save_change_to_status?
            if date != @task.task_date
              @task.task_date = date
              append_positions!([ @task ], date)
            end
          end
          return if performed?

          tax_audit("read", resource: @task, metadata: { unchanged: true }) unless @task.saved_changes?
          render json: { daily_task: serialize_daily_task(@task) }
        end

        # DELETE /api/v1/tax_practice/daily_tasks/:id
        def destroy
          PracticeDailyTask.transaction do
            OrganizationLock.acquire!(tax_organization, mode: "FOR NO KEY UPDATE")
            @task.lock!
            PracticeDailyTask.for_organization(tax_organization).where(copied_from_id: @task.id).order(:id).lock
              .update_all(copied_from_id: nil, updated_at: Time.current)
            @task.destroy!
            record_tax_audit!("mutation", resource: @task, tax_client_id: @task.tax_client_id, metadata: { deleted: true })
          end
          head :no_content
        end

        # POST /api/v1/tax_practice/daily_tasks/reorder
        # { task_date, task_ids }
        def reorder
          date = task_date_param(params[:task_date])
          return unless date

          ids = id_list(params[:task_ids], MAX_PER_DATE)
          tasks = []
          refused = false
          PracticeDailyTask.transaction do
            OrganizationLock.acquire!(tax_organization, mode: "FOR NO KEY UPDATE")
            tasks = PracticeDailyTask.for_organization(tax_organization).where(task_date: date).order(:id).lock.to_a
            if ids.nil? || ids.uniq.size != ids.size || ids.sort != tasks.map(&:id).sort
              refused = true
              next
            end
            by_id = tasks.index_by(&:id)
            ids.each_with_index { |id, index| by_id.fetch(id).update_columns(position: index * 10, updated_at: Time.current) }
            record_tax_audit!("mutation", resource_type: "PracticeDailyTask", metadata: { task_date: date.iso8601,
              reordered_ids: ids.first(200), count: ids.size })
            tasks = ids.map { |id| by_id.fetch(id) }
          end
          if refused
            return render_tax_refused(code: "daily_task_order_invalid", resource_type: "PracticeDailyTask",
              error: "task_ids must list each of the date's tasks exactly once", metadata: { task_date: date.iso8601 })
          end

          render json: { daily_tasks: serialize_daily_tasks(tasks) }
        end

        # POST /api/v1/tax_practice/daily_tasks/bulk_create
        # { task_date, tasks: [{ title, ... }] }
        def bulk_create
          date = task_date_param(params[:task_date])
          return unless date

          rows = params[:tasks]
          unless rows.is_a?(Array) && rows.size.between?(1, MAX_BULK) && rows.all?(ActionController::Parameters)
            return render_tax_refused(code: "bulk_tasks_invalid", resource_type: "PracticeDailyTask",
              error: "tasks must list 1 to #{MAX_BULK} task objects")
          end
          return unless rows.all? { |row| valid_reference_ids?(row) }

          tasks = rows.map { |row| build_task(row.permit(*PERMITTED), date) }
          save_tasks!(tasks, date, created: true) { |all| append_positions!(all, date) }
          return if performed?

          render json: { daily_tasks: serialize_daily_tasks(tasks), created_count: tasks.size }, status: :created
        end

        # POST /api/v1/tax_practice/daily_tasks/copy_to_date
        # { task_ids, target_date }
        def copy_to_date
          date = task_date_param(params[:target_date], field: "target_date")
          return unless date

          ids = id_list(params[:task_ids], MAX_COPY)
          if ids.blank?
            return render_tax_refused(code: "copy_tasks_invalid", resource_type: "PracticeDailyTask",
              error: "task_ids must list 1 to #{MAX_COPY} task IDs")
          end

          copies = []
          skipped = []
          missing = false
          PracticeDailyTask.transaction do
            OrganizationLock.acquire!(tax_organization, mode: "FOR NO KEY UPDATE")
            sources = PracticeDailyTask.for_organization(tax_organization).where(id: ids.uniq).order(:id).lock.to_a
            if sources.size != ids.uniq.size
              missing = true
              next
            end
            copied = PracticeDailyTask.for_organization(tax_organization).where(task_date: date, copied_from_id: ids)
              .pluck(:copied_from_id)
            by_id = sources.index_by(&:id)
            ids.uniq.each do |id|
              source = by_id.fetch(id)
              next skipped << id if copied.include?(id) || source.task_date == date

              copies << copy_of(source, date)
            end
            ensure_date_room!(copies, date)
            append_positions!(copies, date)
            copies.each(&:save!)
            if copies.any?
              record_tax_audit!("mutation", resource_type: "PracticeDailyTask", metadata: { copied_to: date.iso8601,
                source_ids: copies.map(&:copied_from_id).first(200), created_ids: copies.map(&:id).first(200), skipped_count: skipped.size })
            end
          end
          if missing
            return render_tax_denied(:not_found, reason: "A daily task to copy is not in this organization",
              resource_type: "PracticeDailyTask")
          end

          tax_audit("read", resource_type: "PracticeDailyTask", metadata: { copied_to: date.iso8601, skipped_count: skipped.size }) if copies.empty?
          render json: { daily_tasks: serialize_daily_tasks(copies),
            created_count: copies.size, skipped_ids: skipped }, status: copies.any? ? :created : :ok
        rescue ActiveRecord::RecordInvalid => error
          render_tax_refused(code: "daily_task_invalid", record: error.record)
        rescue DateFull
          render_tax_refused(code: "daily_task_date_full", resource_type: "PracticeDailyTask", error: DATE_FULL,
            metadata: { task_date: date.iso8601 })
        rescue ActiveRecord::StatementInvalid => error
          render_database_refusal(error, resource_type: "PracticeDailyTask", message: "The copies were refused",
            conflict_code: "daily_task_copy_conflict")
        end

        private

        def set_task
          @task = find_tax_record!(PracticeDailyTask, params[:id])
          @tax_audit_tax_client_id = @task&.tax_client_id
        end

        def serialize_daily_task(task)
          serialize_daily_tasks([ task ]).first
        end

        # Batch-resolves assignee display names and linked return reviewer names
        # in at most two queries (linked returns + users), avoiding N+1 lookups.
        def serialize_daily_tasks(tasks)
          return [] if tasks.empty?

          return_ids = tasks.filter_map(&:tax_return_id).uniq
          returns_by_id = if return_ids.empty?
            {}
          else
            TaxReturn.for_organization(tax_organization)
              .where(id: return_ids)
              .select(:id, :reviewed_by_id, :legacy_reviewed_actor_name)
              .index_by(&:id)
          end

          user_ids = (tasks.filter_map(&:assigned_to_id) + returns_by_id.values.filter_map(&:reviewed_by_id)).uniq
          user_names = if user_ids.empty?
            {}
          else
            User.where(id: user_ids, organization_id: tax_organization.id).pluck(:id, :name).to_h
          end

          tasks.map do |task|
            linked_return = returns_by_id[task.tax_return_id]
            reviewer_name = if linked_return
              user_names[linked_return.reviewed_by_id] || linked_return.legacy_reviewed_actor_name.presence
            end
            PracticeOperationsPayload.daily_task(
              task,
              assigned_to_name: user_names[task.assigned_to_id],
              reviewed_by_name: reviewer_name
            )
          end
        end

        # Active Tax staff grant holders in this organization (active users only),
        # read via the SECURITY DEFINER tax_staff_grant_lookup function so every
        # staff role can see teammate names without exposing emails or cross-org data.
        def active_staff_members
          ActiveRecord::Base.uncached do
            User.active
              .where(organization_id: tax_organization.id)
              .where("EXISTS (SELECT 1 FROM tax_staff_grant_lookup(users.id, ?))", tax_organization.id)
              .order(Arel.sql("LOWER(users.name), users.id"))
              .pluck(:id, :name)
          end.map { |id, name| { id: id, name: name } }
        end

        def task_params
          params.require(:daily_task).permit(*PERMITTED)
        end

        def build_task(attributes, date)
          task = PracticeDailyTask.new(attributes.merge(organization: tax_organization, task_date: date, created_by: current_user))
          task.completed_by = current_user if task.done?
          task
        end

        def copy_of(source, date)
          PracticeDailyTask.new(organization: tax_organization, task_date: date, title: source.title,
            description: source.description, priority: source.priority, status: "not_started", due_on: source.due_on,
            assigned_to_id: grant_holder(source.assigned_to_id), tax_client_id: source.tax_client_id,
            practice_service_type_id: source.practice_service_type_id, tax_return_id: source.tax_return_id,
            copied_from_id: source.id, created_by: current_user)
        end

        # The user when they still hold an active Tax grant here, else nil.
        def grant_holder(user_id)
          return nil unless user_id

          @grant_holders ||= {}
          @grant_holders.fetch(user_id) do
            @grant_holders[user_id] = (user_id if TaxStaffAccessGrant.lookup_active(user_id: user_id,
              organization_id: tax_organization.id))
          end
        end

        # Raises DateFull when the tasks would take the date past
        # MAX_PER_DATE. Call it under the organization's lock.
        def ensure_date_room!(tasks, date)
          others = PracticeDailyTask.for_organization(tax_organization).where(task_date: date).where.not(id: tasks.filter_map(&:id))
          raise DateFull if others.count + tasks.size > MAX_PER_DATE
        end

        # Appends tasks after the date's last position, in order. Call it
        # under the organization's lock.
        def append_positions!(tasks, date)
          last = PracticeDailyTask.for_organization(tax_organization).where(task_date: date).where.not(id: tasks.map(&:id).compact)
            .maximum(:position)
          tasks.each_with_index do |task, index|
            task.position = [ (last || -10) + ((index + 1) * 10), PracticeDailyTask::MAX_POSITION ].min
          end
        end

        # Saves the tasks in one transaction under the organization's lock
        # (positions on the date stay unique in order), logging each change.
        def save_tasks!(tasks, date, created: false)
          PracticeDailyTask.transaction do
            OrganizationLock.acquire!(tax_organization, mode: "FOR NO KEY UPDATE")
            yield tasks
            ensure_date_room!(tasks, date)
            tasks.each(&:save!)
            changed = tasks.select(&:saved_changes?)
            next if changed.empty?

            if changed.one?
              task = changed.first
              record_tax_audit!("mutation", resource: task, tax_client_id: task.tax_client_id,
                metadata: { changed_fields: changed_fields(task), created: created, task_date: date.iso8601 })
            else
              record_tax_audit!("mutation", resource_type: "PracticeDailyTask", metadata: { created: created,
                task_date: date.iso8601, created_ids: changed.map(&:id).first(200), count: changed.size })
            end
          end
        rescue ActiveRecord::RecordInvalid => error
          render_tax_refused(code: "daily_task_invalid", record: error.record,
            metadata: tasks.size > 1 ? { row_index: tasks.index(error.record) } : {})
        rescue DateFull
          render_tax_refused(code: "daily_task_date_full", resource_type: "PracticeDailyTask", error: DATE_FULL,
            metadata: { task_date: date.iso8601 })
        rescue ActiveRecord::StatementInvalid => error
          render_database_refusal(error, resource_type: "PracticeDailyTask", message: "The task's links were refused")
        end

        def task_date_param(value, field: "task_date")
          date = iso_date(value)
          return date if date

          render_tax_refused(code: "invalid_date", resource_type: "PracticeDailyTask", error: "#{field} must be YYYY-MM-DD",
            metadata: { invalid_fields: [ field ] })
          nil
        end

        def valid_reference_ids?(body)
          return true unless body.respond_to?(:key?)

          invalid = ID_FIELDS.select { |field| body.key?(field) && body[field].present? && tax_record_id(body[field]).nil? }
          return true if invalid.empty?

          render_tax_refused(code: "invalid_reference_id", resource_type: "PracticeDailyTask", error: "Invalid record ID",
            metadata: { invalid_fields: invalid })
          false
        end

        def board_scope
          params[:scope].to_s == "mine" ? "mine" : "firm"
        end

        def filtered_scope
          scope = PracticeDailyTask.for_organization(tax_organization)
          if params[:from].present? || params[:to].present?
            @from = iso_date(params[:from])
            @to = iso_date(params[:to])
            return refuse_filter(:from) unless @from
            return refuse_filter(:to) unless @to && @to >= @from && (@to - @from).to_i < MAX_RANGE_DAYS
          else
            @from = @to = params[:date].present? ? iso_date(params[:date]) : PayrollBusinessClock.today
            return refuse_filter(:date) unless @from
          end
          scope = scope.where(task_date: @from..@to)
          return refuse_filter(:scope) unless params[:scope].blank? || %w[mine firm].include?(params[:scope])

          scope = scope.where(assigned_to_id: current_user.id) if board_scope == "mine"
          if params[:status].present?
            statuses = case params[:status]
            when "open" then PracticeDailyTask::STATUSES - PracticeDailyTask::DONE_STATUSES
            when "done" then PracticeDailyTask::DONE_STATUSES
            else [ params[:status] ]
            end
            return refuse_filter(:status) unless (statuses - PracticeDailyTask::STATUSES).empty?

            scope = scope.where(status: statuses)
          end
          if params[:priority].present?
            return refuse_filter(:priority) unless PracticeDailyTask::PRIORITIES.include?(params[:priority])

            scope = scope.where(priority: params[:priority])
          end
          ID_FILTERS.each do |key|
            next if params[key].blank?

            id = tax_record_id(params[key])
            return refuse_filter(key) unless id

            scope = scope.where(key => id)
          end
          scope
        end
      end
    end
  end
end
