# frozen_string_literal: true

module Api
  module V1
    module TaxPractice
      # A tax client's dependents (#971), for every Tax staff role. Dates of
      # birth are masked here; ClientsController#reveal_sensitive reveals them.
      class ClientDependentsController < ClientRecordsController
        PERMITTED = %i[
          name date_of_birth relationship months_lived_with_client is_student is_disabled can_be_claimed_by_other
        ].freeze

        before_action :set_dependent, only: %i[update destroy]

        # GET /api/v1/tax_practice/clients/:client_id/dependents
        def index
          dependents = @client.dependents.ordered.to_a
          tax_audit("read", metadata: { result_count: dependents.size })
          render json: { dependents: dependents.map { |dependent| TaxClientPayload.dependent(dependent) } }
        end

        # POST /api/v1/tax_practice/clients/:client_id/dependents
        def create
          dependent = @client.dependents.new(dependent_params.merge(organization: tax_organization))
          save_dependent!(dependent)
          render json: { dependent: TaxClientPayload.dependent(dependent) }, status: :created
        rescue ActiveRecord::RecordInvalid
          render_tax_invalid(dependent)
        end

        # PATCH /api/v1/tax_practice/clients/:client_id/dependents/:id
        def update
          @dependent.assign_attributes(dependent_params)
          save_dependent!(@dependent)
          render json: { dependent: TaxClientPayload.dependent(@dependent) }
        rescue ActiveRecord::RecordInvalid
          render_tax_invalid(@dependent)
        end

        # DELETE /api/v1/tax_practice/clients/:client_id/dependents/:id
        def destroy
          TaxDependent.transaction do
            @dependent.destroy!
            record_mutation!(@dependent, %w[deleted])
          end
          head :no_content
        end

        private

        def set_dependent
          @dependent = find_client_record!(TaxDependent, params[:id])
        end

        def dependent_params
          params.require(:dependent).permit(*PERMITTED)
        end

        def save_dependent!(dependent)
          TaxDependent.transaction do
            dependent.save!
            record_mutation!(dependent, dependent.saved_changes.keys)
          end
        end
      end
    end
  end
end
