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
    # It would be their own raise, or a staff member deciding their own.
    class OwnRaise < Refused; end

    LINK = "payroll_files"
    WAITING = "waiting"
    SET_UP = "set_up"
    DECIDED = [ "approved", "declined", SET_UP ].freeze
    REASON_LIMIT = 1_000

    def self.key(row, period_start:)
      Digest::SHA256.hexdigest(ChangeRows.raise_key(row, period_start: period_start).to_json)[0, 32]
    end

    # Everything that writes a client's hours or pay to a payroll waits until
    # each raise on that payday's files is decided, whichever files staff use,
    # so the paychecks have the new pay.
    def self.refuse_import_while_waiting!(pay_run, *periods)
      message = import_refusal(pay_run, *periods)
      raise ArgumentError, message if message
    end

    def self.import_refusal(pay_run, *periods)
      names = (pay_run.client_submission_periods | periods).flat_map { |period| new(period: period).waiting_names }.uniq
      "Approve or decline every raise the client asked for before importing. Still to decide: #{names.to_sentence}." if names.any?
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

    def waiting_names = waiting.map { |row| employees[row["employee_id"]].full_name }

    # What the client is told about each raise they sent, by row key.
    def answers
      asked.filter_map do |row|
        next [ key(row), { status: SET_UP } ] if state(row) == SET_UP

        request = decision(row)
        next unless request

        answer = { status: request.approved? ? "approved" : "declined" }
        answer[:starts_on] = request.applied_effective_on if request.approved?
        answer[:reason] = request.review_notes if request.rejected?
        [ key(row), answer ]
      end.to_h
    end

    # The rate a client's hours were sent with is out of date only because
    # their own raise, in the same files, moved that job from the rate they saw
    # to the one payroll uses now.
    def explains_rate?(hours, rate)
      asked.any? do |row|
        request = decision(row) if row["employee_id"] == hours["employee_id"] && row["wage_unit"] == RaisePay::HOURLY
        request&.approved? && rates_written(request).any? do |job|
          job.values_at(:id, :from, :to) == [ hours["employee_wage_rate_id"]&.to_i, hours["wage_rate"].to_d * 100, rate.to_d * 100 ]
        end
      end
    end

    # Each person is saved on their own: a refusal leaves that person as they
    # were and never touches the others.
    def approve!(choice)
      decide(choice, "approved") do |raises, row, employee, run, drafts|
        starts_on = raises.start_date!(choice[:starts_on].presence || raises.requested_on(row))
        request = raises.build(row, employee)
        unless (raises.warnings(row, request, starts_on).pluck(:key) - Array(choice[:seen_warnings]).map(&:to_s)).empty?
          raise Refused, CHANGED
        end
        begin
          raises.save!(request, row)
          request.apply!(actor: @actor, effective_on: starts_on.iso8601, seen_warnings: Array(choice[:seen_warnings]).map(&:to_s),
            raise_plan_revision: choice[:raise_plan_revision].to_s, raise_job_ids: choice[:raise_job_ids])
        rescue EmployeeChangeRequest::WarningsChanged
          raise Refused, CHANGED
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
    # be approved, for example because the person has left or the login that
    # sent it was removed.
    def decline!(choice)
      reason = choice[:reason].to_s.strip
      decide(choice, "declined") do |raises, row, employee|
        raise Refused, "Write a reason the client can read." if reason.blank?
        raise Refused, "Keep the reason under #{REASON_LIMIT} characters." if reason.length > REASON_LIMIT

        request = raises.plain_request(row, employee)
        raises.save!(request, row)
        request.reject!(actor: @actor, review_notes: reason)
        audit!(request, "reject")
        "#{employee.full_name}'s raise is declined. The client can see why."
      end
    end

    # Someone already changed this person's pay on their own page, so approving
    # can't write it. Staff say it's done, or that it isn't after all. Nobody's
    # pay changes here. The same tick as a deduction staff set up by hand.
    def set_up!(choice, done: true)
      decide(choice, done ? SET_UP : WAITING) do |raises, row, employee|
        raises.refuse_own_decision!(raises.plain_request(row, employee)) if @actor
        if done && !raises.changed_by_hand?(row, employee)
          raise Refused, "#{employee.full_name}'s pay hasn't changed on their page since the client sent this. Change it there first, or approve or decline it here."
        end

        pay = RaisePay.now(employee, [ @period.end_date, Date.iso8601(raises.requested_on(row)) ].max)
        HandChanges.tick!(@period, key: choice[:key].to_s, done: done, actor: @actor, change: ChangeRows::LABELS["wage_change"], request_context: @request_context,
          employee: { id: employee.id, name: employee.full_name }, revision: @submission.revision, asked_for: row["new_wage"], paid: pay && RaisePay.words(pay[:amount], pay[:per]))
        done ? "#{employee.full_name}'s raise is marked as set up on their page." : "#{employee.full_name}'s raise is back on the list to decide."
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

    # The version that first asked for this raise; the ones after it only carry
    # it along with another answer.
    def sender(row) = asked_in(row).first

    def sender!(row)
      sender(row)&.submitted_by || raise(Refused, "The login that sent this raise has been removed, so nobody can be recorded as asking for it. " \
        "Ask the client to take it off, send, then add it again. Or decline it.")
    end

    # The request as the client would have made it on the person's page, not
    # saved yet. Raises Refused with why it can't be approved.
    def build(row, employee)
      if (waiting = ClientPeopleRequest.waiting_summary(employee))
        raise OtherChangeWaiting, "Another change from #{waiting[:requested_by_name]} is already waiting for #{employee.full_name}. Decide that one in Change requests first."
      end

      compensation = employee.payroll_compensation_on(PayrollBusinessClock.today)
      asked, now = ChangeRows.raise_per(row), RaisePay.per(compensation)
      request = ClientPeopleRequest.new(employee: employee, actor: sender!(row), company: employee.company, attributes: {
        kind: "raise", pay_rate: row["new_wage"], requested_effective_on: requested_on(row), note: row["note"].to_s.first(ClientPeopleRequest::NOTE_LIMIT)
      }).build_raise
      unless RaisePay.unit(compensation) == row["wage_unit"]
        raise Refused, "The client sent #{row['wage_unit'] == RaisePay::HOURLY ? 'an hourly amount' : 'an amount that isn’t hourly'}, " \
          "and that isn’t how #{employee.full_name} is paid. Ask the client what they meant, or decline it."
      end
      if asked && asked != now
        raise Refused, "The client asked for #{RaisePay.words(row['new_wage'], asked)}, and #{employee.full_name} is now paid #{RaisePay.paid_words(now)}. " \
          "Ask the client what they meant, or decline it."
      end
      refuse_own_decision!(request) if @actor
      request
    rescue ClientPeopleRequest::Refused => error
      if error.code == "own_record"
        raise OwnRaise, "#{sender!(row).name.presence || 'The client'} asked for their own raise. Someone else at the client has to ask for it: " \
          "they take it off the list, send, then add it again. Or decline it."
      end

      raise Refused, error.message
    rescue EmployeeProfileIdentity::LinkCheckUnavailable => error
      raise Refused, error.message
    end

    # The client's row as a request that only records a decision: nothing here
    # checks whether it could be approved.
    def plain_request(row, employee)
      EmployeeChangeRequest.new(company: employee.company, employee: employee, requested_by: sender(row)&.submitted_by, request_kind: "update",
        requested_effective_on: requested_on(row), request_notes: row["note"].presence,
        proposed_changes: { "pay_rate" => row["new_wage"].to_d.to_f },
        original_values: { "pay_rate" => employee.default_payroll_rate_on(PayrollBusinessClock.today).to_d.to_f })
    end

    def refuse_own_decision!(request)
      return unless request.same_person_reviewer?(@actor)

      raise OwnRaise, "This looks like your own record, or a raise you sent, so someone else has to decide it."
    end

    # What staff have to see before approving, on top of the pay itself.
    def warnings(row, request, starts_on)
      list = EmployeeChangeRequestApprovalCheck.new(request, effective_on: starts_on.iso8601, payday: @period).warnings
      return list if ChangeRows.raise_per(row)

      now = RaisePay.per(request.employee.payroll_compensation_on(PayrollBusinessClock.today))
      [ { code: "amount_unclear", key: "amount_unclear:#{now}", message: "The files don’t say if #{RaisePay.words(row['new_wage'], nil)} is for a year or a payday. " \
        "#{request.employee.full_name} is paid #{RaisePay.paid_words(now)} now, so approving pays them #{RaisePay.words(row['new_wage'], now)}. Tick it only if that’s right." } ] + list
    end

    # Their pay was changed some other way after the client asked, or is
    # already the new amount from another day.
    def changed_by_hand?(row, employee)
      now = RaisePay.now(employee)
      return true if now && now[:unit] == row["wage_unit"] && now[:amount].to_d == row["new_wage"].to_d

      (employee.employee_compensation_changes.to_a + employee.employee_wage_rate_versions.to_a).any? { |change| changed_since_asked?(row, change) }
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
      elsif set_up_tick(row) then SET_UP
      elsif already_paid?(row) then "already_paid"
      else WAITING
      end
    end

    # What is on record for a raise somebody already decided.
    def recorded(row)
      if state(row) == SET_UP
        tick = set_up_tick(row)
        return "#{tick.user&.name || tick.actor_name || 'Someone'} already marked this raise as set up on their page."
      end
      request = decision(row)
      who = request.reviewed_by&.name || "Someone"
      return "#{who} already declined this raise: #{request.review_notes}" if request.rejected?

      starts_on = request.applied_effective_on
      "#{who} already approved this raise#{", starting #{EmployeeChangeRequestApprovalCheck.day(Date.iso8601(starts_on))}" if starts_on}."
    end

    private

    CHANGED = "What approving this changes is different now. Check it again, then approve."
    private_constant :CHANGED

    def company_id = @period.company_id

    def key(row) = self.class.key(row, period_start: @period.start_date)

    def asked
      @asked ||= Array(@submission&.change_rows).select { |row| row["kind"] == "wage_change" }.uniq { |row| key(row) }
    end

    def employees
      @employees ||= Employee.where(company_id: company_id, id: asked.pluck("employee_id")).with_compensation_history.includes(:company).index_by(&:id)
    end

    # Raises from this period's files that staff decided, oldest first.
    def decided
      @decided ||= EmployeeChangeRequest.for_company(company_id).where(status: %i[approved rejected])
        .where("original_values -> ? ->> 'period_id' = ?", LINK, @period.id.to_s).includes(:employee, :reviewed_by).order(:id).to_a
    end

    def link_key(request) = request.original_values.dig(LINK, "key")

    # The versions in a row, oldest first, that ask for this raise, up to the
    # one shown here. Taking it off and putting it back is asking again.
    def asked_in(row)
      @versions ||= @period.submissions.where(revision: ..@submission.revision).includes(:submitted_by).sort_by { |version| -version.revision }
      (@asked_in ||= {})[key(row)] ||= @versions
        .take_while { |version| version.change_rows.any? { |sent| sent["kind"] == "wage_change" && key(sent) == key(row) } }.reverse
    end

    # Whether this is still the same ask staff said no to, or ticked, in this
    # version. An approval always stands: their pay went up.
    def same_ask?(row, revision) = revision.present? && sender(row).present? && revision.to_i >= sender(row).revision

    # Staff can also change a saved pay record in place, so when it was last
    # saved counts, not when it was made.
    def changed_since_asked?(row, change)
      asked_at = sender(row)&.submitted_at
      change.present? && asked_at.present? && change.source != "backfill" && change.updated_at >= asked_at
    end

    # The decision that still answers this row. One for a different amount or
    # date, approved later and no longer asked for, reopens it.
    def decision(row)
      last = decided.reverse.find do |request|
        link_key(request) == key(row) && (request.approved? || same_ask?(row, request.original_values.dig(LINK, "revision")))
      end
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

    # They have the new pay on every day it was asked for in this payday (or on
    # the day it starts, when that's later), no job was left on the old pay, and
    # no other job went to some other pay. Anything less is for staff to look at.
    def already_paid?(row)
      employee = employees[row["employee_id"]]
      first = [ Date.iso8601(requested_on(row)), @period.start_date ].max
      last = [ first, @period.end_date ].max
      changes = pay_change_days(employee)
      [ first, *changes.select { |day| day > first && day <= last }, last ].uniq.all? do |day|
        paid = RaisePay.now(employee, day)
        paid && paid[:unit] == row["wage_unit"] && paid[:per] == (ChangeRows.raise_per(row) || paid[:per]) &&
          paid[:amount].to_d == row["new_wage"].to_d && !job_left_behind?(employee, day, paid[:amount].to_d, changes) &&
          !job_changed_otherwise?(row, employee, day)
      end
    end

    # A job still at the rate the main one had before it went up.
    def job_left_behind?(employee, day, amount, changes)
      return false unless (main = employee.primary_wage_rate_on(day))

      before = changes.select { |change| change <= day }.sort.reverse_each
        .filter_map { |change| employee.default_payroll_rate_on(change - 1)&.to_d }.find { |rate| rate != amount }
      before.present? && employee.wage_rates_on(day).any? { |job| job.id != main.id && job.rate.to_d == before }
    end

    # Another job whose pay changed after the client asked, to something else.
    def job_changed_otherwise?(row, employee, day)
      main = employee.primary_wage_rate_on(day)
      employee.wage_rates_on(day).any? do |job|
        job.id != main.id && job.rate.to_d != row["new_wage"].to_d && changed_since_asked?(row, employee.wage_rate_version_for(job, day))
      end
    end

    def pay_change_days(employee)
      (employee.employee_compensation_changes.to_a + employee.employee_wage_rate_versions.to_a)
        .flat_map { |change| [ change.effective_on, change.ends_on&.next_day ] }.compact.uniq
    end

    def set_up_tick(row)
      @ticks ||= HandChanges.ticks(@period)
      tick = @ticks[key(row)]
      tick if tick&.action == HandChanges::DONE && same_ask?(row, tick.metadata["revision"])
    end

    # Each job an approved raise wrote, in cents; id nil is the regular pay
    # rate of someone with no saved job.
    def rates_written(request)
      jobs = Array(request.direct_changes_applied.to_h["wage_rates"]).map { |job| { id: job["id"], from: job["from_cents"], to: job["to_cents"] } }
      return jobs if jobs.any?

      [ { id: nil, from: request.original_values["pay_rate"].to_d * 100, to: request.proposed_changes["pay_rate"].to_d * 100 } ]
    end

    def present(row, typed_start)
      employee = employees[row["employee_id"]]
      result = { key: key(row), employee_id: row["employee_id"], employee_name: employee&.full_name, state: state(row), new_pay: row["new_wage"],
        requested_on: requested_on(row), note: row["note"].presence }
      result[:per] = ChangeRows.raise_per(row)
      return result.compact unless employee

      if state(row) == SET_UP
        tick = set_up_tick(row)
        result.merge!(decided_by: tick.user&.name || tick.actor_name, decided_at: tick.created_at)
      elsif (request = decision(row))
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
      request = build(row, employee)
      plan = EmployeeChangeRequestApprovalCheck.new(request, effective_on: starts_on).raise_plan
      finished, warnings = warnings(row, request, Date.iso8601(starts_on)).partition { |warning| warning[:code] == "finished_covers_part" }
      refusal = finished.first&.fetch(:message) || plan.main[:refusal]
      { starts_on: starts_on, raise_plan: plan.review_payload, warnings: warnings, lower: plan.main[:to_cents] < plan.main[:from_cents],
        refusal: refusal, can_mark_set_up: (true if refusal && changed_by_hand?(row, employee)) }
    rescue Refused => error
      set_up = error.instance_of?(Refused) && changed_by_hand?(row, employee)
      { refusal: error.message, other_change: error.is_a?(OtherChangeWaiting), can_mark_set_up: (true if set_up) }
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

    # outcome: the state this decision leaves. Pressing again is fine; hearing
    # "saved" when somebody else decided it the other way is not.
    def decide(choice, outcome)
      message = with_locks do |run, drafts|
        raises = self.class.new(period: @period, actor: @actor)
        row = raises.row_for(choice[:employee_id], choice[:key])
        raise Refused, "The client changed this since the list loaded. Check it again." unless row

        employee = Employee.find_by(id: row["employee_id"], company_id: company_id)
        state = raises.state(row)
        undoing = state == SET_UP && outcome == WAITING
        next raises.recorded(row) if state == outcome && state != WAITING
        raise Refused, raises.recorded(row) if state.in?(DECIDED) && !undoing
        raise Refused, "They’re already paid this, so there’s nothing to decide." unless state == WAITING || undoing
        next "This raise is on the list to decide." if state == outcome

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
