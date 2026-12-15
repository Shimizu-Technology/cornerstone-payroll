# frozen_string_literal: true

module ExternalWorkforceHistory
  module Conversion
    module Converters
      # AIRE schedules (one worker, one date, start and end time) -> scheduled shifts.
      class Schedules < Base
        def call(record, _children)
          row = data(record)
          worker = ctx.worker!(row["user_id"])
          date = Parsing.date(row["work_date"])
          starts = Parsing.minutes_of_day(row["start_time"])
          ends = Parsing.minutes_of_day(row["end_time"])
          unless date && starts && ends && starts != ends
            raise Unmatched.new("schedule_window_invalid", "AIRE schedule #{record.source_id} needs a date and two different start and end times.", owner: "source_data")
          end

          starts_at = Parsing.local_time(date, starts)
          ends_at = Parsing.local_time(date, ends)
          ends_at += 1.day if ends <= starts
          shift = nil
          begin
            shift = TimekeepingScheduledShift.create!(
              company_id: ctx.company.id, clock_subject: worker.subject, employee: worker.employee, work_date: date,
              timezone: Parsing::ZONE_NAME, starts_at: starts_at, ends_at: ends_at, status: "scheduled",
              created_by_user_id: ctx.actor.id
            )
          rescue ActiveRecord::StatementInvalid => error
            raise schedule_conflict(error)
          end
          result(shift, { "work_date" => date.iso8601, "source_created_by_id" => row["created_by_id"], "notes" => Parsing.text(row["notes"], 500) })
        end

        private

        def schedule_conflict(error)
          case error.cause
          when PG::ExclusionViolation
            Unmatched.new("overlapping_scheduled_shift", "It overlaps a scheduled shift this worker already has.", owner: "operator")
          when PG::CheckViolation
            if error.message.include?("Approved leave conflicts")
              Unmatched.new("overlaps_approved_leave", "It falls on approved leave for this worker. Decide whether the schedule or the leave stands, then run the conversion again.", owner: "operator")
            else
              error
            end
          else
            error
          end
        end
      end
    end
  end
end
