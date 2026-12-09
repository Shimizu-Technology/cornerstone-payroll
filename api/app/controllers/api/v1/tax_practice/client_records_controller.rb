# frozen_string_literal: true

module Api
  module V1
    module TaxPractice
      # Shared by a tax client's nested records (#971): loads the client in
      # the organization (a logged 404 otherwise) and records each mutation
      # with the client's ID and the changed field names, never their values.
      class ClientRecordsController < BaseController
        before_action :set_client

        private

        def set_client
          @client = find_tax_record!(TaxClient, params[:client_id])
          @tax_audit_tax_client_id = @client&.id
        end

        def find_client_record!(relation, value)
          id = tax_record_id(value)
          record = id && relation.for_organization(tax_organization).find_by(id: id, tax_client_id: @client.id)
          return record if record

          render_tax_denied(:not_found, reason: "#{relation.model_name.human} not found for this client")
          nil
        end

        def record_mutation!(record, fields)
          record_tax_audit!("mutation", resource: record, tax_client_id: @client.id,
            metadata: { changed_fields: (fields - %w[updated_at created_at]).sort })
        end
      end
    end
  end
end
