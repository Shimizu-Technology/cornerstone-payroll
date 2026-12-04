# frozen_string_literal: true

module YearEnd
  module Box12Classifications
    # Builds the staff review workspace and CSV preview rows for 2026+ W-2GU
    # Box 12 TP (cash tips) and TT (qualified overtime) classifications.
    #
    # Shares NativeLineage and HistoricalCoverage with W2GuAggregator so
    # workspace, CSV preview, and filing gates always report one consistent
    # coverage and classification result.
    class Workspace
      def initialize(company:, year:, user: nil, include_proposals: false)
        @company = company
        @year = Integer(year)
        @user = user
        @include_proposals = include_proposals
      end

      def call
        raise ArgumentError, "Box 12 TP/TT classifications apply from tax year 2026 onward" if year < 2026

        report = W2GuAggregator.new(company, year).generate
        rows_by_employee = Array(report[:employees]).index_by { |row| row[:employee_id] }
        employee_ids = rows_by_employee.keys

        classifications = YearEndBox12Classification.for_company_year(company.id, year).order(:id).to_a
        by_item = classifications.select { |c| c.source_scope == "payroll_item" }.index_by(&:payroll_item_id)
        by_balance = classifications.select { |c| c.source_scope == "historical_balance" }.index_by(&:historical_employee_ytd_balance_id)
        by_check = classifications.select { |c| c.source_scope == "historical_paycheck" }.index_by(&:historical_paycheck_id)

        can_review = can_review?
        show_proposals = @include_proposals && year == NativeProposal::YEAR && can_review &&
          CompanyFeatures.for(company).option(OperatingProfileCatalog::BOX12_PROPOSALS_OPTION) == true
        native_items = YearEnd::W2PayrollItems.scope(company.id, year)
          .includes(:pay_period, { payroll_item_field_entries: :payroll_field_definition }, payroll_item_deductions: :deduction_type)
          .order("pay_periods.pay_date ASC, payroll_items.id ASC")
        native_items = native_items.includes(:payroll_item_earnings) if show_proposals
        native_items_by_emp = native_items.to_a.group_by(&:employee_id)

        balances_by_emp, bridge_batch_ids, checks_by_emp_batch, adjustments_by_emp_batch = load_historical_data(employee_ids)

        stale_count = 0
        csv_rows = []
        employee_entries = []

        rows_by_employee.each do |employee_id, w2_row|
          native_items = native_items_by_emp.fetch(employee_id, [])
          balances = balances_by_emp.fetch(employee_id, [])
          sources = []

          NativeLineage.group_and_evaluate(items: native_items, classifications_by_item_id: by_item).each do |lineage|
            next unless lineage.should_display?

            stale_count += 1 if lineage.stale
            entry = build_native_source(lineage)
            if show_proposals
              proposal = NativeProposal.new(lineage).call
              entry[:proposal] = proposal if proposal.present?
            end
            sources << entry
            csv_rows << build_csv_row(employee_name: w2_row[:employee_name], source: entry)
          end

          balances.each do |balance|
            batch_id = bridge_batch_ids[balance.historical_ytd_bridge_id]
            coverage = HistoricalCoverage.evaluate(
              balance: balance,
              batch_id: batch_id,
              checks: checks_by_emp_batch.fetch([ employee_id, batch_id ], []),
              adjustments: adjustments_by_emp_batch.fetch([ employee_id, batch_id ], []),
              balance_classification: by_balance[balance.id],
              paycheck_classifications_by_check_id: by_check
            )
            next unless coverage.should_display?

            stale_count += coverage.stale_count
            check_entries = coverage.relevant_checks.map { |check_result| build_historical_paycheck_source(check_result) }
            balance_entry = build_historical_balance_source(coverage, paychecks: check_entries)
            sources << balance_entry

            if coverage.can_prove_via_raw_checks && coverage.has_paycheck_classifications && coverage.balance_classification.nil?
              check_entries.each { |chk| csv_rows << build_csv_row(employee_name: w2_row[:employee_name], source: chk) }
            else
              csv_rows << build_csv_row(employee_name: w2_row[:employee_name], source: balance_entry)
            end
          end

          next if sources.empty?

          employee_entries << {
            employee_id: employee_id,
            employee_name: w2_row[:employee_name],
            missing_tip_classification: w2_row[:missing_tip_classification],
            missing_qualified_overtime: w2_row[:missing_qualified_overtime],
            unresolved_tip_preview: w2_row[:unresolved_tip_preview],
            tip_wage_misclassification: w2_row[:tip_wage_misclassification],
            missing_box14b_occupation_code: w2_row[:missing_box14b_occupation_code],
            reported_tips_total: w2_row[:reported_tips_total],
            box12_tp: box12_amount(w2_row, "TP"),
            box12_tt: box12_amount(w2_row, "TT"),
            box14b_tipped_occupation_codes: Array(w2_row[:box14b_tipped_occupation_codes]),
            sources: sources
          }
        end

        employee_entries.sort_by! do |emp|
          needs_action = emp[:missing_tip_classification] || emp[:missing_qualified_overtime] ||
            emp[:tip_wage_misclassification] || emp[:missing_box14b_occupation_code]
          [ needs_action ? 0 : 1, emp[:employee_name].to_s.downcase ]
        end

        {
          tax_year: year,
          can_review: can_review,
          methods: YearEndBox12Classification::CLASSIFICATION_METHODS.map do |value, info|
            { value: value, label: info[:label], description: info[:description] }
          end,
          summary: {
            employee_count: employee_entries.length,
            unresolved_tip_employees: employee_entries.count { |e| e[:missing_tip_classification] },
            unresolved_overtime_employees: employee_entries.count { |e| e[:missing_qualified_overtime] },
            tip_wage_misclassification_employees: employee_entries.count { |e| e[:tip_wage_misclassification] },
            missing_box14b_employees: employee_entries.count { |e| e[:missing_box14b_occupation_code] },
            stale_classification_count: stale_count,
            total_box12_tp: report.dig(:totals, :box12_code_tp_total).to_f,
            total_box12_tt: report.dig(:totals, :box12_code_tt_total).to_f
          },
          employees: employee_entries,
          csv_preview_rows: csv_rows
        }
      end

      private

      attr_reader :company, :year, :user

      def can_review?
        return false unless user
        return false if company.test_workspace_read_only? || WriteMaintenance.enabled?

        user.payroll_access_allowed? &&
          user.can_access_company?(company.id) &&
          StaffRolePolicy.allowed?(user, :manage_filing_review)
      end

      def load_historical_data(employee_ids)
        return [ {}, {}, {}, {} ] if employee_ids.empty?

        range = Date.new(year, 1, 1)..Date.new(year, 12, 31)
        has_locked = company.historical_import_batches
          .joins(:historical_paychecks)
          .where(status: "locked", historical_paychecks: { pay_date: range })
          .exists?
        return [ {}, {}, {}, {} ] unless has_locked

        source = HistoricalPayrollFilingSource.new(company)
        source.validate!(range: range)
        balances = source.annual_balances(year)
        bridge_batch_ids = HistoricalYtdBridge.where(id: balances.map(&:historical_ytd_bridge_id).uniq)
          .pluck(:id, :historical_import_batch_id).to_h
        batch_ids = bridge_batch_ids.values.uniq
        checks = HistoricalPaycheck.includes(:historical_pay_period).where(
          company_id: company.id,
          historical_import_batch_id: batch_ids,
          employee_id: employee_ids,
          pay_date: range
        ).order(:pay_date, :id).to_a
        adjustments = HistoricalPaycheckAdjustment
          .joins(:historical_paycheck)
          .where(
            company_id: company.id,
            effective_pay_date: range,
            historical_paychecks: {
              historical_import_batch_id: batch_ids,
              employee_id: employee_ids
            }
          )
          .select(
            "historical_paycheck_adjustments.*",
            "historical_paychecks.employee_id AS ledger_employee_id",
            "historical_paychecks.historical_import_batch_id AS ledger_batch_id"
          )
          .chronological
          .to_a

        [
          balances.group_by(&:employee_id),
          bridge_batch_ids,
          checks.group_by { |c| [ c.employee_id, c.historical_import_batch_id ] },
          adjustments.group_by { |a| [ a.ledger_employee_id, a.ledger_batch_id ] }
        ]
      end

      def build_native_source(lineage)
        item = lineage.original_item
        cls = lineage.classification
        supp_count = lineage.supplementals.length
        label = "Paycheck ##{item.id} · #{item.pay_period.pay_date.iso8601}"
        label = "#{label} (+#{supp_count} corrective)" if supp_count.positive?

        {
          source_scope: "payroll_item",
          source_id: item.id,
          label: label,
          pay_date: item.pay_period.pay_date.iso8601,
          gross_pay: lineage.combined_gross_pay.to_f,
          reported_tips: lineage.combined_reported_tips.to_f,
          social_security_taxable_tips: lineage.combined_ss_tips.to_f,
          overtime_hours: lineage.combined_overtime_hours.round(2).to_f,
          overtime_info: lineage.combined_overtime_hours.nonzero? ? "#{format('%.2f', lineage.combined_overtime_hours)} hrs" : "",
          native_cash_tips_reported: lineage.native_tp&.to_f,
          native_qualified_overtime_compensation: lineage.native_tt&.to_f,
          effective_cash_tips_reported: lineage.effective_tp.to_f,
          effective_qualified_overtime_compensation: lineage.effective_tt.to_f,
          uses_unresolved_tip_fallback: lineage.uses_unresolved_tip_fallback,
          needs_tip_review: lineage.needs_tip_review,
          needs_overtime_review: lineage.needs_overtime_review,
          tip_wage_misclassification: lineage.tip_wage_misclassification,
          correction_count: supp_count,
          lineage_baseline_conflict: lineage.lineage_baseline_conflict,
          coverage_note: lineage.lineage_note,
          status: lineage.status,
          current_source_digest: lineage.digest,
          classification: cls&.payload(stale: lineage.stale)
        }
      end

      def build_historical_balance_source(coverage, paychecks:)
        balance = coverage.balance
        cls = coverage.balance_classification
        ot_labels = coverage.balance_ot_labels
        ot_parts = []
        ot_parts << ot_labels.join("/") if ot_labels.any?
        ot_parts << "#{format('%.2f', coverage.balance_ot_hours)} hrs" if coverage.balance_ot_hours.nonzero?
        ot_parts << "$#{format('%.2f', coverage.balance_ot_earnings)}" if coverage.balance_ot_earnings.nonzero?

        {
          source_scope: "historical_balance",
          source_id: balance.id,
          historical_import_batch_id: coverage.batch_id,
          label: "Historical YTD balance ##{balance.id} (through #{balance.through_pay_date.iso8601})",
          through_pay_date: balance.through_pay_date.iso8601,
          gross_pay: balance.gross_pay.to_d.round(2).to_f,
          reported_tips: coverage.balance_tips.to_f,
          social_security_taxable_tips: balance.social_security_taxable_tips.to_d.round(2).to_f,
          historical_overtime_earnings: coverage.balance_ot_earnings.to_f,
          historical_overtime_hours: coverage.balance_ot_hours.round(2).to_f,
          historical_overtime_labels: ot_labels,
          overtime_info: ot_parts.join(" / "),
          native_cash_tips_reported: nil,
          native_qualified_overtime_compensation: nil,
          effective_cash_tips_reported: coverage.effective_tp.to_f,
          effective_qualified_overtime_compensation: coverage.effective_tt.to_f,
          uses_unresolved_tip_fallback: false,
          needs_tip_review: coverage.needs_tip_review,
          needs_overtime_review: coverage.needs_overtime_review,
          tip_wage_misclassification: coverage.tip_wage_misclassification,
          has_paycheck_classifications: coverage.has_paycheck_classifications,
          can_prove_via_raw_checks: coverage.can_prove_via_raw_checks,
          requires_balance_review: coverage.requires_balance_review,
          coverage_note: coverage.coverage_note,
          status: coverage.status,
          current_source_digest: coverage.balance_digest,
          classification: cls&.payload(stale: coverage.balance_stale),
          paychecks: paychecks
        }
      end

      def build_historical_paycheck_source(check_result)
        check = check_result.check
        cls = check_result.classification
        ot_parts = []
        ot_parts << check_result.overtime_labels.join("/") if check_result.overtime_labels.any?
        ot_parts << "#{format('%.2f', check_result.overtime_hours)} hrs" if check_result.overtime_hours.nonzero?
        ot_parts << "$#{format('%.2f', check_result.overtime_earnings)}" if check_result.overtime_earnings.nonzero?

        {
          source_scope: "historical_paycheck",
          source_id: check.id,
          label: "Imported check #{check.external_key} · #{check.pay_date.iso8601}",
          pay_date: check.pay_date.iso8601,
          gross_pay: check.gross_pay.to_d.round(2).to_f,
          reported_tips: check_result.tips.to_f,
          overtime_earnings: check_result.overtime_earnings.to_f,
          overtime_hours: check_result.overtime_hours.round(2).to_f,
          overtime_info: ot_parts.join(" / "),
          native_cash_tips_reported: nil,
          native_qualified_overtime_compensation: nil,
          effective_cash_tips_reported: check_result.effective_tp.to_f,
          effective_qualified_overtime_compensation: check_result.effective_tt.to_f,
          uses_unresolved_tip_fallback: false,
          needs_tip_review: check_result.needs_tip_review,
          needs_overtime_review: check_result.needs_overtime_review,
          tip_wage_misclassification: check_result.tip_wage_misclassification,
          status: check_result.status,
          current_source_digest: check_result.digest,
          classification: cls&.payload(stale: check_result.stale)
        }
      end

      def build_csv_row(employee_name:, source:)
        cls = source[:classification]
        {
          employee_name: employee_name,
          tax_year: year,
          source_scope: source[:source_scope],
          source_reference: source[:label],
          source_reported_tips: source[:reported_tips],
          source_overtime_info: source[:overtime_info].to_s,
          native_tp: source[:native_cash_tips_reported],
          reviewed_tp: cls ? cls[:cash_tips_reported] : nil,
          effective_tp: source[:effective_cash_tips_reported],
          uses_unresolved_tip_fallback: source[:uses_unresolved_tip_fallback],
          native_tt: source[:native_qualified_overtime_compensation],
          reviewed_tt: cls ? cls[:qualified_overtime_compensation] : nil,
          effective_tt: source[:effective_qualified_overtime_compensation],
          status: source[:status],
          tip_wage_misclassification: source[:tip_wage_misclassification] == true,
          coverage_note: source[:coverage_note],
          classification_method: cls ? cls[:classification_method_label] : nil,
          evidence_reference: cls ? cls[:evidence_reference] : nil,
          reviewed_by: cls ? cls.dig(:reviewed_by, :name) : nil,
          reviewed_at: cls ? cls[:reviewed_at] : nil
        }
      end

      def box12_amount(row, code)
        Array(row[:box12]).select { |entry| entry[:code] == code }.sum(0.to_d) { |entry| entry[:amount].to_d }.round(2).to_f
      end
    end
  end
end
