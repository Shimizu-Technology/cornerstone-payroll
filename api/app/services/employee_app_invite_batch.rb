# frozen_string_literal: true

# A company's group of employee app email invites (or resends), sent in the
# background by EmployeeAppInviteBatchJob so a manager can invite everyone at
# once. Its state lives in append-only audit rows, so nothing new is stored:
# one "queued" row (who, which employees, the request key) and one "result"
# row per employee, then a "finished" row. The page polls #payload.
#
# Never sends twice: a repeated request key returns the batch it started; only
# one batch runs per company at a time; the job skips anyone who already has a
# result row; and a resend skips a link reissued since the batch started.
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
  ALREADY_RUNNING = "Invites are already going out for this company. Wait for them to finish, then try again."
  ALREADY_SENT = "A new invite already went out to this person after this group started."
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
    EmployeeAppInviteBatchJob.perform_later(company.id, batch.id) unless replayed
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

  def results
    AuditLog.where(company_id: company_id, action: RESULT, created_at: started_at..)
      .where("metadata ->> 'batch_id' = ?", id.to_s).order(:id).to_a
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

  def payload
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
      started_by: queued.actor_name,
      results: rows.map do |row|
        { id: row.record_id, name: row.subject_name, outcome: row.metadata["outcome"], message: row.metadata["message"] }.compact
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
    pending.each { |employee_id| record_result(employee_id, records[employee_id], company) }
    return finish! if remaining_ids.empty?

    true
  end

  private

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

  def record_result(employee_id, employee, company)
    outcome, message = deliver(employee, company)
    AuditLog.record!(
      user: actor, actor: (AuditActor.system_job("Employee app invites") unless actor),
      organization_id: queued.organization_id, company_id: company_id,
      action: RESULT, record_type: "Employee", record_id: employee_id,
      subject_name: employee&.display_name || "Employee", event_category: "security",
      metadata: { batch_id: id.to_s, operation: operation, outcome: outcome, message: message }.compact,
      ip_address: queued.ip_address, user_agent: queued.user_agent, request_id: queued.request_id
    )
  end

  # [outcome, message]: an email status (sent, captured, skipped, failed), or
  # "error" with the reason, or "already_sent".
  def deliver(employee, company)
    return [ "error", EmployeeAppRolloutActions::EMPLOYEE_NOT_FOUND ] unless employee
    raise EmployeeLinks::Forbidden, "Employee invitation access required" unless actor

    link = EmployeeAppRollout.new(company).latest_access(employee)
    return [ "already_sent", ALREADY_SENT ] if link&.invited? && link.last_invited_at && link.last_invited_at >= started_at

    result = operation == "invite" ? invite(employee) : resend(link)
    [ result.email_status.to_s, nil ]
  rescue EmployeeLinks::SignUpAccepted => error
    message = if actor&.client? && error.message == EmployeeLinks::Resend::ACCEPTED_STALE
      "This person already created their account, but that sign-up can no longer finish. Ask Cornerstone to reset it."
    else
      error.message
    end
    [ "error", message ]
  rescue EmployeeLinks::Error, EmployeeLinks::Forbidden => error
    [ "error", error.message ]
  rescue StandardError => error
    Rails.logger.error("[EmployeeAppInviteBatch] #{operation} failed for employee #{employee&.id}: #{error.class}")
    [ "error", "Couldn't complete this invite. Check the employee's app status before trying again." ]
  end

  def invite(employee)
    EmployeeLinks::Invite.call(employee: employee, actor: actor, delivery: "email", request: request)
  end

  # Only an open email invite is resent here: a printed code stays with the
  # person who has it, and a lock or a pending sign-up reset is staff's call.
  def resend(link)
    raise EmployeeLinks::Error, "This person doesn't have an open invite to resend." unless link&.invited?
    raise EmployeeLinks::Error, "This person has a printed sign-up code. Cornerstone resends those." if link.invite_delivery == "code"
    raise EmployeeLinks::Error, "This person's sign-up is locked. Cornerstone can unlock it." if link.activation_locked?
    raise EmployeeLinks::Error, EmployeeLinks::Resend::RESET_PENDING if link.sign_up_reset_pending?

    EmployeeLinks::Resend.call(link: link, actor: actor, delivery: "email", request: request)
  end

  def request
    Request.new(remote_ip: queued.ip_address, user_agent: queued.user_agent, request_id: queued.request_id)
  end
end
