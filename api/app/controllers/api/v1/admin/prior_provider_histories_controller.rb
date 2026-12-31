# frozen_string_literal: true

module Api
  module V1
    module Admin
      class PriorProviderHistoriesController < BaseController
        rescue_from ArgumentError, ActiveRecord::RecordInvalid, QuickbooksHistory::SourceFileStorageService::StorageError,
                    ClientDocumentScanner::Blocked do |error|
          render json: { error: error.message }, status: :unprocessable_entity
        end
        rescue_from PriorProviderHistory::Authorization::NotAuthorized do |error|
          render json: { error: error.message }, status: :forbidden
        end
        # Declared after ArgumentError so the per-date reasons are returned.
        rescue_from PriorProviderHistory::RegisterConfirmation::Refused do |error|
          render json: { error: error.message, failures: error.failures }, status: :unprocessable_entity
        end
        rescue_from PriorProviderHistory::RegisterConfirmation::Conflict do |error|
          render json: { error: error.message, draft: serialize_draft(error.draft) }, status: :conflict
        end
        rescue_from PriorProviderHistoryDraft::YearTaken do |error|
          render json: { error: error.message }, status: :conflict
        end
        # Declared after ArgumentError so the per-row problems are returned.
        rescue_from PriorProviderHistory::RegisterFileParser::Invalid do |error|
          render json: { error: error.message, problems: error.problems }, status: :unprocessable_entity
        end

        SERVER_OWNED_KEYS = [ PriorProviderHistory::RegisterConfirmation::ATTESTATIONS_KEY, PriorProviderHistory::RegisterImport::METADATA_KEY ].freeze

        def index
          register_import = register_import_on?
          draft = requested_draft
          tax_year = selected_tax_year(draft)
          # Under the switch, suggestions come from the selected tax year only.
          eligible = PriorProviderHistory::Discovery.candidates(current_company, tax_year: register_import ? tax_year : nil)
          eligible_count = eligible.count
          candidates = eligible.order(:pay_date, :id).limit(PriorProviderHistory::SourceAdapter::MAX_RUNS).map do |period|
              PriorProviderHistory::SourceAdapter.candidate(period)
            end
          render json: {
            company_id: current_company_id,
            # Guam business date: pay dates must be before it (the browser clock may differ).
            business_date: PayrollBusinessClock.today.iso8601,
            enabled: current_company.historical_payroll_enabled?,
            can_manage: can_manage?,
            # Client administration: needed to activate or reverse bound history.
            can_administer: can_manage? && PriorProviderHistory::Authorization.allowed?(current_user, current_company, admin: true),
            register_import_enabled: register_import,
            tax_year: tax_year,
            # Without the switch, a client with payroll or history in another
            # year cannot start recording history for this one.
            cross_year_blocked: !register_import && PriorProviderHistory::TaxYearScope.other_year_activity?(current_company, tax_year),
            candidates: candidates,
            eligible_run_count: eligible_count,
            candidates_overflow: eligible_count > candidates.size,
            employees: current_company.employees.order(:last_name, :first_name).map { |employee| { id: employee.id, name: employee.full_name, ssn_last_four: employee.ssn_last_four } },
            draft: serialize_draft(draft),
            # Each tax year stages its own draft; payloads load one at a time.
            drafts: PriorProviderHistoryDraft.where(company_id: current_company_id).order(:tax_year).includes(:updated_by).map do |draft|
              { tax_year: draft.tax_year, step: draft.step, updated_at: draft.updated_at.iso8601, updated_by_name: draft.updated_by.name }
            end,
            readiness_gaps: readiness_gaps,
            onboardings: PriorProviderHistoryOnboarding.where(company_id: current_company_id).order(id: :desc).map { |record| serialize(record) }
          }
        end

        # Shared by everyone working this client's history so a second staff
        # member can resume; a stale save is refused rather than overwritten.
        def save_draft
          authorize_change!
          step = Integer(params.fetch(:step, 0).to_s, 10)
          conflict = nil
          removed = false
          draft = ModuleSwitch.with_open_locks(current_company, [ PriorProviderHistory::TaxYearScope::SWITCH_KEY ]) do |locks|
            authorize_change!(lock: true)
            record, tax_year = PriorProviderHistoryDraft.for_update(company_id: current_company_id, payload: payload, tax_year: params[:tax_year])
            PriorProviderHistory::TaxYearScope.ensure_cross_year_allowed!(locks.fetch(:company), tax_year,
              switch_on: PriorProviderHistory::TaxYearScope.switch_open?(locks))
            if record.new_record? && params[:lock_version].present?
              removed = true
              next
            end
            if record.persisted? && params[:lock_version].to_s != record.lock_version.to_s
              conflict = record
              next
            end
            # Register attestations and the imported register's summary
            # (including its unmatched employees) are server-owned: a draft
            # save can neither add, alter nor remove them.
            saved = payload.except(*SERVER_OWNED_KEYS)
            SERVER_OWNED_KEYS.each { |key| saved[key] = record.payload[key] if record.persisted? && record.payload.key?(key) }
            ensure_held_pay_dates_unchanged!(saved)
            record.update!(payload: saved, step: step, tax_year: tax_year, updated_by: current_user)
            record
          end
          if removed
            return render json: { error: "The saved draft was removed. Reload before starting again.", draft: nil }, status: :conflict
          end
          if conflict
            return render json: { error: "#{conflict.updated_by.name} saved newer changes. Reload to continue from their version.",
              draft: serialize_draft(conflict) }, status: :conflict
          end
          render json: { draft: serialize_draft(draft) }
        end

        # Confirms every pay date against the paid registers at once, under one
        # attestation. The service re-validates every date; nothing is trusted
        # from the browser except the payload being confirmed.
        def confirm_registers
          draft = PriorProviderHistory::RegisterConfirmation.new(
            company: current_company, actor: current_user, payload: payload,
            lock_version: params[:lock_version].presence, step: params.fetch(:step, 2), tax_year: params[:tax_year].presence,
            register_name: params[:register_name], acknowledgement: params[:acknowledgement],
            expected: params[:confirmed].respond_to?(:permit) ? params[:confirmed].permit(:period_count, :paycheck_count, :gross_pay, :net_pay).to_h : {}
          ).call
          render json: { draft: serialize_draft(draft) }
        end

        # The blank Cornerstone Register CSV staff fill and import below.
        def register_template
          authorize_change!
          raise ArgumentError, PriorProviderHistory::RegisterImport::SWITCH_OFF_ERROR unless register_import_on?

          send_data PriorProviderHistory::RegisterTemplate.csv, filename: PriorProviderHistory::RegisterTemplate::FILENAME,
            type: "text/csv", disposition: "attachment"
        end

        # Stages a Register CSV or QuickBooks Payroll Register into the named
        # tax year's draft for review; it records nothing.
        def import_register
          draft = PriorProviderHistory::RegisterImport.new(company: current_company, actor: current_user, file: params[:file],
            tax_year: params[:tax_year], lock_version: params[:lock_version].presence, step: params[:step]).call
          render json: { draft: serialize_draft(draft) }
        end

        # Adds one unmatched register employee's paychecks to a roster
        # employee, or leaves them out, in the saved draft.
        def resolve_unmatched
          draft = PriorProviderHistory::RegisterImportResolution.new(company: current_company, actor: current_user,
            tax_year: params[:tax_year], lock_version: params[:lock_version], source_key: params[:source_key],
            resolution: params[:resolution], employee_id: params[:employee_id]).call
          render json: { draft: serialize_draft(draft) }
        end

        # Discards one tax year's draft. Without a tax year (single-year
        # callers) it discards the client's only draft and refuses to guess
        # between several.
        def discard_draft
          authorize_change!
          tax_year = params[:tax_year].presence && PriorProviderHistoryDraft.parse_tax_year(params[:tax_year])
          raise ArgumentError, "Tax year must be 2000–2200" if params[:tax_year].present? && tax_year.nil?

          # Discarding is always allowed, switch or not: it records nothing.
          ModuleSwitch.with_open_locks(current_company, []) do
            authorize_change!(lock: true)
            drafts = PriorProviderHistoryDraft.where(company_id: current_company_id)
            if tax_year
              drafts.where(tax_year: tax_year).destroy_all
            elsif drafts.count > 1
              raise ArgumentError, "Choose which tax year's draft to discard"
            else
              drafts.destroy_all
            end
          end
          head :no_content
        end

        def preview
          authorize_change!
          plan = PriorProviderHistory::Plan.new(company: current_company, payload: payload).call
          render json: { ready: plan.ready?, errors: plan.errors, digest: plan.digest, totals: plan.ready? ? plan.totals : nil }
        end

        def create
          record = PriorProviderHistory::Conversion.new(company: current_company, actor: current_user, payload: payload,
            preview_digest: params.require(:preview_digest), idempotency_key: params.require(:idempotency_key),
            files: params[:files], acknowledgement: params[:acknowledgement], draft_tax_year: params[:tax_year].presence).call
          render json: { onboarding: serialize(record) }, status: :created
        end

        def activate
          record = scoped_record
          PriorProviderHistory::Activation.new(onboarding: record, actor: current_user, acknowledgement: params[:acknowledgement],
            quarter_confirmation: quarter_confirmation_params).call
          render json: { onboarding: serialize(record.reload) }
        end

        def reverse
          record = scoped_record
          PriorProviderHistory::Reversal.new(onboarding: record, actor: current_user, reason: params[:reason], acknowledgement: params[:acknowledgement]).call
          render json: { onboarding: serialize(record.reload) }
        end

        def source_file
          record = scoped_record
          batch = record.historical_import_batch
          file = batch.historical_import_source_files.find(params[:source_file_id])
          file.ensure_upload_usable!(:download)
          bytes = QuickbooksHistory::SourceFileVerificationService.new(batch: batch, actor: current_user).verified_bytes!(file)
          AuditLog.record!(user: current_user, organization_id: current_company.organization_id, company_id: current_company_id,
            action: "prior_provider_histories#source_file", record_type: "historical_import_source_files", record_id: file.id,
            subject_name: file.original_filename,
            metadata: { prior_provider_history_onboarding_id: record.id, historical_import_batch_id: batch.id, sha256: file.sha256 })
          send_data bytes, filename: file.original_filename, type: file.content_type, disposition: "attachment"
        rescue R2StorageService::DownloadError => error
          render json: { error: error.message }, status: :unprocessable_entity
        end

        private

        def payload
          raw = params.require(:payload)
          value = raw.is_a?(String) ? JSON.parse(raw) : (raw.respond_to?(:to_unsafe_h) ? raw.to_unsafe_h : raw)
          raise ArgumentError, "History payload must be an object" unless value.is_a?(Hash)
          value
        rescue JSON::ParserError
          raise ArgumentError, "History payload is not valid JSON"
        end

        def quarter_confirmation_params
          raw = params[:quarter_confirmation]
          raw.respond_to?(:permit) ? raw.permit(:filing_party, :deposit_custody, :receipt_notes).to_h : {}
        end

        # The named tax year, else the draft's, else the latest suggested run's
        # pay-date year (a January client finishing December's history), else
        # the Guam business year.
        def selected_tax_year(draft)
          if params[:tax_year].present?
            PriorProviderHistoryDraft.parse_tax_year(params[:tax_year]) || raise(ArgumentError, "Tax year must be 2000–2200")
          else
            draft&.tax_year || PriorProviderHistory::Discovery.candidates(current_company).maximum(:pay_date)&.year || PayrollBusinessClock.today.year
          end
        end

        # The named tax year's draft, else the most recently saved one.
        def requested_draft
          drafts = PriorProviderHistoryDraft.where(company_id: current_company_id)
          return drafts.find_by(tax_year: PriorProviderHistoryDraft.parse_tax_year(params[:tax_year])) if params[:tax_year].present?

          drafts.order(updated_at: :desc, id: :desc).first
        end

        def can_manage?
          PriorProviderHistory::Authorization.allowed?(current_user, current_company) && !current_company.practice_copy?
        end

        def authorize_change!(lock: false)
          PriorProviderHistory::Authorization.ensure_authorized!(actor: current_user, company_id: current_company_id, lock: lock)
        end

        def serialize_draft(draft)
          return unless draft

          { payload: draft.payload, step: draft.step, tax_year: draft.tax_year, lock_version: draft.lock_version,
            updated_at: draft.updated_at.iso8601, updated_by_name: draft.updated_by.name }
        end

        def readiness_gaps
          current_company.employees.active.where(document_readiness_required: true).flat_map do |employee|
            EmployeeDocumentReadiness.gaps_for(employees: [ employee ]).map { |gap| gap.merge(employee_id: employee.id) }
          end
        end

        # Per-employee year-to-date this history contributes, available before
        # activation creates the opening balances.
        def employee_totals(batch)
          batch.historical_paychecks.group_by(&:employee_id).map do |employee_id, rows|
            totals = PriorProviderHistory::Amounts.totals(rows.map { |row| row.source_metadata.fetch("verified_amounts") })
            totals.slice("gross_pay", "net_pay", "federal_income_tax", "social_security_taxable_wages", "social_security_taxable_tips", "medicare_taxable_wages")
              .merge("employee_id" => employee_id, "paycheck_count" => rows.size)
          end
        end

        def register_import_on?
          return @register_import_on if defined?(@register_import_on)

          @register_import_on = PriorProviderHistory::TaxYearScope.switch_on?(current_company)
        end

        # Committed runs that rule out reversal: the history's own tax year
        # when it is year-scoped, every year otherwise.
        def reversal_committed_runs(record)
          runs = current_company.pay_periods.committed
          return runs unless PriorProviderHistory::TaxYearScope.scoped?(record, switch_on: register_import_on?)

          runs.where(pay_date: PriorProviderHistory::TaxYearScope.year_range(record.tax_year))
        end

        def scoped_record
          PriorProviderHistoryOnboarding.where(company_id: current_company_id).find(params[:id])
        end

        # Changing a period's pay date while unmatched register paychecks are
        # still held for that period would silently attach them to a different
        # date than the operator reviewed.
        def ensure_held_pay_dates_unchanged!(saved)
          unmatched = Array(saved.dig(PriorProviderHistory::RegisterImport::METADATA_KEY, "unmatched_employees"))
          return if unmatched.empty?

          held_dates = {}
          unmatched.each do |entry|
            next unless entry.is_a?(Hash)

            Array(entry["rows"]).each do |row|
              next unless row.is_a?(Hash) && row["period_key"].present?

              held_dates[row["period_key"].to_s] ||= row["pay_date"].to_s
            end
          end
          return if held_dates.empty?

          Array(saved["periods"]).each do |period|
            next unless period.is_a?(Hash)

            expected = held_dates[period["key"].to_s]
            next unless expected && period["pay_date"].to_s != expected

            raise ArgumentError, "Resolve the unmatched employees for #{expected} before changing its pay date"
          end
        end

        def serialize(record)
          batch = record.historical_import_batch
          {
            id: record.id, status: record.status, provider_name: batch.source_label, tax_year: record.tax_year,
            takeover_on: record.takeover_on.iso8601, converted_at: record.created_at.iso8601,
            activated_at: record.activated_at&.iso8601, reversed_at: record.reversed_at&.iso8601,
            reversal_reason: record.reversal_reason, batch_id: batch.id,
            periods: batch.historical_pay_periods.chronological.map { |period| period.attributes.slice("id", "pay_date", "start_date", "end_date", "paycheck_count", "totals") },
            totals: batch.preview_summary["totals"],
            payment_references: batch.historical_paychecks.order(:pay_date, :employee_id, :id).map do |check|
              { employee_id: check.employee_id, pay_date: check.pay_date,
                reference: check.source_metadata["provider_payment_reference"] }
            end,
            employee_balances: batch.historical_ytd_bridge&.historical_employee_ytd_balances&.map { |balance| balance.attributes.slice("employee_id", "gross_pay", "net_pay", "federal_income_tax", "social_security_taxable_wages", "social_security_taxable_tips", "medicare_taxable_wages") } || [],
            employee_totals: employee_totals(batch),
            source_files: batch.historical_import_source_files.in_manifest_order.map { |file| file.attributes.slice("id", "original_filename", "sha256", "byte_size", "verification_status") },
            source_run_ids: record.evidence["source_run_ids"],
            filing_responsibilities: record.status == "active" ? record.filing_after.map { |row| row.slice("filing_type", "quarter", "responsible_party", "imported_payroll_inclusion") } : [],
            requires_admin_activation: record.requires_admin_activation?,
            mid_quarter_takeover: record.mid_quarter_takeover?,
            takeover_quarter: record.takeover_quarter,
            takeover_quarter_confirmation: record.takeover_quarter_confirmed_at && {
              filing_party: record.takeover_quarter_filing_party, deposit_custody: record.takeover_quarter_deposit_custody,
              receipt_notes: record.takeover_quarter_receipt_notes, confirmed_at: record.takeover_quarter_confirmed_at.iso8601
            },
            can_reverse: record.status != "reversed" && !reversal_committed_runs(record).exists?
          }
        end
      end
    end
  end
end
