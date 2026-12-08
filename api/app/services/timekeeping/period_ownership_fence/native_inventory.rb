# frozen_string_literal: true

module Timekeeping
  module PeriodOwnershipFence
    # Native Payroll writes that are still in flight for a company: shifts left
    # open, pay periods on or after the effective date that hold native
    # punches but are not committed (uncommitted correction runs included), and
    # completed native shifts on or after the date that no pay period has
    # picked up yet. Activation and rollback both need zero unhandled writes,
    # so neither hands a period to the other writer while native time is still
    # moving. Counts only; no worker names or pay.
    module NativeInventory
      module_function

      def snapshot(company_id:, native_effective_on:)
        open_shifts = TimekeepingShift.where(company_id: company_id).active.count
        unclosed = unclosed_native_period_ids(company_id, native_effective_on)
        uncovered = uncovered_native_shift_count(company_id, native_effective_on)
        {
          "open_shifts" => open_shifts,
          "unclosed_native_periods" => unclosed.size,
          "unclosed_native_period_ids" => unclosed.first(25),
          "uncovered_native_shifts" => uncovered,
          "unhandled" => open_shifts + unclosed.size + uncovered
        }
      end

      # Pay periods starting on or after the date that are not committed (a
      # voided run no longer holds anything; an uncommitted correction run
      # does) and contain at least one native shift.
      def unclosed_native_period_ids(company_id, native_effective_on)
        PayPeriod.where(company_id: company_id).where.not(status: "committed")
          .where("start_date >= ?", native_effective_on).where("correction_status IS DISTINCT FROM 'voided'")
          .where(<<~SQL.squish, company_id).order(:id).pluck(:id)
            EXISTS (
              SELECT 1 FROM timekeeping_shifts s
              WHERE s.company_id = ? AND s.clock_in_work_date BETWEEN pay_periods.start_date AND pay_periods.end_date
            )
          SQL
      end

      # Completed shifts clocked in or out on or after the date that no
      # non-voided pay period covers. Native time can exist before any
      # PayPeriod row does; releasing the external writer over it would let
      # both writers own those hours. Shifts under an uncommitted period are
      # counted by unclosed_native_period_ids, and ones under a committed
      # period are handled.
      def uncovered_native_shift_count(company_id, native_effective_on)
        TimekeepingShift.where(company_id: company_id, status: "completed")
          .where("clock_in_work_date >= :on OR clock_out_work_date >= :on", on: native_effective_on)
          .where(<<~SQL.squish, company_id).count
            NOT EXISTS (
              SELECT 1 FROM pay_periods p
              WHERE p.company_id = ? AND p.correction_status IS DISTINCT FROM 'voided'
                AND timekeeping_shifts.clock_in_work_date BETWEEN p.start_date AND p.end_date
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
