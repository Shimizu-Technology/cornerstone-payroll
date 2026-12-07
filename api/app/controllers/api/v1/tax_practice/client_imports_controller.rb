# frozen_string_literal: true

module Api
  module V1
    module TaxPractice
      # Bulk Tax Client CSV import (#971), Tax admins only. preview is the dry
      # run; create imports under the organization's lock, rechecking every
      # row there so two imports can't both add the same client. A live
      # migration import is refused on a demo organization (422) and the
      # refusal is logged. See TaxClientCsvImport for the file rules.
      class ClientImportsController < BaseController
        before_action :require_tax_admin!

        # POST /api/v1/tax_practice/client_imports/preview
        def preview
          import = TaxClientCsvImport.new(organization: tax_organization, upload: params[:file], mode: params[:import_mode]).preview
          summary = import.summary
          tax_audit("read", metadata: audit_counts(summary).merge(dry_run: true))
          render json: summary.merge(dry_run: true)
        rescue TaxClientCsvImport::Refused => error
          render_refused(error)
        end

        # POST /api/v1/tax_practice/client_imports
        def create
          skip_invalid = ActiveModel::Type::Boolean.new.cast(params[:skip_invalid_rows]) == true
          summary = nil
          created = nil
          TaxClient.transaction do
            OrganizationLock.acquire!(tax_organization, mode: "FOR NO KEY UPDATE")
            import = TaxClientCsvImport.new(organization: tax_organization, upload: params[:file], mode: params[:import_mode]).preview
            summary = import.summary
            created = import.execute!(skip_invalid_rows: skip_invalid)
            next unless created

            record_tax_audit!("mutation", resource_type: "TaxClient", metadata: audit_counts(summary).merge(
              created_count: created.size, skip_invalid_rows: skip_invalid, created_ids: created.first(50).map(&:id)
            ))
          end
          unless created
            return render json: summary.merge(dry_run: false, error: "Fix the invalid rows, or import with skip_invalid_rows",
              code: "csv_rows_invalid"), status: :unprocessable_content
          end

          render json: summary.merge(dry_run: false, created_count: created.size,
            created_ids: created.map(&:id)), status: :created
        rescue TaxClientCsvImport::Refused => error
          render_refused(error)
        end

        private

        def audit_counts(summary)
          summary.slice(:import_mode, :total_rows, :valid_rows, :invalid_rows)
        end

        def render_refused(error)
          if error.code == "live_migration_refused_on_demo"
            record_tax_audit!("mutation", outcome: "denied", http_status: 422, reason: error.message,
              metadata: { import_mode: params[:import_mode].to_s.first(40), dry_run: action_name == "preview" })
          end
          render json: { error: error.message, code: error.code }, status: :unprocessable_content
        end
      end
    end
  end
end
