# frozen_string_literal: true

module PayrollSubmissions
  # "Raises the client asked for": staff approve or decline each raise on a
  # period's payroll files before importing.
  #
  # A decision here is an ordinary EmployeeChangeRequest, made and decided in
  # one step from the client's row, so the pay is written, checked, recorded
  # and announced exactly as a raise from "Ask for a raise". The request keeps
  # which files and which row it came from (original_values["payroll_files"]),
  # and that is what stops a second press, a second import or a new version of
  # the client's answers from raising anyone twice.
  class Raises
    # Why one raise can't be approved, or a decision can't be saved.
    class Refused < StandardError; end
    # Another change for this person has to be decided first.
    class OtherChangeWaiting < Refused; end

    LINK = "payroll_files"
    WAITING = "waiting"
    REASON_LIMIT = 1_000

    def self.key(row, period_start:)
      Digest::SHA256.hexdigest(ChangeRows.raise_key(row, period_start: period_start).to_json)[0, 32]
    end

    # recheck_access: called with the locked company before each decision.
    def initialize(period:, submission: nil, actor: nil, pay_run: nil, request_context: {}, expected_organization_id: nil, recheck_access: nil)
      @period = period
      @submission = submission || period.current_submission
      @actor = actor
      @pay_run = pay_run
      @request_context = request_context
      @expected_organization_id = expected_organization_id
      @recheck_access = recheck_access
    end

    # Every raise in the client's latest answers with where it stands and, for
    # one still waiting, what approving it would do. starts_on: another start
    # date staff are trying, by employee id.
    def list(starts_on: {})
      { rows: asked.map { |row| present(row, starts_on[row["employee_id"]].presence) }, removed: removed, waiting: waiting.size }
    end

    def waiting
      asked.select { |row| state(row) == WAITING }
    end

    # Whether there is anything to show staff.
    def any? = asked.any? || removed.any?

    # Importing waits until every raise is approved or declined, so the
    # paychecks it makes use the new pay.
    def refuse_import_while_waiting!
      names = waiting.map { |row| employees[row["employee_id"]].full_name }
      return if names.empty?

      raise ArgumentError, "Approve or decline every raise the client asked for before importing. Still to decide: #{names.to_sentence}."
    end

    # What the client is told about each raise they sent, by row key.
    def answers
      asked.filter_map do |row|
        request = decision(row)
        next unless request

        answer = { status: request.approved? ? "approved" : "declined" }
        answer[:starts_on] = request.applied_effective_on if request.approved?
        answer[:reason] = request.review_notes if request.rejected?
        [ key(row), answer ]
      end.to_h
    end

    # The rate a client's hours were sent with is out of date only because
    # their own raise, in the same files, is now on payroll.
    def explains_rate?(employee_id, rate)
      asked.any? do |row|
        row["employee_id"] == employee_id && row["wage_unit"] == RaisePay::HOURLY && row["new_wage"].to_d == rate.to_d &&
          state(row).in?(%w[approved already_paid])
      end
    end

    # Each person is saved on their own: a refusal leaves that person as they
    # were and never touches the others.
    def approve!(choice)
      decide(choice) do |raises, row, employee, run, drafts|
        starts_on = raises.start_date!(choice[:starts_on].presence || raises.requested_on(row))
        request = raises.build(row, employee)
        begin
          raises.save!(request, row)
          request.apply!(actor: @actor, effective_on: starts_on.iso8601, seen_warnings: Array(choice[:seen_warnings]).map(&:to_s),
            raise_plan_revision: choice[:raise_plan_revision].to_s, raise_job_ids: choice[:raise_job_ids])
        rescue EmployeeChangeRequest::WarningsChanged
          raise Refused, "What approving this changes is different now. Check it again, then approve."
        rescue EmployeeChangeRequest::NoLongerApplies, EmployeeCompensationChangeService::Error => error
          message = EmployeeChangeRequestApprovalCheck.error_message(error, request, effective_on: starts_on.iso8601)
          raise Refused, message.delete_prefix("Nothing was changed. ")
        end
        audit!(request, "approve", effective_on: request.applied_compensation_effective_on&.iso8601,
          wage_rates: Array(request.direct_changes_applied.to_h["wage_rates"]).presence)
        paycheck = RaisePaycheck.new(run: run, employee: employee, actor: @actor, drafts: drafts).work_out_again!
        [ "#{employee.full_name}'s raise is approved.", paycheck ].compact.join(" ")
      end
    end

    # The client sees the reason. It works even when the raise could no longer
    # be approved, for example because the person has left.
    def decline!(choice)
      reason = choice[:reason].to_s.strip
      decide(choice) do |raises, row, employee|
        raise Refused, "Write a reason the client can read." if reason.blank?
        raise Refused, "Keep the reason under #{REASON_LIMIT} characters." if reason.length > REASON_LIMIT

        request = EmployeeChangeRequest.new(company: employee.company, employee: employee, requested_by: raises.sender!, request_kind: "update",
          requested_effective_on: raises.requested_on(row), request_notes: row["note"].presence,
          proposed_changes: { "pay_rate" => row["new_wage"].to_d.to_f },
          original_values: { "pay_rate" => employee.default_payroll_rate_on(PayrollBusinessClock.today).to_d.to_f })
        raises.save!(request, row)
        request.reject!(actor: @actor, review_notes: reason)
        audit!(request, "reject")
        "#{employee.full_name}'s raise is declined. The client can see why."
      end
    end

    # The steps below run on a fresh copy read under the locks (see decide).

    def row_for(employee_id, key)
      asked.find { |row| row["employee_id"].to_s == employee_id.to_s && key(row) == key.to_s }
    end

    def requested_on(row)
      row["effective_date"].presence || @period.start_date.iso8601
    end

    def start_date!(value)
      Date.iso8601(value.to_s)
    rescue Date::Error
      raise Refused, "Choose the date this raise starts."
    end

    def sender!
      @submission.submitted_by || raise(Refused, "The login that sent these files has been removed, so nobody can be recorded as asking for this. " \
        "Ask the client to send the raise again.")
    end

    # The request as the client would have made it on the person's page, not
    # saved yet. Raises Refused with why it can't be approved.
    def build(row, employee)
      if (waiting = ClientPeopleRequest.waiting_summary(employee))
        raise OtherChangeWaiting, "Another change from #{waiting[:requested_by_name]} is already waiting for #{employee.full_name}. Decide that one in Change requests first."
      end

      request = ClientPeopleRequest.new(employee: employee, actor: sender!, company: employee.company, attributes: {
        kind: "raise", pay_rate: row["new_wage"], requested_effective_on: requested_on(row), note: row["note"].to_s.first(ClientPeopleRequest::NOTE_LIMIT)
      }).build_raise
      unless RaisePay.unit(employee.payroll_compensation_on(PayrollBusinessClock.today)) == row["wage_unit"]
        raise Refused, "The client sent #{row['wage_unit'] == RaisePay::HOURLY ? 'an hourly amount' : 'an amount that isn’t hourly'}, " \
          "and that isn’t how #{employee.full_name} is paid. Ask the client what they meant, or decline it."
      end
      if @actor && request.same_person_reviewer?(@actor)
        raise Refused, "This looks like your own record, or a raise you sent, so someone else has to decide it."
      end
      request
    rescue ClientPeopleRequest::Refused => error
      raise Refused, "#{sender!.name.presence || 'The client'} asked for their own raise. Someone else at the client has to ask for it." if error.code == "own_record"

      raise Refused, error.message
    rescue EmployeeProfileIdentity::LinkCheckUnavailable => error
      raise Refused, error.message
    end

    def save!(request, row)
      request.original_values = request.original_values.merge(LINK => {
        "period_id" => @period.id, "submission_id" => @submission.id, "revision" => @submission.revision, "key" => key(row)
      })
      EmployeeChangeRequest.transaction(requires_new: true) { request.save! }
    rescue ActiveRecord::RecordNotUnique
      raise OtherChangeWaiting, "Another change is already waiting for #{request.employee.full_name}. Decide that one in Change requests first."
    end

    def state(row)
      @states ||= {}
      @states[key(row)] ||= if employees[row["employee_id"]].nil? then "gone"
      elsif (request = decision(row)) then request.approved? ? "approved" : "declined"
      elsif already_paid?(row) then "already_paid"
      else WAITING
      end
    end

    private

    def company_id = @period.company_id

    def key(row) = self.class.key(row, period_start: @period.start_date)

    def asked
      @asked ||= Array(@submission&.change_rows).select { |row| row["kind"] == "wage_change" }.uniq { |row| key(row) }
    end

    def employees
      @employees ||= Employee.where(company_id: company_id, id: asked.pluck("employee_id")).includes(:company).index_by(&:id)
    end

    # Raises from this period's files that staff decided, oldest first.
    def decided
      @decided ||= EmployeeChangeRequest.for_company(company_id).where(status: %i[approved rejected])
        .where("original_values -> ? ->> 'period_id' = ?", LINK, @period.id.to_s).includes(:employee, :reviewed_by).order(:id).to_a
    end

    def link_key(request) = request.original_values.dig(LINK, "key")

    # The decision that still answers this row. One for a different amount or
    # date, approved later and no longer asked for, reopens it.
    def decision(row)
      last = decided.reverse.find { |request| link_key(request) == key(row) }
      last unless last && earlier_approval(row, after: last.id)
    end

    # What staff approved for this person that the client doesn't ask for now.
    def earlier_approval(row, after: 0)
      asked_keys = asked.map { |other| key(other) }
      decided.reverse.find do |request|
        request.approved? && request.id > after && request.employee_id == row["employee_id"] && asked_keys.exclude?(link_key(request))
      end
    end

    # The pay this payday uses: on the period's last day, or on the raise's
    # own start date when that comes later.
    def paid_for_period(employee, from: nil)
      RaisePay.now(employee, [ from, @period.end_date ].compact.max)
    end

    def already_paid?(row)
      paid = paid_for_period(employees[row["employee_id"]], from: Date.iso8601(requested_on(row)))
      paid.present? && paid[:unit] == row["wage_unit"] && paid[:amount].to_d == row["new_wage"].to_d
    end

    def present(row, typed_start)
      employee = employees[row["employee_id"]]
      result = { key: key(row), employee_id: row["employee_id"], employee_name: employee&.full_name, state: state(row), new_pay: row["new_wage"],
        requested_on: requested_on(row), note: row["note"].presence }
      return result.merge(per: row["wage_unit"] == RaisePay::HOURLY ? "hour" : nil).compact unless employee

      result[:per] = RaisePay.per(employee.payroll_compensation_on(PayrollBusinessClock.today))
      if (request = decision(row))
        result.merge!(decided_by: request.reviewed_by&.name, decided_at: request.reviewed_at, reason: (request.review_notes if request.rejected?),
          starts_on: (request.applied_effective_on if request.approved?), jobs: applied_jobs(request))
      elsif state(row) == WAITING
        result.merge!(preview(row, employee, typed_start))
        if (before = earlier_approval(row))
          result[:approved_before] = { new_pay: format("%.2f", before.proposed_changes["pay_rate"].to_d), starts_on: before.applied_effective_on }
        end
      end
      result.compact
    end

    # What approving would do, worked out by the raise plan and the approval
    # check. refusal: why it can't be approved as it stands.
    def preview(row, employee, typed_start)
      starts_on = start_date!(typed_start || requested_on(row)).iso8601
      check = EmployeeChangeRequestApprovalCheck.new(build(row, employee), effective_on: starts_on)
      plan = check.raise_plan
      finished, warnings = check.warnings.partition { |warning| warning[:code] == "finished_covers_part" }
      { starts_on: starts_on, raise_plan: plan.review_payload, warnings: warnings, lower: plan.main[:to_cents] < plan.main[:from_cents],
        refusal: finished.first&.fetch(:message) || plan.main[:refusal] }
    rescue Refused => error
      { refusal: error.message, other_change: error.is_a?(OtherChangeWaiting) }
    end

    def applied_jobs(request)
      Array(request.direct_changes_applied.to_h["wage_rates"]).map { |job| job.slice("id", "label", "from_cents", "to_cents", "starts_on") }.presence if request.approved?
    end

    # Approved from an earlier version of the client's answers, then taken off
    # the list. Their pay stays as approved until staff change it.
    def removed
      asked_ids = asked.pluck("employee_id")
      decided.select(&:approved?).group_by(&:employee_id).except(*asked_ids).filter_map do |employee_id, requests|
        request = requests.last
        paid = paid_for_period(request.employee)
        next unless paid && paid[:amount].to_d == request.proposed_changes["pay_rate"].to_d

        { employee_id: employee_id, employee_name: request.employee.full_name, new_pay: paid[:amount], per: paid[:per], starts_on: request.applied_effective_on }
      end
    end

    def decide(choice)
      message = with_locks do |run, drafts|
        raises = self.class.new(period: @period, actor: @actor)
        row = raises.row_for(choice[:employee_id], choice[:key])
        raise Refused, "The client changed this since the list loaded. Check it again." unless row

        employee = Employee.find_by(id: row["employee_id"], company_id: company_id)
        state = raises.state(row)
        next "This one was already #{state}." if state.in?(%w[approved declined])
        raise Refused, "They’re already paid this, so there’s nothing to decide." unless state == WAITING

        yield raises, row, employee, run, drafts
      end
      { employee_id: choice[:employee_id].to_i, key: choice[:key].to_s, ok: true, message: message }
    rescue Refused => error
      refused(choice, error.message)
    rescue ActiveRecord::RecordInvalid => error
      refused(choice, error.record.errors.full_messages.to_sentence)
    end

    def refused(choice, message)
      { employee_id: choice[:employee_id].to_i, key: choice[:key].to_s, ok: false, message: message }
    end

    # Organization, company, pay run, then the client's period: the order
    # importing and calculating take them.
    def with_locks
      if @pay_run
        PayPeriodWorksheetDrafts.with_lock(@pay_run, actor: @actor, requires_new: true) do |drafts|
          @recheck_access&.call(@pay_run.company)
          @period.lock!
          yield @pay_run, drafts
        end
      else
        ModuleSwitch.with_open_locks(@period.company, [], expected_organization_id: @expected_organization_id, requires_new: true) do |locks|
          @recheck_access&.call(locks.fetch(:company))
          @period.lock!
          yield nil, nil
        end
      end
    end

    # The same entries as deciding a request on the Change requests page.
    def audit!(request, action, **metadata)
      AuditLog.record!(user: @actor, company_id: company_id, action: "employee_change_requests##{action}", record_type: "employee_change_requests",
        record_id: request.id, metadata: { employee_id: request.employee_id, payroll_submission_period_id: @period.id }.merge(metadata).compact,
        **@request_context.slice(:ip_address, :user_agent))
    end
  end
end
