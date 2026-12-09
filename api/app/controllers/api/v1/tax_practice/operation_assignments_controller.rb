# frozen_string_literal: true

module Api
  module V1
    module TaxPractice
      # Tax clients assigned to Operations Board templates (#977): the
      # client's cadence (blank follows the template's), excluded template
      # tasks and active window. Every Tax staff role may list them; only Tax
      # admins create, edit or delete one. Assigning a payroll template is
      # refused (422 payroll_category_refused). An assignment with cycles is
      # deactivated rather than deleted; migrated ones are read-only.
      class OperationAssignmentsController < BaseController
        include TaxPracticeOperationsSupport

        PERMITTED = [
          :cadence_type, :cadence_interval, :cadence_anchor, :active_from, :active_until, :is_active, :auto_generate,
          { excluded_template_task_ids: [] }
        ].freeze

        before_action :require_tax_admin!, except: :index
        before_action :set_assignment, only: %i[update destroy]

        # GET /api/v1/tax_practice/operation_assignments
        def index
          scope = PracticeClientOperationAssignment.for_organization(tax_organization).includes(:tax_client).order(:id)
          %i[tax_client_id practice_operation_template_id].each do |key|
            next if params[key].blank?

            id = tax_record_id(params[key])
            return refuse_filter(key) unless id

            scope = scope.where(key => id)
          end
          scope = scope.active if params[:active].to_s == "true"
          page, per_page = page_params
          total = scope.count
          assignments = scope.offset((page - 1) * per_page).limit(per_page).to_a
          tax_audit("read", resource_type: "PracticeClientOperationAssignment",
            metadata: { result_count: assignments.size, total: total })
          render json: { operation_assignments: assignments.map { |assignment| PracticeOperationsPayload.assignment(assignment) },
            meta: { page: page, per_page: per_page, total: total } }
        end

        # POST /api/v1/tax_practice/operation_assignments
        def create
          body = params.require(:operation_assignment)
          client = find_tax_record!(TaxClient, body[:tax_client_id])
          return unless client

          @tax_audit_tax_client_id = client.id
          template = find_tax_record!(PracticeOperationTemplate, body[:practice_operation_template_id])
          return unless template

          if client.archived?
            return render_tax_refused(code: "tax_client_archived", resource_type: "PracticeClientOperationAssignment",
              error: "Archived clients can't be assigned operations")
          end
          assignment = PracticeClientOperationAssignment.new(assignment_params.merge(organization: tax_organization,
            tax_client: client, template: template, created_by: current_user))
          save_assignment!(assignment, created: true)
          render json: { operation_assignment: PracticeOperationsPayload.assignment(assignment) }, status: :created unless performed?
        end

        # PATCH /api/v1/tax_practice/operation_assignments/:id
        def update
          return render_legacy_refused(@assignment) if @assignment.legacy_readonly

          save_assignment!(@assignment) do
            # Template first, then the assignment: the order the generator
            # takes, and it holds a concurrent template-task delete off until
            # this edit's excluded task IDs are saved.
            PracticeOperationTemplate.for_organization(tax_organization).lock("FOR SHARE")
              .find(@assignment.practice_operation_template_id)
            @assignment.lock!
            @assignment.assign_attributes(assignment_params)
          end
          return if performed?

          tax_audit("read", resource: @assignment, metadata: { unchanged: true }) unless @assignment.saved_changes?
          render json: { operation_assignment: PracticeOperationsPayload.assignment(@assignment) }
        end

        # DELETE /api/v1/tax_practice/operation_assignments/:id
        def destroy
          return render_legacy_refused(@assignment) if @assignment.legacy_readonly

          has_cycles = false
          PracticeClientOperationAssignment.transaction do
            @assignment.lock!
            has_cycles = @assignment.cycles.exists?
            next if has_cycles

            @assignment.destroy!
            record_tax_audit!("mutation", resource: @assignment, metadata: { deleted: true })
          end
          if has_cycles
            return render_tax_refused(code: "assignment_has_cycles", resource_type: "PracticeClientOperationAssignment",
              error: "The assignment has cycles; deactivate it instead", metadata: { assignment_id: @assignment.id })
          end

          head :no_content
        end

        private

        def set_assignment
          @assignment = find_tax_record!(PracticeClientOperationAssignment, params[:id])
          @tax_audit_tax_client_id = @assignment&.tax_client_id
        end

        def assignment_params
          params.require(:operation_assignment).permit(*PERMITTED)
        end

        def save_assignment!(assignment, created: false)
          PracticeClientOperationAssignment.transaction do
            yield if block_given?
            assignment.save!
            next unless assignment.saved_changes?

            record_tax_audit!("mutation", resource: assignment, tax_client_id: assignment.tax_client_id,
              metadata: { changed_fields: changed_fields(assignment), created: created })
          end
        rescue ActiveRecord::RecordInvalid
          payroll = assignment.errors.of_kind?(:practice_operation_template_id, :payroll_refused)
          render_tax_refused(code: payroll ? "payroll_category_refused" : "operation_assignment_invalid", record: assignment)
        rescue ActiveRecord::RecordNotUnique
          assignment.errors.add(:practice_operation_template_id, "is already assigned to this client")
          render_tax_refused(code: "operation_assignment_invalid", record: assignment)
        rescue ActiveRecord::StatementInvalid => error
          render_database_refusal(error, resource_type: "PracticeClientOperationAssignment", message: "The assignment was refused")
        end
      end
    end
  end
end
