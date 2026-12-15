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
        # Assigning an inactive service type is refused. Assigning one the
        # client already has (including one a concurrent request just
        # assigned) changes nothing and is logged as a read.
        def create
          type = find_tax_record!(PracticeServiceType, params[:practice_service_type_id])
          return unless type

          existing = @client.client_service_types.find_by(practice_service_type_id: type.id)
          return render_already_assigned(existing, type) if existing
          unless type.is_active
            return render json: { error: "Inactive service types can't be assigned", code: "service_type_inactive" },
              status: :unprocessable_content
          end

          assignment = @client.client_service_types.new(practice_service_type: type, organization: tax_organization)
          begin
            TaxClientServiceType.transaction(requires_new: true) do
              assignment.save!
              record_mutation!(assignment, %w[practice_service_type_id])
            end
          rescue ActiveRecord::RecordNotUnique
            return render_already_assigned(@client.client_service_types.find_by!(practice_service_type_id: type.id), type)
          end
          render json: { service_type: payload(type) }, status: :created
        rescue ActiveRecord::RecordInvalid
          raced = @client.client_service_types.find_by(practice_service_type_id: type.id)
          raced ? render_already_assigned(raced, type) : render_tax_invalid(assignment)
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

        def render_already_assigned(assignment, type)
          tax_audit("read", resource: assignment, metadata: { already_assigned: true })
          render json: { service_type: payload(type) }
        end

        def payload(type)
          type.slice(:id, :name, :color, :is_active).symbolize_keys
        end
      end
    end
  end
end
