# frozen_string_literal: true

module Api
  module V1
    module TaxPractice
      # Operations Board cycles (#977). Every Tax staff role may list and
      # read them (migrated payroll history included, read-only, with its
      # time-entry links) and generate an assignment's cycle for the period
      # containing a ChST date (default today). Generating is idempotent: a
      # period that already has its cycle returns it (200, logged as a read),
      # never a duplicate. A payroll template or migrated assignment is
      # refused (422 payroll_category_refused): payroll runs stay on the
      # Payroll Run Board. Automatic generation is
      # PracticeOperationCycleGenerationJob.
      class OperationCyclesController < BaseController
        include TaxPracticeOperationsSupport

        STATUS_FILTERS = PracticeOperationCycle::STATUSES
        ID_FILTERS = %i[tax_client_id practice_operation_template_id practice_client_operation_assignment_id].freeze

        before_action :set_cycle, only: :show

        # GET /api/v1/tax_practice/operation_cycles
        def index
          scope = filtered_scope
          return unless scope

          page, per_page = page_params
          total = scope.count
          cycles = scope.includes(:tax_client).recent_first.offset((page - 1) * per_page).limit(per_page).to_a
          tax_audit("read", resource_type: "PracticeOperationCycle", metadata: { result_count: cycles.size, total: total })
          render json: { operation_cycles: cycles.map { |cycle| PracticeOperationsPayload.cycle(cycle) },
            meta: { page: page, per_page: per_page, total: total } }
        end

        # GET /api/v1/tax_practice/operation_cycles/:id
        def show
          tax_audit("read", resource: @cycle, metadata: { legacy_readonly: @cycle.legacy_readonly })
          render json: { operation_cycle: PracticeOperationsPayload.cycle(@cycle, tasks: @cycle.tasks.ordered) }
        end

        # POST /api/v1/tax_practice/operation_cycles
        # { practice_client_operation_assignment_id, date (YYYY-MM-DD, optional) }
        def create
          assignment = find_tax_record!(PracticeClientOperationAssignment, params[:practice_client_operation_assignment_id])
          return unless assignment

          @tax_audit_tax_client_id = assignment.tax_client_id
          date = params[:date].present? ? iso_date(params[:date]) : PayrollBusinessClock.today
          unless date
            return render_tax_refused(code: "invalid_date", resource_type: "PracticeOperationCycle", error: "date must be YYYY-MM-DD")
          end

          result = PracticeOperationCycle.transaction do
            generated = PracticeOperationCycleGenerator.generate!(assignment: assignment, date: date, mode: "manual", actor: current_user)
            if generated.created
              record_tax_audit!("mutation", resource: generated.cycle, metadata: { generated: true, period_key: generated.cycle.period_key,
                task_count: generated.cycle.tasks.count, assignment_id: assignment.id })
            end
            generated
          end
          unless result.created
            tax_audit("read", resource: result.cycle, metadata: { already_generated: true, period_key: result.cycle.period_key })
          end
          render json: { operation_cycle: PracticeOperationsPayload.cycle(result.cycle, tasks: result.cycle.tasks.ordered),
            created: result.created }, status: result.created ? :created : :ok
        rescue PracticeOperationCycleGenerator::Refused => error
          render_tax_refused(code: error.code, resource_type: "PracticeOperationCycle", error: error.message,
            metadata: { assignment_id: assignment.id })
        rescue ActiveRecord::RecordInvalid => error
          render_tax_refused(code: "operation_cycle_invalid", record: error.record)
        rescue ActiveRecord::StatementInvalid => error
          render_database_refusal(error, resource_type: "PracticeOperationCycle", message: "The cycle was refused",
            conflict_code: "operation_cycle_conflict", metadata: { assignment_id: assignment&.id }.compact)
        end

        private

        def set_cycle
          @cycle = find_tax_record!(PracticeOperationCycle, params[:id])
          @tax_audit_tax_client_id = @cycle&.tax_client_id
        end

        def filtered_scope
          scope = PracticeOperationCycle.for_organization(tax_organization)
          if params[:status].present?
            return refuse_filter(:status) unless STATUS_FILTERS.include?(params[:status])

            scope = scope.where(status: params[:status])
          end
          if params[:category].present?
            return refuse_filter(:category) unless PracticeOperationRecord::CATEGORIES.include?(params[:category])

            scope = scope.where(category: params[:category])
          end
          ID_FILTERS.each do |key|
            next if params[key].blank?

            id = tax_record_id(params[key])
            return refuse_filter(key) unless id

            scope = scope.where(key => id)
          end
          { from: "period_end >= ?", to: "period_start <= ?" }.each do |key, condition|
            next if params[key].blank?

            date = iso_date(params[key])
            return refuse_filter(key) unless date

            scope = scope.where(condition, date)
          end
          scope = scope.where(legacy_readonly: false) if params[:include_legacy].to_s == "false"
          scope
        end
      end
    end
  end
end
