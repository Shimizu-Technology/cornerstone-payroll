# frozen_string_literal: true

module YearEnd
  module Box12Classifications
    # Builds the staff review workspace and CSV preview rows for 2026+ W-2GU
    # Box 12 TP (cash tips) and TT (qualified overtime) classifications.
    class Workspace
      def initialize(company:, year:, user: nil)
        @company = company
        @year = Integer(year)
        @user = user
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

        native_items_by_emp = YearEnd::W2PayrollItems.scope(company.id, year)
          .includes(:pay_period)
          .order("pay_periods.pay_date ASC, payroll_items.id ASC")
          .to_a
          .group_by(&:employee_id)

        balances_by_emp, bridge_batch_ids, checks_by_emp_batch = load_historical_data(employee_ids)

        stale_count = 0
        csv_rows = []
        employee_entries = []

        rows_by_employee.each do |employee_id, w2_row|
          native_items = native_items_by_emp.fetch(employee_id, [])
          balances = balances_by_emp.fetch(employee_id, [])
          sources = []

          native_items.each do |item|
            cls = by_item[item.id]
            needs_tip = item.reported_tips.to_d.nonzero? && item.cash_tips_reported.nil?
            needs_ot = item.overtime_hours.to_d.nonzero? && item.qualified_overtime_compensation.nil?
            next unless needs_tip || needs_ot || cls

            digest = Box12SourceEvidence.for_payroll_item(item)
            stale = cls.present? && cls.source_evidence_digest != digest
            stale_count += 1 if stale

            entry = build_native_source(item, cls, digest: digest, stale: stale, needs_tip: needs_tip, needs_ot: needs_ot)
            sources << entry
            csv_rows << build_csv_row(employee_name: w2_row[:employee_name], source: entry)
          end

          balances.each do |balance|
            batch_id = bridge_batch_ids[balance.historical_ytd_bridge_id]
            checks = checks_by_emp_batch.fetch([ employee_id, batch_id ], [])
            bal_cls = by_balance[balance.id]
            relevant_checks = checks.select do |check|
              by_check.key?(check.id) ||
                Box12SourceEvidence.historical_paycheck_has_tips?(check) ||
                Box12SourceEvidence.historical_paycheck_has_overtime?(check)
            end
            balance_has_tips = balance.reported_tips.to_d.nonzero?
            balance_has_ot = Box12SourceEvidence.historical_balance_overtime?(balance)
            has_check_cls = relevant_checks.any? { |check| by_check.key?(check.id) }
            next unless balance_has_tips || balance_has_ot || bal_cls || has_check_cls

            bal_digest = Box12SourceEvidence.for_historical_balance(balance)
            bal_stale = bal_cls.present? && bal_cls.source_evidence_digest != bal_digest
            stale_count += 1 if bal_stale

            check_entries = relevant_checks.map do |check|
              chk_cls = by_check[check.id]
              chk_digest = Box12SourceEvidence.for_historical_paycheck(check)
              chk_stale = chk_cls.present? && chk_cls.source_evidence_digest != chk_digest
              stale_count += 1 if chk_stale

              build_historical_paycheck_source(check, chk_cls, digest: chk_digest, stale: chk_stale)
            end

            balance_entry = build_historical_balance_source(
              balance, bal_cls,
              batch_id: batch_id,
              digest: bal_digest,
              stale: bal_stale,
              needs_tip: balance_has_tips,
              needs_ot: balance_has_ot,
              has_paycheck_classifications: has_check_cls,
              paychecks: check_entries
            )
            sources << balance_entry

            if has_check_cls && bal_cls.nil?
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
            reported_tips_total: w2_row[:reported_tips_total],
            box12_tp: box12_amount(w2_row, "TP"),
            box12_tt: box12_amount(w2_row, "TT"),
            box14b_tipped_occupation_codes: Array(w2_row[:box14b_tipped_occupation_codes]),
            sources: sources
          }
        end

        employee_entries.sort_by! do |emp|
          [ (emp[:missing_tip_classification] || emp[:missing_qualified_overtime]) ? 0 : 1, emp[:employee_name].to_s.downcase ]
        end

        {
          tax_year: year,
          can_review: can_review?,
          methods: YearEndBox12Classification::CLASSIFICATION_METHODS.map do |value, info|
            { value: value, label: info[:label], description: info[:description] }
          end,
          summary: {
            employee_count: employee_entries.length,
            unresolved_tip_employees: employee_entries.count { |e| e[:missing_tip_classification] },
            unresolved_overtime_employees: employee_entries.count { |e| e[:missing_qualified_overtime] },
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
        return [ {}, {}, {} ] if employee_ids.empty?

        range = Date.new(year, 1, 1)..Date.new(year, 12, 31)
        has_locked = company.historical_import_batches
          .joins(:historical_paychecks)
          .where(status: "locked", historical_paychecks: { pay_date: range })
          .exists?
        return [ {}, {}, {} ] unless has_locked

        source = HistoricalPayrollFilingSource.new(company)
        source.validate!(range: range)
        balances = source.annual_balances(year)
        bridge_batch_ids = HistoricalYtdBridge.where(id: balances.map(&:historical_ytd_bridge_id).uniq)
          .pluck(:id, :historical_import_batch_id).to_h
        checks = HistoricalPaycheck.where(
          company_id: company.id,
          historical_import_batch_id: bridge_batch_ids.values.uniq,
          employee_id: employee_ids,
          pay_date: range
        ).order(:pay_date, :id).to_a

        [
          balances.group_by(&:employee_id),
          bridge_batch_ids,
          checks.group_by { |c| [ c.employee_id, c.historical_import_batch_id ] }
        ]
      end

      def build_native_source(item, cls, digest:, stale:, needs_tip:, needs_ot:)
        fresh = cls && !stale
        effective_tp = if !item.cash_tips_reported.nil?
          item.cash_tips_reported.to_d.round(2).to_f
        elsif fresh && !cls.cash_tips_reported.nil?
          cls.cash_tips_reported.to_d.round(2).to_f
        else
          item.reported_tips.to_d.round(2).to_f
        end
        effective_tt = if !item.qualified_overtime_compensation.nil?
          item.qualified_overtime_compensation.to_d.round(2).to_f
        elsif fresh && !cls.qualified_overtime_compensation.nil?
          cls.qualified_overtime_compensation.to_d.round(2).to_f
        else
          0.0
        end

        tip_resolved = !needs_tip || (fresh && !cls.cash_tips_reported.nil?)
        ot_resolved = !needs_ot || (fresh && !cls.qualified_overtime_compensation.nil?)
        status = if stale
          "stale"
        elsif tip_resolved && ot_resolved
          "resolved"
        else
          "unresolved"
        end

        {
          source_scope: "payroll_item",
          source_id: item.id,
          label: "Paycheck ##{item.id} · #{item.pay_period.pay_date.iso8601}",
          pay_date: item.pay_period.pay_date.iso8601,
          gross_pay: item.gross_pay.to_d.round(2).to_f,
          reported_tips: item.reported_tips.to_d.round(2).to_f,
          overtime_hours: item.overtime_hours.to_d.round(2).to_f,
          overtime_info: item.overtime_hours.to_d.nonzero? ? "#{format('%.2f', item.overtime_hours.to_d)} hrs" : "",
          native_cash_tips_reported: item.cash_tips_reported&.to_d&.round(2)&.to_f,
          native_qualified_overtime_compensation: item.qualified_overtime_compensation&.to_d&.round(2)&.to_f,
          effective_cash_tips_reported: effective_tp,
          effective_qualified_overtime_compensation: effective_tt,
          uses_unresolved_tip_fallback: needs_tip && !(fresh && !cls.cash_tips_reported.nil?),
          needs_tip_review: needs_tip,
          needs_overtime_review: needs_ot,
          status: status,
          current_source_digest: digest,
          classification: cls&.payload(stale: stale)
        }
      end

      def build_historical_balance_source(balance, cls, batch_id:, digest:, stale:, needs_tip:, needs_ot:, has_paycheck_classifications:, paychecks:)
        fresh = cls && !stale
        ot_earnings = Box12SourceEvidence.historical_balance_overtime_earnings(balance)
        ot_labels = Box12SourceEvidence.historical_balance_overtime_labels(balance)

        effective_tp = if fresh && !cls.cash_tips_reported.nil?
          cls.cash_tips_reported.to_d.round(2).to_f
        elsif has_paycheck_classifications
          paychecks.sum(0.to_d) { |p| p[:effective_cash_tips_reported].to_d }.round(2).to_f
        else
          0.0
        end

        effective_tt = if fresh && !cls.qualified_overtime_compensation.nil?
          cls.qualified_overtime_compensation.to_d.round(2).to_f
        elsif has_paycheck_classifications
          paychecks.sum(0.to_d) { |p| p[:effective_qualified_overtime_compensation].to_d }.round(2).to_f
        else
          0.0
        end

        status = if stale
          "stale"
        elsif has_paycheck_classifications && cls.nil?
          paychecks.all? { |p| p[:status] == "resolved" } ? "resolved" : "unresolved"
        elsif (!needs_tip || (fresh && !cls.cash_tips_reported.nil?)) &&
              (!needs_ot || (fresh && !cls.qualified_overtime_compensation.nil?))
          "resolved"
        else
          "unresolved"
        end

        {
          source_scope: "historical_balance",
          source_id: balance.id,
          historical_import_batch_id: batch_id,
          label: "Historical YTD balance ##{balance.id} (through #{balance.through_pay_date.iso8601})",
          through_pay_date: balance.through_pay_date.iso8601,
          gross_pay: balance.gross_pay.to_d.round(2).to_f,
          reported_tips: balance.reported_tips.to_d.round(2).to_f,
          historical_overtime_earnings: ot_earnings.to_f,
          historical_overtime_labels: ot_labels,
          overtime_info: ot_labels.any? ? "#{ot_labels.join('/')} $#{format('%.2f', ot_earnings)}" : "",
          native_cash_tips_reported: nil,
          native_qualified_overtime_compensation: nil,
          effective_cash_tips_reported: effective_tp,
          effective_qualified_overtime_compensation: effective_tt,
          uses_unresolved_tip_fallback: false,
          needs_tip_review: needs_tip,
          needs_overtime_review: needs_ot,
          has_paycheck_classifications: has_paycheck_classifications,
          status: status,
          current_source_digest: digest,
          classification: cls&.payload(stale: stale),
          paychecks: paychecks
        }
      end

      def build_historical_paycheck_source(check, cls, digest:, stale:)
        fresh = cls && !stale
        tips = Box12SourceEvidence.historical_paycheck_tips(check)
        ot_earnings = Box12SourceEvidence.historical_paycheck_overtime_earnings(check)
        ot_hours = Box12SourceEvidence.historical_paycheck_overtime_hours(check)
        needs_tip = tips.nonzero?
        needs_ot = ot_earnings.nonzero? || ot_hours.nonzero?

        status = if stale
          "stale"
        elsif (!needs_tip || (fresh && !cls.cash_tips_reported.nil?)) &&
              (!needs_ot || (fresh && !cls.qualified_overtime_compensation.nil?))
          "resolved"
        else
          "unresolved"
        end

        ot_parts = []
        ot_parts << "#{format('%.2f', ot_hours)} hrs" if ot_hours.nonzero?
        ot_parts << "$#{format('%.2f', ot_earnings)}" if ot_earnings.nonzero?

        {
          source_scope: "historical_paycheck",
          source_id: check.id,
          label: "Imported check #{check.external_key} · #{check.pay_date.iso8601}",
          pay_date: check.pay_date.iso8601,
          gross_pay: check.gross_pay.to_d.round(2).to_f,
          reported_tips: tips.to_f,
          overtime_earnings: ot_earnings.to_f,
          overtime_hours: ot_hours.round(2).to_f,
          overtime_info: ot_parts.join(" / "),
          native_cash_tips_reported: nil,
          native_qualified_overtime_compensation: nil,
          effective_cash_tips_reported: (fresh && !cls.cash_tips_reported.nil?) ? cls.cash_tips_reported.to_d.round(2).to_f : 0.0,
          effective_qualified_overtime_compensation: (fresh && !cls.qualified_overtime_compensation.nil?) ? cls.qualified_overtime_compensation.to_d.round(2).to_f : 0.0,
          uses_unresolved_tip_fallback: false,
          needs_tip_review: needs_tip,
          needs_overtime_review: needs_ot,
          status: status,
          current_source_digest: digest,
          classification: cls&.payload(stale: stale)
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
