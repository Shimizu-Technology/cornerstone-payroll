# frozen_string_literal: true

module YearEnd
  module Box12Classifications
    # Draft reporting suggestions for the staff review. See docs/2027_NATIVE_BOX12_PROPOSALS.md.
    class NativeProposal
      YEAR = 2027
      HALF_TIME = BigDecimal("0.5")
      TIME_AND_A_HALF = BigDecimal("1.5")

      def initialize(lineage)
        @lineage = lineage
        @item = lineage.original_item
        @period = item.pay_period
      end

      def call
        return unless [ period.start_date, period.end_date, period.pay_date ].all? { |date| date.year == YEAR }
        return if item.correction_for_payroll_item_id? || lineage.supplementals.any? || lineage.tip_wage_misclassification

        proposals = {}
        proposals[:tp] = voluntary_cash_tips if lineage.missing_tip_classification
        proposals[:tt] = flsa_half_time_premium if lineage.missing_qualified_overtime
        proposals.compact
      end

      private

      attr_reader :item, :period, :lineage

      # A classified tip earning is the draft evidence of voluntary cash/charged tips.
      # Separate service-charge wages never enter this sum.
      def voluntary_cash_tips
        tips = earnings.select { |line| line.category == "tips" }.sum(0.to_d, &:amount)
        return unless tips.positive? && tips == item.reported_tips

        occupations = EmployeeTippedOccupation.where(company_id: item.company_id, employee_id: item.employee_id)
          .effective_during(period.start_date..period.end_date).to_a
        return unless occupations.all? { |occupation| qualifying_occupation?(occupation) }
        return unless occupations.any? { |occupation| occupation_covers_period?(occupation) }

        codes = occupations.map(&:occupation_code).uniq.sort.join(", ")
        { amount: tips.to_f, basis: "Recorded tip earnings with tipped occupation #{codes}. Verify voluntary cash or charged tips and any tip sharing." }
      end

      def qualifying_occupation?(occupation)
        occupation.occupation_code != "000" && CompanyJobRole::CODES.key?(occupation.occupation_code)
      end

      def occupation_covers_period?(occupation)
        occupation.effective_from <= period.start_date && (occupation.effective_to.nil? || occupation.effective_to >= period.end_date)
      end

      # Use the committed hourly rate only when the retained earnings show ordinary
      # single-rate pay and the applied workweek split reconciles to the check.
      def flsa_half_time_premium
        return unless item.hourly? && item.overtime_hours.to_d.positive? && item.pay_rate.positive?
        return unless ordinary_hourly_earnings? && confirmed_nonexempt_profile?

        hours = reconciled_workweek_hours
        return unless hours

        amount = PayrollEarningsRounding.line_amount(hours * item.pay_rate * HALF_TIME)
        rate = item.pay_rate.round(2) == item.pay_rate ? format("%.2f", item.pay_rate) : item.pay_rate.to_s("F")
        { amount: amount.to_f, basis: "#{format('%.2f', hours)} overtime hours from applied workweeks × $#{rate} regular rate × 0.5. Verify FLSA coverage and other pay for those weeks." }
      end

      def ordinary_hourly_earnings?
        return false if item.wage_rate_hours.many? || item.bonus.to_d.nonzero? || item.service_charge_wages.to_d.nonzero?
        return false if earnings.any? { |line| line.amount.nonzero? && !line.category.in?(%w[regular overtime pto tips]) }
        return false unless earnings.sum(0.to_d, &:amount) == item.gross_pay

        regular = earnings.select { |line| line.category == "regular" }
        overtime = earnings.select { |line| line.category == "overtime" }
        matches_earning?(regular, item.hours_worked, item.pay_rate) &&
          matches_earning?(overtime, item.overtime_hours, item.pay_rate * TIME_AND_A_HALF)
      end

      def matches_earning?(lines, hours, rate)
        lines.one? && lines.first.hours == hours && lines.first.rate == rate.round(6) &&
          lines.first.amount == PayrollEarningsRounding.line_amount(hours * rate)
      end

      def confirmed_nonexempt_profile?
        profile = EmployeeWorkProfile.where(company_id: item.company_id, employee_id: item.employee_id)
          .effective_on(period.start_date).first
        profile&.confirmed? && profile.nonexempt? && profile.pay_basis == "hourly" &&
          (profile.ends_on.nil? || profile.ends_on >= period.end_date)
      end

      def reconciled_workweek_hours
        return unless item.import_origin == "intake" && (period.end_date - period.start_date + 1).in?([ 7, 14 ])

        rows = PayrollIntakeRow.joins(:payroll_intake_session).includes(:payroll_intake_session)
          .where(company_id: item.company_id, employee_id: item.employee_id, applied_payroll_item_id: item.id,
                 status: "applied", excluded: false, disposition: "included",
                 payroll_intake_sessions: { company_id: item.company_id, pay_period_id: period.id, source_type: item.import_source,
                                           status: "applied", superseded_at: nil })
          .where.not(payroll_intake_sessions: { applied_at: nil })
          .where.not(payroll_intake_sessions: { reviewed_at: nil })
          .limit(2).to_a
        return unless rows.one?

        row = rows.first
        evidence = row.payroll_intake_session.evidence_snapshot
        workweek = evidence["workweek"]
        return unless aligned_workweeks?(workweek)

        regular, overtime = split_applied_hours(row, evidence.dig("intake_settings", "overtime_mode"))
        overtime if regular == row.regular_hours && regular == item.hours_worked &&
          overtime == row.overtime_hours && overtime == item.overtime_hours
      end

      def aligned_workweeks?(workweek)
        workweek.is_a?(Hash) && workweek["company_workweek_id"].present? && workweek["aligned_with_pay_period"] == true &&
          workweek["starts_at_minutes"] == 0 && workweek["starts_on_weekday"] == period.start_date.wday &&
          workweek["pay_period_start"] == period.start_date.iso8601 && workweek["pay_period_end"] == period.end_date.iso8601
      end

      def split_applied_hours(row, mode)
        case mode
        when "weekly_split"
          weeks = [ row.week1_hours, row.week2_hours ]
          return unless weeks.all? { |hours| hours.between?(0, 168) }
          return if period.start_date + 6.days == period.end_date && row.week2_hours.nonzero?

          PayrollIntake::Adapters::CornerstoneWorkbook.split_for_weekly_hours(*weeks)
        when "daily_records"
          entries = row.source_payload["daily_hours"] || row.source_payload["days"]
          return unless entries.is_a?(Array) && entries.present? && entries.all?(Hash)
          return unless period.resolved_company_workweek&.starts_on_weekday == period.start_date.wday

          regular, overtime, errors = PayrollIntake::Adapters::SpikeEmail.split_for_daily_records(entries, pay_period: period)
          [ regular, overtime ] if errors.empty?
        end
      end

      def earnings
        item.payroll_item_earnings
      end
    end
  end
end
