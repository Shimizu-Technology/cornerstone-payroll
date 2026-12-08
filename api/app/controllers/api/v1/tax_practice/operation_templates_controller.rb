# frozen_string_literal: true

module Api
  module V1
    module TaxPractice
      # Operations Board templates (#977). Every Tax staff role may list and
      # read them; only Tax admins create or edit one. A template is
      # deactivated, never deleted, so its cycles keep their history. payroll
      # is refused as a category (422 payroll_category_refused): payroll runs
      # stay on the Payroll Run Board. Migrated templates (legacy_readonly)
      # are read-only.
      class OperationTemplatesController < BaseController
        include TaxPracticeOperationsSupport

        PERMITTED = %i[name description category recurrence_type recurrence_interval auto_generate is_active].freeze

        before_action :require_tax_admin!, except: %i[index show]
        before_action :set_template, only: %i[show update]

        # GET /api/v1/tax_practice/operation_templates
        def index
          scope = PracticeOperationTemplate.for_organization(tax_organization).ordered
          if params[:category].present?
            return refuse_filter(:category) unless PracticeOperationRecord::CATEGORIES.include?(params[:category])

            scope = scope.where(category: params[:category])
          end
          scope = scope.active if params[:active].to_s == "true"
          templates = scope.limit(PracticeOperationTemplate::MAX_PER_ORGANIZATION).to_a
          tax_audit("read", resource_type: "PracticeOperationTemplate", metadata: { result_count: templates.size })
          render json: { operation_templates: templates.map { |template| PracticeOperationsPayload.template(template) },
            active_categories: PracticeOperationRecord::ACTIVE_CATEGORIES, recurrences: PracticeOperationRecord::RECURRENCES }
        end

        # GET /api/v1/tax_practice/operation_templates/:id
        def show
          tax_audit("read", resource: @template)
          render json: { operation_template: PracticeOperationsPayload.template(@template, tasks: @template.template_tasks.ordered) }
        end

        # POST /api/v1/tax_practice/operation_templates
        def create
          template = PracticeOperationTemplate.new(template_params.merge(organization: tax_organization, created_by: current_user))
          PracticeOperationTemplate.transaction do
            OrganizationLock.acquire!(tax_organization, mode: "FOR NO KEY UPDATE")
            if PracticeOperationTemplate.for_organization(tax_organization).count >= PracticeOperationTemplate::MAX_PER_ORGANIZATION
              template.errors.add(:base, "An organization can have at most #{PracticeOperationTemplate::MAX_PER_ORGANIZATION} templates")
              raise ActiveRecord::RecordInvalid, template
            end
            template.save!
            record_tax_audit!("mutation", resource: template, metadata: { changed_fields: changed_fields(template), created: true })
          end
          render json: { operation_template: PracticeOperationsPayload.template(template, tasks: []) }, status: :created
        rescue ActiveRecord::RecordInvalid, ActiveRecord::RecordNotUnique => error
          render_template_refused(template, error)
        end

        # PATCH /api/v1/tax_practice/operation_templates/:id
        # An edit that changes nothing is logged as a read.
        def update
          return render_legacy_refused(@template) if @template.legacy_readonly

          PracticeOperationTemplate.transaction do
            @template.lock!
            @template.assign_attributes(template_params)
            @template.save!
            record_tax_audit!("mutation", resource: @template, metadata: { changed_fields: changed_fields(@template) }) if @template.saved_changes?
          end
          tax_audit("read", resource: @template, metadata: { unchanged: true }) unless @template.saved_changes?
          render json: { operation_template: PracticeOperationsPayload.template(@template, tasks: @template.template_tasks.ordered) }
        rescue ActiveRecord::RecordInvalid, ActiveRecord::RecordNotUnique => error
          render_template_refused(@template, error)
        end

        private

        def set_template
          @template = find_tax_record!(PracticeOperationTemplate, params[:id])
        end

        def template_params
          params.require(:operation_template).permit(*PERMITTED)
        end

        def render_template_refused(template, error)
          template.errors.add(:name, "is already used by another template") if error.is_a?(ActiveRecord::RecordNotUnique)
          code = template.errors.of_kind?(:category, :payroll_refused) ? "payroll_category_refused" : "operation_template_invalid"
          render_tax_refused(code: code, record: template)
        end
      end
    end
  end
end
