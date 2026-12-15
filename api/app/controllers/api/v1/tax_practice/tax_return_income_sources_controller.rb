# frozen_string_literal: true

module Api
  module V1
    module TaxPractice
      # A Tax return's income sources (W-2 and 1099 payers) (#972). Every Tax
      # staff role may manage them; each change appends a workflow event and
      # logs a mutation with field names only.
      class TaxReturnIncomeSourcesController < BaseController
        PERMITTED = %i[source_type payer_name notes].freeze

        before_action :set_tax_return
        before_action :set_income_source, only: %i[update destroy]

        # GET /api/v1/tax_practice/returns/:return_id/income_sources
        def index
          sources = @tax_return.income_sources.ordered.to_a
          tax_audit("read", resource: @tax_return, metadata: { result_count: sources.size })
          render json: { income_sources: sources.map { |source| TaxReturnPayload.income_source(source) } }
        end

        # POST /api/v1/tax_practice/returns/:return_id/income_sources
        def create
          source = @tax_return.income_sources.new(source_params.merge(organization: tax_organization))
          TaxReturnIncomeSource.transaction do
            source.save!
            record_change!(source, "income_source_added", source.saved_changes.keys)
          end
          render json: { income_source: TaxReturnPayload.income_source(source) }, status: :created
        rescue ActiveRecord::RecordInvalid
          render_tax_refused(code: "income_source_invalid", record: source)
        end

        # PATCH /api/v1/tax_practice/returns/:return_id/income_sources/:id
        def update
          TaxReturnIncomeSource.transaction do
            @source.lock!
            @source.update!(source_params)
            record_change!(@source, "income_source_updated", @source.saved_changes.keys) if @source.saved_changes?
          end
          tax_audit("read", resource: @source, metadata: { unchanged: true }) unless @source.saved_changes?
          render json: { income_source: TaxReturnPayload.income_source(@source) }
        rescue ActiveRecord::RecordInvalid
          render_tax_refused(code: "income_source_invalid", record: @source)
        end

        # DELETE /api/v1/tax_practice/returns/:return_id/income_sources/:id
        def destroy
          TaxReturnIncomeSource.transaction do
            @source.destroy!
            record_change!(@source, "income_source_removed", %w[deleted])
          end
          head :no_content
        end

        private

        def set_tax_return
          @tax_return = find_tax_record!(TaxReturn, params[:return_id])
          @tax_audit_tax_client_id = @tax_return&.tax_client_id
        end

        def set_income_source
          id = tax_record_id(params[:id])
          @source = id && @tax_return.income_sources.for_organization(tax_organization).find_by(id: id)
          render_tax_denied(:not_found, reason: "Income source not found for this return") unless @source
        end

        def source_params
          params.require(:income_source).permit(*PERMITTED)
        end

        def record_change!(source, event_type, fields)
          changed = (fields - %w[id updated_at created_at]).sort
          TaxReturnWorkflowEvent.record!(@tax_return, current_user, event_type,
            "#{event_type.humanize}: #{source.payer_name}", new_value: source.payer_name,
            metadata: { income_source_id: source.id, changed_fields: changed })
          record_tax_audit!("mutation", resource: source, metadata: { tax_return_id: @tax_return.id, changed_fields: changed })
        end
      end
    end
  end
end
