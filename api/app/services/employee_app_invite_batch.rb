# frozen_string_literal: true

# A company's group of employee app email invites (or resends), sent in the
# background by EmployeeAppInviteBatchJob so a manager can invite everyone at
# once. Its state lives in employee_app_invite_groups (who, which employees,
# the request key) and employee_app_invite_group_results (one row per
# employee). The same steps are also written as audit rows ("queued", "result"
# per employee, "finished") for the history. The page polls #payload. A
# batch's ID is its queued audit row's, as it was before the tables existed.
#
# Never sends twice: a repeated request key returns the batch it started; only
# one batch runs per company at a time (the database allows one open), and an
# older one stops once a newer one starts; the job skips anyone who already has
# a result row; and a resend skips anyone whose invite went out in the last
# RESEND_GAP (so starting the same group again after a stall sends only the
# rest).
class EmployeeAppInviteBatch
  QUEUED = "employee_app_invites#queued"
  RESULT = "employee_app_invites#result"
  FINISHED = "employee_app_invites#finished"
  OPERATIONS = %w[invite resend].freeze
  MAX_SIZE = 5000
  SLICE_SIZE = 25
  # A batch with no progress for this long has stopped (say, its job died);
  # starting the same group again sends only what's left.
  STALLED_AFTER = 30.minutes
  # How long the page keeps showing the latest batch.
  SHOWN_FOR = 1.day
  # A running batch with no progress for this long gets its job queued again
  # when someone looks at it (a lost or failed job); the job's lock and result
  # rows make a second run harmless.
  NUDGE_AFTER = 2.minutes
  RESEND_GAP = 1.hour
  # Results the page lists while a batch runs, besides every problem row.
  SHOWN_RESULTS = 500
  ALREADY_RUNNING = "Invites are already going out for this company. Wait for them to finish, then try again."
  ALREADY_SENT = "A new invite already went out to this person after this group started."
  RECENTLY_SENT = "A new invite went out to this person in the last hour, so they weren't sent another."
  SUPERSEDED = "A newer group of invites started, so this one stopped here."
  # Messages a client may see from a group Cornerstone staff started. Any other
  # reason (say, which payroll login an email belongs to) is staff-only.
  CLIENT_SAFE_ERRORS = [
    EmployeeAppRolloutActions::EMPLOYEE_NOT_FOUND, "Only active employees can be invited",
    "This employee already has an invite. Resend it instead.", "This employee already has employee app access",
    "Only an open invite can be resent", "Email is required to send an email invite"
  ].freeze
  CLIENT_HIDDEN_ERROR = "Cornerstone couldn't send this invite. Ask them why."
  LOCK_NAMESPACE = 742_031_877

  Request = Data.define(:remote_ip, :user_agent, :request_id)

  attr_reader :group

  def self.start!(company:, actor:, operation:, employee_ids:, request_key:, request: nil)
    raise ArgumentError, "unknown operation" unless OPERATIONS.include?(operation)

    batch = nil
    replayed = false
    with_company_lock(company) do
      AuditImport.groups!(company)
      if (existing = EmployeeAppInviteGroup.find_by(company_id: company.id, request_key: request_key))
        batch = new(existing)
        replayed = true
        next
      end
      newest = EmployeeAppInviteGroup.where(company_id: company.id).order(queued_audit_log_id: :desc).first
      raise EmployeeLinks::Error, ALREADY_RUNNING if newest && new(newest).running?

      # Anything still open has stopped; this group takes over.
      EmployeeAppInviteGroup.open.where(company_id: company.id).update_all(superseded_at: Time.current, updated_at: Time.current)
      batch = new(create_group!(company, actor, operation, employee_ids, request_key, request), import: false)
    end
    # A replay of a group that never started (its job was lost) queues it again.
    batch.enqueue! if !replayed || (batch.running? && batch.results.empty?)
    [ batch, replayed ]
  end

  def self.create_group!(company, actor, operation, employee_ids, request_key, request)
    ip_address = request&.remote_ip || Current.ip_address
    user_agent = request&.user_agent || Current.user_agent
    request_id = request&.request_id || Current.request_id
    queued = AuditLog.record!(
      user: actor, organization_id: company.organization_id, company_id: company.id,
      action: QUEUED, record_type: "Company", record_id: company.id, subject_name: company.name,
      event_category: "security",
      metadata: { operation: operation, employee_ids: employee_ids, request_key: request_key, actor_id: actor.id },
      ip_address: ip_address, user_agent: user_agent, request_id: request_id
    )
    EmployeeAppInviteGroup.create!(
      company_id: company.id, queued_audit_log_id: queued.id, operation: operation, request_key: request_key,
      employee_ids: employee_ids, started_by_user_id: actor.id, started_by_name: queued.actor_name,
      started_by_staff: queued.actor_type == "staff_user", ip_address: ip_address, user_agent: user_agent,
      request_id: request_id, started_at: queued.created_at
    )
  end
  private_class_method :create_group!

  # Serializes starting a group for one company, across releases.
  def self.with_company_lock(company)
    ApplicationRecord.transaction do
      ApplicationRecord.connection.execute(
        ApplicationRecord.sanitize_sql_array([ "SELECT pg_advisory_xact_lock(?, ?)", LOCK_NAMESPACE, company.id ])
      )
      yield
    end
  end

  def self.recent(company)
    import_from_audit(company)
    EmployeeAppInviteGroup.where(company_id: company.id, started_at: SHOWN_FOR.ago..)
  end

  # A view-only support session may not write, so it shows what's stored.
  def self.import_from_audit(company)
    return if Current.view_as_grant || !AuditImport.groups_missing?(company)

    with_company_lock(company) { AuditImport.groups!(company) }
  end
  private_class_method :import_from_audit

  def self.latest(company)
    group = recent(company).order(queued_audit_log_id: :desc).first
    group && new(group)
  end

  def self.find(company, id)
    group = recent(company).find_by(queued_audit_log_id: id)
    group && new(group)
  end

  # import: false for a group just created, which has nothing to copy.
  def initialize(group, import: true)
    @group = group
    AuditImport.progress!(group) if import && !Current.view_as_grant
  end

  def id = group.queued_audit_log_id
  def company_id = group.company_id
  def operation = group.operation
  def employee_ids = group.employee_ids
  def started_at = group.started_at

  def actor
    @actor ||= group.started_by_user
  end

  Row = Data.define(:employee_id, :employee_name, :outcome, :message, :staff_only, :created_at)

  def results
    EmployeeAppInviteGroupResult.where(employee_app_invite_group_id: group.id, company_id: company_id).order(:id)
      .pluck(*Row.members).map { |values| Row.new(*values) }
  end

  def enqueue!
    EmployeeAppInviteBatchJob.perform_later(company_id, id)
  end

  # Queues the job again for a running batch with no recent progress.
  def nudge!
    rows = results
    return unless running?(rows)
    return if [ started_at, rows.last&.created_at ].compact.max > NUDGE_AFTER.ago
    return unless Rails.cache.write("employee_app_invites:nudge:#{id}", true, unless_exist: true, expires_in: NUDGE_AFTER)

    enqueue!
  end

  # Asked before each person, so it never reloads the group's employee list.
  def superseded?
    EmployeeAppInviteGroup.where(id: group.id, company_id: company_id).where.not(superseded_at: nil).exists? ||
      AuditImport.superseded?(group)
  end

  def remaining_ids(rows = results)
    done = rows.to_set(&:employee_id)
    employee_ids.reject { |employee_id| done.include?(employee_id) }
  end

  def running?(rows = results)
    return false if group.finished_at || remaining_ids(rows).empty?

    last_progress = [ started_at, rows.last&.created_at ].compact.max
    last_progress > STALLED_AFTER.ago
  end

  # for_staff: false hides staff names and staff-only reasons from a client.
  def payload(for_staff: true)
    rows = results
    state = if group.finished_at || remaining_ids(rows).empty? then "finished"
    elsif running?(rows) then "running"
    else "stopped"
    end
    outcomes = rows.map(&:outcome)
    {
      id: id,
      operation: operation,
      state: state,
      total: employee_ids.size,
      done: rows.size,
      sent: outcomes.count { |outcome| %w[sent captured].include?(outcome) },
      problems: outcomes.count { |outcome| %w[failed error skipped].include?(outcome) },
      started_at: started_at.iso8601,
      finished_at: group.finished_at&.iso8601,
      already_sent: outcomes.count("already_sent"),
      started_by: for_staff || !group.started_by_staff ? group.started_by_name : "Cornerstone",
      results: shown_results(rows).map do |row|
        { id: row.employee_id, name: row.employee_name, outcome: row.outcome,
          message: for_staff ? row.message : client_message(row) }.compact
      end
    }
  end

  # The job's step: up to SLICE_SIZE employees still waiting. Returns whether
  # any are left after it.
  def process_slice!
    rows = results
    pending = remaining_ids(rows).first(SLICE_SIZE)
    return finish! if pending.empty?

    company = Company.find(company_id)
    records = company.employees.where(id: pending).index_by(&:id)
    links = EmployeeAppRollout.new(company).latest_accesses(pending)
    pending.each do |employee_id|
      if superseded?
        record_result(employee_id, records[employee_id], company, links, stop: true)
        next
      end
      record_result(employee_id, records[employee_id], company, links)
    end
    return finish! if remaining_ids(rows).size <= pending.size

    true
  end

  private

  # Every problem row, and the latest SHOWN_RESULTS of the rest.
  def shown_results(rows)
    ok = rows.reject { |row| problem?(row.outcome) }
    hidden = ok.first([ ok.size - SHOWN_RESULTS, 0 ].max).to_set(&:employee_id)
    rows.reject { |row| hidden.include?(row.employee_id) }
  end

  def problem?(outcome)
    %w[failed error skipped].include?(outcome)
  end

  def client_message(row)
    message = row.message
    return message if message.nil? || !row.staff_only
    # A web address that isn't live is the client's to know about, in their words.
    return EmployeeLinks::AppUrl::NOT_LIVE_FOR_CLIENT if message == EmployeeLinks::AppUrl::NOT_LIVE

    CLIENT_SAFE_ERRORS.include?(message) ? message : CLIENT_HIDDEN_ERROR
  end

  def finish!
    group.with_lock do
      next if group.finished_at

      finished = AuditLog.record!(
        **audit_identity, action: FINISHED, record_type: "Company", record_id: company_id, subject_name: company_name,
        event_category: "security", metadata: { batch_id: id.to_s }
      )
      group.update!(finished_at: finished.created_at)
    end
    false
  end

  def record_result(employee_id, employee, company, links, stop: false)
    outcome, message = stop ? [ "error", SUPERSEDED ] : deliver(employee, company, links[employee_id])
    name = employee&.display_name.presence || "Employee"
    staff_only = message.present? && actor&.staff_member? || false
    # Saved together, so AuditImport never takes our own result for an older release's.
    ApplicationRecord.transaction do
      audit = AuditLog.record!(
        **audit_identity, action: RESULT, record_type: "Employee", record_id: employee_id, subject_name: name,
        event_category: "security",
        metadata: { batch_id: id.to_s, operation: operation, outcome: outcome, message: message,
          staff_only: staff_only || nil }.compact,
        ip_address: group.ip_address, user_agent: group.user_agent, request_id: group.request_id
      )
      EmployeeAppInviteGroupResult.create!(
        company_id: company_id, employee_app_invite_group_id: group.id, employee_id: employee_id, employee_name: name,
        outcome: outcome, message: message, staff_only: staff_only, created_at: audit.created_at
      )
    end
  end

  def audit_identity
    { user: actor, actor: (AuditActor.system_job("Employee app invites") unless actor),
      organization_id: group.company.organization_id, company_id: company_id }
  end

  def company_name = group.company.name

  # [outcome, message]: an email status (sent, captured, skipped, failed), or
  # "error" with the reason, or "already_sent".
  def deliver(employee, company, link)
    return [ "error", EmployeeAppRolloutActions::EMPLOYEE_NOT_FOUND ] unless employee
    raise EmployeeLinks::Forbidden, "Employee invitation access required" unless actor

    if link&.invited? && link.last_invited_at
      return [ "already_sent", ALREADY_SENT ] if link.last_invited_at >= started_at
      # Wall clocks differ a little between servers; an hour's gap doesn't care.
      return [ "already_sent", RECENTLY_SENT ] if operation == "resend" && link.last_invited_at > RESEND_GAP.ago
    end

    result = operation == "invite" ? invite(employee) : resend(link)
    [ result.email_status.to_s, nil ]
  rescue EmployeeLinks::SignUpAccepted => error
    message = if actor&.client? && error.message == EmployeeLinks::Resend::ACCEPTED_STALE
      "This person already created their account, but that sign-up can no longer finish. Ask Cornerstone to reset this sign-up."
    else
      error.message
    end
    [ "error", message ]
  rescue EmployeeLinks::Error, EmployeeLinks::Forbidden => error
    [ "error", EmployeeLinks::AppUrl.client_message_for(error.message, actor) ]
  rescue StandardError => error
    Rails.logger.error("[EmployeeAppInviteBatch] #{operation} failed for employee #{employee&.id}: #{error.class}")
    [ "error", "Couldn't complete this invite. Check the employee's app status before trying again." ]
  end

  def invite(employee)
    EmployeeLinks::Invite.call(employee: employee, actor: actor, delivery: "email", request: request)
  end

  # Only an open email invite is resent here: a printed code stays with the
  # person who has it, a lock is cleared from the employee record first, and
  # a pending sign-up reset is staff's call.
  def resend(link)
    raise EmployeeLinks::Error, "This person doesn't have an open invite to resend." unless link&.invited?
    raise EmployeeLinks::Error, "This person has a printed sign-up code. Cornerstone resends those." if link.invite_delivery == "code"
    raise EmployeeLinks::Error, "This person's sign-up is locked. Unlock it from their employee record first." if link.activation_locked?
    raise EmployeeLinks::Error, EmployeeLinks::Resend::RESET_PENDING if link.sign_up_reset_pending?

    EmployeeLinks::Resend.call(link: link, actor: actor, delivery: "email", request: request)
  end

  def request
    Request.new(remote_ip: group.ip_address, user_agent: group.user_agent, request_id: group.request_id)
  end
end
