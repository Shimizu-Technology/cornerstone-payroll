# frozen_string_literal: true

module LoanSchedules
  # Everything one payroll run needs to work out its scheduled loan lines
  # (docs/payroll/LOAN_DEDUCTION_SCHEDULES.md §4.3, §5.2): the run's slot
  # (MonthPaydays plus staff decisions), the switch activation, and each
  # eligible scheduled loan's line. Read-only: calculation, approve and commit
  # step 1 build a fresh context and compare what it says with saved lines.
  #
  # Every query here leaves out the run itself and the ledger entries it
  # wrote: commit! marks the run committed before its ledger effects run, and
  # a retried commit must see what the first attempt saw (R2-B1).
  class RunContext
    COLLECT_STATUSES = %w[not_scheduled collect_only].freeze

    attr_reader :pay_period

    def initialize(pay_period)
      @pay_period = pay_period
      @lines = {}
      @calendar_answers = {}
    end

    def month
      pay_period.pay_date.beginning_of_month
    end

    def payday_run?
      return @payday_run if defined?(@payday_run)

      @payday_run = MonthPaydays.payday_run?(pay_period)
    end

    def activation
      return @activation if defined?(@activation)

      @activation = LoanSchedules.activation_for(pay_period.company)
    end

    def decisions
      @decisions ||= PayPeriodLoanScheduleDecision.active.where(pay_period_id: pay_period.id).order(:id).to_a
    end

    # The MonthPaydays answer, for a regular run only.
    def calendar
      return unless payday_run?

      @calendar ||= MonthPaydays.calendar(pay_period)
    end

    # The run's slot after staff decisions: { status:, basis:, decision_id:, blocked_reason: }.
    def slot
      @slot ||= payday_run? ? payday_slot : off_cycle_slot
    end

    # Decisions on the run that don't apply right now (§4.3: a decision counts
    # only while its condition is shown). The run board lists them.
    def ignored_decisions
      used = [ slot[:decision_id] ].compact
      decisions.reject do |decision|
        used.include?(decision.id) || (decision.take_missed_month? && payday_run?)
      end
    end

    def collect_allowed?
      !payday_run? && pay_period.cycle == "regular" && !pay_period.parallel_run? &&
        pay_period.test_workspace_role.nil? && pay_period.status != "retired_history"
    end

    # The computed line for one loan on this run, or nil when the loan isn't
    # on a schedule or isn't eligible (no line, no due).
    def line_for(loan, payroll_item: nil, contractor: nil)
      return unless LoanSchedules.applies?(loan)

      contractor = payroll_item ? payroll_item.contractor? : loan.employee.contractor? if contractor.nil?
      key = [ loan.id, contractor, payroll_item&.correction_entry? ]
      return @lines[key] if @lines.key?(key)

      @lines[key] = build_line(loan, payroll_item: payroll_item, contractor: contractor)
    end

    # Whether a committed run was its month's scheduled payday by today's
    # calendar (§4.3 missed month, condition 1).
    def scheduled_payday_today?(run)
      @calendar_answers.fetch(run.id) do
        eligible = MonthPaydays.payday_run?(run) || MonthPaydays.stand_in_run?(run)
        @calendar_answers[run.id] = eligible && MonthPaydays.calendar(run).scheduled?
      end
    end

    # "This payroll takes no scheduled installment" is a valid answer (§4.3
    # already_recorded) only when it skips no loan's installment: some loan
    # on this run has this month's due from another non-voided run, and every
    # loan here already has a due for the month (a due from a voided run is
    # already owed and carries). Only loans that get a line here count: a
    # financially reportable paycheck and a loan eligible on it, so a paid-off
    # or not-yet-started loan's due never lets another loan's month be
    # skipped. Decisions checks this before offering the answer, and the slot
    # before applying it.
    def already_recorded_on_run?
      return @already_recorded_on_run if defined?(@already_recorded_on_run)

      items = pay_period.payroll_items.financially_reportable.includes(:employee).to_a
      loans = EmployeeLoan.where(company_id: pay_period.company_id, deduction_schedule: SECOND_PAYDAY_OF_MONTH,
        employee_id: items.map(&:employee_id)).includes(:employee).to_a.group_by(&:employee_id)
      eligible_ids = items.flat_map do |item|
        loans.fetch(item.employee_id, []).select do |loan|
          LoanSchedules.eligible?(loan, pay_date: pay_period.pay_date, payroll_item: item)
        end.map(&:id)
      end.uniq
      month_dues = dues_from_other_runs.where(employee_loan_id: eligible_ids, due_month: month)
      recorded = month_dues.where.not(pay_period_id: PayPeriod.where(correction_status: "voided").select(:id))
      @already_recorded_on_run = eligible_ids.any? && recorded.exists? &&
        month_dues.distinct.pluck(:employee_loan_id).to_set.superset?(eligible_ids.to_set)
    end

    private

    def payday_slot
      result = calendar
      case result.status
      when "duplicate_period"
        { status: "blocked", blocked_reason: "duplicate_period", basis: "schedule" }
      when "needs_review"
        if (decision = active_decision("scheduled_payday"))
          { status: "scheduled", basis: "staff_decision", decision_id: decision.id }
        elsif (decision = active_decision("not_scheduled_payday"))
          { status: "not_scheduled", basis: "staff_decision", decision_id: decision.id }
        else
          { status: "needs_review", basis: "schedule" }
        end
      when "scheduled"
        decision = active_decision("not_scheduled_payday")
        if decision && already_recorded_on_run?
          { status: "not_scheduled", basis: "staff_decision", decision_id: decision.id }
        else
          { status: "scheduled", basis: "schedule" }
        end
      else
        { status: "not_scheduled", basis: "schedule" }
      end
    end

    def off_cycle_slot
      decision = collect_allowed? && active_decision("collect_carried_on_run")
      return { status: "collect_only", basis: "run_override", decision_id: decision.id } if decision

      { status: "not_scheduled", basis: "schedule" }
    end

    def active_decision(kind)
      decisions.find { |decision| decision.decision == kind }
    end

    def dues_from_other_runs
      EmployeeLoanScheduleEntry.where(entry_type: "due").where.not(pay_period_id: pay_period.id)
    end

    def build_line(loan, payroll_item:, contractor:)
      return unless LoanSchedules.eligible?(loan, pay_date: pay_period.pay_date, payroll_item: payroll_item, contractor: contractor)
      raise ArgumentError, LoanSchedules.off_for_loan_message(loan) unless activation

      status = slot.fetch(:status)
      basis = slot.fetch(:basis)
      decision_id = slot[:decision_id]
      blocked_reason = slot[:blocked_reason]
      # Contractors and correction entries never collect (§4.1, §5.3 step 7).
      if status == "collect_only" && (contractor || payroll_item&.correction_entry?)
        status, basis, decision_id = "not_scheduled", "schedule", nil
      end

      dues = dues_from_other_runs.where(employee_loan_id: loan.id).includes(:pay_period).to_a
      own_month_due = dues.find { |due| due.due_month == month }
      if status == "scheduled"
        if own_month_due && !own_month_due.pay_period.voided?
          status, blocked_reason = "blocked", "already_recorded"
        elsif dues.any? { |due| due.due_month > month && due.pay_period.committed? && !due.pay_period.voided? }
          status, blocked_reason = "blocked", "later_month_recorded"
        end
      end

      owed = Ledger.owed(loan, excluding_pay_period_id: pay_period.id)
      balance = loan.balance_tracked? ? loan.schedule_balance_before(pay_period.pay_date).to_d : nil
      room = balance ? [ balance - owed, 0.to_d ].max : nil
      take = lambda do |amount|
        next amount unless room

        taken = [ amount, room ].min
        room -= taken
        taken
      end

      missed = []
      if payday_run?
        # A run that takes its own month's installment never also lists that
        # month as missed, so a month is never targeted twice.
        missed_entries(loan, dues, own_month: status == "scheduled").each do |entry|
          amount = take.call(loan.payment_amount.to_d)
          missed << entry.merge("amount" => format("%.2f", amount)) if amount.positive?
        end
      end
      if missed.any? { |entry| !entry["covered"] } && status.in?(%w[scheduled not_scheduled])
        status, blocked_reason = "blocked", "missed_month"
      end

      installment = status == "scheduled" && own_month_due.nil? ? loan.payment_amount.to_d : 0.to_d
      scheduled_amount = take.call(installment)
      missed_amount = missed.select { |entry| entry["covered"] }.sum(0.to_d) { |entry| entry["amount"].to_d }
      carried_in = balance ? [ owed, balance ].min : owed
      target = if status == "scheduled" || (status == "not_scheduled" && missed_amount.positive?)
        scheduled_amount + missed_amount + carried_in
      elsif status == "collect_only"
        carried_in
      else
        0.to_d
      end

      Line.new(
        employee_loan_id: loan.id, slot_status: status, blocked_reason: blocked_reason, slot_basis: basis,
        slot_month: month, payday_position: calendar&.position, month_paydays: calendar&.rows_json || [],
        company_pay_schedule_id: calendar&.company_pay_schedule_id, decision_id: decision_id,
        switch_activation_id: activation.id, scheduled_amount: scheduled_amount.round(2), missed: missed,
        missed_amount: missed_amount.round(2), carried_in: carried_in.round(2),
        carried_from: Ledger.carried_from(loan, excluding_pay_period_id: pay_period.id).map do |entry|
          { "pay_date" => entry.fetch(:pay_date).iso8601, "amount" => format("%.2f", entry.fetch(:amount)) }
        end,
        target: target.round(2),
        balance_capped: balance.present? && (scheduled_amount < installment ||
          missed.any? { |entry| entry["amount"].to_d < loan.payment_amount.to_d })
      )
    end

    # §4.3 missed month: an earlier month whose scheduled payday (by today's
    # calendar) is a committed, non-voided run other than this one that saved
    # a not_scheduled or collect_only line for the loan, on a paycheck that
    # wasn't reversed (a reversed paycheck was never paid that month), in the
    # current activation, and the month has no due. Oldest first. own_month:
    # this run is the month's scheduled payday, so the month itself is its
    # own installment, never a missed one.
    def missed_entries(loan, dues, own_month:)
      due_months = dues.map(&:due_month).to_set
      lines = PayrollItemLoanScheduleLine.joins(:pay_period, :payroll_item).includes(:pay_period)
        .where(employee_loan_id: loan.id, slot_status: COLLECT_STATUSES, switch_activation_id: activation.id)
        .where("payroll_item_loan_schedule_lines.slot_month #{own_month ? '<' : '<='} ?", month)
        .where.not(pay_period_id: pay_period.id)
        .where(pay_periods: { status: "committed" })
        .where("pay_periods.correction_status IS NULL OR pay_periods.correction_status = 'correction'")
        .where(payroll_items: { payroll_reversed_at: nil })
        .order(:slot_month, :id).to_a
      lines.reject { |line| due_months.include?(line.slot_month) }.group_by(&:slot_month).filter_map do |missed_month, group|
        run = group.map(&:pay_period).uniq(&:id).find { |candidate| scheduled_payday_today?(candidate) }
        next unless run

        cover = covering_decision(loan, missed_month)
        { "month" => missed_month.iso8601, "slot_pay_date" => run.pay_date.iso8601, "covered" => cover.present?,
          "decision_id" => cover&.id }
      end
    end

    def covering_decision(loan, missed_month)
      decisions.find do |decision|
        decision.take_missed_month? && Array(decision.covers).any? do |pair|
          pair = pair.with_indifferent_access
          pair[:employee_loan_id].to_i == loan.id && pair[:month].to_s == missed_month.iso8601
        end
      end
    end
  end
end
