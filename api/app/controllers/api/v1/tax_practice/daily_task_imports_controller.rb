# frozen_string_literal: true

module Api
  module V1
    module TaxPractice
      # Daily Task Board spreadsheet import (#977), for every Tax staff role.
      # preview is the dry run; create parses the file first, then checks and
      # imports the rows for task_date under the organization's lock. Every
      # refusal (a bad file, a bad date, failing rows) is logged. See
      # PracticeDailyTaskImport for the file rules.
      class DailyTaskImportsController < BaseController
        include TaxPracticeOperationsSupport

        # POST /api/v1/tax_practice/daily_task_imports/preview
        def preview
          date = import_date
          return unless date

          import = PracticeDailyTaskImport.new(organization: tax_organization, upload: params[:file], task_date: date,
            user: current_user).preview
          summary = import.summary
          tax_audit("read", resource_type: "PracticeDailyTask", metadata: audit_counts(summary).merge(dry_run: true))
          render json: summary.merge(dry_run: true)
        rescue PracticeDailyTaskImport::Refused => error
          render_refused(error)
        end

        # POST /api/v1/tax_practice/daily_task_imports
        def create
          date = import_date
          return unless date

          skip_invalid = ActiveModel::Type::Boolean.new.cast(params[:skip_invalid_rows]) == true
          # The file is read and parsed before the lock, so a large or bad
          # file never holds it.
          import = PracticeDailyTaskImport.new(organization: tax_organization, upload: params[:file], task_date: date,
            user: current_user).parse!
          summary = nil
          created = nil
          PracticeDailyTask.transaction do
            OrganizationLock.acquire!(tax_organization, mode: "FOR NO KEY UPDATE")
            summary = import.check!.summary
            created = import.execute!(skip_invalid_rows: skip_invalid)
            next if created.blank?

            record_tax_audit!("mutation", resource_type: "PracticeDailyTask", metadata: audit_counts(summary).merge(
              created_count: created.size, skip_invalid_rows: skip_invalid, created_ids: created.first(200).map(&:id)
            ))
          end
          return render_rows_invalid(summary) unless created
          return render_nothing_valid(summary) if created.empty?

          render json: summary.merge(dry_run: false, created_count: created.size, created_ids: created.map(&:id)), status: :created
        rescue PracticeDailyTaskImport::Refused => error
          render_refused(error)
        rescue ActiveRecord::RecordInvalid => error
          render_tax_refused(code: "daily_task_invalid", record: error.record, metadata: { dry_run: false })
        rescue ActiveRecord::StatementInvalid => error
          render_database_refusal(error, resource_type: "PracticeDailyTask", message: "The imported tasks were refused",
            metadata: { dry_run: false })
        end

        private

        def import_date
          date = iso_date(params[:task_date])
          return date if date

          render_tax_refused(code: "invalid_date", resource_type: "PracticeDailyTask", error: "task_date must be YYYY-MM-DD",
            metadata: { invalid_fields: %w[task_date], dry_run: action_name == "preview" })
          nil
        end

        def audit_counts(summary)
          summary.slice(:format, :total_rows, :valid_rows, :invalid_rows).merge(task_date: summary[:task_date].iso8601)
        end

        def render_rows_invalid(summary)
          record_tax_audit!("mutation", outcome: "denied", http_status: 422, reason: "Spreadsheet rows failed validation",
            resource_type: "PracticeDailyTask", metadata: audit_counts(summary).merge(dry_run: false))
          render json: summary.merge(dry_run: false, error: "Fix the invalid rows, or import with skip_invalid_rows",
            code: "import_rows_invalid"), status: :unprocessable_content
        end

        # skip_invalid_rows with no valid row would create nothing.
        def render_nothing_valid(summary)
          record_tax_audit!("mutation", outcome: "denied", http_status: 422, reason: "No spreadsheet row passed validation",
            resource_type: "PracticeDailyTask", metadata: audit_counts(summary).merge(dry_run: false, skip_invalid_rows: true))
          render json: summary.merge(dry_run: false, error: "No row passed validation; nothing was imported",
            code: "import_no_valid_rows"), status: :unprocessable_content
        end

        def render_refused(error)
          render_tax_refused(code: error.code, resource_type: "PracticeDailyTask", error: error.message,
            metadata: { dry_run: action_name == "preview" })
        end
      end
    end
  end
end
