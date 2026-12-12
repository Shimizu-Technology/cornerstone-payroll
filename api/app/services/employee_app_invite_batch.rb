# frozen_string_literal: true

# A company's group of employee app email invites (or resends), sent in the
# background by EmployeeAppInviteBatchJob so a manager can invite everyone at
# once. Its state lives in append-only audit rows, so nothing new is stored:
# one "queued" row (who, which employees, the request key) and one "result"
# row per employee, then a "finished" row. The page polls #payload.
#
# Never sends twice: a repeated request key returns the batch it started; only
# one batch runs per company at a time, and an older one stops once a newer
# one starts; the job skips anyone who already has a result row; and a resend
# skips anyone whose invite went out in the last RESEND_GAP (so starting the
# same group again after a stall sends only the rest).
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

  attr_reader :queued

  def self.start!(company:, actor:, operation:, employee_ids:, request_key:, request: nil)
    raise ArgumentError, "unknown operation" unless OPERATIONS.include?(operation)

    batch = nil
    replayed = false
    ApplicationRecord.transaction do
      ApplicationRecord.connection.execute(
        ApplicationRecord.sanitize_sql_array([ "SELECT pg_advisory_xact_lock(?, ?)", LOCK_NAMESPACE, company.id ])
      )
      if (existing = recent(company).where("metadata ->> 'request_key' = ?", request_key).first)
        batch = new(existing)
        replayed = true
        next
      end
      raise EmployeeLinks::Error, ALREADY_RUNNING if latest(company)&.running?

      batch = new(AuditLog.record!(
        user: actor, organization_id: company.organization_id, company_id: company.id,
        action: QUEUED, record_type: "Company", record_id: company.id, subject_name: company.name,
        event_category: "security",
        metadata: { operation: operation, employee_ids: employee_ids, request_key: request_key, actor_id: actor.id },
        ip_address: request&.remote_ip || Current.ip_address, user_agent: request&.user_agent || Current.user_agent,
        request_id: request&.request_id || Current.request_id
      ))
    end
    # A replay of a group that never started (its job was lost) queues it again.
    batch.enqueue! if !replayed || (batch.running? && batch.results.empty?)
    [ batch, replayed ]
  end

  def self.recent(company)
    AuditLog.where(company_id: company.id, action: QUEUED, created_at: SHOWN_FOR.ago..)
  end

  def self.latest(company)
    row = recent(company).order(created_at: :desc, id: :desc).first
    row && new(row)
  end

  def self.find(company, id)
    row = recent(company).find_by(id: id)
    row && new(row)
  end

  def initialize(queued)
    @queued = queued
  end

  def id = queued.id
  def company_id = queued.company_id
  def operation = queued.metadata.fetch("operation")
  def employee_ids = queued.metadata.fetch("employee_ids")
  def started_at = queued.created_at

  def actor
    @actor ||= User.find_by(id: queued.metadata["actor_id"])
  end

  Row = Data.define(:record_id, :subject_name, :metadata, :created_at)

  def results
    AuditLog.where(company_id: company_id, action: RESULT, created_at: started_at..)
      .where("metadata ->> 'batch_id' = ?", id.to_s).order(:id)
      .pluck(:record_id, :subject_name, :metadata, :created_at).map { |values| Row.new(*values) }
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

  def superseded?
    self.class.recent(Company.new(id: company_id)).where("id > ?", id).exists?
  end

  def finished_row
    AuditLog.where(company_id: company_id, action: FINISHED, created_at: started_at..)
      .where("metadata ->> 'batch_id' = ?", id.to_s).first
  end

  def remaining_ids(rows = results)
    done = rows.to_set { |row| row.record_id }
    employee_ids.reject { |employee_id| done.include?(employee_id) }
  end

  def running?(rows = results, finished = finished_row)
    return false if finished || remaining_ids(rows).empty?

    last_progress = [ started_at, rows.last&.created_at ].compact.max
    last_progress > STALLED_AFTER.ago
  end

  # for_staff: false hides staff names and staff-only reasons from a client.
  def payload(for_staff: true)
    rows = results
    finished = finished_row
    state = if finished || remaining_ids(rows).empty? then "finished"
    elsif running?(rows, finished) then "running"
    else "stopped"
    end
    outcomes = rows.map { |row| row.metadata["outcome"] }
    {
      id: id,
      operation: operation,
      state: state,
      total: employee_ids.size,
      done: rows.size,
      sent: outcomes.count { |outcome| %w[sent captured].include?(outcome) },
      problems: outcomes.count { |outcome| %w[failed error skipped].include?(outcome) },
      started_at: started_at.iso8601,
      finished_at: finished&.created_at&.iso8601,
      already_sent: outcomes.count("already_sent"),
      started_by: for_staff || queued.actor_type != "staff_user" ? queued.actor_name : "Cornerstone",
      results: shown_results(rows).map do |row|
        { id: row.record_id, name: row.subject_name, outcome: row.metadata["outcome"],
          message: for_staff ? row.metadata["message"] : client_message(row.metadata) }.compact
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
    ok = rows.reject { |row| problem?(row.metadata["outcome"]) }
    hidden = ok.first([ ok.size - SHOWN_RESULTS, 0 ].max).to_set(&:record_id)
    rows.reject { |row| hidden.include?(row.record_id) }
  end

  def problem?(outcome)
    %w[failed error skipped].include?(outcome)
  end

  def client_message(metadata)
    message = metadata["message"]
    return message if message.nil? || metadata["staff_only"] != true
    # A web address that isn't live is the client's to know about, in their words.
    return EmployeeLinks::AppUrl::NOT_LIVE_FOR_CLIENT if message == EmployeeLinks::AppUrl::NOT_LIVE

    CLIENT_SAFE_ERRORS.include?(message) ? message : CLIENT_HIDDEN_ERROR
  end

  def finish!
    unless finished_row
      AuditLog.record!(
        user: actor, actor: (AuditActor.system_job("Employee app invites") unless actor),
        organization_id: queued.organization_id, company_id: company_id,
        action: FINISHED, record_type: "Company", record_id: company_id, subject_name: queued.subject_name,
        event_category: "security", metadata: { batch_id: id.to_s }
      )
    end
    false
  end

  def record_result(employee_id, employee, company, links, stop: false)
    outcome, message = stop ? [ "error", SUPERSEDED ] : deliver(employee, company, links[employee_id])
    AuditLog.record!(
      user: actor, actor: (AuditActor.system_job("Employee app invites") unless actor),
      organization_id: queued.organization_id, company_id: company_id,
      action: RESULT, record_type: "Employee", record_id: employee_id,
      subject_name: employee&.display_name || "Employee", event_category: "security",
      metadata: { batch_id: id.to_s, operation: operation, outcome: outcome, message: message,
        staff_only: (true if message && actor&.staff_member?) }.compact,
      ip_address: queued.ip_address, user_agent: queued.user_agent, request_id: queued.request_id
    )
  end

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
    Request.new(remote_ip: queued.ip_address, user_agent: queued.user_agent, request_id: queued.request_id)
  end
end
