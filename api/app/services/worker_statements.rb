# frozen_string_literal: true

require "digest"
require "set"

# Worker statements and supervisor delivery (p3.07, #880). A pay stub link is
# emailed to the worker's own email on file: by the worker from the employee
# app, or by staff or a time supervisor, often for a request the worker made
# at a kiosk. Senders see only blind facts (worker name, pay dates, how many
# times a stub was sent); never an amount, a rate, a PDF, a link token or the
# address. It is behind the phone clock switch, the company's pay stubs
# switch must be on, and a real company must also have opted in with Cutoff
# notices (Timekeeping::RealCompanyRollout).
module WorkerStatements
  SWITCH_KEY = Timekeeping::PhoneClock::SWITCH_KEY
  CHANNEL = "employee_statement_link"
  LINK_TTL = 72.hours
  USES_PER_LINK = 3
  # Offered to senders: the newest statements with a posted PDF.
  SENDABLE_LIMIT = 12
  # Newest-first pages read while collecting that many; stops a worker with a
  # very long history of PDF-less checks from scanning forever.
  SENDABLE_MAX_PAGES = 25
  # A send saves its link as pending, then emails it after the commit. If the
  # process dies in between, the next send or dismissal for that worker marks
  # a pending link older than this failed and carries on.
  PENDING_RESERVATION_TTL = 5.minutes
  STATEMENT_ID = /\A(?:qb-)?[1-9]\d{0,18}\z/
  POSITIVE_ID = /\A[1-9]\d{0,18}\z/
  REASON_MAX = 500
  ADVISORY_LOCK_NAMESPACE = 710_880
  SENDER_ADVISORY_LOCK_NAMESPACE = 710_881

  STAFF_SCOPE = :staff
  SUPERVISOR_SCOPE = :supervisor
  SCOPES = [ STAFF_SCOPE, SUPERVISOR_SCOPE ].freeze

  # Durable limits counted from saved rows, under the worker's advisory lock.
  LIMITS = {
    self_sends: { max: 5, window: 1.day, message: "You've emailed yourself 5 pay stubs in the last 24 hours. Try again later." },
    sends_to_worker: { max: 10, window: 1.day, message: "10 pay stub links have already gone to this worker in the last 24 hours. Try again later." },
    sends_by_sender: { max: 30, window: 1.hour, message: "You've sent 30 pay stub links in the last hour. Wait a few minutes and try again." },
    per_statement: { max: 3, window: 1.day, message: "This pay stub has already been emailed 3 times in the last 24 hours. Try again later." },
    kiosk_requests: { max: 3, window: 1.day, message: "You've asked for your pay stub 3 times in the last 24 hours. The office will follow up." }
  }.freeze

  NotFoundError = Timekeeping::Kiosk::NotFoundError
  ValidationError = Timekeeping::Kiosk::ValidationError
  ForbiddenError = Timekeeping::Kiosk::ForbiddenError
  ConflictError = Timekeeping::Kiosk::ConflictError
  RateLimitError = Timekeeping::Kiosk::RateLimitError

  class UnavailableError < Timekeeping::Kiosk::Error
    def initialize(code = "email_unavailable", message = "Pay stub email isn't available right now. Try again later.")
      super(code, message, status: :service_unavailable)
    end
  end

  class DeliveryFailedError < Timekeeping::Kiosk::Error
    def initialize
      super("email_failed", "The email didn't go out, so that link was cancelled. Try again.", status: :bad_gateway)
    end
  end

  # A current worker's statements, read as EmployeeStatements reads them for
  # the employee app.
  Context = Struct.new(:company_id, :employee_id, keyword_init: true) do
    def former?
      false
    end

    def former_access_until
      nil
    end
  end

  # What a sender may know about a statement.
  Entry = Data.define(:id, :pay_date, :period_start, :period_end)

  module_function

  def available?(company)
    company.present? && !company.practice_copy? && company.active? &&
      company.operating? && company.organization&.active? &&
      ModuleSwitch.on?(company, SWITCH_KEY) && Timekeeping::RealCompanyRollout.opted_in?(company) &&
      CompanyFeatures.for(company).employee_portal_feature?(:stubs)
  end

  def company_usable?(locked_org, locked_company)
    locked_company.organization_id == locked_org.id && locked_org.active? && locked_company.active? &&
      locked_company.operating? && !locked_company.practice_copy? &&
      Timekeeping::RealCompanyRollout.opted_in?(locked_company) &&
      CompanyFeatures.for(locked_company).employee_portal_feature?(:stubs)
  end

  # Organization -> Company -> CompanyModuleSwitch (all FOR SHARE; a real
  # company's cutoff switch after the phone clock), the kiosk's parent order,
  # then the caller's own locks.
  def with_locked_company(company)
    WorkerStatementLink.transaction do
      ActiveRecord::Base.uncached do
        CompanyFeatures.without_cache do
          locked_org = OrganizationLock.acquire!(company.organization_id, mode: "FOR SHARE")
          locked_company = Company.lock("FOR SHARE").find(company.id)
          raise ModuleSwitch::Off, "This module is off" unless company_usable?(locked_org, locked_company)

          locked_company.association(:organization).target = locked_org
          ModuleSwitch.with_open!(locked_company, SWITCH_KEY) do
            Timekeeping::RealCompanyRollout.with_opt_in!(locked_company) { yield locked_company }
          end
        end
      end
    end
  end

  # Serializes one worker's limits and open request without row-locking the
  # employee, which a clock punch reads FOR SHARE.
  def lock_worker!(employee_id)
    key = Integer(employee_id) % 2_147_483_647
    ApplicationRecord.connection.execute(
      ApplicationRecord.sanitize_sql_array([ "SELECT pg_advisory_xact_lock(?, ?)", ADVISORY_LOCK_NAMESPACE, key ])
    )
  end

  def lock_sender!(actor_id)
    key = Integer(actor_id) % 2_147_483_647
    ApplicationRecord.connection.execute(
      ApplicationRecord.sanitize_sql_array([ "SELECT pg_advisory_xact_lock(?, ?)", SENDER_ADVISORY_LOCK_NAMESPACE, key ])
    )
  end

  def current_worker?(employee, now = Time.current)
    return false unless employee&.active?

    employee.termination_date.nil? || employee.termination_date > PayrollBusinessClock.date_for(now)
  end

  # The worker's own address on file. The employee app's own sends also need
  # it verified there; staff keep it on the worker's record.
  def on_file_email(employee, verified:)
    address = DemoOutbound.normalize(employee.email)
    return unless address&.match?(URI::MailTo::EMAIL_REGEXP)
    return if verified && employee.email_verified_at.nil?

    address
  end

  def recipient_digest(address)
    Digest::SHA256.hexdigest(address)
  end

  def statements_for(company_id, employee_id)
    EmployeeStatements.new(context: Context.new(company_id: company_id, employee_id: employee_id))
  end

  # The newest statements with a PDF that can be sent, newest first. The
  # limit applies after the PDF check, so a run of older PDF-less checks on
  # the first page can't hide a sendable stub on the next one.
  def sendable(company_id, employee_id, limit: SENDABLE_LIMIT)
    statements = statements_for(company_id, employee_id)
    entries = []
    page_number = 1
    while page_number && page_number <= SENDABLE_MAX_PAGES && entries.size < limit
      page = statements.page(page: page_number)
      page.statements.each do |statement|
        next if statement.withdrawn?

        entry = entry_for(statements, statement)
        entries << entry if entry
        break if entries.size >= limit
      end
      page_number = page.next_page
    end
    entries
  end

  # nil unless the id is one of this worker's statements with a current PDF.
  # A replaced revision's id finds the statement that replaced it.
  def find_sendable(company_id, employee_id, id)
    return unless id.is_a?(String) && STATEMENT_ID.match?(id)

    statements = statements_for(company_id, employee_id)
    statement = statements.find(id)
    entry_for(statements, statement) if statement && !statement.withdrawn?
  end

  def entry_for(statements, statement)
    return unless statements.pdf_document(statement.id)

    if statement.kind == :payroll
      item = statement.document.payroll_item
      period = item.pay_period
      Entry.new(id: statement.id, pay_date: item.check_date || period.pay_date,
        period_start: period.start_date, period_end: period.end_date)
    else
      check = statement.check
      Entry.new(id: statement.id, pay_date: check.pay_date, period_start: check.period_start, period_end: check.period_end)
    end
  end

  def check_limit!(kind, relation, now)
    limit = LIMITS.fetch(kind)
    recent = relation.where("created_at > ?", now - limit[:window]).order(created_at: :desc).limit(limit[:max]).pluck(:created_at)
    return if recent.size < limit[:max]

    raise RateLimitError.new("statement_send_limited", limit[:message],
      retry_after: [ (recent.last + limit[:window] - now).ceil, 1 ].max)
  end

  def parse_id!(raw, code:, message:)
    text = raw.is_a?(Integer) ? raw.to_s : raw.to_s.strip
    raise ValidationError.new(code, message) unless POSITIVE_ID.match?(text) && text.to_i <= 2**63 - 1

    text.to_i
  end

  def serialize_entry(entry)
    {
      id: entry.id,
      pay_date: entry.pay_date&.iso8601,
      period_start: entry.period_start&.iso8601,
      period_end: entry.period_end&.iso8601
    }
  end

  # Blind delivery facts: never the address, token, URL or anything about pay.
  def serialize_link(link)
    {
      id: link.id.to_s,
      statement_id: link.statement_ref,
      pay_date: link.pay_date.iso8601,
      period_start: link.period_start&.iso8601,
      period_end: link.period_end&.iso8601,
      origin: link.origin,
      email_status: link.email_status,
      state: link.state,
      sent_at: link.emailed_at&.iso8601,
      expires_at: link.expires_at.iso8601,
      max_uses: link.max_uses,
      uses_left: link.uses_left
    }
  end
end
