# frozen_string_literal: true

module ExternalWorkforceHistory
  module Conversion
    module Converters
      # An AIRE time entry with its breaks, payroll revisions and review batch
      # items -> one native completed shift (manual-recovery punches authored by
      # the operator, with the source identity and checksum on every row), its
      # breaks, auditable corrections for each later revision, and review
      # decisions that keep the prior time and overtime approvals.
      #
      # AIRE's approvers do not map to Payroll users, so every native decision
      # is authored by the operator and names the original actor, time and note
      # in its metadata. Nothing here approves, denies or pays anything new.
      class TimeEntries < Base
        APPROVAL_FOR = {
          "approved" => "approved", "denied" => "denied", "rejected" => "denied", "declined" => "denied",
          "needs_correction" => "needs_correction", "pending" => nil, "" => nil
        }.freeze
        OVERTIME_FOR = {
          "none" => "not_applicable", "not_applicable" => "not_applicable", "" => "not_applicable", "pending" => "pending",
          "approved" => "approved", "denied" => "denied_unauthorized", "rejected" => "denied_unauthorized",
          "denied_unauthorized" => "denied_unauthorized"
        }.freeze
        State = Data.define(:clock_in, :clock_out, :break_seconds, :source_version, :recorded_at, :record) do
          def interval_seconds = (clock_out - clock_in).round
          def worked_seconds = interval_seconds - break_seconds
          def signature = [ clock_in.to_f, clock_out.to_f, break_seconds ]
        end

        # A review batch item can wait on its review batch; it is re-attempted on
        # its own once the batch has converted.
        def self.retryable_child_types = %w[review_batch_item]

        def call(record, children_by_type)
          row = data(record)
          approval = status_for(APPROVAL_FOR, row["approval_status"], "approval_status_unsupported", "approval status")
          assert_not_denied!(record, row) if approval == "denied"
          worker = ctx.worker!(row["user_id"])
          interval = self.class.interval_for(row, record)
          category = category_for(row)
          assert_unlocked!(interval)
          overtime = status_for(OVERTIME_FOR, row["overtime_status"], "overtime_status_unsupported", "overtime status")
          assert_overtime_has_approval!(record, approval, overtime)

          breaks = children_by_type["time_entry_break"] || []
          revisions = (children_by_type["time_entry_revision"] || []).sort_by { |rev| [ data(rev)["source_version"].to_i, rev.id ] }
          batch_items = (children_by_type["review_batch_item"] || []).sort_by { |item| item.source_id.to_i }
          timeline, revision_states, placement = build_timeline(row, record, interval, breaks, revisions)

          needs_group = approval || batch_items.any? || timeline.size > 1
          group = needs_group ? ctx.review_group_for(worker, row["user_id"]) : nil
          if needs_group && group.nil?
            raise Unmatched.new("no_review_group",
              "#{worker.employee.full_name} has no review group in Payroll, and this entry has approvals or corrections that need one. Set the worker's approval group in the conversion or Roles & access, then run it again.",
              owner: "worker_mapping")
          end

          break_children = []
          shift, work_choice = create_shift!(record, worker, timeline.first, row, category)
          break_children = create_breaks!(shift, worker, breaks, placement)
          corrections = create_corrections!(shift, worker, group, record, timeline)
          revision_children = revision_outcomes(revisions, revision_states, timeline, corrections, shift)
          decisions, decision_children = create_decisions!(record, shift, worker, group, corrections, batch_items, row, approval, overtime)

          effective = corrections.last ? corrections.last.corrected_worked_seconds : shift.worked_seconds
          source_seconds = Parsing.decimal(row["hours"])&.then { |hours| Parsing.seconds(hours) }
          meal_rule_paid = break_children.sum { |child| child.facts["meal_rule_paid_seconds"].to_i }
          facts = {
            "worker_id" => row["user_id"], "work_date" => row["work_date"], "category_id" => category&.id,
            "site_id" => work_choice&.site_id, "source_category_id" => row["time_category_id"], "source_schedule_id" => row["schedule_id"],
            "source_hours" => row["hours"], "source_hours_seconds" => source_seconds, "effective_worked_seconds" => effective,
            "source_hours_missing" => source_seconds.nil?,
            # Hours AIRE did not record count as zero, so the difference is the whole worked time and is listed.
            "hours_difference_seconds" => source_seconds ? effective - source_seconds : effective,
            "meal_rule_paid_break_seconds" => meal_rule_paid,
            "entry_method" => row["entry_method"], "clock_source" => row["clock_source"], "attendance_status" => row["attendance_status"],
            "admin_override" => row["admin_override"], "source_status" => row["status"], "approval_status" => row["approval_status"],
            "overtime_status" => row["overtime_status"], "approval" => approval || "pending",
            # An unreviewed entry has no decision to carry an overtime status; the source status stays in "overtime_status".
            "overtime_authorization" => approval ? overtime : "not_applicable",
            "corrections" => corrections.size, "decisions" => decisions.size, "break_seconds" => timeline.last.break_seconds,
            "source_lock_version" => row["lock_version"]
          }
          # The shift's own evidence as converted, so a later edit makes it
          # count as time again (W-F design 2.5). The batch already holds the
          # worker's subject FOR UPDATE (Runner#run_batch).
          facts.merge!(PayrollSourceFreshness::ConvertedHistory.facts_for(ctx.company.id, shift.id))
          result(shift, facts, break_children + revision_children + decision_children)
        end

        # Review batch items that waited on their batch: written as decisions after
        # the ones the entry already has, then the entry's own approval is re-asserted.
        def retry_children(record, parent_item, todo, _children_by_type)
          shift = parent_item.target
          raise Unmatched.new("native_target_missing", "The converted shift for AIRE time entry #{record.source_id} no longer exists.", owner: "engineering") unless shift

          row = data(record)
          worker = ctx.worker!(row["user_id"])
          approval = status_for(APPROVAL_FOR, row["approval_status"], "approval_status_unsupported", "approval status")
          overtime = status_for(OVERTIME_FOR, row["overtime_status"], "overtime_status_unsupported", "overtime status")
          group = ctx.review_group_for(worker, row["user_id"])
          raise Unmatched.new("no_review_group", "#{worker.employee.full_name} has no review group in Payroll.", owner: "worker_mapping") unless group

          # One lock on the worker's subject (already held by the batch) covers
          # reading the shift, checking its saved fingerprint, writing the
          # decisions and saving the new fingerprint, so a manager's edit can
          # never land in between and be saved as "unedited".
          TimekeepingClockSubject.where(company_id: ctx.company.id, id: worker.subject.id).lock("FOR UPDATE").load
          shift.reload
          unedited = PayrollSourceFreshness::ConvertedHistory.unedited_facts?(ctx.company.id, shift.id, parent_item.facts)
          decisions = TimekeepingShiftReviewDecision.where(company_id: ctx.company.id, shift_id: shift.id).order(:decision_number).to_a
          latest_correction = TimekeepingShiftCorrection.where(company_id: ctx.company.id, shift_id: shift.id).order(:revision_number).last
          write = decision_writer(record, shift, worker, group, latest_correction, decisions)
          outcomes = todo.select { |child| child.record_type == "review_batch_item" }.sort_by { |item| item.source_id.to_i }
            .map { |item| batch_item_decision(item, write) }
          settle_current_approval!(record, row, approval, overtime, decisions, write)
          # Only the two fingerprint facts change. An edited shift keeps its
          # old fingerprint and stays "edited".
          if unedited
            parent_item.update!(facts: parent_item.facts.merge(PayrollSourceFreshness::ConvertedHistory.facts_for(ctx.company.id, shift.id)))
          end
          outcomes.compact
        end

        private

        # The runner uses these same Guam intervals for the read-only
        # sealed-payroll check before any batch can write.
        def self.interval_for(row, record)
          clock_in = Parsing.instant(row["clock_in_at"])
          clock_out = Parsing.instant(row["clock_out_at"])
          # AIRE stores time_entries.start_time/end_time as UTC clock times (08:00 Guam is "22:00:00").
          start_time = Parsing.guam_seconds_of_utc_clock(row["start_time"])
          end_time = Parsing.guam_seconds_of_utc_clock(row["end_time"])
          date = Parsing.date(row["work_date"])
          if clock_in && clock_out
            # use the recorded instants
          elsif clock_in && !clock_out && end_time.nil?
            raise Unmatched.new("open_time_entry", "AIRE time entry #{record.source_id} is still open (clocked in, never clocked out). Close it in AIRE and export a new snapshot.", owner: "source_data")
          elsif date && start_time && end_time
            if start_time == end_time
              raise Unmatched.new("invalid_interval", "AIRE time entry #{record.source_id} starts and ends at the same time of day, so its length is unknown (it could be nothing or a full day).", owner: "source_data")
            end

            clock_in, clock_out = Parsing.guam_interval(date, start_time, end_time)
          else
            raise Unmatched.new("no_worked_interval", "AIRE time entry #{record.source_id} records #{row['hours'].inspect} hours but no clock-in and clock-out (or start and end) times, so no exact worked interval can be built.", owner: "source_data")
          end
          unless clock_out > clock_in
            raise Unmatched.new("invalid_interval", "AIRE time entry #{record.source_id} ends before it starts.", owner: "source_data")
          end

          [ clock_in, clock_out ]
        end

        def self.revision_snapshot(data, work_date:)
          snapshot = data["snapshot"]
          return if Parsing.bool(data["deleted"]) || !snapshot.is_a?(Hash)

          snapshot.merge("work_date" => snapshot["work_date"] || work_date)
        end

        # AIRE never pays a denied entry (its batch builder excludes it as denied_approval), and a
        # native shift, even one with a denied decision, would still hold its time against the
        # worker's other shifts: a corrected re-submission of the same hours could not convert.
        # So a denied entry stays as evidence only and is not converted.
        def assert_not_denied!(record, row)
          raise Unmatched.new("denied_in_aire", "AIRE time entry #{record.source_id} was denied (#{row['approval_status']}), so AIRE never paid it. It is kept as evidence and not converted into a shift.",
            owner: "source_data", details: { approval_status: row["approval_status"] })
        end

        def category_for(row)
          return if row["time_category_id"].blank?

          item = ctx.converted("time_category", row["time_category_id"])
          raise Unmatched.new("category_unmatched", "AIRE category #{row['time_category_id']} did not convert. Resolve the category, then run the conversion again.") unless item&.target

          item.target
        end

        def assert_unlocked!(interval)
          Timekeeping::PeriodLocks.assert_unlocked!(company_id: ctx.company.id, from: PayrollBusinessClock.date_for(interval.first),
            to: PayrollBusinessClock.date_for(interval.last), error_class: Timekeeping::ShiftReview::ConflictError)
        rescue Timekeeping::ShiftReview::ConflictError
          raise Unmatched.new("period_locked", "The pay period for this time is locked. Unlock it (or correct the time another way), then run the conversion again.")
        end

        def status_for(table, value, code, label)
          key = value.to_s.downcase
          raise Unmatched.new(code, "AIRE #{label} #{value.inspect} is not one this conversion understands.", owner: "source_data") unless table.key?(key)

          table[key]
        end

        # The states the shift passes through, oldest first: AIRE's payroll
        # revisions, then the entry as it stands now. The first becomes the
        # shift; each later, different one becomes a correction.
        def build_timeline(row, record, interval, breaks, revisions)
          states = {}
          revisions.each do |revision|
            snapshot = self.class.revision_snapshot(data(revision), work_date: row["work_date"])
            next unless snapshot

            window = begin
              self.class.interval_for(snapshot, record)
            rescue Unmatched
              next
            end
            states[revision.id] = State.new(clock_in: window.first, clock_out: window.last, break_seconds: snapshot["break_minutes"].to_i * 60,
              source_version: data(revision)["source_version"], recorded_at: Parsing.instant(data(revision)["recorded_at"]) || ctx.now, record: revision)
          end
          # The shift is created with its earliest recorded times and breaks may only sit inside
          # both those times and the entry's current times.
          first_state = states.values.first
          initial = first_state ? [ first_state.clock_in, first_state.clock_out ] : interval
          placement = place_breaks(breaks, [ [ initial.first, interval.first ].max, [ initial.last, interval.last ].min ])
          current = State.new(clock_in: interval.first, clock_out: interval.last, break_seconds: break_seconds_for(row, breaks, placement),
            source_version: nil, recorded_at: Parsing.instant(row["updated_at"]) || ctx.now, record: nil)
          timeline = []
          (states.values + [ current ]).each { |state| timeline << state unless timeline.last&.signature == state.signature }
          if timeline.any? { |state| state.worked_seconds.negative? }
            raise Unmatched.new("breaks_exceed_shift", "The recorded breaks are longer than the shift.", owner: "source_data")
          end

          [ timeline, states, placement ]
        end

        # Where each AIRE break can go: :ok, :no_times (no start and end, so it only counts as
        # deducted time), :outside (not inside the shift's bounds) or :overlap (another break
        # already holds that time). A break the shift cannot hold is never counted in its break time.
        def place_breaks(breaks, bounds, placed = [])
          breaks.to_h do |child|
            row = data(child)
            started = Parsing.instant(row["start_time"])
            ended = Parsing.instant(row["end_time"])
            status = if !(started && ended && ended >= started) then :no_times
            elsif started < bounds.first || ended > bounds.last then :outside
            elsif placed.any? { |range| started < range.last && ended > range.first } then :overlap
            else
              placed << [ started, ended ]
              :ok
            end
            [ child.id, status ]
          end
        end

        def break_seconds_for(row, breaks, placement)
          return row["break_minutes"].to_i * 60 if breaks.empty?

          breaks.sum { |child| placement[child.id].in?(%i[ok no_times]) ? break_duration(data(child)) : 0 }
        end

        def break_duration(break_row)
          started = Parsing.instant(break_row["start_time"])
          ended = Parsing.instant(break_row["end_time"])
          return (ended - started).round if started && ended && ended >= started

          break_row["duration_minutes"].to_i * 60
        end

        def create_shift!(record, worker, state, row, category)
          create_shift_rows!(record, worker, state, row, category)
        rescue ActiveRecord::StatementInvalid => error
          raise error unless error.cause.is_a?(PG::ExclusionViolation)

          raise Unmatched.new("overlapping_shift", "#{worker.employee.full_name} already has a shift that overlaps this time entry. Resolve the overlap, then run the conversion again.", owner: "operator")
        end

        def create_shift_rows!(record, worker, state, row, category)
          dates = [ PayrollBusinessClock.date_for(state.clock_in), PayrollBusinessClock.date_for(state.clock_out) ]
          workweek = Parsing.workweek_start(ctx.company.id, dates.first)
          shift = TimekeepingShift.create!(
            company_id: ctx.company.id, clock_subject: worker.subject, module_switch: ctx.activation, status: "completed",
            timezone: Parsing::ZONE_NAME, clocked_in_at: state.clock_in, clocked_out_at: state.clock_out, clock_in_work_date: dates.first,
            clock_out_work_date: dates.last, workweek_started_on: workweek, worked_seconds: state.worked_seconds, entry_source: "manual_recovery",
            paid_break_seconds: 0, unpaid_break_seconds: state.break_seconds
          )
          clock_in_punch = nil
          [ [ "clock_in", state.clock_in, dates.first ], [ "clock_out", state.clock_out, dates.last ] ].each do |type, at, date|
            punch_workweek = Parsing.workweek_start(ctx.company.id, date)
            extra = type == "clock_out" ? { "original_employee_change" => row["original_employee_change"], "rejected_employee_change" => row["rejected_employee_change"],
                                            "employee_corrected_clock_out" => row["employee_corrected_clock_out"] }.compact : {}
            punch = TimekeepingPunch.create!(
              company_id: ctx.company.id, clock_subject: worker.subject, employee: worker.employee, shift: shift, module_switch: ctx.activation,
              actor_user_id: ctx.actor.id, punch_type: type, capture_channel: "manual_recovery", occurred_at: at, work_date: date,
              workweek_started_on: punch_workweek, timezone: Parsing::ZONE_NAME, client_action_key: native_key("te", record, type == "clock_in" ? "in" : "out"),
              metadata: { "external_origin" => origin(record, "entry_method" => row["entry_method"], "clock_source" => row["clock_source"]) }.merge(extra)
            )
            clock_in_punch = punch if type == "clock_in"
          end
          work_choice = create_work_choice!(shift, clock_in_punch, worker, category)
          [ shift, work_choice ]
        end

        # Records the native manual_recovery work choice (site + work category)
        # when the worker's active assignment carries both, so multi-rate
        # NativePayApply (#1328/#1338) can price converted shifts by category.
        def create_work_choice!(shift, clock_in_punch, worker, category)
          return unless category && clock_in_punch

          assignment = TimekeepingWorkerAssignment.active.find_by(company_id: ctx.company.id, clock_subject_id: worker.subject.id)
          return unless assignment
          return unless assignment.assignment_categories.exists?(company_id: ctx.company.id, work_category_id: category.id)

          assignment_site = assignment.assignment_sites.where(company_id: ctx.company.id)
            .order(Arel.sql("CASE WHEN is_primary THEN 0 ELSE 1 END, id ASC")).first
          site = assignment_site&.site
          return unless site

          TimekeepingWorkChoiceRecord.create!(
            company_id: ctx.company.id, clock_subject: worker.subject, employee: worker.employee, shift: shift, punch: clock_in_punch,
            punch_type: clock_in_punch.punch_type, capture_channel: clock_in_punch.capture_channel,
            client_action_key: clock_in_punch.client_action_key, worker_assignment: assignment, assignment_version: assignment.version,
            module_switch: ctx.activation, site: site, work_category: category, schedule: assignment.schedule,
            review_group: assignment.review_group, actor_user_id: clock_in_punch.actor_user_id,
            site_name_snapshot: site.name, work_category_name_snapshot: category.name,
            schedule_name_snapshot: assignment.schedule&.name, review_group_name_snapshot: assignment.review_group&.name,
            recorded_at: clock_in_punch.occurred_at, work_date: clock_in_punch.work_date, timezone: clock_in_punch.timezone
          )
        end

        def create_breaks!(shift, worker, breaks, placement)
          breaks.map do |child|
            row = data(child)
            case placement.fetch(child.id)
            when :no_times
              child_unmatched(child, "break_times_missing", "AIRE break #{child.source_id} has no start and end time, so it cannot be placed in the shift. Its #{row['duration_minutes'].to_i} minutes are still counted in the shift's unpaid break time.", owner: "source_data")
            when :outside
              child_unmatched(child, "break_outside_shift", "AIRE break #{child.source_id} falls outside the hours its shift was first recorded and is now recorded for, so it was not placed or counted in the shift's break time.", owner: "source_data")
            when :overlap
              child_unmatched(child, "overlapping_break", "AIRE break #{child.source_id} overlaps another break on the same shift, so it was not placed or counted in the shift's break time.", owner: "source_data")
            else
              place_break!(shift, worker, child, row)
            end
          end
        end

        def place_break!(shift, worker, child, row)
          started = Parsing.instant(row["start_time"])
          ended = Parsing.instant(row["end_time"])
          dates = [ PayrollBusinessClock.date_for(started), PayrollBusinessClock.date_for(ended) ]
          # AIRE deducted this time, so it is recorded as a fully relieved meal, unpaid at any length.
          minimum_unpaid_meal_seconds = TimekeepingBreak::UNPAID_MEAL_MINIMUM_SECONDS
          compensation = TimekeepingBreak.evaluate_compensation(
            break_type: "unpaid_meal", started_at: started, ended_at: ended, fully_relieved: true,
            minimum_unpaid_meal_seconds: minimum_unpaid_meal_seconds
          )
          native = TimekeepingBreak.create!(
            company_id: ctx.company.id, clock_subject: worker.subject, employee: worker.employee, shift: shift, module_switch: ctx.activation,
            actor_user_id: ctx.actor.id, break_type: "unpaid_meal", capture_channel: "manual_recovery", end_capture_channel: "manual_recovery",
            status: "completed", started_at: started, ended_at: ended, start_work_date: dates.first, end_work_date: dates.last,
            workweek_started_on: Parsing.workweek_start(ctx.company.id, dates.first), timezone: Parsing::ZONE_NAME,
            minimum_unpaid_meal_seconds: minimum_unpaid_meal_seconds,
            duration_seconds: compensation[:duration_seconds], fully_relieved: compensation[:fully_relieved],
            paid: compensation[:paid], qualifying_unpaid_meal: compensation[:qualifying_unpaid_meal],
            start_action_key: native_key("brk", child, "start"), end_action_key: native_key("brk", child, "end"),
            metadata: { "external_origin" => origin(child) }
          )
          # A break converted before Dec 26, 2026 under 30 minutes stayed paid; meal_rule_paid_seconds reports it.
          child_ok(child, native, { "duration_minutes" => row["duration_minutes"], "time_entry_id" => row["time_entry_id"],
                                    "paid" => native.paid, "qualifying_unpaid_meal" => native.qualifying_unpaid_meal,
                                    "duration_seconds" => native.duration_seconds, "meal_rule_paid_seconds" => native.paid ? native.duration_seconds : 0 })
        end

        def create_corrections!(shift, worker, group, record, timeline)
          previous = nil
          timeline.drop(1).each_with_index.map do |state, index|
            dates = [ PayrollBusinessClock.date_for(state.clock_in), PayrollBusinessClock.date_for(state.clock_out) ]
            correction = TimekeepingShiftCorrection.create!(
              company_id: ctx.company.id, clock_subject: worker.subject, employee: worker.employee, shift: shift, module_switch: ctx.activation,
              review_group: group, actor_user_id: ctx.actor.id, revision_number: index + 1, supersedes_correction_id: previous&.id,
              corrected_clocked_in_at: state.clock_in, corrected_clocked_out_at: state.clock_out, corrected_clock_in_work_date: dates.first,
              corrected_clock_out_work_date: dates.last, corrected_workweek_started_on: Parsing.workweek_start(ctx.company.id, dates.first),
              timezone: Parsing::ZONE_NAME, corrected_paid_break_seconds: 0, corrected_unpaid_break_seconds: state.break_seconds,
              corrected_worked_seconds: state.worked_seconds,
              reason: "Converted from AIRE #{state.record ? "payroll revision #{state.source_version}" : 'the current time entry'}",
              action_key: native_key("cor", record, index + 1), request_fingerprint: Digest::SHA256.hexdigest("#{(state.record || record).payload_sha256}:correction"),
              recorded_at: state.recorded_at, metadata: { "external_origin" => origin(state.record || record, "source_version" => state.source_version) }
            )
            previous = correction
          end
        end

        def revision_outcomes(revisions, states, timeline, corrections, shift)
          revisions.map do |revision|
            state = states[revision.id]
            position = state && timeline.index { |entry| entry.record&.id == revision.id }
            facts = { "source_version" => data(revision)["source_version"], "deleted" => Parsing.bool(data(revision)["deleted"]) }
            if position && position.positive?
              child_ok(revision, corrections[position - 1], facts.merge("revision_number" => position))
            else
              child_ok(revision, shift, facts.merge("role" => position == 0 ? "baseline" : "no_material_change"))
            end
          end
        end

        # Prior approvals first (review batch items, oldest first), then the
        # approval the entry carries now when it is not already the latest.
        def create_decisions!(record, shift, worker, group, corrections, batch_items, row, approval, overtime)
          decisions = []
          write = decision_writer(record, shift, worker, group, corrections.last, decisions)
          children = batch_items.map { |item| batch_item_decision(item, write) }
          settle_current_approval!(record, row, approval, overtime, decisions, write)
          [ decisions, children.compact ]
        end

        def decision_writer(record, shift, worker, group, latest_correction, decisions)
          lambda do |source, review_status:, overtime_status:, decided_at:, reason:, batch: nil, source_kind: "manual", metadata: {}|
            number = decisions.size + 1
            decisions << TimekeepingShiftReviewDecision.create!(
              company_id: ctx.company.id, clock_subject: worker.subject, employee: worker.employee, shift: shift, module_switch: ctx.activation,
              review_group: group, actor_user_id: ctx.actor.id, decision_number: number, supersedes_decision_id: decisions.last&.id,
              shift_correction_id: latest_correction&.id, target_source_revision: latest_correction&.revision_number || 0,
              review_status: review_status, overtime_authorization_status: overtime_status,
              compensable_worked_seconds: latest_correction ? latest_correction.corrected_worked_seconds : shift.worked_seconds,
              reason: reason.to_s.first(1000), action_key: native_key("dec", record, number),
              request_fingerprint: Digest::SHA256.hexdigest("#{source.payload_sha256}:#{source_kind}:#{number}"), decided_at: decided_at,
              metadata: { "external_origin" => origin(source) }.merge(metadata), decision_source: source_kind, review_batch_id: batch&.id
            )
            decisions.last
          end
        end

        # After the batch decisions the entry must stand at the approval it has now.
        def settle_current_approval!(record, row, approval, overtime, decisions, write)
          desired = [ approval, overtime ]
          last = decisions.last
          current = [ last && last.review_status != "pending" ? last.review_status : nil, last&.overtime_authorization_status || "not_applicable" ]
          if approval.nil? && current.first
            raise Unmatched.new("approval_state_inconsistent", "AIRE shows the entry as pending but its review batch history ends approved. Review it by hand.", owner: "source_data")
          end
          return unless approval && desired != current

          write.call(record, review_status: approval, overtime_status: overtime, decided_at: Parsing.instant(row["approved_at"]) || ctx.now,
            reason: Parsing.text(row["approval_note"]) || "Converted from the AIRE approval on this time entry", metadata: current_metadata(row))
        end

        # AIRE's overtime decision lives on the review decision. A pending entry has none to
        # hang it on, so a decided overtime status (approved or denied) without an approval
        # would be silently dropped. An unreviewed pending/pending shift is ordinary: it stays
        # pending with no decision, and its source overtime status is kept in the item facts.
        def assert_overtime_has_approval!(record, approval, overtime)
          return unless approval.nil? && overtime.in?(%w[approved denied_unauthorized])

          raise Unmatched.new("overtime_without_approval", "AIRE time entry #{record.source_id} is not approved or denied yet but carries an overtime status (#{overtime.tr('_', ' ')}). It cannot be kept without guessing; settle the entry in AIRE and import a new snapshot.",
            owner: "source_data")
        end

        def current_metadata(row)
          {
            "source_approved_by_id" => row["approved_by_id"], "source_approved_at" => row["approved_at"], "source_approval_note" => row["approval_note"],
            "source_overtime_approved_by_id" => row["overtime_approved_by_id"], "source_overtime_approved_at" => row["overtime_approved_at"],
            "source_overtime_note" => row["overtime_note"]
          }.compact
        end

        def batch_item_decision(item, write)
          row = data(item)
          batch_item = ctx.converted("review_batch", row["review_batch_id"])
          batch = batch_item&.target
          return child_unmatched(item, "review_batch_unmatched", "AIRE review batch #{row['review_batch_id']} did not convert, so this batch decision cannot be linked to it.") unless batch
          unless Parsing.bool(row["approved_time"])
            return child_unmatched(item, "batch_item_not_an_approval", "AIRE review batch item #{item.source_id} approved no time, so it adds no native decision.", owner: "source_data")
          end

          batch_row = data(ctx.record("review_batch", row["review_batch_id"]))
          decided_at = Parsing.instant(row["created_at"]) || Parsing.instant(batch_row["created_at"]) || ctx.now
          ot = Parsing.bool(row["approved_overtime"]) ? "approved" : "not_applicable"
          metadata = { "source_batch_item_id" => item.source_id, "source_version_before" => row["version_before"],
                       "source_version_after" => row["version_after"], "source_hours" => row["hours"], "source_overtime_hours" => row["overtime_hours"] }
          decision = write.call(item, review_status: "approved", overtime_status: ot, decided_at: decided_at,
            reason: "Converted from AIRE review batch #{batch_row['public_id'] || row['review_batch_id']}", batch: batch, source_kind: "bulk_batch", metadata: metadata)
          if (undone_at = Parsing.instant(row["undone_at"]))
            write.call(item, review_status: "pending", overtime_status: "not_applicable", decided_at: undone_at,
              reason: "Converted from the undo of AIRE review batch #{batch_row['public_id'] || row['review_batch_id']}", batch: batch, source_kind: "batch_undo",
              metadata: metadata.merge("source_undone_by_id" => row["undone_by_id"]))
          end
          child_ok(item, decision, { "review_batch_id" => row["review_batch_id"], "approved_overtime" => Parsing.bool(row["approved_overtime"]), "undone" => undone_at.present? })
        end
      end
    end
  end
end
