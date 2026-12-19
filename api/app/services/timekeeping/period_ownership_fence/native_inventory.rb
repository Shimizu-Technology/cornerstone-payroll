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
      # does) and hold at least one native shift on any of its effective
      # worked dates, so an overnight shift that starts in an earlier
      # committed period still counts here.
      def unclosed_native_period_ids(company_id, native_effective_on)
        sql = ActiveRecord::Base.sanitize_sql_array([ <<~SQL.squish, company_id, native_effective_on ])
          SELECT p.id FROM pay_periods p
          WHERE p.company_id = ? AND p.status <> 'committed' AND p.start_date >= ?
            AND p.correction_status IS DISTINCT FROM 'voided'
            AND EXISTS (
              SELECT 1 FROM (#{shift_days_sql(company_id)}) sd
              WHERE sd.work_date BETWEEN p.start_date AND p.end_date
            )
          ORDER BY p.id
        SQL
        PayPeriod.connection.select_values(sql).map(&:to_i)
      end

      # Completed shifts with an effective worked date on or after the date
      # that no eligible pay period covers. Native time can exist before any
      # PayPeriod row does; releasing the external writer over it would let
      # both writers own those hours. Every worked date is checked, so an
      # overnight shift whose second day no period covers is counted even
      # when its first day sits in a committed period. A covering period is
      # one unclosed_native_period_ids already counts (native-owned, so an
      # uncommitted one is counted there) or one that is committed: an
      # uncommitted period that starts before the date (a boundary-spanning
      # draft) is never coverage, since neither query would count its hours.
      def uncovered_native_shift_count(company_id, native_effective_on)
        sql = ActiveRecord::Base.sanitize_sql_array([ <<~SQL.squish, native_effective_on, company_id, native_effective_on ])
          SELECT COUNT(DISTINCT sd.shift_id) FROM (#{shift_days_sql(company_id)}) sd
          WHERE sd.status = 'completed' AND sd.work_date >= ?
            AND NOT EXISTS (
              SELECT 1 FROM pay_periods p
              WHERE p.company_id = ? AND p.correction_status IS DISTINCT FROM 'voided'
                AND (p.start_date >= ? OR p.status = 'committed')
                AND sd.work_date BETWEEN p.start_date AND p.end_date
            )
        SQL
        TimekeepingShift.connection.select_value(sql).to_i
      end

      # One row per counted shift (an undone or withdrawn one never pays) and
      # Guam work date it counts on: every date from the
      # earliest to the latest of its raw clock-in and clock-out dates and its
      # latest correction's dates (Timekeeping::PeriodLocks.shift_dates), the
      # dates NativeDayProjection can pay it on.
      def shift_days_sql(company_id)
        ActiveRecord::Base.sanitize_sql_array([ <<~SQL.squish, company_id ])
          SELECT s.id AS shift_id, s.status, d::date AS work_date
          FROM timekeeping_shifts s
          LEFT JOIN LATERAL (
            SELECT c.corrected_clock_in_work_date AS ci, c.corrected_clock_out_work_date AS co
            FROM timekeeping_shift_corrections c
            WHERE c.company_id = s.company_id AND c.shift_id = s.id
            ORDER BY c.revision_number DESC, c.id DESC LIMIT 1
          ) latest ON true
          CROSS JOIN LATERAL generate_series(
            LEAST(s.clock_in_work_date, s.clock_out_work_date, latest.ci, latest.co),
            GREATEST(s.clock_in_work_date, s.clock_out_work_date, latest.ci, latest.co),
            interval '1 day'
          ) AS d
          WHERE s.company_id = ? AND s.status NOT IN ('undone', 'withdrawn')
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
