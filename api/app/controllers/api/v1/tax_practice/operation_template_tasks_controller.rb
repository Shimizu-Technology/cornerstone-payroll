# frozen_string_literal: true

module Api
  module V1
    module TaxPractice
      # The tasks of an Operations Board template (#977), Tax admins only.
      # Every write locks the template first, so concurrent edits can't close
      # a dependency cycle or interleave positions (the database trigger takes
      # the same lock). dependency_template_task_ids must name other tasks of
      # the same template, without cycles. A task already generated into a
      # cycle, or one another task depends on, is deactivated rather than
      # deleted.
      class OperationTemplateTasksController < BaseController
        include TaxPracticeOperationsSupport

        PERMITTED = [
          :title, :description, :position, :due_offset_value, :due_offset_unit, :due_offset_from, :default_assignee_id,
          :evidence_required, :is_active, { dependency_template_task_ids: [] }
        ].freeze

        before_action :require_tax_admin!
        before_action :set_template
        before_action :refuse_legacy_template!
        before_action :set_task, only: %i[update destroy]

        # POST /api/v1/tax_practice/operation_templates/:operation_template_id/tasks
        def create
          task = @template.template_tasks.new(organization: tax_organization)
          save_task!(task, created: true) do
            if @template.template_tasks.count >= PracticeOperationTemplateTask::MAX_PER_TEMPLATE
              task.errors.add(:base, "A template can have at most #{PracticeOperationTemplateTask::MAX_PER_TEMPLATE} tasks")
              raise ActiveRecord::RecordInvalid, task
            end
            task.assign_attributes(task_params)
            task.position = next_position if task_params[:position].blank?
          end
          render json: { template_task: PracticeOperationsPayload.template_task(task) }, status: :created unless performed?
        end

        # PATCH /api/v1/tax_practice/operation_templates/:operation_template_id/tasks/:id
        def update
          save_task!(@task) do
            @task.lock!
            @task.assign_attributes(task_params)
          end
          return if performed?

          tax_audit("read", resource: @task, metadata: { unchanged: true }) unless @task.saved_changes?
          render json: { template_task: PracticeOperationsPayload.template_task(@task) }
        end

        # DELETE /api/v1/tax_practice/operation_templates/:operation_template_id/tasks/:id
        # Also drops the task from assignments that excluded it.
        def destroy
          refusal = nil
          PracticeOperationTemplateTask.transaction do
            @template.lock!
            @task.lock!
            refusal = destroy_refusal
            next if refusal

            PracticeClientOperationAssignment.for_organization(tax_organization)
              .where(practice_operation_template_id: @template.id).where("? = ANY (excluded_template_task_ids)", @task.id)
              .order(:id).lock.each do |assignment|
                assignment.update!(excluded_template_task_ids: assignment.excluded_template_task_ids - [ @task.id ])
              end
            @task.destroy!
            record_tax_audit!("mutation", resource: @task, metadata: { deleted: true })
          end
          if refusal
            return render_tax_refused(code: refusal.first, resource_type: "PracticeOperationTemplateTask", error: refusal.last,
              metadata: { template_task_id: @task.id })
          end

          head :no_content
        end

        # POST /api/v1/tax_practice/operation_templates/:operation_template_id/tasks/reorder
        # task_ids lists every task of the template exactly once, in order.
        def reorder
          ids = id_list(params[:task_ids], PracticeOperationTemplateTask::MAX_PER_TEMPLATE)
          tasks = []
          refused = false
          PracticeOperationTemplateTask.transaction do
            @template.lock!
            tasks = @template.template_tasks.order(:id).lock.to_a
            if ids.nil? || ids.uniq.size != ids.size || ids.sort != tasks.map(&:id).sort
              refused = true
              next
            end
            by_id = tasks.index_by(&:id)
            ids.each_with_index { |id, index| by_id.fetch(id).update!(position: [ index * 10, 10_000 ].min) }
            record_tax_audit!("mutation", resource: @template, metadata: { reordered_task_ids: ids })
            tasks = ids.map { |id| by_id.fetch(id) }
          end
          if refused
            return render_tax_refused(code: "template_task_order_invalid", resource_type: "PracticeOperationTemplateTask",
              error: "task_ids must list each of the template's tasks exactly once", metadata: { template_id: @template.id })
          end

          render json: { template_tasks: tasks.map { |task| PracticeOperationsPayload.template_task(task) } }
        end

        private

        def set_template
          @template = find_tax_record!(PracticeOperationTemplate, params[:operation_template_id])
        end

        def refuse_legacy_template!
          render_legacy_refused(@template) if @template.legacy_readonly
        end

        def set_task
          @task = @template.template_tasks.find_by(id: tax_record_id(params[:id]))
          render_tax_denied(:not_found, reason: "Template task not found in this template") unless @task
        end

        def task_params
          params.require(:template_task).permit(*PERMITTED)
        end

        def next_position
          [ (@template.template_tasks.maximum(:position) || -10) + 10, 10_000 ].min
        end

        # Locks the template (serializing dependency edits), runs the block,
        # saves, and logs the change; refusals are logged 422s.
        def save_task!(task, created: false)
          PracticeOperationTemplateTask.transaction do
            @template.lock!
            yield
            task.save!
            next unless task.saved_changes?

            record_tax_audit!("mutation", resource: task, metadata: { changed_fields: changed_fields(task), created: created,
              template_id: @template.id })
          end
        rescue ActiveRecord::RecordInvalid
          render_tax_refused(code: "template_task_invalid", record: task)
        rescue ActiveRecord::RecordNotUnique
          task.errors.add(:title, "is already used by another task of this template")
          render_tax_refused(code: "template_task_invalid", record: task)
        rescue ActiveRecord::StatementInvalid => error
          render_database_refusal(error, resource_type: "PracticeOperationTemplateTask", message: "The task's dependencies were refused",
            metadata: { template_id: @template.id })
        end

        # A migrated assignment can't be edited, so its excluded task IDs
        # can't be cleaned up when the task goes.
        def legacy_assignment_excludes_task?
          PracticeClientOperationAssignment.for_organization(tax_organization)
            .where(practice_operation_template_id: @template.id, legacy_readonly: true)
            .where("? = ANY (excluded_template_task_ids)", @task.id).exists?
        end

        def destroy_refusal
          if @task.operation_tasks.exists?
            return [ "template_task_in_use", "The task has generated cycle tasks; deactivate it instead" ]
          end
          if legacy_assignment_excludes_task?
            return [ "template_task_in_legacy_assignment",
              "A migrated, read-only assignment excludes this task; deactivate the task instead" ]
          end
          return unless @template.template_tasks.where.not(id: @task.id).where("? = ANY (dependency_template_task_ids)", @task.id).exists?

          [ "template_task_has_dependents", "Other tasks depend on this task; remove those dependencies first" ]
        end
      end
    end
  end
end
