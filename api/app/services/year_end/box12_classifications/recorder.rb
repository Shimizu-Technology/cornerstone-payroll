# frozen_string_literal: true

module YearEnd
  module Box12Classifications
    # Records or removes a reporting-only reviewed Box 12 TP/TT classification.
    # Never mutates committed payroll items or historical paychecks.
    class Recorder
      class StaleSource < StandardError; end

      def initialize(company:, actor:, tax_year:)
        @company = company
        @actor = actor
        @tax_year = Integer(tax_year)
      end

      def upsert!(params:, expected_source_digest: nil, &revalidate)
        PayrollFilingResponsibilityPolicy.authorize_record!(actor: actor, company: company)
        raise ArgumentError, "Box 12 TP/TT classifications apply from tax year 2026 onward" if tax_year < 2026

        source_scope = params[:source_scope].to_s
        raise ArgumentError, "Unsupported source_scope" unless YearEndBox12Classification::SOURCE_SCOPES.include?(source_scope)

        YearEndBox12Classification.transaction do
          company.lock!
          @actor = User.lock.find_by(id: actor&.id)
          PayrollFilingResponsibilityPolicy.authorize_record!(actor: actor, company: company)
          revalidate&.call

          employee = company.employees.find(params[:employee_id])
          source_record, lookup_key = find_source_record!(source_scope, employee, params)
          current_digest = Box12SourceEvidence.for_source(source_scope, source_record)

          if expected_source_digest.present? && expected_source_digest.to_s != current_digest
            raise StaleSource, "The underlying payroll source changed since you loaded this screen. Reload and re-review before saving."
          end

          if source_scope == "historical_balance" &&
             ActiveModel::Type::Boolean.new.cast(params[:replace_paycheck_classifications])
            clear_batch_paycheck_classifications!(employee: employee, balance: source_record)
          end

          record = company.year_end_box12_classifications.find_or_initialize_by(
            tax_year: tax_year,
            **lookup_key
          )
          before = record.persisted? ? record.payload(stale: false) : nil

          record.assign_attributes(
            employee: employee,
            source_scope: source_scope,
            cash_tips_reported: parse_nullable_decimal(params[:cash_tips_reported], :cash_tips_reported),
            qualified_overtime_compensation: parse_nullable_decimal(params[:qualified_overtime_compensation], :qualified_overtime_compensation),
            classification_method: params[:classification_method].to_s,
            evidence_reference: params[:evidence_reference].to_s.strip,
            source_evidence_digest: current_digest,
            reviewed_by: actor,
            reviewed_by_name: actor.name,
            reviewed_by_email: actor.email,
            reviewed_by_role: actor.role,
            reviewed_at: Time.current
          )
          record.save!

          AuditLog.record!(
            user: actor,
            organization_id: company.organization_id,
            company_id: company.id,
            action: "year_end_box12_classifications#recorded",
            record_type: "YearEndBox12Classification",
            record_id: record.id,
            subject_name: "#{company.name} #{tax_year} Box 12 classification: #{employee.full_name} (#{source_scope})",
            metadata: { tax_year: tax_year, before: before, after: record.payload(stale: false) }
          )

          record
        end
      end

      def destroy!(classification_id:, &revalidate)
        PayrollFilingResponsibilityPolicy.authorize_record!(actor: actor, company: company)

        YearEndBox12Classification.transaction do
          company.lock!
          @actor = User.lock.find_by(id: actor&.id)
          PayrollFilingResponsibilityPolicy.authorize_record!(actor: actor, company: company)
          revalidate&.call

          record = company.year_end_box12_classifications.find(classification_id)
          snapshot = record.payload(stale: record.stale?)
          employee_name = record.employee.full_name
          record.destroy!

          AuditLog.record!(
            user: actor,
            organization_id: company.organization_id,
            company_id: company.id,
            action: "year_end_box12_classifications#removed",
            record_type: "YearEndBox12Classification",
            record_id: record.id,
            subject_name: "#{company.name} #{record.tax_year} Box 12 classification removed: #{employee_name}",
            metadata: { tax_year: record.tax_year, before: snapshot }
          )

          snapshot
        end
      end

      private

      attr_reader :company, :actor, :tax_year

      def find_source_record!(source_scope, employee, params)
        case source_scope
        when "payroll_item"
          item = YearEnd::W2PayrollItems.scope(company.id, tax_year)
            .where(employee_id: employee.id)
            .find(params[:payroll_item_id])
          if item.correction_for_payroll_item_id.present?
            raise ArgumentError, "Classify the original paycheck's combined correction lineage rather than the corrective supplemental item."
          end

          [ item, { payroll_item_id: item.id } ]
        when "historical_paycheck"
          range = Date.new(tax_year, 1, 1)..Date.new(tax_year, 12, 31)
          check = HistoricalPaycheck.joins(:historical_import_batch)
            .includes(:historical_pay_period)
            .where(company_id: company.id, employee_id: employee.id, pay_date: range,
                   historical_import_batches: { status: "locked" })
            .find(params[:historical_paycheck_id])
          validate_historical_paycheck_coverage_allowed!(check)
          [ check, { historical_paycheck_id: check.id } ]
        when "historical_balance"
          balance = HistoricalEmployeeYtdBalance.joins(:historical_ytd_bridge)
            .where(company_id: company.id, employee_id: employee.id, tax_year: tax_year,
                   historical_ytd_bridges: { status: "applied" })
            .find(params[:historical_employee_ytd_balance_id])
          [ balance, { historical_employee_ytd_balance_id: balance.id } ]
        end
      end

      def validate_historical_paycheck_coverage_allowed!(check)
        balance = Box12SourceEvidence.latest_applied_balance_for_paycheck(check)
        raise ArgumentError, "An applied historical YTD bridge is required before classifying imported checks." unless balance

        range = Date.new(tax_year, 1, 1)..Date.new(tax_year, 12, 31)
        checks = HistoricalPaycheck.includes(:historical_pay_period).where(
          company_id: company.id,
          historical_import_batch_id: check.historical_import_batch_id,
          employee_id: check.employee_id,
          pay_date: range
        ).to_a
        adjustments = HistoricalPaycheckAdjustment.joins(:historical_paycheck).where(
          company_id: company.id,
          effective_pay_date: range,
          historical_paychecks: {
            historical_import_batch_id: check.historical_import_batch_id,
            employee_id: check.employee_id
          }
        ).to_a

        coverage = HistoricalCoverage.evaluate(
          balance: balance,
          batch_id: check.historical_import_batch_id,
          checks: checks,
          adjustments: adjustments,
          balance_classification: nil,
          paycheck_classifications_by_check_id: {}
        )
        return if coverage.can_prove_via_raw_checks

        raise ArgumentError, coverage.coverage_note || "Review the full current historical YTD balance instead of individual checks."
      end

      def clear_batch_paycheck_classifications!(employee:, balance:)
        batch_id = balance.historical_ytd_bridge&.historical_import_batch_id
        return unless batch_id

        existing = company.year_end_box12_classifications
          .where(tax_year: tax_year, employee_id: employee.id, source_scope: "historical_paycheck")
          .joins(:historical_paycheck)
          .where(historical_paychecks: { historical_import_batch_id: batch_id })
          .order(:id)
          .to_a
        return if existing.empty?

        removed_snapshots = existing.map { |entry| entry.payload(stale: entry.stale?) }
        existing.each(&:destroy!)

        AuditLog.record!(
          user: actor,
          organization_id: company.organization_id,
          company_id: company.id,
          action: "year_end_box12_classifications#cleared_for_balance_review",
          record_type: "HistoricalEmployeeYtdBalance",
          record_id: balance.id,
          subject_name: "#{company.name} #{tax_year} Box 12 check reviews cleared for whole-balance review: #{employee.full_name}",
          metadata: {
            tax_year: tax_year,
            employee_id: employee.id,
            historical_employee_ytd_balance_id: balance.id,
            historical_import_batch_id: batch_id,
            removed_count: removed_snapshots.length,
            removed_classifications: removed_snapshots
          }
        )
      end

      # Preserves NULL (blank/omitted) vs reviewed 0.00!
      def parse_nullable_decimal(value, field_name)
        return nil if value.nil? || (value.is_a?(String) && value.strip.empty?)

        parsed = BigDecimal(value.to_s.strip, exception: false)
        raise ArgumentError, "#{field_name.to_s.humanize} must be a valid decimal amount" unless parsed

        parsed.round(2)
      end
    end
  end
end
