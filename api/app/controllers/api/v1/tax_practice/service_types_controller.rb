# frozen_string_literal: true

module Api
  module V1
    module TaxPractice
      # The organization's practice service catalog (#971), Tax admins only.
      # A service type is retired by setting is_active false, never deleted,
      # so client assignments keep their history. Each committed change asks
      # TaxServiceCatalogSync to queue a work category sync, which it does
      # only for a demo organization until the native timekeeping switchover.
      class ServiceTypesController < BaseController
        PERMITTED = %i[name description color position is_active].freeze

        before_action :require_tax_admin!
        before_action :set_service_type, only: :update

        # GET /api/v1/tax_practice/service_types
        def index
          types = PracticeServiceType.for_organization(tax_organization).ordered.to_a
          tasks = PracticeServiceTask.for_organization(tax_organization).where(practice_service_type_id: types.map(&:id))
            .ordered.group_by(&:practice_service_type_id)
          tax_audit("read", metadata: { result_count: types.size })
          render json: { service_types: types.map { |type| payload(type, tasks.fetch(type.id, [])) },
            work_category_sync: TaxServiceCatalogSync.enabled_for?(tax_organization) }
        end

        # POST /api/v1/tax_practice/service_types
        def create
          type = PracticeServiceType.new(service_type_params.merge(organization: tax_organization))
          PracticeServiceType.transaction do
            type.save!
            record_mutation!(type, type.saved_changes.keys)
          end
          TaxServiceCatalogSync.enqueue(tax_organization, actor: current_user)
          render json: { service_type: payload(type, []) }, status: :created
        rescue ActiveRecord::RecordInvalid
          render_tax_invalid(type)
        end

        # PATCH /api/v1/tax_practice/service_types/:id
        def update
          PracticeServiceType.transaction do
            @service_type.update!(service_type_params)
            record_mutation!(@service_type, @service_type.saved_changes.keys)
          end
          TaxServiceCatalogSync.enqueue(tax_organization, actor: current_user)
          render json: { service_type: payload(@service_type, @service_type.tasks.ordered.to_a) }
        rescue ActiveRecord::RecordInvalid
          render_tax_invalid(@service_type)
        end

        private

        def set_service_type
          @service_type = find_tax_record!(PracticeServiceType, params[:id])
        end

        def service_type_params
          params.require(:service_type).permit(*PERMITTED)
        end

        def payload(type, tasks)
          type.slice(:id, :name, :description, :color, :position, :is_active).symbolize_keys
            .merge(tasks: tasks.map { |task| ServiceTasksController.payload(task) })
        end

        def record_mutation!(record, fields)
          record_tax_audit!("mutation", resource: record, metadata: { changed_fields: (fields - %w[updated_at created_at]).sort })
        end
      end
    end
  end
end
