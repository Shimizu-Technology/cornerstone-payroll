# frozen_string_literal: true

module ExternalWorkforceHistory
  module Conversion
    module Converters
      # An AIRE leave request and its audit_logs (auditable_type LeaveRequest)
      # -> a native leave request with one event per status change, so the
      # decision history survives. Open "other" requests convert like any
      # other: their description is AIRE's reason, never invented.
      #
      # Historical conversion records what happened; it never runs the live
      # rules that clear scheduled shifts. A decided request needs a Payroll
      # login for the worker (the database refuses a request decided by the
      # person who made it), and one that conflicts with a native scheduled
      # shift stays unmatched with the conflicting shifts named.
      class LeaveRequests < Base
        STATUS_FOR = {
          "pending" => "pending", "approved" => "approved", "declined" => "declined", "denied" => "declined",
          "rejected" => "declined", "cancelled" => "cancelled", "canceled" => "cancelled"
        }.freeze
        NO_REASON = "No reason recorded in the source"
        REVIEWER_EVENTS = %w[approved declined decision_undone decision_changed].freeze
        Step = Data.define(:event_type, :from, :to, :at, :reason, :log)

        def call(record, children_by_type)
          row = data(record)
          worker = ctx.worker!(row["user_id"])
          type = row["leave_type"].to_s
          unless TimekeepingLeaveRequest::LEAVE_TYPES.include?(type)
            raise Unmatched.new("leave_type_unsupported", "AIRE leave type #{type.inspect} has no native leave type.", owner: "source_data")
          end
          status = STATUS_FOR[row["status"].to_s.downcase]
          raise Unmatched.new("leave_status_unsupported", "AIRE leave status #{row['status'].inspect} is not one this conversion understands.", owner: "source_data") unless status

          start_date = Parsing.date(row["start_date"])
          end_date = Parsing.date(row["end_date"])
          unless start_date && end_date && end_date >= start_date && (end_date - start_date) <= 30
            raise Unmatched.new("leave_dates_invalid", "AIRE leave request #{record.source_id} needs a start and end date up to 31 days apart.", owner: "source_data")
          end

          reason = Parsing.text(row["reason"])
          description = type == "other" ? Parsing.text(reason, 120) : nil
          if type == "other" && description.nil?
            raise Unmatched.new("other_description_missing", "AIRE \"Other\" leave request #{record.source_id} has no reason to use as its description.", owner: "source_data")
          end

          requester = ctx.login_user_id(worker.employee.id) || ctx.actor.id
          decider = decider_user(row, requester)
          if status.in?(%w[approved declined]) && decider == requester
            raise Unmatched.new("worker_login_required_for_decision",
              "#{worker.employee.full_name} has no Payroll sign-in, and a decided leave request must be decided by someone other than who made it. Link the worker's employee-app sign-in, then run the conversion again.",
              owner: "worker_mapping")
          end

          logs = (children_by_type["audit_log"] || []).sort_by { |log| [ Parsing.instant(data(log)["occurred_at"])&.to_f || 0, log.id ] }
          steps, history = history_steps(row, logs, status)
          if steps.any? { |step| step.event_type.in?(REVIEWER_EVENTS) } && decider == requester
            # The database refuses a reviewer event authored by the requester, so without a
            # distinct reviewer the native history is what the row proves; the audit entries
            # stay on their own items with every original action and time.
            steps = [ steps.first ]
            steps << Step.new(event_type: "cancelled", from: "pending", to: "cancelled", at: final_time(row, "cancelled"), reason: nil, log: nil) if status == "cancelled"
            history = "synthesized_no_distinct_reviewer"
          end
          review_note = Parsing.text(row["review_note"], 500)
          if status != "approved" && steps.any? { |step| step.to == "approved" } && scheduled_shift_overlap?(worker, row, start_date, end_date)
            # The history passes through an approval that was later undone. Replaying it would trip the
            # database's guard against approved leave over a scheduled shift, and that guard is about
            # approvals that stand, so the request keeps the history its row proves.
            steps = synthesized_steps(row, status)
            history = "synthesized_scheduled_shift_overlap"
          end
          decided_at = Parsing.instant(row["reviewed_at"])
          cancelled_at = Parsing.instant(row["cancelled_at"])
          if status.in?(%w[approved declined]) && decided_at.nil?
            raise Unmatched.new("decision_time_missing", "AIRE leave request #{record.source_id} is #{status} but has no reviewed_at.", owner: "source_data")
          end
          if status == "cancelled"
            cancelled_at ||= Parsing.instant(row["updated_at"])
            raise Unmatched.new("cancel_time_missing", "AIRE leave request #{record.source_id} is cancelled but has no cancelled_at.", owner: "source_data") unless cancelled_at
          end

          created_at = Parsing.instant(row["created_at"]) || ctx.now
          attributes = {
            company_id: ctx.company.id, clock_subject: worker.subject, employee: worker.employee, requested_by_user_id: requester,
            leave_type: type, other_description: description, note: Parsing.text(reason, 500), start_date: start_date, end_date: end_date,
            partial_day: false, timezone: Parsing::ZONE_NAME, starts_at: Parsing.local_time(start_date, 0),
            ends_at: Parsing.local_time(end_date + 1.day, 0), status: "pending", version: 0, created_at: created_at, updated_at: created_at
          }
          final = { status: status, review_note: review_note, decided_at: decided_at, cancelled_at: cancelled_at,
                    updated_at: Parsing.instant(row["updated_at"]) || created_at }
          request, events = create_with_history!(worker, attributes, steps, final, requester, decider)
          children = logs.map { |log| log_child(log, steps, events, request) }
          result(request, {
            "leave_type" => type, "source_status" => row["status"], "status" => status, "other_description" => description,
            "source_reviewed_by_id" => row["reviewed_by_id"], "source_cancelled_by_id" => row["cancelled_by_id"],
            "source_lock_version" => row["lock_version"], "event_count" => events.size, "history_source" => history,
            "requested_by_user_id" => requester, "decided_by_user_id" => status.in?(%w[approved declined]) ? decider : nil
          }, children)
        end

        private

        # The Payroll login of the AIRE reviewer when they are mapped and have
        # one; otherwise the operator running the conversion.
        def decider_user(row, requester)
          reviewer = row["reviewed_by_id"]
          mapped = reviewer && ctx.mapping(reviewer)
          login = mapped&.disposition == "matched" ? ctx.login_user_id(mapped.employee_id) : nil
          login || ctx.actor.id
        end

        # [steps, "audit_logs" | "synthesized"]: one step per status change.
        # The audit trail is used only when it forms a valid chain that ends at
        # the request's current status; otherwise the history is the two facts
        # the row itself proves (submitted, then its final status).
        def history_steps(row, logs, final)
          submitted = Step.new(event_type: "submitted", from: nil, to: "pending", at: Parsing.instant(row["created_at"]) || ctx.now, reason: nil, log: nil)
          chain = [ submitted ]
          state = "pending"
          valid = true
          logs.each do |log|
            target = target_status(log)
            next if target.nil? || target == state

            event_type = transition(state, target)
            unless event_type
              valid = false
              break
            end
            chain << Step.new(event_type: event_type, from: state, to: target, at: Parsing.instant(data(log)["occurred_at"]) || ctx.now,
              reason: Parsing.text(log_note(log), 500), log: log)
            state = target
          end
          valid &&= state == final || (state == "pending" && final != "pending")
          if valid && state != final
            chain << Step.new(event_type: transition("pending", final), from: "pending", to: final, at: final_time(row, final), reason: nil, log: nil)
            return [ chain, history_source(chain) ] if chain.last.event_type
          elsif valid
            return [ chain, history_source(chain) ]
          end

          [ synthesized_steps(row, final, submitted), "synthesized" ]
        end

        # The audit trail is the history only when at least one of its entries is a step in it.
        def history_source(chain)
          chain.any?(&:log) ? "audit_logs" : "synthesized"
        end

        def synthesized_steps(row, final, submitted = nil)
          submitted ||= Step.new(event_type: "submitted", from: nil, to: "pending", at: Parsing.instant(row["created_at"]) || ctx.now, reason: nil, log: nil)
          steps = [ submitted ]
          steps << Step.new(event_type: transition("pending", final), from: "pending", to: final, at: final_time(row, final), reason: nil, log: nil) unless final == "pending"
          steps
        end

        def scheduled_shift_overlap?(worker, _row, start_date, end_date)
          TimekeepingScheduledShift.where(company_id: ctx.company.id, clock_subject_id: worker.subject.id, status: "scheduled")
            .where("starts_at < ? AND ends_at > ?", Parsing.local_time(end_date + 1.day, 0), Parsing.local_time(start_date, 0)).exists?
        end

        def final_time(row, final)
          time = final == "cancelled" ? row["cancelled_at"] : row["reviewed_at"]
          Parsing.instant(time) || Parsing.instant(row["updated_at"]) || ctx.now
        end

        def target_status(log)
          row = data(log)
          changes = row["changes_made"]
          if changes.is_a?(Hash) && changes["status"].is_a?(Array)
            return STATUS_FOR[changes["status"].last.to_s.downcase]
          end

          action = row["action"].to_s.downcase
          if action.match?(/undo|revers|reopen|restor|withdraw_decision/) then "pending"
          elsif action.match?(/approv/) then "approved"
          elsif action.match?(/declin|deni|reject/) then "declined"
          elsif action.match?(/cancel/) then "cancelled"
          end
        end

        def log_note(log)
          row = data(log)
          # A changed value is [old, new]; the note that stands after the change is the new one.
          [ row.dig("changes_made", "review_note"), row.dig("metadata", "review_note"), row.dig("metadata", "reason") ]
            .compact.map { |value| value.is_a?(Array) ? value.last : value }.find(&:present?)
        end

        def transition(from, to)
          return if from == to

          case [ from, to ]
          in [ "pending", "approved" ] then "approved"
          in [ "pending", "declined" ] then "declined"
          in [ "pending", "cancelled" ] then "cancelled"
          in [ "cancelled", "pending" ] then "cancellation_undone"
          in [ "approved" | "declined", "pending" ] then "decision_undone"
          in [ "approved", "declined" ] | [ "declined", "approved" ] then "decision_changed"
          else nil
          end
        end

        # Replays the history the way the live service writes it: the request
        # starts pending at version 0 with its first event, and every later
        # status change advances the version and appends its event.
        def create_with_history!(worker, attributes, steps, final, requester, decider)
          ActiveRecord::Base.transaction(requires_new: true) do
            request = TimekeepingLeaveRequest.create!(attributes)
            events = [ create_event!(request, steps.first, 0, requester, decider, final) ]
            steps.drop(1).each_with_index do |step, index|
              last = index == steps.size - 2
              request.update_columns(transition_attributes(step, request, last, final, requester, decider))
              events << create_event!(request.reload, step, index + 1, requester, decider, final)
            end
            [ request, events ]
          end
        rescue ActiveRecord::StatementInvalid => error
          # The savepoint above has rolled back, so the conflicting rows can be read now.
          raise refusal_for(error, worker, attributes)
        end

        def transition_attributes(step, request, last, final, requester, decider)
          attrs = { status: step.to, version: request.version + 1, updated_at: last ? final[:updated_at] : step.at }
          case step.to
          when "pending" then attrs.merge!(decided_at: nil, decided_by_user_id: nil, decision_reason: nil, cancelled_at: nil, cancelled_by_user_id: nil)
          when "approved", "declined"
            reason = step.reason || (last ? final[:review_note] : nil)
            reason ||= NO_REASON if step.to == "declined"
            attrs.merge!(decided_at: last ? final[:decided_at] : step.at, decided_by_user_id: decider, decision_reason: reason&.first(500),
              cancelled_at: nil, cancelled_by_user_id: nil)
          when "cancelled"
            attrs.merge!(cancelled_at: last ? final[:cancelled_at] : step.at, cancelled_by_user_id: requester, decided_at: nil, decided_by_user_id: nil,
              decision_reason: nil)
          end
          attrs
        end

        def refusal_for(error, worker, attributes)
          case error.cause
          when PG::ExclusionViolation
            clash = TimekeepingLeaveRequest.where(company_id: ctx.company.id, clock_subject_id: worker.subject.id, status: %w[pending approved])
              .overlapping(attributes[:starts_at], attributes[:ends_at]).order(:id).pluck(:id)
            Unmatched.new("overlapping_leave_request", "#{worker.employee.full_name} already has pending or approved time off during those days.",
              owner: "operator", details: { conflicting_leave_request_ids: clash })
          when PG::CheckViolation
            return error unless error.message.include?("Approved leave conflicts")

            shifts = TimekeepingScheduledShift.where(company_id: ctx.company.id, clock_subject_id: worker.subject.id, status: "scheduled")
              .where("starts_at < ? AND ends_at > ?", attributes[:ends_at], attributes[:starts_at]).order(:id).pluck(:id)
            Unmatched.new("leave_conflicts_with_scheduled_shift",
              "Approved leave overlaps a scheduled shift this worker already has. Clear the shift or change the leave decision, then run the conversion again.",
              owner: "operator", details: { conflicting_scheduled_shift_ids: shifts })
          else
            error
          end
        end

        def create_event!(request, step, version, requester, decider, final)
          worker_event = step.event_type.in?(%w[submitted cancelled cancellation_undone])
          reason = step.reason
          reason ||= final[:review_note] if step.to == request.status && step.event_type.in?(%w[approved declined decision_changed])
          reason ||= NO_REASON if step.event_type.in?(%w[declined decision_changed])
          TimekeepingLeaveRequestEvent.create!(
            company_id: ctx.company.id, leave_request: request, version: version, event_type: step.event_type, from_status: step.from,
            to_status: step.to, actor_user_id: worker_event ? requester : decider, actor_role: worker_event ? "worker" : "reviewer",
            reason: reason&.first(500), cleared_scheduled_shift_ids: [], created_at: step.at
          )
        end

        def log_child(log, steps, events, request)
          index = steps.index { |step| step.log&.id == log.id }
          row = data(log)
          facts = {
            "action" => row["action"], "occurred_at" => row["occurred_at"], "source_actor_id" => row["user_id"], "actor_role" => row["actor_role"],
            "outcome" => row["outcome"], "event_version" => index, "event_type" => index && steps[index].event_type,
            "event_id" => index && events[index].id,
            # Kept so the reviewer's reason and the status change survive even when no distinct reviewer could author the event.
            "reason" => Parsing.text(log_note(log), 500), "target_status" => target_status(log)
          }
          child_ok(log, request, facts)
        end
      end
    end
  end
end
