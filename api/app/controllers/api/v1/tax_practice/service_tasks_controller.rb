# frozen_string_literal: true

module Api
  module V1
    module TaxPractice
      # Tasks within a practice service type (#971), Tax admins only. Like
      # service types, each committed change asks for a work category sync.
      class ServiceTasksController < BaseController
        PERMITTED = %i[name description position is_active].freeze

        before_action :require_tax_admin!
        before_action :set_service_type
        before_action :set_task, only: %i[update destroy]

        def self.payload(task)
          task.slice(:id, :practice_service_type_id, :name, :description, :position, :is_active).symbolize_keys
        end

        # GET /api/v1/tax_practice/service_types/:service_type_id/tasks
        def index
          tasks = @service_type.tasks.ordered.to_a
          tax_audit("read", resource: @service_type, metadata: { result_count: tasks.size })
          render json: { tasks: tasks.map { |task| self.class.payload(task) } }
        end

        # POST /api/v1/tax_practice/service_types/:service_type_id/tasks
        def create
          task = @service_type.tasks.new(task_params.merge(organization: tax_organization))
          PracticeServiceTask.transaction do
            task.save!
            record_mutation!(task, task.saved_changes.keys)
          end
          TaxServiceCatalogSync.enqueue(tax_organization, actor: current_user)
          render json: { task: self.class.payload(task) }, status: :created
        rescue ActiveRecord::RecordInvalid
          render_tax_invalid(task)
        end

        # PATCH /api/v1/tax_practice/service_types/:service_type_id/tasks/:id
        def update
          PracticeServiceTask.transaction do
            @task.update!(task_params)
            record_mutation!(@task, @task.saved_changes.keys)
          end
          TaxServiceCatalogSync.enqueue(tax_organization, actor: current_user)
          render json: { task: self.class.payload(@task) }
        rescue ActiveRecord::RecordInvalid
          render_tax_invalid(@task)
        end

        # DELETE /api/v1/tax_practice/service_types/:service_type_id/tasks/:id
        def destroy
          PracticeServiceTask.transaction do
            @task.destroy!
            record_mutation!(@task, %w[deleted])
          end
          TaxServiceCatalogSync.enqueue(tax_organization, actor: current_user)
          head :no_content
        end

        private

        def set_service_type
          @service_type = find_tax_record!(PracticeServiceType, params[:service_type_id])
        end

        def set_task
          id = tax_record_id(params[:id])
          @task = id && @service_type.tasks.for_organization(tax_organization).find_by(id: id)
          render_tax_denied(:not_found, reason: "Service task not found for this service type") unless @task
        end

        def task_params
          params.require(:task).permit(*PERMITTED)
        end

        def record_mutation!(record, fields)
          record_tax_audit!("mutation", resource: record, metadata: { changed_fields: (fields - %w[updated_at created_at]).sort })
        end
      end
    end
  end
end
