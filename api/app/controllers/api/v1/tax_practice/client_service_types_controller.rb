# frozen_string_literal: true

module Api
  module V1
    module TaxPractice
      # Service types assigned to a tax client (#971). Every Tax staff role
      # may list them; only Tax admins assign or remove one.
      class ClientServiceTypesController < ClientRecordsController
        before_action :require_tax_admin!, only: %i[create destroy]

        # GET /api/v1/tax_practice/clients/:client_id/service_types
        def index
          types = @client.service_types.ordered.to_a
          tax_audit("read", metadata: { result_count: types.size })
          render json: { service_types: types.map { |type| payload(type) } }
        end

        # POST /api/v1/tax_practice/clients/:client_id/service_types
        def create
          type = find_tax_record!(PracticeServiceType, params[:practice_service_type_id])
          return unless type

          assignment = @client.client_service_types.find_or_initialize_by(practice_service_type: type)
          created = assignment.new_record?
          if created
            assignment.organization = tax_organization
            TaxClientServiceType.transaction do
              assignment.save!
              record_mutation!(assignment, %w[practice_service_type_id])
            end
          end
          render json: { service_type: payload(type) }, status: created ? :created : :ok
        rescue ActiveRecord::RecordInvalid
          render_tax_invalid(assignment)
        end

        # DELETE /api/v1/tax_practice/clients/:client_id/service_types/:id
        # :id is the service type's ID.
        def destroy
          id = tax_record_id(params[:id])
          assignment = id && @client.client_service_types.for_organization(tax_organization).find_by(practice_service_type_id: id)
          return render_tax_denied(:not_found, reason: "Service type isn't assigned to this client") unless assignment

          TaxClientServiceType.transaction do
            assignment.destroy!
            record_mutation!(assignment, %w[deleted])
          end
          head :no_content
        end

        private

        def payload(type)
          type.slice(:id, :name, :color, :is_active).symbolize_keys
        end
      end
    end
  end
end
