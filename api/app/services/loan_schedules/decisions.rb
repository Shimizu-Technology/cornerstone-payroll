# frozen_string_literal: true

module LoanSchedules
  # Staff answers on one payroll run (docs/payroll/LOAN_DEDUCTION_SCHEDULES.md
  # §4.3, §6.2): whether a run in question is the month's scheduled loan
  # payday, taking a missed month's installment for listed loans, and
  # collecting carried amounts on an off-cycle or correction run.
  #
  # Each write holds the switch activation (with_open_switch!), then the pay
  # period, in the canonical lock order, is audited, and sends a calculated
  # run back to draft: lines must be recalculated before approval.
  class Decisions
    class Invalid < StandardError; end

    REASON_LENGTH = PayPeriodLoanScheduleDecision::REASON_LENGTH

    def initialize(pay_period:, actor:)
      @pay_period = pay_period
      @actor = actor
    end

    def create!(decision:, reason:, covers: nil)
      decision = decision.to_s
      raise Invalid, "Choose a scheduled loan decision" unless PayPeriodLoanScheduleDecision::DECISIONS.include?(decision)

      reason = normalized_reason!(reason)
      with_locked_run do |locked|
        context = RunContext.new(locked)
        normalized_covers = decision == "take_missed_month" ? validate_covers!(locked, context, covers) : []
        validate_condition!(context, decision) unless decision == "take_missed_month"

        record = PayPeriodLoanScheduleDecision.create!(
          pay_period: locked, decision: decision, covers: normalized_covers, reason: reason, decided_by: @actor
        )
        invalidate!(locked, "A scheduled loan decision was recorded. Calculate payroll again before approval.")
        AuditLog.record!(user: @actor, company_id: locked.company_id, action: "pay_periods#loan_schedule_decision",
          record_type: "PayPeriod", record_id: locked.id, subject_name: AuditRecordSnapshot.subject_name(locked),
          metadata: { decision_id: record.id, decision: decision, covers: normalized_covers, reason: reason })
        record
      end
    end

    def revoke!(decision_id:, reason:)
      reason = normalized_reason!(reason)
      with_locked_run do |locked|
        record = PayPeriodLoanScheduleDecision.lock.find_by(id: decision_id, pay_period_id: locked.id)
        raise Invalid, "Decision not found on this payroll" unless record
        raise Invalid, "This decision was already revoked" unless record.active?

        record.update!(revoked_at: Time.current, revoked_by: @actor, revoke_reason: reason)
        invalidate!(locked, "A scheduled loan decision was revoked. Calculate payroll again before approval.")
        AuditLog.record!(user: @actor, company_id: locked.company_id, action: "pay_periods#revoke_loan_schedule_decision",
          record_type: "PayPeriod", record_id: locked.id, subject_name: AuditRecordSnapshot.subject_name(locked),
          metadata: { decision_id: record.id, decision: record.decision, covers: record.covers, reason: reason })
        record
      end
    end

    private

    def with_locked_run
      LoanSchedules.with_open_switch!(@pay_period.company) do
        locked = PayPeriod.lock.find(@pay_period.id)
        unless locked.status.in?(%w[draft calculated])
          raise Invalid, "Scheduled loan decisions can be made or revoked only while the payroll is a draft or calculated"
        end

        yield locked
      end
    end

    def normalized_reason!(reason)
      reason = reason.to_s.strip
      raise Invalid, "Enter a reason of 5 to 500 characters" unless REASON_LENGTH.cover?(reason.length)

      reason
    end

    # A decision is accepted only while its condition is shown (§4.3).
    def validate_condition!(context, decision)
      case decision
      when "scheduled_payday"
        raise Invalid, "This payroll's scheduled loan payday doesn't need an answer" unless context.calendar&.needs_review?
      when "not_scheduled_payday"
        shown = context.calendar&.needs_review? || (context.calendar&.scheduled? && context.already_recorded_on_run?)
        raise Invalid, "This payroll's scheduled loan payday doesn't need an answer" unless shown
      when "collect_carried_on_run"
        raise Invalid, "Carried loan amounts are collected on off-cycle and correction payrolls only" unless context.collect_allowed?
      end
      # One active slot decision per run (the database's partial unique index).
      return if context.decisions.none? { |active| PayPeriodLoanScheduleDecision::SLOT_DECISIONS.include?(active.decision) }

      raise Invalid, "This payroll already has an active scheduled loan decision. Revoke it first."
    end

    # Only (loan, month) pairs that are missed and not yet covered on this
    # run, for loans of this run's company (RLS doesn't look inside JSONB).
    def validate_covers!(locked, context, covers)
      pairs = Array(covers).map do |pair|
        pair = pair.respond_to?(:to_unsafe_h) ? pair.to_unsafe_h : pair
        raise Invalid, "Name each loan and month to cover" unless pair.is_a?(Hash)

        pair = pair.with_indifferent_access
        loan_id = Integer(pair[:employee_loan_id].to_s, 10, exception: false)
        month = Date.iso8601(pair[:month].to_s) rescue nil
        raise Invalid, "Name each loan and month to cover" unless loan_id&.positive? && month && month.day == 1

        [ loan_id, month ]
      end.uniq
      raise Invalid, "Choose at least one loan to cover" if pairs.empty?

      loans = EmployeeLoan.where(id: pairs.map(&:first), company_id: locked.company_id).includes(:employee).index_by(&:id)
      items = locked.payroll_items.financially_reportable.index_by(&:employee_id)
      pairs.map do |loan_id, month|
        loan = loans[loan_id]
        raise Invalid, "Loan does not belong to this client" unless loan

        item = items[loan.employee_id]
        line = item && context.line_for(loan, payroll_item: item)
        missed = line && Array(line.missed).find { |entry| entry["month"] == month.iso8601 }
        raise Invalid, "#{loan.name} has no missed #{month.strftime('%B')} installment on this payroll" unless missed
        raise Invalid, "#{loan.name}'s #{month.strftime('%B')} installment is already covered on this payroll" if missed["covered"]

        { "employee_loan_id" => loan_id, "month" => month.iso8601 }
      end
    end

    def invalidate!(locked, reason)
      locked.invalidate_calculation!(reason: reason) if locked.calculated?
      # docs/payroll/LOAN_DEDUCTION_SCHEDULES.md §6.5: bump worksheet_revision
      # on the affected draft or calculated run under the pay period lock.
      locked.bump_worksheet_revision!
    end
  end
end
