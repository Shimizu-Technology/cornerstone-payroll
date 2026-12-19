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

      def upsert!(params:, expected_source_digest:, &revalidate)
        PayrollFilingResponsibilityPolicy.authorize_record!(actor: actor, company: company)
        raise ArgumentError, "Box 12 TP/TT classifications apply from tax year 2026 onward" if tax_year < 2026
        raise ArgumentError, "expected_source_digest is required. Reload the Box 12 review before saving." if expected_source_digest.blank?

        source_scope = params[:source_scope].to_s
        raise ArgumentError, "Unsupported source_scope" unless YearEndBox12Classification::SOURCE_SCOPES.include?(source_scope)

        YearEndBox12Classification.transaction do
          company.lock!
          @actor = User.lock.find_by(id: actor&.id)
          PayrollFilingResponsibilityPolicy.authorize_record!(actor: actor, company: company)
          revalidate&.call

          employee = company.employees.find(params[:employee_id])
          source_record, lookup_key = find_source_record!(source_scope, employee, params)
          expected_proposal_digest = params[:expected_proposal_digest]
          unless expected_proposal_digest.nil?
            current_proposal_digest = proposal_digest(source_record)
            unless current_proposal_digest && expected_proposal_digest == current_proposal_digest
              raise StaleSource, "This draft changed; reload and review it before saving."
            end
          end

          current_digest = Box12SourceEvidence.for_source(source_scope, source_record)

          if expected_source_digest.to_s != current_digest
            raise StaleSource, "The underlying payroll source changed since you loaded this screen. Reload and re-review before saving."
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

      def proposal_digest(source)
        return unless source.is_a?(PayrollItem) && tax_year == NativeProposal::YEAR

        items = YearEnd::W2PayrollItems.scope(company.id, tax_year)
          .where(employee_id: source.employee_id).includes(:pay_period).to_a
        item = items.find { |candidate| candidate.id == source.id }
        return unless item

        evidence = NativeProposalInputs.new(company: company, items: items, candidates: [ item ]).call[item.id]
        return unless evidence

        classification = company.year_end_box12_classifications.find_by(tax_year: tax_year, payroll_item_id: item.id)
        supplementals = items.select { |candidate| candidate.correction_for_payroll_item_id == item.id }
        lineage = NativeLineage.new(original: item, supplementals: supplementals, classifications_by_item_id: { item.id => classification }).call
        NativeProposal.new(lineage, evidence: evidence).call&.dig(:digest)
      end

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
            .includes(:historical_ytd_bridge)
            .where(company_id: company.id, employee_id: employee.id, tax_year: tax_year)
            .find(params[:historical_employee_ytd_balance_id])
          latest_bridge_id = HistoricalYtdBridge
            .where(
              company_id: company.id,
              historical_import_batch_id: balance.historical_ytd_bridge.historical_import_batch_id,
              status: "applied"
            )
            .order(revision: :desc, id: :desc)
            .pick(:id)
          unless balance.historical_ytd_bridge.applied? && latest_bridge_id == balance.historical_ytd_bridge_id
            raise StaleSource, "This history was updated — reload and review the current version"
          end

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
