# frozen_string_literal: true

module WorkerStatements
  # Sending pay stub links and handling kiosk requests (#880). Staff reach
  # every worker in the company; a time supervisor reaches only workers whose
  # current assignment is in one of their review groups. Nobody reaches their
  # own employee record here: a worker emails their own stub from the
  # employee app (send_own!). Every send goes to the address on file, never
  # one the sender types, and every response is blind: names, pay dates,
  # counts and delivery status, never pay, a PDF, a token or the address.
  class Delivery
    LINK_ACTIONS = {
      created: "worker_statement#link_created",
      sent: "worker_statement#link_sent",
      failed: "worker_statement#link_failed",
      revoked: "worker_statement#link_revoked"
    }.freeze
    DISMISS_ACTION = "worker_statement#request_dismissed"
    REVOKE_REFUSALS = {
      "expired" => "That link has already expired.",
      "used_up" => "That link has already been used the most times it can.",
      "failed" => "That link's email didn't go out, so it never worked.",
      "pending" => "That link's email is still on its way. Try again in a minute."
    }.freeze

    # --- Staff and supervisor ---

    def help_payload(company:, actor:, scope:)
      assert_scope!(scope)
      raise ModuleSwitch::Off, "This module is off" unless WorkerStatements.available?(company)

      own_ids = own_employee_ids(company, actor)
      group_ids = supervisor?(scope) ? Timekeeping::ShiftReview.assigned_review_group_ids_for(company: company, actor: actor) : nil
      # A supervisor reaches only workers assigned to their review groups; staff
      # reach every current worker in the company, assigned or not, as the
      # worker and deliver endpoints do.
      reachable_ids = if group_ids
        TimekeepingWorkerAssignment.active.where(company_id: company.id, review_group_id: group_ids).pluck(:employee_id).to_set - own_ids
      end

      requests = WorkerStatementRequest.open.where(company_id: company.id).includes(:employee).order(:created_at, :id).to_a
        .reject { |request| own_ids.include?(request.employee_id) }
      requests.select! { |request| reachable_ids.include?(request.employee_id) } if group_ids
      open_by_employee = requests.index_by(&:employee_id)

      now = Time.current
      people = Employee.where(company_id: company.id)
      people = people.where(id: (reachable_ids | open_by_employee.keys.to_set).to_a) if group_ids
      workers = people.where.not(id: own_ids.to_a).to_a
        .select { |employee| WorkerStatements.current_worker?(employee, now) }
        .map { |employee| serialize_worker(employee, open_by_employee[employee.id]) }
        .sort_by { |row| [ row[:open_request_id] ? 0 : 1, row[:full_name].downcase, row[:employee_id].to_i ] }

      {
        scope: supervisor?(scope) ? "review_groups" : "company",
        review_groups_assigned: group_ids.nil? || group_ids.any?,
        open_request_count: requests.size,
        requests: requests.map { |request| serialize_request(request) },
        workers: workers,
        limits: {
          link_hours: (LINK_TTL / 1.hour).to_i,
          uses_per_link: USES_PER_LINK,
          sends_per_worker_per_day: LIMITS.dig(:sends_to_worker, :max),
          sends_per_statement_per_day: LIMITS.dig(:per_statement, :max)
        }
      }
    end

    # One reachable worker's sendable statements and how often each went out.
    def worker_statements(company:, actor:, scope:, employee_id:)
      assert_scope!(scope)
      raise ModuleSwitch::Off, "This module is off" unless WorkerStatements.available?(company)

      parsed = WorkerStatements.parse_id!(employee_id, code: "invalid_employee", message: "Invalid worker ID.")
      employee = reachable_worker(company, actor, parsed, scope)
      raise NotFoundError.new("worker_not_found", "Worker not found.") unless employee

      now = Time.current
      entries = WorkerStatements.sendable(company.id, employee.id)
      links = WorkerStatementLink.where(company_id: company.id, employee_id: employee.id)
      recent = links.where("created_at > ?", now - LIMITS.dig(:per_statement, :window))
      # Quota counts every saved attempt; what's shown counts only emails that went out.
      quota_today = recent.where(statement_ref: entries.map(&:id)).group(:statement_ref).count
      delivered = links.where(email_status: %w[sent captured], statement_ref: entries.map(&:id))
      sent_today = delivered.where("created_at > ?", now - LIMITS.dig(:per_statement, :window)).group(:statement_ref).count
      sent_total = delivered.group(:statement_ref).count
      worker_today = links.where.not(origin: "self").where("created_at > ?", now - LIMITS.dig(:sends_to_worker, :window)).count
      open_request = WorkerStatementRequest.open.find_by(company_id: company.id, employee_id: employee.id)

      {
        worker: serialize_worker(employee, open_request),
        sends_left_today: [ LIMITS.dig(:sends_to_worker, :max) - worker_today, 0 ].max,
        statements: entries.map do |entry|
          WorkerStatements.serialize_entry(entry).merge(
            sent_today: sent_today.fetch(entry.id, 0),
            sent_total: sent_total.fetch(entry.id, 0),
            can_send: quota_today.fetch(entry.id, 0) < LIMITS.dig(:per_statement, :max)
          )
        end,
        recent_links: links.order(created_at: :desc, id: :desc).limit(5).map { |link| WorkerStatements.serialize_link(link) }
      }
    end

    # Sends a link to the worker's address on file, optionally for their open
    # kiosk request. statement_id nil means the newest sendable statement.
    def send_for_worker!(company:, employee_id:, scope:, authorize:, statement_id: nil, request_id: nil)
      assert_scope!(scope)
      parsed = WorkerStatements.parse_id!(employee_id, code: "invalid_employee", message: "Invalid worker ID.")
      parsed_request = (WorkerStatements.parse_id!(request_id, code: "invalid_request", message: "Invalid request ID.") unless request_id.nil?)

      send_link!(company: company, origin: supervisor?(scope) ? "supervisor" : "staff", statement_id: statement_id,
        request_id: parsed_request, actor_scope: scope) do |locked_company|
        actor = authorize.call(locked_company)
        [ actor, lock_reachable_worker!(locked_company, actor, parsed, scope, require_current: true) ]
      end
    end

    # Closes an open kiosk request without sending, with the reason audited.
    # A request from a worker who has since left can still be dismissed.
    def dismiss_request!(company:, request_id:, reason:, scope:, authorize:)
      assert_scope!(scope)
      parsed = WorkerStatements.parse_id!(request_id, code: "invalid_request", message: "Invalid request ID.")
      text = reason.is_a?(String) ? reason.squish : ""
      unless text.length.between?(1, REASON_MAX)
        raise ValidationError.new("reason_required", "Say why you're dismissing this request (up to #{REASON_MAX} characters).")
      end

      WorkerStatements.with_locked_company(company) do |locked_company|
        actor = authorize.call(locked_company)
        employee_id = WorkerStatementRequest.where(company_id: locked_company.id, id: parsed).pick(:employee_id)
        raise NotFoundError.new("request_not_found", "Request not found.") unless employee_id

        employee = lock_reachable_worker!(locked_company, actor, employee_id, scope, require_current: false)
        WorkerStatements.lock_worker!(employee.id)
        recover_stale_reservations!(locked_company, employee, actor, scope)
        request = WorkerStatementRequest.where(company_id: locked_company.id, id: parsed).lock("FOR UPDATE").first
        raise ConflictError.new("request_closed", "That request was already handled.") unless request.open?

        # A send saves its link as pending before the email goes out; closing
        # the request now would leave an active link on a dismissed request.
        assert_no_delivery_in_flight!(locked_company, request)
        request.update!(status: "dismissed", resolved_by_user: actor, resolved_at: Time.current, resolution_reason: text)
        AuditLog.record!(
          user: actor, organization_id: locked_company.organization_id, company_id: locked_company.id,
          action: DISMISS_ACTION, record_type: "WorkerStatementRequest", record_id: request.id,
          subject_name: employee.full_name, event_category: "employee_portal",
          metadata: { request_id: request.id, employee_id: employee.id, actor_scope: scope.to_s, reason: text }
        )
        { request: serialize_request(request) }
      end
    end

    # Turns off a live emailed link at once, with the reason audited: the
    # link went to the wrong person, was forwarded, or is no longer wanted.
    # Same reach as a send (a supervisor only for their groups' workers, and
    # nobody for their own record), under the same lock order: company and
    # switches, the actor, the worker, then the link row. Only an active link
    # can be revoked; one already revoked, expired, used up, failed or still
    # pending is refused with its state, and revoked_at is never rewritten.
    # The answer is the blind link facts the worker list already shows.
    def revoke_link!(company:, link_id:, reason:, scope:, authorize:)
      assert_scope!(scope)
      raise ModuleSwitch::Off, "This module is off" unless WorkerStatements.available?(company)

      parsed = WorkerStatements.parse_id!(link_id, code: "invalid_link", message: "Invalid link ID.")
      text = reason.is_a?(String) ? reason.squish : ""
      unless text.length.between?(1, REASON_MAX)
        raise ValidationError.new("reason_required", "Say why you're turning off this link (up to #{REASON_MAX} characters).")
      end

      WorkerStatements.with_locked_company(company) do |locked_company|
        actor = authorize.call(locked_company)
        # One answer for a link that doesn't exist, is in another company, or
        # belongs to a worker outside the actor's reach (or their own record),
        # so a link ID can't be probed for whose it is.
        not_found = -> { NotFoundError.new("link_not_found", "Link not found.") }
        employee_id = WorkerStatementLink.where(company_id: locked_company.id, id: parsed).pick(:employee_id)
        raise not_found.call unless employee_id

        employee = begin
          lock_reachable_worker!(locked_company, actor, employee_id, scope, require_current: false)
        rescue NotFoundError
          raise not_found.call
        end
        WorkerStatements.lock_worker!(employee.id)
        link = WorkerStatementLink.where(company_id: locked_company.id, id: parsed).lock("FOR UPDATE").first
        raise not_found.call unless link

        state = link.state
        if state == "revoked"
          raise ConflictError.new("link_already_revoked", "That link was already turned off.")
        elsif state != "active"
          raise ConflictError.new("link_not_active", REVOKE_REFUSALS.fetch(state, "Only an active link can be turned off."))
        end

        link.update!(revoked_at: Time.current)
        audit_link!(:revoked, link, actor: actor, employee: employee, company: locked_company, actor_scope: scope,
          reason: text, revoked_at: link.revoked_at.iso8601)
        { link: WorkerStatements.serialize_link(link) }
      end
    end

    # Whether a staff or supervisor send would go to this worker: the same
    # recipient rules a send applies (an address on file, the employee app on,
    # a demo's allow list), without sending. nil when it would, else the
    # refusal code.
    def recipient_refusal(company:, employee:, origin: "staff")
      recipient_for!(company, employee, origin)
      nil
    rescue ValidationError, ForbiddenError => error
      error.code
    end

    # --- The worker's own stub (employee app) ---

    # Only to the worker's own verified address. The link, login and fence are
    # rechecked under the locks, so a deactivated or fenced session can't send.
    def send_own!(link:, user:, statement_id:, verified_session: nil, verified_assisted_fence_generation: nil)
      raise NotFoundError if Current.view_as_grant.present?
      raise ValidationError.new("invalid_statement", "Choose a pay stub to send.") unless statement_id.is_a?(String)

      send_link!(company: link.company, origin: "self", statement_id: statement_id, actor_scope: :self) do |locked_company|
        employee = Employee.lock("FOR SHARE").find_by(id: link.employee_id, company_id: locked_company.id)
        fresh_user = User.lock("FOR SHARE").find_by(id: user.id)
        fresh_link = EmployeeAccountLink.lock("FOR SHARE").find_by(id: link.id, company_id: locked_company.id)
        raise NotFoundError unless employee && fresh_user && fresh_link

        allowed = Timekeeping::PhoneClock.can_clock?(
          link: fresh_link, user: fresh_user, company: locked_company, employee: employee,
          check_switch: false, retire_windows: false
        ) && EmployeeLinks.demo_boundary_allows?(fresh_user, locked_company)
        raise NotFoundError unless allowed

        if EmployeeLinks::SessionFence.fenced_for_locked_user?(fresh_user, verified_session: verified_session) ||
            (verified_session&.session_id.present? &&
              verified_assisted_fence_generation != fresh_user.assisted_session_fence_generation)
          raise Timekeeping::PhoneClock::SessionFencedError
        end

        [ fresh_user, employee ]
      end
    end

    private

    # Validates, saves the link as pending under the locks, then emails it
    # after the commit. The link works only once the email is recorded as
    # sent; a failed or refused email cancels it.
    def send_link!(company:, origin:, statement_id:, actor_scope:, request_id: nil)
      unless statement_id.nil? || (statement_id.is_a?(String) && STATEMENT_ID.match?(statement_id))
        raise ValidationError.new("invalid_statement", "Choose a pay stub to send.")
      end
      raise ModuleSwitch::Off, "This module is off" unless WorkerStatements.available?(company)
      raise UnavailableError unless PortalNotifications.delivery_enabled? && PortalNotifications::Transport.configured?

      app_url = EmployeeLinks::AppUrl.origin_for(company)
      raise UnavailableError unless app_url

      token = WorkerStatementLink.generate_token
      sent = WorkerStatements.with_locked_company(company) do |locked_company|
        actor, employee = yield(locked_company)
        WorkerStatements.lock_sender!(actor.id) unless origin == "self"
        WorkerStatements.lock_worker!(employee.id)
        recover_stale_reservations!(locked_company, employee, actor, actor_scope)
        request = lock_open_request!(locked_company, employee, request_id) if request_id
        recipient = recipient_for!(locked_company, employee, origin)
        entry = if statement_id
          WorkerStatements.find_sendable(locked_company.id, employee.id, statement_id)
        else
          WorkerStatements.sendable(locked_company.id, employee.id, limit: 1).first
        end
        raise NotFoundError.new("statement_not_found", "That pay stub isn't available to send.") unless entry

        now = Time.current
        check_limits!(locked_company, employee, actor, entry, origin, now)
        link = WorkerStatementLink.create!(
          company: locked_company, employee: employee, request: request, origin: origin, sent_by_user: actor,
          statement_ref: entry.id, pay_date: entry.pay_date, period_start: entry.period_start, period_end: entry.period_end,
          recipient_digest: WorkerStatements.recipient_digest(recipient), token_digest: WorkerStatementLink.digest(token),
          expires_at: now + LINK_TTL, max_uses: USES_PER_LINK
        )
        audit_link!(:created, link, actor: actor, employee: employee, company: locked_company, actor_scope: actor_scope)
        { link: link, request: request, recipient: recipient, actor: actor, employee: employee, company: locked_company,
          actor_scope: actor_scope }
      end

      deliver!(sent, token, app_url)
    end

    def lock_open_request!(locked_company, employee, request_id)
      request = WorkerStatementRequest.where(company_id: locked_company.id, id: request_id, employee_id: employee.id)
        .lock("FOR UPDATE").first
      raise NotFoundError.new("request_not_found", "That request isn't for this worker.") unless request
      raise ConflictError.new("request_closed", "That request was already handled.") unless request.open?

      assert_no_delivery_in_flight!(locked_company, request)
      request
    end

    # A process that died after saving a pending link and before mailing it
    # would block this worker's request for good. Past the lease the link is
    # marked failed (audited) under the worker lock; finalize! refuses to
    # activate a link that is no longer pending, so a slow original can't
    # revive it afterwards.
    def recover_stale_reservations!(locked_company, employee, actor, actor_scope)
      stale = WorkerStatementLink.where(company_id: locked_company.id, employee_id: employee.id, revoked_at: nil, email_status: "pending")
        .where("created_at < ?", Time.current - WorkerStatements::PENDING_RESERVATION_TTL).lock("FOR UPDATE").to_a
      stale.each do |link|
        link.update_columns(email_status: "failed", updated_at: Time.current)
        audit_link!(:failed, link, actor: actor, employee: employee, company: locked_company, actor_scope: actor_scope,
          error_class: "StaleReservation")
      end
    end

    def assert_no_delivery_in_flight!(locked_company, request)
      return unless WorkerStatementLink.where(company_id: locked_company.id, request_id: request.id, revoked_at: nil)
        .where(email_status: %w[pending sent captured]).exists?

      raise ConflictError.new("request_in_progress", "A pay stub for this request is already on its way.")
    end

    def recipient_for!(locked_company, employee, origin)
      recipient = WorkerStatements.on_file_email(employee, verified: origin == "self")
      unless recipient
        if origin == "self" && WorkerStatements.on_file_email(employee, verified: false)
          raise ValidationError.new("statement_email_unconfirmed", "Confirm the email already listed in My info before sending a pay stub.")
        end

        message = if origin == "self"
          "Add and confirm your email in My info first."
        else
          "This worker has no email on file. Add one to their record first."
        end
        raise ValidationError.new("no_email_on_file", message)
      end
      # Only while the company's employee app is on. A demo company, or any
      # company in a demo organization, emails only allow-listed addresses
      # (DemoOutbound); a real company that opted in emails the worker's own
      # address on file.
      unless DemoOutbound.employee_app_open?(locked_company)
        raise ForbiddenError.new("employee_app_off", "The employee app is off for this company, so pay stubs can't be emailed.")
      end
      if demo_contained?(locked_company) && !DemoOutbound.allowed?(recipient)
        raise ForbiddenError.new("recipient_not_allowed", "This demo company can't email that address.")
      end

      recipient
    end

    def demo_contained?(company)
      company.demo? || DemoOutbound.demo_organization?(company.organization)
    end

    def check_limits!(locked_company, employee, actor, entry, origin, now)
      links = WorkerStatementLink.where(company_id: locked_company.id, employee_id: employee.id)
      if origin == "self"
        WorkerStatements.check_limit!(:self_sends, links.where(origin: "self"), now)
      else
        WorkerStatements.check_limit!(:sends_to_worker, links.where.not(origin: "self"), now)
        WorkerStatements.check_limit!(:sends_by_sender,
          WorkerStatementLink.where(company_id: locked_company.id, sent_by_user_id: actor.id).where.not(origin: "self"), now)
      end
      WorkerStatements.check_limit!(:per_statement, links.where(statement_ref: entry.id), now)
    end

    def deliver!(sent, token, app_url)
      link = sent[:link]
      response = begin
        DemoOutbound.scoped(sent[:company], channel: CHANNEL) do
          PortalNotifications::Transport.deliver(
            message(sent[:company], link, token, app_url).payload(to: sent[:recipient]),
            idempotency_key: "worker-statement-link-#{link.id}"
          )
        end
      rescue StandardError => error
        Rails.logger.warn("[WorkerStatements] Link email failed for link #{link.id}: #{error.class}")
        cancel!(sent, "failed", error_class: error.class.name)
        raise DeliveryFailedError
      end

      if response["suppressed"]
        cancel!(sent, "suppressed")
        raise ForbiddenError.new("recipient_not_allowed", "This company can't email that address.")
      end

      finalize!(sent, response["captured"] || response["staging_captured"] || response["local_captured"] ? "captured" : "sent")
    end

    # Company and switches (WorkerStatements.with_locked_company) -> worker
    # advisory lock -> request -> link, the order the send took, so a
    # switch-off during the send cancels the link instead of activating it.
    def finalize!(sent, status)
      link = sent[:link]
      WorkerStatements.with_locked_company(sent[:company]) do
        WorkerStatements.lock_worker!(link.employee_id)
        request = WorkerStatementRequest.where(company_id: link.company_id, id: link.request_id).lock("FOR UPDATE").first if link.request_id
        locked = WorkerStatementLink.where(company_id: link.company_id, id: link.id).lock("FOR UPDATE").first
        # A slow send that lost its reservation (recovered as failed, maybe
        # retried) must not bring the old link to life.
        raise DeliveryFailedError unless locked && locked.email_status == "pending" && locked.revoked_at.nil?

        request.update!(status: "fulfilled", resolved_by_user: sent[:actor], resolved_at: Time.current) if request&.open?
        locked.update!(email_status: status, emailed_at: Time.current)
        audit_link!(:sent, locked, actor: sent[:actor], employee: sent[:employee], company: sent[:company],
          actor_scope: sent[:actor_scope])
        { link: WorkerStatements.serialize_link(locked), request: request && serialize_request(request) }.compact
      end
    rescue StandardError => error
      raise if error.is_a?(Timekeeping::Kiosk::Error)

      Rails.logger.warn("[WorkerStatements] Recording link #{link.id} failed: #{error.class}")
      cancel!(sent, "failed", error_class: error.class.name)
      raise DeliveryFailedError
    end

    # update_columns: this must stick even when the record is what failed.
    def cancel!(sent, status, **extra)
      link = sent[:link]
      WorkerStatementLink.where(company_id: link.company_id, id: link.id).update_all(email_status: status, updated_at: Time.current)
      link.email_status = status
      audit_link!(:failed, link, actor: sent[:actor], employee: sent[:employee], company: sent[:company],
        actor_scope: sent[:actor_scope], **extra)
    rescue StandardError => error
      Rails.error.report(error, handled: true, severity: :error, context: { operation: "worker_statement_link_cancel", link_id: link.id })
    end

    # No address, token or URL: the digest and blind facts only.
    def audit_link!(event, link, actor:, employee:, company:, actor_scope:, **extra)
      AuditLog.record!(
        user: actor, organization_id: company.organization_id, company_id: company.id,
        action: LINK_ACTIONS.fetch(event), record_type: "WorkerStatementLink", record_id: link.id,
        subject_name: employee.full_name, event_category: "employee_portal",
        metadata: {
          link_id: link.id, employee_id: employee.id, request_id: link.request_id, origin: link.origin,
          actor_scope: actor_scope.to_s, statement_id: link.statement_ref, pay_date: link.pay_date.iso8601,
          email_status: link.email_status, expires_at: link.expires_at.iso8601, max_uses: link.max_uses, **extra
        }.compact
      )
    end

    def message(company, link, token, app_url)
      date = link.pay_date.strftime("%B %-d, %Y")
      url = "#{app_url}/pay-stub#link=#{token}"
      expires = link.expires_at.in_time_zone(PayrollBusinessClock::TIME_ZONE).strftime("%B %-d at %-l:%M %p")
      EmployeeEmails::Message.new(
        brand: EmployeeEmails::Brand.for(company),
        subject: "Your pay stub for #{date}",
        heading: "Your pay stub is ready",
        paragraphs: [
          "Here's a link to your pay stub for #{date} from #{company.name}.",
          "You can download it #{link.max_uses} times until #{expires} (Guam time). Anyone with this link can open your pay stub, so don't forward this email."
        ],
        action: { label: "Open your pay stub", url: url, text_line: "Open your pay stub: #{url}" },
        closing: [ "If you didn't ask for this, contact #{company.name}." ],
        preheader: "Your pay stub for #{date} is ready."
      )
    end

    # --- Reach ---

    def assert_scope!(scope)
      raise ArgumentError, "Unknown worker statement scope: #{scope.inspect}" unless SCOPES.include?(scope)
    end

    def supervisor?(scope)
      scope == SUPERVISOR_SCOPE
    end

    def own_employee_ids(company, actor)
      EmployeeAccountLink.where(company_id: company.id, user_id: actor.id).pluck(:employee_id).to_set
    end

    # Unlocked read for the list endpoints.
    def reachable_worker(company, actor, employee_id, scope)
      employee = Employee.find_by(id: employee_id, company_id: company.id)
      return unless employee && WorkerStatements.current_worker?(employee)
      return if own_employee_ids(company, actor).include?(employee.id)
      return employee unless supervisor?(scope)

      group_ids = Timekeeping::ShiftReview.assigned_review_group_ids_for(company: company, actor: actor)
      assignment = TimekeepingWorkerAssignment.active.where(company_id: company.id, employee_id: employee.id).first
      employee if assignment && group_ids.include?(assignment.review_group_id)
    end

    # One not-found answer for anyone outside the actor's reach. Review-group
    # rows are read FOR SHARE, as ShiftReview does, so a reviewer removal
    # waits for this send or lands before it.
    def lock_reachable_worker!(locked_company, actor, employee_id, scope, require_current:)
      group_ids = if supervisor?(scope)
        Timekeeping::ShiftReview.assigned_review_group_ids_for(company: locked_company, actor: actor, lock: "FOR SHARE")
      end
      employee = Employee.where(company_id: locked_company.id).lock("FOR SHARE").find_by(id: employee_id)
      reachable = employee.present? &&
        (!require_current || WorkerStatements.current_worker?(employee)) &&
        !EmployeeAccountLink.where(company_id: locked_company.id, employee_id: employee.id, user_id: actor.id).exists?
      if reachable && group_ids
        assignment = TimekeepingWorkerAssignment.active.where(company_id: locked_company.id, employee_id: employee.id)
          .lock("FOR SHARE").first
        reachable = assignment.present? && group_ids.include?(assignment.review_group_id)
      end
      raise NotFoundError.new("worker_not_found", "Worker not found.") unless reachable

      employee
    end

    def serialize_worker(employee, open_request)
      {
        employee_id: employee.id.to_s,
        full_name: employee.full_name,
        email_on_file: WorkerStatements.on_file_email(employee, verified: false).present?,
        open_request_id: open_request&.id&.to_s
      }
    end

    def serialize_request(request)
      {
        id: request.id.to_s,
        employee_id: request.employee_id.to_s,
        full_name: request.employee.full_name,
        source: request.source,
        # What the time clock told the worker they'd get, so the sender sends that one.
        asked_for: request.scope,
        status: request.status,
        requested_at: request.created_at.iso8601,
        resolved_at: request.resolved_at&.iso8601
      }
    end
  end
end
