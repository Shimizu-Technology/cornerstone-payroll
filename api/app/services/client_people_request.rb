# frozen_string_literal: true

# Piece 2b: in approval-first mode a client manager asks the firm for a raise,
# says someone left, or asks to bring someone back. Each becomes one pending
# EmployeeChangeRequest that staff approve through the status or compensation
# service (EmployeeChangeRequest#apply!).
#
# Callers hold the Company lock and have re-checked the manager's access under
# it (Client::EmployeeChangeRequestsController#create). Client-managed
# companies never come here: they keep their direct buttons.
class ClientPeopleRequest
  class Refused < StandardError
    attr_reader :code, :status, :field, :waiting

    def initialize(message, code:, status: :unprocessable_entity, field: nil, waiting: nil)
      @code = code
      @status = status
      @field = field
      @waiting = waiting
      super(message)
    end
  end

  KINDS = %w[raise termination rehire].freeze
  NOTE_LIMIT = 1_000
  MAX_DAYS_AHEAD = 366
  MAX_PAY = 1_000_000

  # The pending request that holds this worker's one place, for every client
  # manager of the company. No proposed values or notes: only what it is, who
  # sent it and when.
  def self.waiting_summary(employee)
    pending = EmployeeChangeRequest.for_company(employee.company_id).without_w4.pending
      .includes(:requested_by).find_by(employee_id: employee.id)
    return unless pending

    from_app = pending.requested_by_link_id.present?
    kind = if pending.termination? then "termination"
    elsif pending.rehire? then "rehire"
    elsif pending.raise_request? then "raise"
    elsif pending.profile_address? then "address"
    elsif pending.request_kind == "create" then "new_hire"
    else "update"
    end
    {
      id: pending.id, kind: kind, from_employee_app: from_app,
      requested_by_name: from_app ? employee.first_name : (pending.requested_by&.name.presence || "Someone at your company"),
      created_at: pending.created_at, requested_effective_on: pending.requested_effective_on
    }
  end

  def initialize(employee:, actor:, company:, attributes:, expected_lifecycle_mode: nil)
    @employee = employee
    @actor = actor
    @company = company
    @attributes = attributes.to_h.symbolize_keys
    @expected_lifecycle_mode = expected_lifecycle_mode.presence
  end

  def create!
    Current.prevent_view_as_side_effects!
    if Current.impersonated_session?
      raise Refused.new(ClientManagerPolicy.refusal_message(:impersonated), code: "client_manager_impersonated", status: :forbidden)
    end
    raise ArgumentError, "ClientPeopleRequest needs the company lock" unless ApplicationRecord.connection.transaction_open?

    kind = @attributes[:kind].to_s
    raise Refused.new("Choose what you're asking for.", code: "unknown_kind", field: :kind) unless KINDS.include?(kind)

    check_mode!
    refuse_own_record!

    @employee.lock!
    refuse_if_waiting!
    request = build(kind)
    begin
      EmployeeChangeRequest.transaction(requires_new: true) { request.save! }
    rescue ActiveRecord::RecordNotUnique => error
      raise unless error.cause&.result&.error_field(PG::Result::PG_DIAG_CONSTRAINT_NAME) == "idx_employee_change_requests_one_pending"

      refuse_if_waiting!
      raise
    end
    PortalNotifications.employee_change_submitted!(request)
    request
  end

  # The raise as it would be asked for, checked by the same rules as create!
  # and not saved. The raises list on the payroll files page checks each row
  # with this when the client sends, and staff approve what it builds
  # (PayrollSubmissions::Raises). Those files work in every company, so the
  # employee-settings mode isn't checked here.
  def build_raise(check_own_record: true)
    refuse_own_record! if check_own_record
    build("raise")
  end

  private

  def refuse_own_record!
    return unless EmployeeProfileIdentity.own_record_for_client_managed?(@employee, @actor)

    raise Refused.new("This is your own record. Someone else at your company has to ask for this.",
      code: "own_record", status: :forbidden)
  end

  def check_mode!
    mode = CompanyFeatures.for(@company).employee_lifecycle_mode
    if @expected_lifecycle_mode && mode != @expected_lifecycle_mode
      raise Refused.new("Your company's employee settings changed. Reload the page and try again.",
        code: "lifecycle_mode_changed", status: :conflict)
    end
    return unless CompanyFeatures.for(@company).client_managed_employee_lifecycle?

    raise Refused.new("Your company makes these changes itself. Use the buttons on the person's page.",
      code: "client_managed", status: :conflict)
  end

  def refuse_if_waiting!
    waiting = self.class.waiting_summary(@employee)
    return unless waiting

    who = waiting[:from_employee_app] ? "#{@employee.first_name}'s own address change from the employee app" : "A request from #{waiting[:requested_by_name]}"
    raise Refused.new("#{who} is already waiting for #{firm_name} for #{@employee.full_name}. " \
      "You can ask once #{firm_name} has finished it.", code: "request_waiting", status: :conflict, waiting: waiting)
  end

  def firm_name
    @company.organization&.name.presence || "your payroll firm"
  end

  def build(kind)
    date = parse_date!
    note = @attributes[:note].to_s.strip
    if note.length > NOTE_LIMIT
      raise Refused.new("Keep the note under #{NOTE_LIMIT} characters.", code: "invalid", field: :note)
    end

    proposed, original, request_kind, summary = case kind
    when "raise" then raise_payload(date)
    when "termination" then termination_payload(date)
    else rehire_payload(date)
    end
    EmployeeChangeRequest.new(
      company: @company, employee: @employee, requested_by: @actor, request_kind: request_kind,
      requested_effective_on: date, proposed_changes: proposed, original_values: original,
      direct_changes_applied: {}, request_notes: note.presence || summary
    )
  end

  def parse_date!
    value = @attributes[:requested_effective_on].to_s
    date = Date.iso8601(value) if value.match?(/\A\d{4}-\d{2}-\d{2}\z/)
    raise Refused.new("Enter the date.", code: "invalid", field: :requested_effective_on) unless date
    if date > PayrollBusinessClock.today + MAX_DAYS_AHEAD
      raise Refused.new("Choose a date within the next year.", code: "invalid", field: :requested_effective_on)
    end
    if @employee.hire_date && date < @employee.hire_date
      raise Refused.new("Choose a date on or after #{@employee.first_name}'s start date, #{day(@employee.hire_date)}.",
        code: "invalid", field: :requested_effective_on)
    end
    date
  rescue Date::Error
    raise Refused.new("Enter the date.", code: "invalid", field: :requested_effective_on)
  end

  def day(date) = EmployeeChangeRequestApprovalCheck.day(date)

  def raise_payload(date)
    unless @employee.status == "active" && !@employee.portal_pending_approval?
      raise Refused.new("#{@employee.full_name} isn't working here right now, so there's no pay to raise.", code: "not_active")
    end
    compensation = @employee.payroll_compensation_on(PayrollBusinessClock.today)
    if compensation.variable_salary?
      raise Refused.new("#{@employee.first_name}'s pay is set each payday. Put the new amount on the payday form.", code: "variable_pay")
    end
    current = @employee.default_payroll_rate_on(PayrollBusinessClock.today, compensation: compensation).to_d
    new_pay = begin
      BigDecimal(@attributes[:pay_rate].to_s).round(2)
    rescue ArgumentError, TypeError
      nil
    end
    unless new_pay&.positive? && new_pay < MAX_PAY
      raise Refused.new("Enter the new pay as a number, like 16.50.", code: "invalid", field: :pay_rate)
    end
    if new_pay == current.round(2)
      raise Refused.new("That's what #{@employee.first_name} is paid now.", code: "invalid", field: :pay_rate)
    end

    snapshot = EmployeeCompensationChangeService.snapshot(@employee, PayrollBusinessClock.today)
    proposed = { "pay_rate" => new_pay.to_f }
    # pay_basis is how they're paid now, checked again when staff approve.
    # It isn't a proposed change, so no screen shows it as one.
    original = { "pay_rate" => snapshot["pay_rate"].to_d.to_f,
                 "pay_basis" => snapshot.slice(*EmployeeChangeRequest::PAY_BASIS_KEYS) }
    primary = compensation.hourly_pay_basis? && @employee.primary_wage_rate_on(PayrollBusinessClock.today)
    if primary
      # Capture the main rate the client is asking to change. Staff check the
      # other jobs and choose their rates when they approve.
      rate = { "id" => primary.id, "label" => primary.label, "rate" => primary.rate.to_f,
               "is_primary" => primary.is_primary, "active" => primary.active }
      original["wage_rates"] = [ rate ]
      proposed["wage_rates"] = [ rate.merge("rate" => new_pay.to_f) ]
    end
    [ proposed, original, "update", "Asked for a raise starting #{day(date)}." ]
  end

  # A W-9 intake and a new hire still waiting (or turned down) haven't
  # started, so they can neither leave nor come back.
  def refuse_not_started!
    if @employee.w9_intake_pending?
      raise Refused.new("#{@employee.full_name} is still waiting on a W-9 and hasn't started, so there's nothing to change yet. " \
        "Message #{firm_name} about them instead.", code: "not_started")
    end
    return unless @employee.portal_pending_approval?

    raise Refused.new("#{@employee.full_name} hasn't started: their new-hire details are waiting for #{firm_name} or were turned down. " \
      "Message #{firm_name} about them instead.", code: "not_started")
  end

  def termination_payload(date)
    refuse_not_started!
    unless %w[active inactive].include?(@employee.status)
      raise Refused.new("#{@employee.full_name} is already marked as left.", code: "not_active")
    end
    if @employee.employee_status_events.where("effective_date > ?", date).exists?
      raise Refused.new("#{@employee.first_name}'s status changed after that day. Choose a later last day.",
        code: "invalid", field: :requested_effective_on)
    end
    reason = @attributes[:reason_category].to_s.presence
    if reason && !EmployeeStatusEvent::TERMINATION_REASONS.include?(reason)
      raise Refused.new("Choose a reason from the list, or leave it blank.", code: "invalid", field: :reason_category)
    end
    proposed = { "last_day" => date.iso8601, "reason_category" => reason }.compact
    [ proposed, { "status" => @employee.status }, "termination", "Said #{@employee.first_name}'s last day is #{day(date)}." ]
  end

  def rehire_payload(date)
    refuse_not_started!
    unless EmployeeStatusTransitionService::REACTIVATABLE_STATUSES.include?(@employee.status)
      raise Refused.new("#{@employee.full_name} is still working here.", code: "not_left")
    end
    if @employee.termination_date && date <= @employee.termination_date
      raise Refused.new("Choose a day after #{@employee.first_name}'s last day, #{day(@employee.termination_date)}.",
        code: "invalid", field: :requested_effective_on)
    end
    if @employee.employee_status_events.where("effective_date >= ?", date).exists?
      raise Refused.new("Choose a later return date: #{@employee.first_name}'s status changed on or after that day.",
        code: "invalid", field: :requested_effective_on)
    end
    original = { "status" => @employee.status, "termination_date" => @employee.termination_date&.iso8601 }
    [ { "return_date" => date.iso8601 }, original, "rehire", "Asked to bring #{@employee.first_name} back on #{day(date)}." ]
  end
end
