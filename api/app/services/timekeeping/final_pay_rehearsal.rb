# frozen_string_literal: true

require "digest"

module Timekeeping
  # Rehearses a separated worker's final pay (p3.11).
  #
  # A rehearsal rides on the worker's final payroll and measures it against the
  # statutory deadline (Timekeeping::FinalPayRules). Time earned on or before the
  # separation date can still be reviewed, calculated and paid after the worker
  # is separated; a work date after separation never can, until an authorized
  # rehire. Delivery is recorded as evidence with an on-time verdict. For
  # disputed wages it tracks both required notices (the worker and the Director
  # of Labor), the conceded wages paid unconditionally, and the open balance,
  # which only an explicit, audited resolution closes.
  #
  # Dark-gated: a demo company with the phone clock on. A rehearsal records
  # evidence and never pays or disburses anything.
  #
  # Lock order: Organization (FOR KEY SHARE) -> Company (FOR UPDATE) ->
  # module switch (FOR SHARE) -> PayPeriod / rehearsal (FOR UPDATE) ->
  # Employee (FOR SHARE).
  class FinalPayRehearsal
    SWITCH_KEY = Timekeeping::ShiftReview::SWITCH_KEY
    CALCULATED_RUN_STATUSES = %w[calculated approved committed].freeze
    REFERENCE_RANGE = (3..200)
    NOTE_RANGE = (10..1000)
    RECIPIENTS = { "worker" => :worker, "director_of_labor" => :director }.freeze
    FUTURE_TOLERANCE = 5.minutes

    class Error < StandardError
      attr_reader :code, :status, :details

      def initialize(code, message, status: :unprocessable_entity, details: {})
        @code = code
        @status = status
        @details = details
        super(message)
      end
    end

    Result = Data.define(:rehearsal, :replayed)

    def self.enabled_for?(company)
      company.present? && company.demo? && ModuleSwitch.on?(company, SWITCH_KEY)
    end

    def initialize(company:, actor:)
      @company = company
      @actor = actor
    end

    # Read-only. What a separation on this date would touch, before anyone
    # records it: earned time, open work, reviews still pending, access that
    # ends and the final-pay deadline. Hours only; dollars appear once a final
    # payroll is calculated.
    def preview(employee_id:, effective_date:, separation_kind:)
      Current.prevent_view_as_side_effects!
      kind = validate_kind!(separation_kind)
      date = parse_date!(effective_date, "separation date")
      employee = find_employee!(employee_id)
      raise_unless_enabled!(@company)
      earned_through(employee, date).merge(
        "employee" => { "id" => employee.id, "name" => employee.display_name, "status" => employee.status,
                         "hire_date" => employee.hire_date&.iso8601, "termination_date" => employee.termination_date&.iso8601 },
        "separation_kind" => kind,
        "effective_date" => date.iso8601,
        "can_record_separation" => employee.status == "active",
        "final_pay_deadline" => preview_deadline(kind, date),
        "dispute_rule" => { "citation" => FinalPayRules::DISPUTE_CITATION,
                            "summary" => "Disputed wages: pay the conceded amount unconditionally and on time, notify the worker " \
                              "and the Director of Labor, and keep the rest open until it is resolved." },
        "rehearsal_only" => true
      )
    end

    def create!(employee_id:, pay_period_id:, separation_kind:, notice_given_at: nil)
      Current.prevent_view_as_side_effects!
      kind = validate_kind!(separation_kind)
      notice_at = notice_given_at.present? ? parse_time!(notice_given_at, "notice date") : nil
      raise Error.new("notice_not_applicable", "Only a resignation has a notice date.") if notice_at && kind != "resignation"

      with_gate do |company|
        employee = find_employee!(employee_id)
        period = PayPeriod.where(company_id: company.id).lock.find_by(id: pay_period_id) or
          raise Error.new("pay_period_not_found", "Pay period not found.", status: :not_found)
        existing = TimekeepingFinalPayRehearsal.lock.find_by(pay_period_id: period.id, employee_id: employee.id)
        if existing
          if existing.separation_kind == kind
            next Result.new(rehearsal: existing, replayed: true)
          end
          raise Error.new("rehearsal_exists", "This worker's final pay was already rehearsed for this payroll as a " \
            "#{existing.separation_kind}.", status: :conflict)
        end

        employee.lock!("FOR SHARE")
        separated_on = require_separated!(employee)
        require_kind_matches_separation!(employee, kind)
        require_final_run!(period)
        item = period.payroll_items.find_by(employee_id: employee.id) or
          raise Error.new("worker_not_on_final_run", "#{employee.display_name} is not on this final payroll.")
        days = paid_native_days!(item, employee, separated_on)
        deadline = FinalPayRules.deadline(kind: kind, separated_on: separated_on,
          regular_payday: FinalPayRules.regular_payday(company.id, separated_on), final_run_pay_date: period.pay_date)
        calculation = build_calculation(employee, period, item, days, separated_on, deadline, kind, notice_at)
        rehearsal = TimekeepingFinalPayRehearsal.create!(
          company_id: company.id, employee: employee, pay_period: period, separation_kind: kind,
          separated_on: separated_on, last_worked_on: last_worked_on(employee), notice_given_at: notice_at,
          rule_key: deadline.rule_key, ruleset_version: deadline.ruleset_version, citation: deadline.citation,
          deadline_on: deadline.deadline_on, deadline_at: deadline.deadline_at,
          earned_gross_cents: (item.gross_pay.to_d * 100).round.to_i, calculation: calculation,
          calculation_digest: Digest::SHA256.hexdigest(JSON.generate(calculation)), status: "calculated",
          created_by: @actor
        )
        record_event!(rehearsal, "calculated", "pay_period_id" => period.id, "earned_gross_cents" => rehearsal.earned_gross_cents,
          "separation_kind" => kind, "rule_key" => deadline.rule_key, "day_count" => days.size)
        Result.new(rehearsal: rehearsal, replayed: false)
      end
    end

    def record_delivery!(rehearsal_id:, method:, delivered_at:, reference:, proof_reference: nil)
      Current.prevent_view_as_side_effects!
      with_rehearsal(rehearsal_id) do |rehearsal|
        raise Error.new("already_disputed", "This rehearsal is disputed. Record the conceded payment instead.",
          status: :conflict) if rehearsal.disputed?
        raise Error.new("delivery_already_recorded", "Delivery was already recorded.", status: :conflict) if rehearsal.delivered_at

        evidence = delivery_evidence!(rehearsal, method, delivered_at, reference, proof_reference)
        rehearsal.update!(status: "delivered", delivery_method: evidence[:method], delivered_at: evidence[:at],
          delivery_reference: evidence[:reference], delivery_proof_reference: evidence[:proof],
          delivery_recorded_by: @actor, on_time: evidence[:on_time])
        record_event!(rehearsal, "delivery_recorded", "method" => evidence[:method], "delivered_at" => evidence[:at].utc.iso8601,
          "on_time" => evidence[:on_time], "deadline_at" => rehearsal.deadline_at.utc.iso8601)
        rehearsal
      end
    end

    def open_dispute!(rehearsal_id:, total_claimed_cents:, conceded_amount_cents:, unconditional:, release_required: false)
      Current.prevent_view_as_side_effects!
      with_rehearsal(rehearsal_id) do |rehearsal|
        raise Error.new("already_disputed", "This worker's wages are already disputed.", status: :conflict) if rehearsal.disputed?
        raise Error.new("already_delivered", "Final pay was already delivered. A dispute opens before delivery.",
          status: :conflict) if rehearsal.delivered_at

        claimed = cents!(total_claimed_cents, "total claimed")
        conceded = cents!(conceded_amount_cents, "conceded amount")
        refuse_conditions!(unconditional, release_required)
        raise Error.new("conceded_exceeds_claim", "The conceded amount cannot be more than the amount claimed.") if conceded > claimed
        raise Error.new("nothing_disputed", "A dispute needs an open amount. If everything claimed is conceded, record " \
          "delivery instead.") if conceded == claimed

        open_amount = claimed - conceded
        rehearsal.update!(status: "disputed_open", disputed_at: Time.current, disputed_by: @actor,
          total_claimed_cents: claimed, conceded_amount_cents: conceded, conceded_unconditional: true,
          disputed_open_amount_cents: open_amount)
        record_event!(rehearsal, "dispute_opened", "total_claimed_cents" => claimed, "conceded_amount_cents" => conceded,
          "disputed_open_amount_cents" => open_amount, "citation" => FinalPayRules::DISPUTE_CITATION)
        rehearsal
      end
    end

    def record_notice!(rehearsal_id:, recipient:, recorded_at:, reference:)
      Current.prevent_view_as_side_effects!
      kind = RECIPIENTS.fetch(recipient.to_s) do
        raise Error.new("invalid_recipient", "A notice goes to the worker or to the Director of Labor.")
      end
      with_rehearsal(rehearsal_id) do |rehearsal|
        require_open_dispute!(rehearsal)
        at = parse_time!(recorded_at, "notice date")
        ref = reference!(reference, "notice reference")
        if kind == :worker
          raise Error.new("notice_already_recorded", "The worker's notice was already recorded.", status: :conflict) if rehearsal.worker_notice_recorded?

          rehearsal.update!(worker_notice_recorded_at: at, worker_notice_reference: ref)
          record_event!(rehearsal, "worker_notice_recorded", "recorded_at" => at.utc.iso8601, "reference" => ref)
        else
          raise Error.new("notice_already_recorded", "The Director of Labor's notice was already recorded.", status: :conflict) if rehearsal.director_notice_recorded?

          rehearsal.update!(director_notice_recorded_at: at, director_notice_reference: ref)
          record_event!(rehearsal, "director_notice_recorded", "recorded_at" => at.utc.iso8601, "reference" => ref)
        end
        rehearsal
      end
    end

    def record_conceded_payment!(rehearsal_id:, amount_cents:, method:, delivered_at:, reference:, unconditional:,
                                 release_required: false, proof_reference: nil)
      Current.prevent_view_as_side_effects!
      with_rehearsal(rehearsal_id) do |rehearsal|
        require_open_dispute!(rehearsal)
        raise Error.new("conceded_payment_already_recorded", "The conceded wages were already recorded as paid.",
          status: :conflict) if rehearsal.conceded_paid?

        refuse_conditions!(unconditional, release_required)
        unless cents!(amount_cents, "conceded amount") == rehearsal.conceded_amount_cents
          raise Error.new("conceded_amount_mismatch", "The conceded wages paid must equal the conceded amount " \
            "(#{rehearsal.conceded_amount_cents} cents). The rest stays open.")
        end
        evidence = delivery_evidence!(rehearsal, method, delivered_at, reference, proof_reference)
        rehearsal.update!(conceded_delivery_method: evidence[:method], conceded_delivered_at: evidence[:at],
          conceded_delivery_reference: evidence[:reference], conceded_proof_reference: evidence[:proof],
          conceded_recorded_by: @actor, conceded_on_time: evidence[:on_time])
        record_event!(rehearsal, "conceded_payment_recorded", "amount_cents" => rehearsal.conceded_amount_cents,
          "unconditional" => true, "method" => evidence[:method], "delivered_at" => evidence[:at].utc.iso8601,
          "on_time" => evidence[:on_time], "deadline_at" => rehearsal.deadline_at.utc.iso8601,
          "disputed_open_amount_cents" => rehearsal.disputed_open_amount_cents)
        rehearsal
      end
    end

    # The open amount is never zeroed by paying the conceded wages. Only this
    # explicit, audited resolution closes the dispute, and only after both
    # notices and the conceded payment are on record.
    def resolve!(rehearsal_id:, resolution_kind:, note:, reference:)
      Current.prevent_view_as_side_effects!
      with_rehearsal(rehearsal_id) do |rehearsal|
        require_open_dispute!(rehearsal)
        kind = resolution_kind.to_s
        unless TimekeepingFinalPayRehearsal::RESOLUTIONS.include?(kind)
          raise Error.new("invalid_resolution", "Resolution must be one of: #{TimekeepingFinalPayRehearsal::RESOLUTIONS.join(', ')}.")
        end
        text = note.to_s.strip
        raise Error.new("invalid_note", "Explain the resolution in #{NOTE_RANGE.min} to #{NOTE_RANGE.max} characters.") unless NOTE_RANGE.cover?(text.length)

        missing = rehearsal.missing_dispute_steps
        if missing.any?
          raise Error.new("dispute_compliance_incomplete", "Both notices and the conceded wages must be on record before " \
            "this dispute can be resolved.", details: { "missing" => missing })
        end
        ref = reference!(reference, "resolution reference")
        rehearsal.update!(status: "resolved", resolved_at: Time.current, resolved_by: @actor, resolution_kind: kind,
          resolution_note: text, resolution_reference: ref)
        record_event!(rehearsal, "resolved", "resolution_kind" => kind, "reference" => ref,
          "disputed_open_amount_cents" => rehearsal.disputed_open_amount_cents)
        rehearsal
      end
    end

    def self.present(rehearsal, events: false)
      payload = {
        "id" => rehearsal.id,
        "employee_id" => rehearsal.employee_id,
        "pay_period_id" => rehearsal.pay_period_id,
        "status" => rehearsal.status,
        "separation_kind" => rehearsal.separation_kind,
        "separated_on" => rehearsal.separated_on.iso8601,
        "last_worked_on" => rehearsal.last_worked_on&.iso8601,
        "notice_given_at" => rehearsal.notice_given_at&.utc&.iso8601,
        "rehearsal_only" => true,
        "disburses_money" => false,
        "deadline" => { "rule_key" => rehearsal.rule_key, "citation" => rehearsal.citation,
                        "ruleset_version" => rehearsal.ruleset_version, "deadline_on" => rehearsal.deadline_on.iso8601,
                        "deadline_at" => rehearsal.deadline_at.utc.iso8601 },
        "calculation" => { "earned_gross_cents" => rehearsal.earned_gross_cents, "digest" => rehearsal.calculation_digest,
                           "evidence" => rehearsal.calculation },
        "delivery" => delivery_json(rehearsal.delivery_method, rehearsal.delivered_at, rehearsal.delivery_reference,
          rehearsal.delivery_proof_reference, rehearsal.on_time),
        "created_at" => rehearsal.created_at.utc.iso8601
      }
      payload["dispute"] = dispute_json(rehearsal) if rehearsal.disputed?
      payload["events"] = rehearsal.events.order(:id).map { |event| event_json(event) } if events
      payload
    end

    def self.delivery_json(method, at, reference, proof, on_time)
      return nil unless at

      { "method" => method, "delivered_at" => at.utc.iso8601, "reference" => reference, "proof_reference" => proof,
        "on_time" => on_time }
    end

    def self.dispute_json(rehearsal)
      missing = rehearsal.missing_dispute_steps
      {
        "citation" => FinalPayRules::DISPUTE_CITATION,
        "opened_at" => rehearsal.disputed_at.utc.iso8601,
        "total_claimed_cents" => rehearsal.total_claimed_cents,
        "conceded_amount_cents" => rehearsal.conceded_amount_cents,
        "conceded_unconditional" => rehearsal.conceded_unconditional,
        "disputed_open_amount_cents" => rehearsal.disputed_open_amount_cents,
        "open_amount_status" => rehearsal.status == "resolved" ? "resolved" : "open",
        "worker_notice" => notice_json(rehearsal.worker_notice_recorded_at, rehearsal.worker_notice_reference),
        "director_of_labor_notice" => notice_json(rehearsal.director_notice_recorded_at, rehearsal.director_notice_reference),
        "conceded_payment" => delivery_json(rehearsal.conceded_delivery_method, rehearsal.conceded_delivered_at,
          rehearsal.conceded_delivery_reference, rehearsal.conceded_proof_reference, rehearsal.conceded_on_time),
        "compliance" => { "missing" => missing, "conceded_paid_on_time" => rehearsal.conceded_on_time,
                          "complete" => missing.empty? && rehearsal.conceded_on_time == true },
        "resolution" => rehearsal.resolved_at && { "kind" => rehearsal.resolution_kind, "note" => rehearsal.resolution_note,
          "reference" => rehearsal.resolution_reference, "resolved_at" => rehearsal.resolved_at.utc.iso8601 }
      }
    end

    def self.notice_json(at, reference)
      at && { "recorded_at" => at.utc.iso8601, "reference" => reference }
    end

    def self.event_json(event)
      { "id" => event.id, "event_type" => event.event_type, "occurred_at" => event.occurred_at.utc.iso8601,
        "actor_id" => event.actor_id, "payload" => event.payload }
    end

    private

    def with_gate
      raise Error.new("forbidden", "Authorization required.", status: :forbidden) unless @actor.is_a?(User)

      result = nil
      ModuleSwitch.with_open_locks(@company, [ SWITCH_KEY ]) do |locked|
        company = locked.fetch(:company)
        raise_unless_enabled!(company, activations: locked.fetch(:activations))
        @company = company
        result = yield(company)
      end
      result
    end

    def with_rehearsal(rehearsal_id)
      with_gate do |company|
        rehearsal = TimekeepingFinalPayRehearsal.where(company_id: company.id).lock.find_by(id: rehearsal_id) or
          raise Error.new("rehearsal_not_found", "Final pay rehearsal not found.", status: :not_found)
        yield rehearsal
      end
    end

    def raise_unless_enabled!(company, activations: nil)
      on = company.demo? && (activations ? activations.key?(SWITCH_KEY) : ModuleSwitch.on?(company, SWITCH_KEY))
      raise Error.new("module_switched_off", "Final pay rehearsal is switched off for this company.", status: :not_found) unless on
    end

    def find_employee!(employee_id)
      Employee.where(company_id: @company.id).find_by(id: employee_id) or
        raise Error.new("employee_not_found", "Worker not found.", status: :not_found)
    end

    def validate_kind!(kind)
      return kind.to_s if TimekeepingFinalPayRehearsal::KINDS.include?(kind.to_s)

      raise Error.new("invalid_separation_kind", "Separation kind must be discharge or resignation.")
    end

    def require_separated!(employee)
      unless employee.status == "terminated" && employee.termination_date
        raise Error.new("worker_not_separated", "Record the separation first. A final pay rehearsal needs the separation date.")
      end
      employee.termination_date
    end

    # A separation recorded as voluntary is a resignation; one recorded as
    # involuntary is a discharge. Other reasons leave the choice to the operator.
    def require_kind_matches_separation!(employee, kind)
      reason = employee.employee_status_events.where(event_type: "terminated").order(:effective_date, :id).last&.reason_category
      expected = if reason == "voluntary" then "resignation"
      elsif reason.in?(%w[involuntary layoff reduction_in_force]) then "discharge"
      end
      return if expected.nil? || expected == kind

      raise Error.new("separation_kind_mismatch", "This separation was recorded as #{reason.tr('_', ' ')}, so its final pay is " \
        "rehearsed as a #{expected}.", details: { "recorded_reason" => reason, "expected_kind" => expected })
    end

    def last_worked_on(employee)
      employee.employee_status_events.where(event_type: "terminated").order(:effective_date, :id).last&.last_worked_on
    end

    def require_final_run!(period)
      unless period.run_purpose == "final" && period.regular_cycle? && !period.voided? && !period.retired_history? &&
          period.correction_status.nil? && !period.parallel_run? && period.test_workspace_role.blank?
        raise Error.new("not_a_final_run", "Final pay is rehearsed on a final payroll.")
      end
      return if CALCULATED_RUN_STATUSES.include?(period.status)

      raise Error.new("calculation_required", "Calculate the final payroll first so the rehearsal measures real pay.")
    end

    # The native days this item pays. Any day after the separation date is
    # refused: it needs an authorized rehire, not a final payroll.
    def paid_native_days!(item, employee, separated_on)
      allocations = PayrollTimeAllocation.native_clock.where(payroll_item_id: item.id).order(:work_date).to_a
      raise Error.new("no_earned_time", "Apply Payroll time to the final payroll first. There is no earned time to rehearse.") if allocations.empty?

      late = allocations.select { |allocation| allocation.work_date > separated_on }
      if late.any?
        raise Error.new("post_separation_time", "#{employee.display_name} has time after the separation date " \
          "(#{late.map { |a| a.work_date.iso8601 }.join(', ')}). Rehire the worker before paying it.",
          details: { "work_dates" => late.map { |a| a.work_date.iso8601 }, "separated_on" => separated_on.iso8601 })
      end
      allocations
    end

    def build_calculation(employee, period, item, allocations, separated_on, deadline, kind, notice_at)
      refused = DailyTimeRecord.current.native_clock.where(company_id: @company.id, employee_id: employee.id)
        .where("work_date > ?", separated_on).where("actual_worked_hours > 0").order(:work_date).pluck(:work_date)
      {
        "version" => 1,
        "employee" => { "id" => employee.id, "name" => employee.display_name },
        "pay_period" => { "id" => period.id, "start_date" => period.start_date.iso8601, "end_date" => period.end_date.iso8601,
                          "pay_date" => period.pay_date.iso8601, "status" => period.status, "run_purpose" => period.run_purpose },
        "item" => { "id" => item.id, "gross_pay_cents" => (item.gross_pay.to_d * 100).round.to_i,
                    "regular_hours" => item.hours_worked.to_d.to_s("F"), "overtime_hours" => item.overtime_hours.to_d.to_s("F"),
                    "pay_rate" => item.pay_rate.to_d.to_s("F") },
        "earned_through" => separated_on.iso8601,
        "days" => allocations.map do |a|
          { "work_date" => a.work_date.iso8601, "regular_hours" => a.regular_hours.to_d.to_s("F"),
            "overtime_hours" => a.overtime_hours.to_d.to_s("F"), "daily_time_record_id" => a.daily_time_record_id }
        end,
        "refused_post_separation_dates" => refused.map(&:iso8601),
        "deadline" => deadline.as_json,
        "notice" => notice_at && { "given_at" => notice_at.utc.iso8601,
                                   "hours_before_separation" => [ ((FinalPayRules.end_of_day(separated_on) - notice_at) / 3600).floor, 0 ].max,
                                   "evidence_only" => true },
        "separation_kind" => kind
      }
    end

    def preview_deadline(kind, date)
      payday = FinalPayRules.regular_payday(@company.id, date)
      return FinalPayRules.deadline(kind: kind, separated_on: date, regular_payday: payday).as_json if kind == "discharge" || payday

      rule = FinalPayRules::RULES.fetch(kind)
      { "rule_key" => rule[:key], "citation" => rule[:citation], "summary" => rule[:summary], "deadline_on" => nil,
        "deadline_at" => nil, "basis" => "no_regular_payday_scheduled", "ruleset_version" => FinalPayRules::RULESET_VERSION }
    end

    def earned_through(employee, date)
      records = DailyTimeRecord.current.native_clock.where(company_id: @company.id, employee_id: employee.id)
        .where("actual_worked_hours > 0")
      earned = records.where("work_date <= ?", date)
      paid_record_ids = PayrollTimeAllocation.native_clock.where(company_id: @company.id, employee_id: employee.id)
        .select(:daily_time_record_id)
      subject_ids = TimekeepingClockSubject.where(company_id: @company.id, employee_id: employee.id).select(:id)
      shifts = TimekeepingShift.where(company_id: @company.id, clock_subject_id: subject_ids)
      approved = TimekeepingShiftReviewDecision.where(company_id: @company.id, review_status: "approved").select(:shift_id)
      pending = shifts.where(status: "completed").where("clock_in_work_date <= ?", date).where.not(id: approved)
      credential = TimekeepingKioskWorkerCredential.where(company_id: @company.id, employee_id: employee.id).order(:id).last
      link = EmployeeAccountLink.where(company_id: @company.id, employee_id: employee.id).order(:id).last
      {
        "earned_time" => {
          "through" => date.iso8601,
          "day_count" => earned.count,
          "hours" => earned.sum(:actual_worked_hours).to_d.to_s("F"),
          "unpaid_day_count" => earned.where.not(id: paid_record_ids).count,
          "after_separation_day_count" => records.where("work_date > ?", date).count,
          "note" => "Time earned on or before the separation date is still reviewed and paid after separation. " \
            "Time after it needs an authorized rehire."
        },
        "open_work" => {
          "open_shift_count" => shifts.active.where("clock_in_work_date <= ?", date).count,
          "open_break_count" => TimekeepingBreak.active.where(company_id: @company.id, shift_id: shifts.active.select(:id)).count
        },
        "pending_reviews" => { "shift_count" => pending.count,
          "work_dates" => pending.order(:clock_in_work_date).distinct.pluck(:clock_in_work_date).map(&:iso8601) },
        "access_revocation" => {
          "kiosk_credential" => credential&.status || "none",
          "employee_app" => link&.status || "none",
          "note" => "Separating ends kiosk and employee app access; the employee app stays read-only for a short former-worker window."
        }
      }
    end

    def delivery_evidence!(rehearsal, method, delivered_at, reference, proof_reference)
      unless TimekeepingFinalPayRehearsal::METHODS.include?(method.to_s)
        raise Error.new("invalid_delivery_method", "Delivery method must be one of: #{TimekeepingFinalPayRehearsal::METHODS.join(', ')}.")
      end
      at = parse_time!(delivered_at, "delivery time")
      if at > Time.current + FUTURE_TOLERANCE
        raise Error.new("delivery_in_future", "Delivery cannot be recorded for a time that has not happened.")
      end
      if at < FinalPayRules.end_of_day(rehearsal.separated_on - 1)
        raise Error.new("delivery_before_separation", "Delivery cannot be earlier than the separation date.")
      end

      { method: method.to_s, at: at, reference: reference!(reference, "delivery reference"),
        proof: proof_reference.present? ? reference!(proof_reference, "proof reference") : nil,
        on_time: at <= rehearsal.deadline_at }
    end

    def require_open_dispute!(rehearsal)
      raise Error.new("not_disputed", "Wages are not disputed on this rehearsal.", status: :conflict) unless rehearsal.disputed?
      raise Error.new("already_resolved", "This dispute was already resolved.", status: :conflict) if rehearsal.status == "resolved"
    end

    # Conceded wages are paid unconditionally: never tied to a release, a
    # waiver or any other condition (22 GCA § 3202; an employee cannot waive
    # earned wages).
    def refuse_conditions!(unconditional, release_required)
      truthy = ActiveModel::Type::Boolean.new
      if truthy.cast(release_required) == true || truthy.cast(unconditional) != true
        raise Error.new("conditional_payment_refused", "Conceded wages must be paid unconditionally, with no release, " \
          "waiver or other condition attached.")
      end
    end

    def cents!(value, label)
      number = Integer(value.to_s, 10)
      raise ArgumentError if number.negative?

      number
    rescue ArgumentError, TypeError
      raise Error.new("invalid_amount", "The #{label} must be a whole number of cents, zero or more.")
    end

    def reference!(value, label)
      text = value.to_s.strip
      return text if REFERENCE_RANGE.cover?(text.length)

      raise Error.new("invalid_reference", "The #{label} must be #{REFERENCE_RANGE.min} to #{REFERENCE_RANGE.max} characters.")
    end

    def parse_date!(value, label)
      Date.iso8601(value.to_s)
    rescue Date::Error
      raise Error.new("invalid_date", "Enter a valid #{label} (YYYY-MM-DD).")
    end

    def parse_time!(value, label)
      Time.iso8601(value.to_s)
    rescue ArgumentError
      raise Error.new("invalid_time", "Enter a valid #{label} (ISO 8601).")
    end

    def record_event!(rehearsal, type, payload)
      event = TimekeepingFinalPayRehearsalEvent.create!(company_id: rehearsal.company_id, rehearsal: rehearsal,
        event_type: type, actor: @actor, payload: payload, occurred_at: Time.current)
      AuditLog.record!(user: @actor, company_id: rehearsal.company_id, organization_id: @company.organization_id,
        action: "final_pay_rehearsal.#{type}", event_category: "payroll",
        record_type: "TimekeepingFinalPayRehearsal", record_id: rehearsal.id,
        metadata: payload.merge("employee_id" => rehearsal.employee_id, "event_id" => event.id))
      event
    end
  end
end
