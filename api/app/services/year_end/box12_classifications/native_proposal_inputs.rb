# frozen_string_literal: true

module YearEnd
  module Box12Classifications
    # Loads proposal evidence in batches for the workspace and for save-time revalidation.
    class NativeProposalInputs
      ORDINARY_CATEGORIES = %w[regular overtime pto tips].freeze
      Evidence = Data.define(:occupations, :work_profile, :intake_rows, :workweek, :overlapping_nonregular_pay)

      def self.nonregular_pay?(item)
        item.bonus.to_d.nonzero? || item.service_charge_wages.to_d.nonzero? ||
          item.payroll_item_earnings.any? { |line| line.amount.nonzero? && !line.category.in?(ORDINARY_CATEGORIES) }
      end

      def initialize(company:, items:, candidates: items)
        @company = company
        @items = items
        @candidates = candidates.select do |item|
          NativeProposal.eligible_period?(item.pay_period) && !item.correction_for_payroll_item_id? &&
            (item.reported_tips.to_d.positive? || item.overtime_hours.to_d.positive?)
        end
      end

      def call
        enabled = enabled_items
        return {} if enabled.empty?

        overtime = enabled.select { |item| item.hourly? && item.overtime_hours.to_d.positive? }
        overtime_employee_ids = overtime.map(&:employee_id).to_set
        peers = @items.select { |item| overtime_employee_ids.include?(item.employee_id) }
        preload(enabled | peers, :payroll_item_earnings)

        occupations = load_occupations(enabled)
        profiles = load_work_profiles(overtime)
        rows_by_item = load_intake_rows(overtime)
        workweeks = load_daily_workweeks(overtime, rows_by_item)
        nonregular_by_employee = peers.select { |item| self.class.nonregular_pay?(item) }.group_by(&:employee_id)

        enabled.index_with do |item|
          period = item.pay_period
          Evidence.new(
            occupations: occupations.fetch(item.employee_id, []).select do |occupation|
              occupation.effective_from <= period.end_date && (occupation.effective_to.nil? || occupation.effective_to >= period.start_date)
            end,
            work_profile: profiles.fetch(item.employee_id, []).find { |profile| effective_on?(profile, period.start_date) },
            intake_rows: rows_by_item.fetch(item.id, []),
            workweek: workweeks[item.id],
            overlapping_nonregular_pay: nonregular_by_employee.fetch(item.employee_id, []).any? do |other|
              other.id != item.id && other.pay_period.start_date <= period.end_date && other.pay_period.end_date >= period.start_date
            end
          )
        end.transform_keys(&:id)
      end

      private

      def enabled_items
        return [] if @candidates.empty?

        pay_dates = @candidates.map { |item| item.pay_period.pay_date }.uniq
        first, last = pay_dates.minmax
        profiles = ClientOperatingProfile.where(company_id: @company.id)
          .where("effective_on <= ? AND (ends_on IS NULL OR ends_on >= ?)", last, first).history_order.to_a
        # With no effective profile the catalog default is off.
        enabled_dates = pay_dates.select do |date|
          profile = profiles.find { |candidate| effective_on?(candidate, date) }
          profile&.option_value(OperatingProfileCatalog::BOX12_PROPOSALS_OPTION, on: date) == true
        end.to_set
        @candidates.select { |item| enabled_dates.include?(item.pay_period.pay_date) }
      end

      def load_occupations(items)
        tipped = items.select { |item| item.reported_tips.to_d.positive? }
        return {} if tipped.empty?

        range = tipped.map { |item| item.pay_period.start_date }.min..tipped.map { |item| item.pay_period.end_date }.max
        EmployeeTippedOccupation.where(company_id: @company.id, employee_id: tipped.map(&:employee_id).uniq)
          .effective_during(range).order(:id).group_by(&:employee_id)
      end

      def load_work_profiles(items)
        return {} if items.empty?

        EmployeeWorkProfile.where(company_id: @company.id, employee_id: items.map(&:employee_id).uniq)
          .where(effective_on: ..items.map { |item| item.pay_period.start_date }.max)
          .order(effective_on: :desc).group_by(&:employee_id)
      end

      def load_intake_rows(items)
        items_by_id = items.select { |item| item.import_origin == "intake" }.index_by(&:id)
        return {} if items_by_id.empty?

        PayrollIntakeRow.joins(:payroll_intake_session).includes(:payroll_intake_session)
          .where(company_id: @company.id, applied_payroll_item_id: items_by_id.keys,
                 status: "applied", excluded: false, disposition: "included",
                 payroll_intake_sessions: { company_id: @company.id, status: "applied", superseded_at: nil })
          .where.not(payroll_intake_sessions: { applied_at: nil })
          .where.not(payroll_intake_sessions: { reviewed_at: nil })
          .order(:id).select do |row|
            item = items_by_id.fetch(row.applied_payroll_item_id)
            session = row.payroll_intake_session
            row.employee_id == item.employee_id && session.pay_period_id == item.pay_period_id && session.source_type == item.import_source
          end.group_by(&:applied_payroll_item_id)
      end

      def load_daily_workweeks(items, rows_by_item)
        daily_items = items.select do |item|
          rows = rows_by_item.fetch(item.id, [])
          rows.one? && rows.first.payroll_intake_session.evidence_snapshot.dig("intake_settings", "overtime_mode") == "daily_records"
        end
        periods = daily_items.map(&:pay_period).uniq(&:id)
        preload(periods, :company_workweek)
        missing = periods.select { |period| period.company_workweek.nil? }
        fallback = if missing.any?
          CompanyWorkweek.where(company_id: @company.id, effective_on: ..missing.map(&:start_date).max).order(effective_on: :desc).to_a
        else
          []
        end
        by_period = periods.index_with do |period|
          period.company_workweek || fallback.find { |workweek| effective_on?(workweek, period.start_date) }
        end
        daily_items.to_h { |item| [ item.id, by_period[item.pay_period] ] }
      end

      def effective_on?(record, date)
        record.effective_on <= date && (record.ends_on.nil? || record.ends_on >= date)
      end

      def preload(records, associations)
        ActiveRecord::Associations::Preloader.new(records: records, associations: associations).call
      end
    end
  end
end
