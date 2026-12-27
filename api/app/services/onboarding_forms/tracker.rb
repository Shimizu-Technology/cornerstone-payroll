# frozen_string_literal: true

module OnboardingForms
  # The forms tracker (onboarding spec v6 §3): every active W-2 employee's W-4
  # and every active contractor's W-9, with a status computed on read from the
  # records payroll already keeps. Nothing here writes, and nothing here
  # changes withholding.
  #
  # W-4 status reads the election in effect today (Employee#w4_election_on,
  # the rule payroll uses). An imported election is evidence of a W-4, not
  # the certificate, so it reads "On file elsewhere" until someone finds the
  # paper or records that they searched and didn't (31.3402(f)(4)-1(a) keeps a
  # furnished certificate in effect; the app never switches anyone to default
  # withholding on its own).
  class Tracker
    W4_STATUSES = {
      # In the employee app or on an emailed W-4 link (the key predates links).
      "signed_in_app" => "Signed electronically",
      "paper_on_file" => "Paper on file",
      "keyed_scan_missing" => "Keyed in, scan missing",
      "on_file_elsewhere" => "On file elsewhere — find or upload the paper",
      "missing" => "Missing",
      "missing_no_paper_found" => "Missing — no paper found",
      "missing_exempt_expired" => "Missing — exempt expired",
      "exempt_renew" => "Exempt, renew by",
      "set_by_agency" => "Set by tax agency"
    }.freeze
    W9_STATUSES = {
      "signed_electronically" => "Signed electronically",
      "paper_w9_on_file" => "Paper W-9 on file",
      "marked_on_file" => "Marked on file, scan missing",
      "ready_to_review" => "Ready to review",
      "applied_for" => "Applied For, due",
      "out_of_date" => "Out of date",
      "missing_tin_on_file" => "Missing — TIN on file",
      "missing_no_tin" => "Missing — no TIN"
    }.freeze
    W4_MISSING = %w[missing missing_no_paper_found missing_exempt_expired].freeze
    # W-9 invite deliveries that reached (or are on their way to) the contractor.
    W9_DELIVERED = %w[sent captured delivered delayed].freeze
    W9_MISSING = %w[missing_tin_on_file missing_no_tin out_of_date].freeze
    IMPORTED_SOURCES = %w[legacy_profile quickbooks_history].freeze
    # The W-9 TIN types that match the profile's 1099 TIN type (an ITIN files as an SSN).
    STAFF_LOGIN_BLOCK = "Address belongs to a staff member or manager"
    PENDING_REVIEW = "Signed, ready to review"
    RETURNED = "W-4 returned, send again"
    W9_TIN_TYPES = { "SSN" => %w[ssn itin], "EIN" => %w[ein] }.freeze
    NEXT_ACTIONS = {
      "keyed_scan_missing" => "Upload the scan",
      "on_file_elsewhere" => "Upload the paper, or mark Searched, not found",
      "w4_ready_to_review" => "Review the signed W-4",
      "missing" => "Send W-4 invite, print a code, sign in person, or upload paper",
      "missing_no_paper_found" => "Send W-4 invite, print a code, sign in person, or upload paper",
      "missing_exempt_expired" => "Send W-4 invite. A new W-4 is needed to claim exempt again.",
      "exempt_renew" => "Send W-4 invite",
      "set_by_agency" => "No send. A W-4 can only raise withholding.",
      "marked_on_file" => "Upload the paper W-9",
      "ready_to_review" => "Review",
      "applied_for" => "Follow up by the due date",
      "out_of_date" => "Ask for a new W-9",
      "missing_tin_on_file" => "Upload a paper W-9",
      "missing_no_tin" => "Upload a paper W-9. Blocks 1099s."
    }.freeze
    # The row's link is still open: the one thing a manager can do now is send
    # a new one, which replaces it (W4Routes/W9Routes.close_others!).
    W4_OPEN_ACTION = "Waiting on them. Send again if they need a new link; the old one stops working."
    W9_OPEN_ACTION = "Waiting on them. Send again from their employee page if they need a new link; " \
      "the old one stops working. Or upload a paper W-9."
    # A W-4 send this recent counts as an open request: bulk skips the person.
    OPEN_REQUEST_FOR = 7.days
    # Where a W-4 row's latest request stands (Row#w4_turn): its email is going
    # out; it failed, wasn't emailed, or may not have gone (the sender's turn);
    # or the worker has it, as an emailed link or in the employee app (signed
    # up or not yet).
    W4_TURNS = %w[sending not_delivered not_emailed not_confirmed link app app_not_signed_up].freeze
    NEVER_RECEIVED_LABEL = "No W-4 ever received"
    NEVER_RECEIVED_NOTE = "Staff decide withholding case by case. Nothing changes automatically."

    Row = Data.define(:employee, :form, :status, :status_label, :due_on, :next_action, :request_line, :has_email,
      :app_state, :no_email_pile, :never_received, :redo_needed, :search, :send_block, :default_selected, :wording,
      :last_send, :open_request, :awaiting_worker, :review_id, :w4_turn) do
      def missing?
        form == "w4" ? W4_MISSING.include?(status) : W9_MISSING.include?(status)
      end
    end

    # The W-4 request an employee sees in the employee app (open_w4_request).
    # wording is what the email said; submitted is true while their signed
    # W-4 waits for staff review.
    OpenW4Request = Data.define(:requested_on, :wording, :submitted)
    # The W-9 a contractor sees in the employee app (open_w9_request). One of
    # the two dates is set: requested_on while it waits on them, signed_on
    # once they signed and it waits for review.
    OpenW9Request = Data.define(:requested_on, :signed_on)

    attr_reader :company, :today

    # staff: true for a Cornerstone staff caller, who sees why an address is
    # blocked. Clients get a generic reason, checked only against logins tied
    # to this company, so the tracker never says whose login an address is.
    # employee_ids: read only these employees (one employee's own app reads
    # their request without loading the whole company).
    def initialize(company, today: PayrollBusinessClock.today, staff: false, employee_ids: nil)
      @company = company
      @today = today
      @staff = staff ? true : false
      @employee_ids = employee_ids&.map(&:to_i)
    end

    def setting
      @setting ||= OnboardingFormSetting.for(company)
    end

    def rows
      @rows ||= w4_rows + w9_rows
    end

    def row_for(employee_id, form: "w4")
      rows.find { |row| row.employee.id == employee_id && row.form == form }
    end

    # The open W-4 request this employee was emailed, or nil. Same rule as the
    # tracker's Open request count (w4_request_open?), so Home and the tracker
    # never disagree: sent while the sign-up link lives, and not yet answered
    # by a W-4 signed in the app, paper, or a returned form. The tracker also
    # counts a queued send; Home waits until its email has gone out.
    def open_w4_request(employee)
      send = last_send(employee)
      return unless w4_request_open?(employee, send)

      OpenW4Request.new(requested_on: send.sent_at.in_time_zone(EmployeeEmails::Message::GUAM_TIME_ZONE).to_date,
        wording: send.wording, submitted: pending_w4_review_ids.include?(employee.id))
    end

    # The W-9 a contractor sees in the employee app (piece 3b), or nil:
    # signed_on while a W-9 they signed waits for review, otherwise
    # requested_on while the company still waits for one from them. Waiting
    # means an open W-9 request (hr.form_requests), or a W-9 link that reached
    # them and isn't answered (w9_awaiting_worker?, the tracker's own rule).
    # A paper W-9 staff uploaded answers the request; it never reads as
    # "signed" here. Reads only, like the rest of the tracker.
    def open_w9_request(employee)
      return unless employee.contractor? && employees.any? { |listed| listed.id == employee.id }

      pending = pending_w9_review(employee)
      if pending
        submission = pending.submission
        return OpenW9Request.new(requested_on: nil, signed_on: submission.received_on) if submission.source == "contractor_esigned"

        return
      end

      requested_on = [ open_w9_form_request_on(employee),
        (w9_open_request_on(employee, nil) if w9_awaiting_worker?(employee, nil, latest_w9_review(employee))) ].compact.min
      OpenW9Request.new(requested_on: requested_on, signed_on: nil) if requested_on
    end

    def app_enabled?
      @app_enabled ||= EmployeeAccountLink.new(company: company).portal_enabled?
    end

    # How a W-4 invite would reach this employee now: "link" (an emailed W-4
    # link they sign without a login) or "app" (the employee app). The send
    # dialogs say which, so a sender knows what the worker gets.
    def w4_route(employee)
      link_route?(employee) ? "link" : "app"
    end

    private

    def employees
      @employees ||= only_listed(company.employees).where(status: "active")
        .where("termination_date IS NULL OR termination_date > ?", today)
        .includes(:employee_w4_elections).order(:last_name, :first_name, :id).to_a
    end

    def w4_rows
      employees.select(&:w2_employee?).map { |employee| w4_row(employee) }
    end

    def w9_rows
      employees.select(&:contractor?).map { |employee| w9_row(employee) }
    end

    # ---------- W-4 ----------

    def w4_row(employee)
      election = employee.w4_election_on(today)
      search = latest_search(employee, "w4")
      status, due_on = w4_status(employee, election, search)
      redo_needed = setting.redo_all? && !w4_received_since?(employee, election, setting.redo_all_since)
      send = last_send(employee)
      block = w4_send_block(employee, status)
      open_since = open_request_on(employee, send)
      review_id = pending_w4_reviews[employee.id]
      # A signed W-4 waiting for review was received: the row reads "Signed,
      # ready to review", not "No W-4 ever received". It still isn't done
      # until staff approve it, and a returned one counts as never again.
      never = review_id.nil? && W4_MISSING.include?(status) && status != "missing_exempt_expired" && !w4_ever_received?(employee)
      wording = if W4_MISSING.include?(status) then "please_complete"
      elsif status == "exempt_renew" then "exempt_renewal"
      elsif redo_needed then "redo_requested"
      else "optional_update"
      end
      Row.new(
        employee: employee, form: "w4", status: status, status_label: W4_STATUSES.fetch(status), due_on: due_on,
        next_action: w4_next_action(status, review_id, block, open_since),
        request_line: w4_request_line(employee, send), has_email: email?(employee),
        app_state: app_state(employee), no_email_pile: no_email_pile?(employee), never_received: never,
        redo_needed: redo_needed, search: search, send_block: block,
        default_selected: block.nil? && open_since.nil? && (W4_MISSING.include?(status) || status == "exempt_renew" || redo_needed),
        wording: wording, last_send: send, open_request: open_since,
        # An unanswered request is open even when an earlier W-4 is on file
        # (an optional update or a redo request); the tracker then doesn't
        # count the row as done. #1502's employee Home prompt agrees.
        awaiting_worker: review_id.nil? && w4_awaiting_worker?(employee, send), review_id: review_id,
        w4_turn: (w4_turn(employee, send) if review_id.nil? && status != "set_by_agency")
      )
    end

    # Where the latest W-4 request stands, for the row's "whose turn" line:
    # W4_TURNS, or nil when no request is out. awaiting_worker stays as it is
    # (it drives the Open request count and "done"); this only says why. A
    # signed W-4 waiting for review and an agency letter both win over it, so
    # the caller leaves it out for those.
    def w4_turn(employee, send)
      return unless send
      return "sending" if send.status == "queued"
      if %w[failed skipped].include?(send.status)
        # A failed send has no sent_at: a W-4 received since it was made answers it.
        return if w4_request_answered?(employee, send.created_at) || w4_returned_since?(employee, send.created_at)

        return "not_emailed" if send.status == "skipped"
        # The send stopped before anyone could tell whether the email went out.
        return "not_confirmed" if send.reason_code == "unconfirmed"

        return "not_delivered"
      end
      return unless w4_request_open?(employee, send)
      return w4_link_turn(w4_invites[send.employee_w4_invite_id]&.delivery_status) if send.channel == "w4_link"

      # A sign-up that is locked, revoked or expired isn't the worker's to do:
      # no turn here, so the row says what staff or the manager do next.
      link = links[employee.id]
      return "app" if link&.active?

      "app_not_signed_up" if link&.invite_open? && !link.activation_locked?
    end

    # The W-9 side's rule (W9_DELIVERED): only a delivery known to have gone
    # out puts the link in the worker's hands.
    def w4_link_turn(delivery)
      return "link" if W9_DELIVERED.include?(delivery)
      return "not_emailed" if delivery == "skipped"
      return "not_confirmed" if delivery.nil? || delivery == "unknown"

      "not_delivered"
    end

    def w4_next_action(status, review_id, block, open_since)
      return NEXT_ACTIONS["w4_ready_to_review"] if review_id
      # An open request the tracker's Send again button can replace.
      return W4_OPEN_ACTION if open_since && block.nil? && status != "set_by_agency"

      NEXT_ACTIONS[status]
    end

    def w4_status(employee, election, search)
      return [ "missing", nil ] if election.nil? || election.source == "default_withholding"
      return [ "missing_exempt_expired", nil ] if election.source == "system_exempt_lapse"
      return [ "set_by_agency", nil ] if EmployeeW4Election::AGENCY_SOURCES.include?(election.source)

      if election.withholding_exempt && election.exempt_tax_year
        deadline = W4FormEdition.exempt_renewal_deadline_for(election.exempt_tax_year)
        return [ "exempt_renew", deadline ] if deadline >= today

        # Past the deadline the exemption has ended (26 CFR
        # 31.3402(f)(4)-1(b)(1)), even before (or, for a year with no
        # recorded edition, without) W4ExemptLapseService recording the lapse.
        return [ "missing_exempt_expired", nil ]
      end

      return [ "signed_in_app", nil ] if election.source == "employee_esigned"

      scanned = scanned?(employee, election)
      return [ "paper_on_file", nil ] if election.source == "paper" || (scanned && EmployeeW4Election::SIGNED_FORM_SOURCES.include?(election.source))

      status = if EmployeeW4Election::SIGNED_FORM_SOURCES.include?(election.source) && election.w4_signed_on.present?
        "keyed_scan_missing"
      else
        # legacy_profile, quickbooks_history, or a signed-form source with no
        # signed date, signature or scan (bulk import, QuickBooks bootstrap).
        "on_file_elsewhere"
      end
      return [ "missing_no_paper_found", nil ] if status == "on_file_elsewhere" && search && search.recorded_at >= election.created_at

      [ status, nil ]
    end

    # A W-4 the company actually received at some point: one signed in the
    # app, a paper form, or a keyed form with a signed date or scan. Imports
    # alone don't count.
    def w4_ever_received?(employee)
      employee.employee_w4_elections.any? do |election|
        election.source == "employee_esigned" || election.source == "paper" ||
          (EmployeeW4Election::SIGNED_FORM_SOURCES.include?(election.source) &&
            (election.w4_signed_on.present? || scanned?(employee, election)))
      end
    end

    # The election in effect came from a form received since `since`: signed
    # in the app or entered from paper since then, or a staff-keyed or
    # employee_creation form whose scan was uploaded since then.
    def w4_received_since?(employee, election, since)
      return false unless election && since
      return election.created_at >= since if %w[employee_esigned paper].include?(election.source)
      return false unless EmployeeW4Election::SIGNED_FORM_SOURCES.include?(election.source)

      (w4_uploads[employee.id] || []).any? do |_employee_id, election_id, request_id, created_at|
        created_at >= since && (election_id == election.id ||
          (request_id && request_id == election.employee_change_request_id))
      end
    end

    def scanned?(employee, election)
      scanned_election_ids(employee).include?(election.id) ||
        (election.employee_change_request_id.present? && scanned_request_ids(employee).include?(election.employee_change_request_id))
    end

    def w4_send_block(employee, status)
      return "Set by a tax agency letter" if status == "set_by_agency"
      # Their signed W-4 is waiting for staff review: asking again would
      # re-email someone who already answered. Not selected, not batched.
      return PENDING_REVIEW if pending_w4_reviews.key?(employee.id)

      contact_block(employee) || (link_route?(employee) ? nil : app_block(employee))
    end

    # The worker gets an emailed W-4 link rather than the app (W4Delivery).
    def link_route?(employee)
      W4Delivery.route_for(employee, link: links[employee.id], link_enabled: link_enabled?, online_open: online_open?) == :link
    end

    def link_enabled?
      @link_enabled = W4Delivery.link_enabled?(company, setting: setting) if @link_enabled.nil?
      @link_enabled
    end

    def online_open?
      @online_open = W4Request.online_open?(company) if @online_open.nil?
      @online_open
    end

    # The Guam date of an open W-4 request (queued, or sent in the last
    # OPEN_REQUEST_FOR), or nil. Bulk skips these; a single send replaces one.
    # A request the worker has answered is closed: an election signed in the
    # app (applied) or paper received since it went out. A signed W-4 still
    # awaiting review doesn't close it here; w4_send_block holds that worker
    # back instead, so they are never re-emailed meanwhile.
    def open_request_on(employee, send)
      return unless send
      return PayrollBusinessClock.today if send.status == "queued"
      return unless send.status == "sent" && send.sent_at && send.sent_at > OPEN_REQUEST_FOR.ago
      # A closed or locked-out W-4 link asks nothing more of the worker.
      return if send.channel == "w4_link" && !usable_w4_invite?(send)
      return if w4_request_answered?(employee, send.sent_at)
      # Staff returned what they signed: the request is over, ask again.
      return if w4_returned_since?(employee, send.sent_at)

      send.sent_at.in_time_zone(EmployeeEmails::Message::GUAM_TIME_ZONE).to_date
    end

    # Whether a W-4 request still waits on the worker: queued (its email is
    # going out), or open per w4_request_open?.
    def w4_awaiting_worker?(employee, send)
      send&.status == "queued" || w4_request_open?(employee, send)
    end

    # The one "open" rule, shared by the tracker and the employee app's Home
    # prompt (open_w4_request): sent within the sign-up link's life
    # (EmployeeAccountLink::INVITE_LIFETIME; redeem checks invite_open?) and
    # not answered or returned since. Only a W-4 received after the request
    # answers it, so an optional_update or redo_requested request stays open
    # though an earlier W-4 is on file. Wider than open_request_on, whose
    # OPEN_REQUEST_FOR window is only the bulk skip.
    def w4_request_open?(employee, send)
      return false unless send&.status == "sent" && send.sent_at && send.sent_at > EmployeeAccountLink::INVITE_LIFETIME.ago
      # An emailed W-4 link that closed (reported, replaced, expired) waits on staff, not the worker.
      return false if send.channel == "w4_link" && !usable_w4_invite?(send)

      !w4_request_answered?(employee, send.sent_at) && !w4_returned_since?(employee, send.sent_at)
    end

    # The send's emailed W-4 link can still be opened and verified: pending,
    # not expired, and not locked out by wrong codes.
    def usable_w4_invite?(send)
      invite = w4_invites[send.employee_w4_invite_id]
      invite.present? && invite.usable? && !invite.otp_locked_out?
    end

    def w4_request_answered?(employee, sent_at)
      paper = w4_paper_received_at(employee)
      (paper && paper >= sent_at) || signed_in_app_since?(employee, sent_at)
    end

    def w4_request_line(employee, send)
      return PENDING_REVIEW if pending_w4_reviews.key?(employee.id)

      paper = w4_paper_received_at(employee)
      return "Paper received" if send&.sent_at && paper && paper >= send.sent_at
      return unless send
      # Signed in the app since the request: it's done, nothing is open.
      return if send.sent_at && signed_in_app_since?(employee, send.sent_at)
      return RETURNED if send.sent_at && w4_returned_since?(employee, send.sent_at)

      date = send.sent_at || send.created_at
      day = date.in_time_zone(EmployeeEmails::Message::GUAM_TIME_ZONE).strftime("%b %-d")
      case Batch.live_status(send, links: revoke_failed_links)
      when "queued" then "Sending…"
      when "failed" then "Invite couldn't be sent"
      when "skipped" then "Invite not sent (#{(@staff && send.staff_message.presence) || send.message.presence || 'skipped'})"
      when "cancelled" then "Request cancelled"
      when "revoked" then "Invite revoked #{day}"
      when "revoke_pending" then "Batch cancelled. Closing this invite; it retries on its own."
      when "superseded" then "Batch cancelled. A newer invite stays open."
      when "revoke_failed" then "Batch cancelled, but this invite couldn't be revoked. Revoke it from the employee page."
      else
        return w4_link_line(send, day) if send.channel == "w4_link"

        link = links[employee.id]
        # date, not sent_at: a send whose email never confirmed has none.
        if link&.active? && link.activated_at && link.activated_at >= date
          "Signed up, W-4 not started"
        else
          "Sent #{day}#{send.email_status == 'sent' ? '' : " · #{send.email_status}" if send.email_status}"
        end
      end
    end

    def w4_link_line(send, day)
      invite = w4_invites[send.employee_w4_invite_id]
      return "W-4 link sent #{day}" unless invite
      return "Bounced" if EmailedFormLink::FINAL_DELIVERY_STATUSES.include?(invite.delivery_status)
      return "W-4 link email failed" if invite.delivery_status == "failed"
      return "W-4 link not emailed" if invite.delivery_status == "skipped"
      if invite.status == "revoked"
        return "They said the W-4 link reached the wrong person. Check their email, then send again." if invite.revoke_reason == "recipient_reported"

        return "W-4 link closed"
      end
      return "W-4 link closed" if invite.otp_locked_out?
      return "W-4 link expired, send again" if invite.expired?

      "W-4 link sent #{day}"
    end

    def w4_invites
      @w4_invites ||= begin
        ids = sends.values.filter_map(&:employee_w4_invite_id)
        ids.empty? ? {} : EmployeeW4Invite.where(company_id: company.id, id: ids).index_by(&:id)
      end
    end

    # A W-4 review staff rejected after this time (the signed form went back).
    def w4_returned_since?(employee, time)
      rejected_at = w4_rejected_at[employee.id]
      rejected_at.present? && rejected_at >= time
    end

    def w4_rejected_at
      @w4_rejected_at ||= only_listed(EmployeeChangeRequest.for_company(company.id).rejected.where(request_kind: "w4"), :employee_id)
        .group(:employee_id).maximum(:reviewed_at)
    end

    def signed_in_app_since?(employee, time)
      employee.employee_w4_elections.any? { |election| election.source == "employee_esigned" && election.created_at >= time }
    end

    # ---------- W-9 ----------

    def w9_row(employee)
      review = latest_w9_review(employee)
      pending = pending_w9_review(employee)
      search = latest_search(employee, "w9")
      status, due_on = w9_status(employee, pending, review)
      redo_needed = setting.redo_all? && !(review && %w[applied applied_for_pending_tin].include?(review.status) &&
        review.submission.created_at >= setting.redo_all_since)
      send = last_w9_send(employee)
      # Bulk W-9 invites (W9Batch): why this contractor can't get one now.
      block = W9Batch.send_block(employee: employee, status: status, pending_review: pending, redo_needed: redo_needed,
        contact_block: contact_block(employee), unavailable: w9_unavailable)
      open_since = w9_open_request_on(employee, send)
      Row.new(
        employee: employee, form: "w9", status: status, status_label: W9_STATUSES.fetch(status), due_on: due_on,
        next_action: w9_next_action(status, block, open_since, open_link: W9_DELIVERED.include?(open_w9_invites[employee.id]&.delivery_status)), request_line: w9_request_line(employee, pending, send, review), has_email: email?(employee),
        app_state: app_state(employee), no_email_pile: no_email_pile?(employee), never_received: false,
        redo_needed: redo_needed, search: search, send_block: block,
        default_selected: block.nil? && open_since.nil? && (W9_MISSING.include?(status) || redo_needed),
        wording: W9Batch::WORDING, last_send: send, open_request: open_since,
        awaiting_worker: send&.status == "queued" || w9_awaiting_worker?(employee, pending, review), review_id: pending&.id,
        w4_turn: nil
      )
    end

    def w9_status(employee, pending, review)
      return [ "ready_to_review", nil ] if pending
      return [ "applied_for", review.tin_follow_up_due_on ] if review&.status == "applied_for_pending_tin"

      if review&.status == "applied"
        submission = review.submission
        # A paper upload stores the scan, not the TIN fields, so there is
        # nothing digital to compare: an approved paper W-9 is on file.
        return [ "paper_w9_on_file", nil ] if submission.paper_upload?
        return [ "out_of_date", nil ] if w9_out_of_date?(employee, submission)

        return [ "signed_electronically", nil ]
      end
      return [ "marked_on_file", nil ] if employee.w9_on_file?

      employee.form_1099_tin ? [ "missing_tin_on_file", nil ] : [ "missing_no_tin", nil ]
    end

    # The profile's payee name, TIN or TIN type changed after the W-9 was
    # applied. The payee is the business name for a business contractor
    # (Line 2 counts for a disregarded entity), otherwise the legal name.
    # The whole TIN, as W9ApplyGuards.replaces_tin? compares it: the HMAC of
    # the profile TIN (already read for the last four) against the
    # submission's fingerprint. A legacy submission with no fingerprint, or a
    # key that isn't available here, falls back to the last four and type.
    def tin_fingerprint_differs?(digits, submission)
      fingerprint = submission.try(:tin_fingerprint)
      return false if fingerprint.blank?

      !W9TinFingerprint.matches?(digits, fingerprint: fingerprint, version: submission.tin_fingerprint_key_version)
    rescue KeyError
      false
    end

    def w9_out_of_date?(employee, submission)
      tin = employee.form_1099_tin
      return true if tin.nil? || submission.tin_last4.to_s != tin[:digits].last(4)
      return true unless W9_TIN_TYPES.fetch(tin[:type]).include?(submission.tin_type)
      return true if tin_fingerprint_differs?(tin[:digits], submission)

      line1 = submission.payload["line1_name"]
      return false if line1.blank?

      payee = (employee.business_contractor? && employee.business_name.presence) || employee.legal_name
      names = [ line1 ]
      names << submission.payload["line2_business_name"] if employee.business_contractor?
      names.compact_blank.none? { |name| W9ReviewIdentity.normalize(name) == W9ReviewIdentity.normalize(payee) }
    end

    # A W-9 link reached the contractor and they haven't answered it: nothing
    # signed is waiting for review and the email is known to have gone out.
    # Failed, skipped, bounced, complained or not yet recorded deliveries wait
    # on staff, not on the contractor. As for the W-4, a link sent to someone
    # with an earlier W-9 on file (a redo) is open until it's answered; the
    # tracker then doesn't count the row as done. Signing completes the link
    # and a paper upload revokes it (W9Routes.close_others!); a W-9 applied
    # (or applied as Applied For) since the link went out also answers it.
    def w9_awaiting_worker?(employee, pending, review)
      return false if pending

      invite = open_w9_invites[employee.id]
      return false unless invite && W9_DELIVERED.include?(invite.delivery_status)

      # Applied, or applied as Applied For (TIN pending), as redo_needed reads it.
      !(review && %w[applied applied_for_pending_tin].include?(review.status) && review.submission.created_at >= invite.created_at)
    end

    def w9_request_line(employee, pending, send = nil, review = nil)
      return "Signed, ready to review" if pending

      invite = open_w9_invites[employee.id]
      # A bulk send newer than the open link (or still going out, or a cancel
      # still closing the link it sent) says how it went, unless a newer
      # request (another W-9 link) or W-9 applied since has taken its place.
      closing = invite && send&.employee_w9_invite_id == invite.id && Batch::REVOKE_OWED.include?(send.status)
      if send && send.status != "sent" &&
          (send.status == "queued" || closing || ((invite.nil? || send.created_at > invite.created_at) && !w9_send_superseded?(send, review)))
        line = w9_send_line(send)
        return line if line
      end
      return unless invite

      day = invite.created_at.in_time_zone(EmployeeEmails::Message::GUAM_TIME_ZONE).strftime("%b %-d")
      return "Bounced" if EmployeeW9Invite::FINAL_DELIVERY_STATUSES.include?(invite.delivery_status)
      return "W-9 link email failed" if invite.delivery_status == "failed"
      return "W-9 link not emailed" if invite.delivery_status == "skipped"
      return "W-9 link created, email not confirmed" unless W9_DELIVERED.include?(invite.delivery_status)

      "W-9 link sent #{day}"
    end

    def w9_next_action(status, block, open_since, open_link: false)
      # A W-9 link is still open and its email went out (not failed, bounced or
      # merely a bulk send going out).
      return W9_OPEN_ACTION if open_link && block.nil? && W9_MISSING.include?(status)
      return NEXT_ACTIONS[status] unless block.nil? && open_since.nil? && W9_MISSING.include?(status)

      "Send a W-9 invite, or upload a paper W-9.#{' Blocks 1099s.' if status == 'missing_no_tin'}"
    end

    # A W-9 link other than this send's own was created after it, or a W-9
    # was applied from a submission made after it.
    def w9_send_superseded?(send, review)
      return true if review && review.submission.created_at > send.created_at

      (w9_invite_times[send.employee_id] || []).any? do |id, created_at|
        id != send.employee_w9_invite_id && created_at > send.created_at
      end
    end

    # Employee id => [[invite id, created_at], ...] for every W-9 link, any status.
    def w9_invite_times
      @w9_invite_times ||= only_listed(EmployeeW9Invite.where(company_id: company.id), :employee_id)
        .pluck(:employee_id, :id, :created_at).group_by(&:first).transform_values { |rows| rows.map { |row| row.drop(1) } }
    end

    def w9_send_line(send)
      day = (send.sent_at || send.created_at).in_time_zone(EmployeeEmails::Message::GUAM_TIME_ZONE).strftime("%b %-d")
      # The cancel's close read from the link as it is now (W9Batch.live_status).
      case Batch.live_status(send, invites: revoke_owed_invites)
      when "queued" then "Sending…"
      when "failed" then "W-9 link couldn't be sent"
      when "skipped" then "W-9 link not sent (#{(@staff && send.staff_message.presence) || send.message.presence || 'skipped'})"
      when "cancelled" then "Request cancelled"
      when "revoked" then "W-9 link closed #{day}"
      when "revoke_pending" then "Batch cancelled. Closing this W-9 link; it retries on its own."
      when "revoke_failed" then "Batch cancelled, but this W-9 link couldn't be closed. Send a new one from the employee page to replace it."
      end
    end

    # The Guam date of an open W-9 request (a bulk send going out, or a W-9
    # link that is still open), or nil. Bulk skips these.
    def w9_open_request_on(employee, send)
      return PayrollBusinessClock.today if send&.status == "queued"

      invite = open_w9_invites[employee.id]
      invite&.created_at&.in_time_zone(EmployeeEmails::Message::GUAM_TIME_ZONE)&.to_date
    end

    # The Guam date of this contractor's open W-9 request (OnboardingFormRequest),
    # or nil. Opened only while hr.form_requests is on; signing or paper closes it.
    def open_w9_form_request_on(employee)
      requested_at = only_listed(OnboardingFormRequest.open_requests.w9.where(company_id: company.id), :employee_id)
        .where(employee_id: employee.id).minimum(:requested_at)
      requested_at&.in_time_zone(EmployeeEmails::Message::GUAM_TIME_ZONE)&.to_date
    end

    def w9_unavailable
      @w9_unavailable = [ W9Batch.unavailable_reason(company) ] unless defined?(@w9_unavailable)
      @w9_unavailable.first
    end

    def last_w9_send(employee)
      w9_sends[employee.id]
    end

    # W-9 links behind the latest W-9 sends' owed closes, loaded once for every row.
    def revoke_owed_invites
      @revoke_owed_invites ||= W9Batch.revoke_owed_invites(w9_sends.values)
    end

    def w9_sends
      @w9_sends ||= only_listed(OnboardingFormSend.where(company_id: company.id, form_kind: "w9"), :employee_id)
        .select("DISTINCT ON (employee_id) onboarding_form_sends.*")
        .reorder(:employee_id, created_at: :desc, id: :desc).index_by(&:employee_id)
    end

    # ---------- shared ----------

    def email?(employee)
      EmployeeLinks.email_format?(EmployeeLinks.normalized_email(employee.email))
    end

    def no_email_pile?(employee)
      !email?(employee) && !links[employee.id]&.active?
    end

    def app_state(employee)
      link = links[employee.id]
      return "not_invited" unless link
      return "locked" if link.invited? && link.activation_locked?

      link.status
    end

    # Why this person can't get an emailed request now, or nil.
    def contact_block(employee)
      return "Add email first" unless email?(employee)

      issue = contact_statuses(employee)["email_issue"]
      return "Email on file looks like a placeholder. Add their own email first." if %w[placeholder placeholder_pattern].include?(issue)
      return "Address shared with another worker" if issue == "shared_with_coworker"
      if staff_or_manager_emails.include?(EmployeeLinks.normalized_email(employee.email))
        return @staff ? STAFF_LOGIN_BLOCK : EmployeeContactValidator::CLIENT_GENERIC_LOGIN_EMAIL_ERROR
      end
      return "Email bounced or was marked spam" if blocked_addresses[employee.id].include?(EmployeeLinks.normalized_email(employee.email))

      nil
    end

    def app_block(employee)
      return "The employee app isn't turned on for this company" unless app_enabled?

      link = links[employee.id]
      return unless link&.invited?
      return "Sign-up is locked. Unlock it from their employee page first." if link.activation_locked?
      return "Has a printed sign-up code" if link.invite_delivery == "code"
      return "A sign-up reset hasn't finished" if link.sign_up_reset_pending?

      nil
    end

    def contact_statuses(employee)
      @contact_context ||= EmployeeContactValidator.contact_details_context(company: company)
      EmployeeContactValidator.contact_details_status(employee, context: @contact_context)
    end

    # Logins that aren't employee app logins. For staff: users of this
    # company's organization and platform super admins (the rule of
    # EmployeeContactValidator#staff_can_confirm_login_email?). For a client:
    # only users tied to this company (their home company, or an unexpired
    # assignment to it), so a client never learns that an address is a
    # super admin's or another company's login. Any other login's address is
    # still refused when the invite is made (EmployeeLinks.login_email_taken?).
    def staff_or_manager_emails
      @staff_or_manager_emails ||= begin
        emails = employees.filter_map { |employee| EmployeeLinks.normalized_email(employee.email).presence }.uniq
        if emails.empty?
          Set.new
        else
          users = User.arel_table
          User.where(EmployeeContactValidator.normalized_email_node(users[:email]).in(emails))
            .where(@staff ? staff_login_scope(users) : company_login_scope(users))
            .where.not(role: "portal_employee").pluck(:email).to_set { |email| EmployeeLinks.normalized_email(email) }
        end
      end
    end

    def staff_login_scope(users)
      users[:organization_id].eq(company.organization_id).or(users[:role].eq(User.roles.fetch("super_admin")))
    end

    def company_login_scope(users)
      assigned = CompanyAssignment.where(company_id: company.id)
        .where("company_assignments.expires_at IS NULL OR company_assignments.expires_at > ?", Time.current)
        .select(:user_id)
      users[:company_id].eq(company.id).or(users[:id].in(assigned.arel))
    end

    def links
      @links ||= EmployeeAppRollout.new(company).latest_accesses(employees.map(&:id))
    end

    def latest_search(employee, form)
      searches.dig(employee.id, form)
    end

    def searches
      @searches ||= only_listed(EmployeeFormSearch.where(company_id: company.id), :employee_id).includes(:recorded_by).order(:recorded_at, :id)
        .each_with_object({}) do |search, by|
        (by[search.employee_id] ||= {})[search.form_kind] = search
      end
    end

    def last_send(employee)
      sends[employee.id]
    end

    # Links behind the latest sends' failed revokes, loaded once for every row.
    def revoke_failed_links
      @revoke_failed_links ||= Batch.revoke_failed_links(sends.values)
    end

    def sends
      @sends ||= only_listed(OnboardingFormSend.where(company_id: company.id, form_kind: "w4"), :employee_id)
        .select("DISTINCT ON (employee_id) onboarding_form_sends.*")
        .reorder(:employee_id, created_at: :desc, id: :desc).index_by(&:employee_id)
    end

    def w4_uploads
      @w4_uploads ||= only_listed(EmployeeSignedFormUpload.where(company_id: company.id, form_kind: "w4"), :employee_id)
        .pluck(:employee_id, :employee_w4_election_id, :employee_change_request_id, :created_at)
        .group_by(&:first)
    end

    def scanned_election_ids(employee)
      (w4_uploads[employee.id] || []).filter_map { |row| row[1] }.to_set
    end

    def scanned_request_ids(employee)
      (w4_uploads[employee.id] || []).filter_map { |row| row[2] }.to_set
    end

    # When paper last came back: a scan uploaded, or a paper W-4 staff keyed
    # in (W4PaperEntryService can record one without a scan).
    def w4_paper_received_at(employee)
      keyed = employee.employee_w4_elections.select { |election| election.source == "paper" }.map(&:created_at).max
      [ latest_w4_upload_at(employee), keyed ].compact.max
    end

    def latest_w4_upload_at(employee)
      (w4_uploads[employee.id] || []).map(&:last).max
    end

    # Employee id => their newest pending W-4 review (the one the review screen opens).
    def pending_w4_reviews
      @pending_w4_reviews ||= only_listed(EmployeeChangeRequest.for_company(company.id).pending, :employee_id)
        .where(request_kind: "w4").group(:employee_id).maximum(:id)
    end

    def pending_w4_review_ids
      @pending_w4_review_ids ||= pending_w4_reviews.keys.to_set
    end

    # Same rule as EmployeeW9Invite.blocking_delivery_for, for every row in
    # one query, for W-9 and W-4 link emails alike.
    def blocked_addresses
      @blocked_addresses ||= begin
        ids = employees.map(&:id)
        w4 = EmployeeW4Invite.blocked_addresses_by_employee(company_id: company.id, employee_ids: ids)
        EmployeeW9Invite.blocked_addresses_by_employee(company_id: company.id, employee_ids: ids).tap do |by|
          w4.each { |id, emails| by[id].merge(emails) }
        end
      end
    end

    # Only the reviews the status reads: never quarantined (wrong person) or
    # rejected ones, nor their submissions.
    def w9_reviews
      @w9_reviews ||= only_listed(EmployeeW9ReviewRequest.where(company_id: company.id, status: %w[pending applied applied_for_pending_tin]), :employee_id)
        .includes(:submission).order(:id).group_by(&:employee_id)
    end

    def only_listed(relation, column = :id)
      @employee_ids ? relation.where(column => @employee_ids) : relation
    end

    def pending_w9_review(employee)
      (w9_reviews[employee.id] || []).reverse.find(&:pending?)
    end

    def latest_w9_review(employee)
      (w9_reviews[employee.id] || []).reverse.find { |review| %w[applied applied_for_pending_tin].include?(review.status) }
    end

    def open_w9_invites
      @open_w9_invites ||= only_listed(EmployeeW9Invite.where(company_id: company.id), :employee_id).active_pending.order(:id).index_by(&:employee_id)
    end
  end
end
