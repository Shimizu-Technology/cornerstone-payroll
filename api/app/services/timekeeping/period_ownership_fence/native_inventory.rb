# frozen_string_literal: true

module Timekeeping
  module PeriodOwnershipFence
    # Native Payroll writes that are still in flight for a company: shifts left
    # open and pay periods on or after the effective date that hold native
    # punches but are not committed. Activation and rollback both need zero
    # unhandled writes, so neither hands a period to the other writer while
    # native time is still moving. Counts only; no worker names or pay.
    module NativeInventory
      module_function

      def snapshot(company_id:, native_effective_on:)
        open_shifts = TimekeepingShift.where(company_id: company_id).active.count
        unclosed = unclosed_native_period_ids(company_id, native_effective_on)
        {
          "open_shifts" => open_shifts,
          "unclosed_native_periods" => unclosed.size,
          "unclosed_native_period_ids" => unclosed.first(25),
          "unhandled" => open_shifts + unclosed.size
        }
      end

      # Pay periods starting on or after the date that are not committed and
      # contain at least one native shift.
      def unclosed_native_period_ids(company_id, native_effective_on)
        PayPeriod.where(company_id: company_id).where.not(status: "committed")
          .where("start_date >= ?", native_effective_on).where(correction_status: nil)
          .where(<<~SQL.squish, company_id).order(:id).pluck(:id)
            EXISTS (
              SELECT 1 FROM timekeeping_shifts s
              WHERE s.company_id = ? AND s.clock_in_work_date BETWEEN pay_periods.start_date AND pay_periods.end_date
            )
          SQL
      end

      # Draft periods already created for dates the native writer will own.
      # They are pinned to native ownership; nothing external may claim them.
      def precreated_native_drafts(company_id, native_effective_on)
        PayPeriod.where(company_id: company_id, status: "draft", correction_status: nil)
          .where("start_date >= ?", native_effective_on).order(:start_date, :id)
          .limit(25).pluck(:id, :start_date, :end_date)
          .map { |id, start_date, end_date| { "id" => id, "start_date" => start_date.iso8601, "end_date" => end_date.iso8601 } }
      end

      # Existing periods that contain the date strictly inside them.
      def boundary_spanning_period_ids(company_id, native_effective_on)
        PayPeriod.where(company_id: company_id).where("correction_status IS DISTINCT FROM 'voided'")
          .where("start_date < ? AND end_date >= ?", native_effective_on, native_effective_on).order(:id).pluck(:id)
      end
    end
  end
end
