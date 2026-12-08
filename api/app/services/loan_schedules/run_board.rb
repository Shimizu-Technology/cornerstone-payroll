# frozen_string_literal: true

module LoanSchedules
  # The scheduled-loan state of one payroll run, for the run board and the
  # approve/commit refusal messages (docs/payroll/LOAN_DEDUCTION_SCHEDULES.md
  # §4.3, §6.3). Worked out fresh from the run's paychecks, so a decision
  # shows here before the run is recalculated.
  class RunBoard
    BLOCKING = %w[needs_review already_recorded later_month_recorded missed_month duplicate_period].freeze

    def initialize(pay_period)
      @pay_period = pay_period
      @context = RunContext.new(pay_period)
    end

    def payload
      {
        enabled: @context.activation.present?,
        pay_period_id: @pay_period.id,
        month: month.iso8601,
        payday_run: @context.payday_run?,
        editable: @pay_period.status.in?(%w[draft calculated]),
        can_manage: false,
        slot: slot_payload,
        cards: cards,
        collect: collect_payload,
        correction_notice: correction_notice,
        decisions: decisions_payload,
        lines: lines_payload
      }
    end

    # The messages that stop approve and commit, one per card.
    def blocking_messages
      cards.select { |card| card[:blocking] }.map { |card| card.fetch(:message) }
    end

    private

    def month
      @context.month
    end

    # A committed run's saved lines are its record (§3.5): it is never
    # recalculated, so its board shows what it saved, not a fresh computation
    # that later waivers, voids and commits would change.
    def loan_lines
      @loan_lines ||= committed? ? saved_loan_lines : computed_loan_lines
    end

    def committed?
      @pay_period.committed_at.present?
    end

    def saved_loan_lines
      PayrollItemLoanScheduleLine.where(pay_period_id: @pay_period.id).includes(:payroll_item, employee_loan: :employee)
        .order(:payroll_item_id, :employee_loan_id).map do |record|
          { item: record.payroll_item, loan: record.employee_loan, line: Line.from_record(record) }
        end
    end

    def computed_loan_lines
      items = @pay_period.payroll_items.financially_reportable.includes(:employee).order(:id).to_a
      loans = EmployeeLoan.where(employee_id: items.map(&:employee_id), deduction_schedule: SECOND_PAYDAY_OF_MONTH)
        .includes(:employee).order(:id).to_a.group_by(&:employee_id)
      items.flat_map do |item|
        loans.fetch(item.employee_id, []).filter_map do |loan|
          line = @context.line_for(loan, payroll_item: item)
          { item: item, loan: loan, line: line } if line
        end
      rescue ArgumentError => e
        [ { item: item, loan: loans.fetch(item.employee_id).first, error: e.message } ]
      end
    end

    def slot_payload
      calendar = @context.calendar
      slot = @context.slot
      {
        status: slot[:status], basis: slot[:basis], decision_id: slot[:decision_id], blocked_reason: slot[:blocked_reason],
        calendar_status: calendar&.status, payday_position: calendar&.position, reason: calendar&.reason,
        detail: calendar&.detail || {}, rows: calendar&.rows_json || []
      }
    end

    def cards
      @cards ||= if @context.activation.nil?
        # Switch off: no calendar questions, only why a scheduled loan can't calculate.
        [ errors_card ].compact
      else
        [ errors_card, needs_review_card, duplicate_card, already_recorded_card, later_month_card ].compact + missed_cards
      end
    end

    def errors_card
      errors = loan_lines.filter_map { |entry| entry[:error] }.uniq
      return if errors.empty?

      { type: "calculation_error", blocking: true, message: errors.join(" ") }
    end

    def needs_review_card
      calendar = @context.calendar
      return unless calendar&.needs_review?

      answered = @context.slot[:basis] == "staff_decision" ? @context.slot[:decision_id] : nil
      # It blocks only a run with a scheduled-loan line waiting on the
      # answer, as approve and commit do; otherwise it is informational.
      waiting = loan_lines.any? { |entry| entry[:line]&.needs_review? }
      name = month.strftime("%B")
      card = {
        type: "needs_review", blocking: answered.nil? && waiting, answered_by_decision_id: answered, reason: calendar.reason,
        rows: calendar.rows_json,
        question: "Is this payroll #{name}'s scheduled loan payday (the second payday of #{name}, or the only one)?",
        message: "#{name}'s scheduled loan payday needs review on this payroll. Answer it on the run board.",
        actions: %w[scheduled_payday not_scheduled_payday]
      }
      uncreated = calendar.detail[:uncreated_period_ends]
      if uncreated.present?
        card[:uncreated_period_ends] = uncreated
        card[:create_first] = "Create the payroll for the period ending #{short(Date.iso8601(uncreated.first))} with its pay date, and this question goes away."
      end
      if (year_end = calendar.detail[:year_end])
        card[:year_end] = year_end.merge(question: year_end_question(year_end))
        card[:actions] = [ "create_draft_payroll" ] + card[:actions]
      end
      card
    end

    def year_end_question(year_end)
      scheduled = Date.iso8601(year_end[:scheduled_on])
      proposed = Date.iso8601(year_end[:proposed_on])
      closure = year_end[:closure].to_s
      why = closure.in?(Date::DAYNAMES) ? "is a #{closure}" : "is a bank holiday"
      period = "#{Date.iso8601(year_end[:period_start]).strftime('%b %-d')}–#{Date.iso8601(year_end[:period_end]).strftime('%-d')}"
      "#{long(scheduled)} #{why}. Will the #{period} payroll be paid on #{weekday(scheduled)} (#{scheduled.year} W-2) or " \
        "#{weekday(proposed)} (#{proposed.year} W-2)?"
    end

    def duplicate_card
      calendar = @context.calendar
      return unless calendar&.duplicate_period?

      messages = calendar.detail[:duplicates].map do |duplicate|
        ids = duplicate[:pay_period_ids].map { |id| "##{id}" }
        "Two regular payrolls cover the period ending #{short(Date.iso8601(duplicate[:period_end]))} (#{ids.to_sentence}). Delete or void one."
      end
      { type: "duplicate_period", blocking: true, message: messages.join(" "), duplicates: calendar.detail[:duplicates] }
    end

    def already_recorded_card
      entries = blocked("already_recorded")
      return if entries.empty?

      run = due_run(entries.map { |entry| entry[:loan].id }, month)
      name = month.strftime("%B")
      { type: "already_recorded", blocking: true, loans: loan_refs(entries), recorded_pay_period_id: run&.id,
        recorded_pay_date: run&.pay_date&.iso8601,
        message: "#{name}'s scheduled loan deduction was already recorded on the #{run ? short(run.pay_date) : 'earlier'} payroll. " \
          "This payroll would also be #{name}'s scheduled payday.",
        # "No scheduled installment" only when it skips no loan's month.
        actions: %w[change_pay_date void_and_redo] + (@context.already_recorded_on_run? ? %w[not_scheduled_payday] : []) }
    end

    def later_month_card
      entries = blocked("later_month_recorded")
      return if entries.empty?

      # The same dues RunContext blocks on: from a committed, non-voided run.
      later = EmployeeLoanScheduleEntry.where(entry_type: "due", employee_loan_id: entries.map { |entry| entry[:loan].id })
        .where("due_month > ?", month).where.not(pay_period_id: @pay_period.id)
        .where(pay_period_id: PayPeriod.where(company_id: @pay_period.company_id, status: "committed")
          .where("correction_status IS DISTINCT FROM 'voided'").select(:id))
        .includes(:pay_period).order(:due_month, :id).first
      run = later&.pay_period
      label = run ? short(run.pay_date) : "later"
      { type: "later_month_recorded", blocking: true, loans: loan_refs(entries), recorded_pay_period_id: run&.id,
        recorded_pay_date: run&.pay_date&.iso8601,
        message: "#{later&.due_month&.strftime('%B') || 'A later month'}'s scheduled loan deduction was already recorded on the #{label} payroll. " \
          "Commit payrolls in pay-date order: void the #{label} payroll and redo it after this one, or correct this payroll's pay date.",
        actions: %w[void_and_redo change_pay_date] }
    end

    def missed_cards
      by_month = Hash.new { |hash, key| hash[key] = [] }
      loan_lines.each do |entry|
        next unless entry[:line]

        Array(entry[:line].missed).each { |missed| by_month[[ missed["month"], missed["slot_pay_date"] ]] << entry.merge(missed: missed) }
      end
      by_month.sort.map do |(missed_month, slot_pay_date), entries|
        uncovered = entries.reject { |entry| entry[:missed]["covered"] }
        name = Date.iso8601(missed_month).strftime("%B")
        listed = uncovered.presence || entries
        people = listed.map do |entry|
          "#{entry[:loan].employee.full_name} (#{entry[:loan].name} #{LoanSchedules.money(entry[:missed]['amount'])})"
        end
        {
          type: "missed_month", blocking: uncovered.any?, month: missed_month, slot_pay_date: slot_pay_date,
          message: "#{name}'s scheduled payday was #{short(Date.iso8601(slot_pay_date))}, and #{name}'s loan installment " \
            "wasn't taken for #{people.size == 1 ? 'this employee' : 'these employees'}: #{people.join(', ')}.",
          action_label: "Take #{name}'s installment on this payroll",
          loans: listed.map do |entry|
            { employee_loan_id: entry[:loan].id, employee_id: entry[:loan].employee_id, employee_name: entry[:loan].employee.full_name,
              loan_name: entry[:loan].name, amount: entry[:missed]["amount"], covered: entry[:missed]["covered"],
              decision_id: entry[:missed]["decision_id"] }
          end,
          covers: uncovered.map { |entry| { employee_loan_id: entry[:loan].id, month: missed_month } },
          actions: uncovered.any? ? %w[take_missed_month] : []
        }
      end
    end

    def collect_payload
      decision = @context.decisions.find { |candidate| candidate.decision == "collect_carried_on_run" }
      {
        available: @context.collect_allowed?,
        active_decision_id: decision&.id,
        applied: @context.slot[:status] == "collect_only",
        carried: loan_lines.filter_map do |entry|
          line = entry[:line]
          next unless line&.carried_in.to_d.positive?

          { employee_loan_id: entry[:loan].id, employee_name: entry[:loan].employee.full_name, loan_name: entry[:loan].name,
            amount: format("%.2f", line.carried_in) }
        end
      }
    end

    # §6.3: a correction run whose source took scheduled loan deductions,
    # anywhere up its correction chain (a correction of a correction).
    def correction_notice
      return unless @pay_period.correction_status == "correction" && @pay_period.source_pay_period_id

      chain = CorrectionChain.ancestor_ids(@pay_period)
      reversed = EmployeeLoanScheduleEntry.where(entry_type: "payment_reversal", pay_period_id: chain)
      return unless reversed.exists?

      next_payday = reversed.includes(:employee_loan).first&.employee_loan&.then { |loan| NextPayday.for(loan, after: @pay_period) }
      "The payroll this corrects took scheduled loan deductions. They will carry to " \
        "#{next_payday ? short(next_payday, year: true) : 'the next scheduled payday'} unless you collect them on this run."
    end

    def decisions_payload
      ignored = @context.ignored_decisions.map(&:id)
      PayPeriodLoanScheduleDecision.where(pay_period_id: @pay_period.id).includes(:decided_by, :revoked_by).order(:id).map do |decision|
        {
          id: decision.id, decision: decision.decision, covers: decision.covers, reason: decision.reason,
          decided_by: decision.decided_by&.name, created_at: decision.created_at.iso8601,
          revoked_at: decision.revoked_at&.iso8601, revoked_by: decision.revoked_by&.name, revoke_reason: decision.revoke_reason,
          applied: decision.active? && !ignored.include?(decision.id)
        }
      end
    end

    def lines_payload
      saved = PayrollItemLoanScheduleLine.where(pay_period_id: @pay_period.id).index_by { |line| [ line.payroll_item_id, line.employee_loan_id ] }
      loan_lines.filter_map do |entry|
        line = entry[:line]
        next unless line

        record = saved[[ entry[:item].id, entry[:loan].id ]]
        {
          payroll_item_id: entry[:item].id, employee_id: entry[:item].employee_id, employee_name: entry[:loan].employee.full_name,
          employee_loan_id: entry[:loan].id, loan_name: entry[:loan].name, slot_status: line.slot_status,
          blocked_reason: line.blocked_reason, scheduled_amount: format("%.2f", line.scheduled_amount),
          missed: line.missed, missed_amount: format("%.2f", line.missed_amount), carried_in: format("%.2f", line.carried_in),
          carried_from: line.carried_from, target: format("%.2f", line.target),
          taken: record && format("%.2f", record.taken), calculated: record.present?,
          stale: record.present? && !committed? && Line.from_record(record).comparable != line.comparable
        }
      end
    end

    def blocked(reason)
      loan_lines.select { |entry| entry[:line]&.blocked_reason == reason }
    end

    def loan_refs(entries)
      entries.map do |entry|
        { employee_loan_id: entry[:loan].id, employee_id: entry[:loan].employee_id, employee_name: entry[:loan].employee.full_name,
          loan_name: entry[:loan].name }
      end
    end

    def due_run(loan_ids, due_month)
      EmployeeLoanScheduleEntry.where(entry_type: "due", employee_loan_id: loan_ids, due_month: due_month)
        .where.not(pay_period_id: @pay_period.id).includes(:pay_period).order(:id).first&.pay_period
    end

    def short(date, year: false)
      year ? date.strftime("%b %-d, %Y") : date.strftime("%b %-d")
    end

    def long(date)
      date.strftime("%b %-d, %Y")
    end

    def weekday(date)
      date.strftime("%a %b %-d, %Y")
    end
  end
end
