# frozen_string_literal: true

require "cgi"

module PortalNotifications
  # Branded portal alerts use company names, dates and scoped destinations.
  # Legacy rendering preserves the provider payload for older claimed batches.
  class Email
    SUBJECT = "New activity in Cornerstone Payroll"
    MESSAGE_LINE = "You have a new message in the portal."
    UPDATE_LINE = "You have a new message or update in the portal."
    DIGEST_LINE = "You have updates waiting in Cornerstone Payroll."
    EMPLOYEE_FOOTER_LINE = "Replies to this email are not monitored."
    SIGN_IN_LINE = "Sign in to view it."
    FOOTER_LINE = "Please reply in the portal. Replies to this email are not monitored. " \
      "You can change these alerts under Notifications in your account menu."
    # Extra addresses belong to people without an account menu.
    EXTRA_ADDRESS_FOOTER_LINE = "Replies to this email are not monitored. " \
      "Contact Cornerstone to change who receives these alerts."
    CORNERSTONE_BLUE = "#194baa"

    FILE_REQUEST_EVENTS = %w[file_requested file_request_responded file_request_reviewed].freeze
    PAYROLL_REVIEW_EVENTS = %w[payroll_review_published payroll_review_decided].freeze

    CATALOG_COPY = {
      "w4_renewal_reminder" => [ "Form W-4 exemption ending", "Your exemption from withholding is ending. If your employer does not receive a new Form W-4 by the deadline, income tax withholding will be figured with the standard calculation, and the amount depends on your pay." ],
      "w4_lapsed" => [ "Form W-4 exemption ended", "Your exemption from withholding ended. Income tax withholding is now figured with the standard calculation, and the amount depends on your pay." ],
      "w4_renewal_client" => [ "Form W-4 renewals due", "Open the renewal list to see which employees need to submit a new form." ],
      "w4_renewal_staff" => [ "Form W-4 renewals due", "Open the renewal list to see which employees need to submit a new form." ],
      "w4_lapsed_client" => [ "Form W-4 renewal missed", "Open the renewal list to see the current status." ],
      "w4_lapsed_staff" => [ "Form W-4 renewal missed", "Open the renewal list to see the current status." ],
      "w4_paper_applied" => [ "W-4 applied", "Your paper Form W-4 was applied. Open the portal for its effective date." ],
      "w4_paper_status" => [ "W-4 status updated", "A paper Form W-4 was applied. Open the portal for its status." ],
      "w4_review_due" => [ "W-4 review due", "A Form W-4 needs review before payroll can proceed." ],
      "w4_received" => [ "Form W-4 received", "Open the employee portal to see your W-4 status." ],
      "w4_submitted" => [ "W-4 waiting for review", "A Form W-4 is waiting for review." ],
      "w4_status_changed" => [ "W-4 status updated", "A Form W-4 was reviewed. Open the portal for its status." ],
      "w4_applied" => [ "W-4 applied", "Your Form W-4 was applied. Open the portal for its effective date." ],
      "w4_invalid" => [ "W-4 could not be used", "Please sign a new W-4 or give your manager a signed paper W-4." ],
      "w9_submitted" => [ "W-9 waiting for review", "A contractor Form W-9 is waiting for review." ],
      "w9_status_changed" => [ "W-9 status updated", "A contractor Form W-9 status changed. Open the portal for details." ],
      "w9_link_reported" => [
        "A W-9 link reached the wrong person",
        "The person who opened a Form W-9 link said it wasn't meant for them, so the link was stopped. Check the contractor's email before sending a new one."
      ],
      "w4_link_reported" => [
        "A W-4 link reached the wrong person",
        "The person who opened a Form W-4 link said it wasn't meant for them, so the link was stopped. Check the employee's email before sending a new one."
      ],
      "w9_applied" => [ "Form W-9 on file", "Your Form W-9 was reviewed and placed on file." ],
      "w9_invalid" => [ "Form W-9 could not be used", "Please submit a new Form W-9 or give the requester a signed paper Form W-9." ],
      "payroll_committed" => [ "Payroll committed", "Payroll is final. Pay statements post on pay date." ],
      "payroll_commit_receipt" => [ "Payroll commit receipt", "A payroll run was committed and its firm receipt is ready." ],
      "admin_override" => [ "Administrative change recorded", "Sign in to review your client workspace." ],
      "payroll_reopened" => [ "Payroll rolled back or reopened", "View the current payroll status in the portal." ],
      "employee_change_submitted" => [ "Employee change request", "An employee change request is pending." ],
      "employee_verification_queued" => [
        "Employee updates to verify",
        "A client manager added or updated employee details. Review and verify them before committing payroll."
      ],
      "employee_verification_returned" => [
        "Review an employee update",
        "An employee update was sent back with a note. Sign in to review and update the record."
      ],
      "lifecycle_mode_activation_blocked" => [
        "Scheduled mode switch could not activate",
        "A scheduled switch to Client-managed employee lifecycle stayed in Cornerstone approves first because one or more preflight conditions changed. Sign in to review blockers and retry activation."
      ],
      "address_approval_requested" => [ "Address request to review", "An employee address request is pending." ],
      "employee_contact_changed" => [ "Employee contact changes", "Employee contact information changed." ],
      "employee_contact_confirmation_requested" => [ "Contact changes to confirm", "Employee contact or delivery changes need confirmation." ],
      "employee_signup_locked" => [ "Employee app sign-up locked", "An employee app sign-up was locked." ],
      "employee_invite_expiring" => [ "Employee app invite expiring", "An invite is due to expire." ],
      "tax_form_paper_required" => [ "Paper W-2 due", "A paper copy is due. The Year-end checklist shows the deadline." ],
      "w2_ready_to_post" => [ "W-2s ready to post", "The W-2 posting checklist is available." ],
      "credential_expiry_reminder_staff" => [
        "Employee credentials need attention",
        "One or more employee credentials or health certificates are expiring soon or expired. Sign in to review and record renewals."
      ],
      "credential_expiry_reminder_client" => [
        "Employee credentials need attention",
        "One or more employee credentials or health certificates are expiring soon or expired. Sign in to review and record renewals."
      ],
      "timekeeping_kiosk_paused" => [
        "Possible PIN guessing",
        "A site kiosk was paused after many wrong PINs. Sign in to Site kiosks to review and unlock it."
      ],
      "timekeeping_kiosk_pin_conflict" => [
        "Two workers share a time clock PIN",
        "A worker typed a PIN that is also an AIRE PIN that hasn't moved yet, so the time clock refused it. " \
          "Both workers now know that PIN. Sign in to Site kiosks, Workers, and choose Give PINs: it gives both workers " \
          "a new PIN. Until then the time clock refuses that PIN."
      ],
      "timekeeping_kiosk_pin_probe" => [
        "Many time clock PINs were tried",
        "Someone typed many PINs into Site kiosks or PIN help, which can be a way to look for workers' PINs. " \
          "Check the security log in Payroll, and if it wasn't expected, review who can manage time clocks."
      ],
      "timekeeping_kiosk_renewal_due" => [
        "Time clock setup ends soon",
        "Renew it in Site kiosks before it ends, or the tablet will need to be set up again."
      ]
    }.freeze

    # What a routine alert is about, in its title and first line. Retest, Dec 31:
    # "Portal update" didn't say whether payroll was ready or files had arrived.
    # %{firm} is the payroll firm. Never names, amounts or anyone's own words.
    ROUTINE_COPY = {
      "client_message" => [ "New message from your client", MESSAGE_LINE ],
      "client_upload" => [ "New files from your client", "Your client uploaded files in the portal." ],
      "payroll_submission_sent" => [ "Payroll files sent", "Your client sent payroll files for this pay period." ],
      # A later revision can change only a note or an answer, so it doesn't say files.
      "payroll_submission_updated" => [ "Payroll update sent", "Your client sent an update for this pay period." ],
      "staff_reply" => [ "New message from %{firm}", MESSAGE_LINE ],
      # The company's own manager can answer too, so it doesn't say who.
      "employee_change_decided" => [ "Change request answered", "There's an answer to a change you asked for." ],
      "payroll_submission_acknowledged" => [ "%{firm} has your payroll files", "%{firm} confirmed your payroll files for this pay period arrived." ],
      "payroll_submission_imported" => [ "%{firm} is working on your payroll", "%{firm} added your files to this pay period's payroll." ]
    }.freeze

    attr_reader :subject, :lines, :link, :footer

    def self.payroll_review_batch?(events)
      events.any? && events.all? { |event| PAYROLL_REVIEW_EVENTS.include?(event.event_type) }
    end

    # recipient: the user the email goes to, when there is one. A received
    # form links to its review page only for a recipient who can open it.
    def initialize(audience:, delivery_mode:, events:, app_user: true, legacy_renderer: false, recipient: nil)
      @recipient = recipient
      @delivery_firm = unless legacy_renderer || audience == "staff"
        firms = events.map { |event| safe_display_text(event.company&.organization&.name) }.uniq
        firms.first if firms.one?
      end
      @footer = if audience == "employee" then EMPLOYEE_FOOTER_LINE
      elsif app_user then FOOTER_LINE
      elsif legacy_renderer || audience == "staff" then EXTRA_ADDRESS_FOOTER_LINE
      else "Replies to this email are not monitored. Contact #{@delivery_firm || 'your payroll firm'} to change who receives these alerts."
      end

      unless legacy_renderer
        @branded_message = if events.one? && events.first.event_type == "payroll_commit_receipt"
          build_payroll_commit_receipt_message(event: events.first)
        elsif self.class.payroll_review_batch?(events)
          build_payroll_review_message(audience: audience, events: events)
        elsif audience == "client" && events.all? { |event| event.event_type == "file_requested" }
          build_file_request_message(audience: audience, events: events)
        else
          build_portal_message(audience: audience, delivery_mode: delivery_mode, events: events)
        end
        @subject = @branded_message.subject
        @lines = [ @branded_message.heading, *@branded_message.paragraphs ]
        @link = @branded_message.action&.fetch(:url, nil)
        return
      end

      @subject = SUBJECT
      headline = if delivery_mode == "digest" then DIGEST_LINE
      elsif events.all?(&:message_event?) then MESSAGE_LINE
      else UPDATE_LINE
      end
      if events.any? { |event| event.event_type == "tax_form_paper_required" }
        @subject = "Paper tax form follow-up required"
        headline = "A tax form email could not be delivered. Review the paper copy deadline in the Year-end checklist."
      end
      @lines = [ headline, SIGN_IN_LINE ]
      @link = if audience == "employee"
        self.class.employee_portal_url(events.first.company)
      else
        "#{self.class.frontend_url}#{path_for(audience, events, legacy: legacy_renderer)}"
      end
    end

    def payload(from:, to:)
      if @branded_message
        return {
          from: @delivery_firm ? EmployeeEmails::Message.from_header(@delivery_firm, from) : EmployeeEmails::Message.product_from_header(from),
          to: to,
          subject: @branded_message.subject,
          text: @branded_message.text,
          html: @branded_message.html
        }
      end

      { from: from, to: to, subject: subject, text: text, html: html }
    end

    def text
      return @branded_message.text if @branded_message

      [ *lines, "", "Open portal: #{link}", "", footer ].join("\n")
    end

    def html
      return @branded_message.html if @branded_message

      <<~HTML
        <!doctype html>
        <html>
          <head><meta charset="utf-8"><meta name="viewport" content="width=device-width, initial-scale=1.0"><title>#{h(subject)}</title></head>
          <body style="margin:0;padding:0;background-color:#f3f4f6;font-family:-apple-system,BlinkMacSystemFont,'Segoe UI',Roboto,Arial,sans-serif;">
            <table role="presentation" width="100%" cellspacing="0" cellpadding="0" style="background-color:#f3f4f6;">
              <tr><td align="center" style="padding:40px 16px;">
                <table role="presentation" width="100%" cellspacing="0" cellpadding="0" style="max-width:500px;background-color:#ffffff;border:1px solid #e5e7eb;border-radius:12px;">
                  <tr><td style="padding:32px 32px 0 32px;font-size:18px;font-weight:700;color:#111827;">Cornerstone Payroll</td></tr>
                  <tr><td style="padding:16px 32px 0 32px;font-size:15px;line-height:1.6;color:#374151;">#{lines.map { |line| h(line) }.join('<br>')}</td></tr>
                  <tr><td style="padding:24px 32px 0 32px;">
                    <a href="#{h(link)}" style="display:inline-block;padding:12px 28px;background-color:#2563eb;border-radius:6px;color:#ffffff;text-decoration:none;font-size:14px;font-weight:700;">Open portal</a>
                  </td></tr>
                  <tr><td style="padding:24px 32px 32px 32px;font-size:12px;line-height:1.6;color:#6b7280;">#{h(footer)}</td></tr>
                </table>
              </td></tr>
            </table>
          </body>
        </html>
      HTML
    end

    # The dispatcher batches only events that share a destination, so every
    # email's link reaches all the work it mentions. Digest batches split per
    # client; immediate payroll review emails split per client and pay period.
    # A worker's new W-4 or W-9 waiting for review. It batches apart from
    # later status changes, so its email always says "received" and links to
    # the reviews.
    def self.form_received?(event)
      (event.event_type == "w4_status_changed" && event.metadata["status"] == "pending") ||
        (event.event_type == "w9_status_changed" && event.metadata["status"] == "received")
    end

    def self.destination_group(event, delivery_mode: "immediate")
      return [ :admin_override, event.company_id, event.audience ] if event.event_type == "admin_override"
      if event.event_type.in?(%w[employee_verification_queued employee_verification_returned lifecycle_mode_activation_blocked])
        return [ event.event_type.to_sym, event.company_id ]
      end

      if event.event_type == "payroll_commit_receipt"
        return [ :payroll_commit_receipt, event.company_id, event.subject_id ]
      end
      if event.event_type.in?(%w[payroll_committed payroll_reopened])
        return [ event.event_type, event.company_id, event.subject_id, event.metadata["self_override"] ]
      end
      if event.event_type == "w2_ready_to_post"
        return [ :w2_posting, event.company_id, event.metadata["tax_year"] ]
      end
      if event.event_type.in?(%w[employee_signup_locked employee_invite_expiring])
        return :employee_rollout
      end
      return :messages if event.message_event? && !FILE_REQUEST_EVENTS.include?(event.event_type)
      return [ :payroll, event.company_id, event.subject_id ] if event.subject_type == "PayrollSubmissionPeriod"
      # Keyed on the event, not its shared category: a file request is
      # answered or reviewed where the request card is.
      return [ :tax_form_paper, event.company_id, event.metadata["tax_year"] ] if event.event_type == "tax_form_paper_required"

      if event.event_type == "payroll_review_published"
        return [ :payroll_review_published, event.company_id ] if delivery_mode == "digest"

        return [ :payroll_review_published, event.company_id, pay_period_id_for(event) ]
      end

      if event.override_decision?
        return [ :payroll_review_decided, event.company_id, pay_period_id_for(event), event.metadata["decision"], event.audience ]
      end

      if event.event_type == "payroll_review_decided"
        return [ :payroll_review_decided, event.company_id ] if delivery_mode == "digest"

        return [ :payroll_review_decided, event.company_id, pay_period_id_for(event), event.metadata["decision"] ]
      end

      return [ :w4_reviews, event.company_id ] if event.event_type.in?(%w[w4_submitted w4_review_due])
      if event.event_type.in?(%w[w4_renewal_client w4_renewal_staff w4_lapsed_client w4_lapsed_staff])
        return [ :w4_renewals, event.company_id ]
      end
      if form_received?(event)
        return [ event.event_type == "w4_status_changed" ? :w4_received : :w9_received, event.company_id ]
      end
      return [ :w4_status, event.company_id ] if event.event_type.in?(%w[w4_status_changed w4_paper_status])
      return [ :w9_reviews, event.company_id ] if event.event_type == "w9_submitted"
      return [ :w9_status, event.company_id ] if event.event_type == "w9_status_changed"
      return [ :w9_link_reported, event.metadata["employee_id"] ] if event.event_type == "w9_link_reported"
      return [ :w4_link_reported, event.metadata["employee_id"] ] if event.event_type == "w4_link_reported"
      # One email per request, so each one can say its own due date and link to it.
      return [ :file_requested, event.company_id, event.metadata["file_request_id"] ] if event.event_type == "file_requested"
      return :file_requests if FILE_REQUEST_EVENTS.include?(event.event_type)
      return [ :contact_confirmation, event.company_id ] if event.event_type == "employee_contact_confirmation_requested"
      if event.event_type.in?(%w[credential_expiry_reminder_staff credential_expiry_reminder_client])
        return [ :credentials, event.company_id ]
      end
      if event.event_type.in?(%w[timekeeping_kiosk_paused timekeeping_kiosk_pin_conflict timekeeping_kiosk_pin_probe
                                   timekeeping_kiosk_renewal_due])
        return [ :timekeeping_kiosks, event.company_id ]
      end

      case event.category
      when "payroll_submissions", "payroll_updates" then :payroll
      when "employee_changes", "employee_change_decisions", "address_approvals" then :changes
      when "contact_changes" then :contact_changes
      when "employee_address_decisions" then [ :employee, event.company_id ]
      else :general
      end
    end

    def self.pay_period_id_for(event)
      return event.subject_id if event.subject_type == "PayPeriod" && event.subject_id.present?

      event.metadata["pay_period_id"]
    end

    def self.employee_portal_url(company)
      EmployeeLinks::AppUrl.origin_for(company) ||
        TenantSubdomainRegistry.https_url(ENV["EMPLOYEE_PORTAL_URL"].to_s.strip.delete_suffix("/"))
    end

    def self.frontend_url
      ENV.fetch("FRONTEND_URL") { ENV.fetch("ALLOWED_ORIGINS", "http://localhost:5173").split(",").first.strip }.chomp("/")
    end

    private

    def build_portal_message(audience:, delivery_mode:, events:)
      event = events.first
      company_name = safe_display_text(event.company.name) || "your client"
      period = event.subject if event.subject_type.in?(%w[PayPeriod PayrollSubmissionPeriod])
      range = format_period_range(period)
      context = [ range, event.metadata["tax_year"] ].compact.first
      context = "#{company_name}#{context ? " (#{context})" : ""}"
      copies = events.filter_map { |entry| CATALOG_COPY[entry.event_type] }.uniq
      has_generic_updates = events.any? { |entry| !CATALOG_COPY.key?(entry.event_type) }
      routine = routine_copy(events) unless delivery_mode == "digest"
      heading = if copies.one? && !has_generic_updates
        copies.first.first
      elsif delivery_mode == "digest"
        "Daily portal digest"
      else
        routine&.first || "Portal update"
      end
      if event.event_type == "payroll_reopened" && event.super_admin_alert? && event.metadata["self_override"] == true
        heading = "Payroll rolled back by its own operator"
      end
      details = copies.map(&:last)
      if events.one? && event.event_type.in?(%w[w4_applied w4_paper_applied]) && event.metadata["pay_date"]
        date = Date.iso8601(event.metadata.fetch("pay_date")).strftime("%b %-d, %Y")
        details = [ "Your new W-4 applies starting with the #{date} payroll." ]
      elsif events.one? && event.event_type.in?(%w[w4_applied w4_paper_applied]) && event.metadata["effective_on"]
        date = Date.iso8601(event.metadata.fetch("effective_on")).strftime("%b %-d, %Y")
        details = [ "Your new W-4 is effective #{date}." ]
      elsif events.one? && event.event_type == "timekeeping_kiosk_paused"
        window = event.metadata["window_minutes"].to_i >= 1440 ? "24 hours" : "an hour"
        count = event.metadata["failures"].to_i
        # A company pause counts every site, so no one site is named.
        line = if event.metadata["scope"] == "company"
          "Possible PIN guessing across your time clocks: #{count} wrong PINs in #{window}."
        else
          "Possible PIN guessing at #{safe_display_text(event.metadata['site_name']) || 'a site kiosk'}: #{count} wrong PINs in #{window}."
        end
        details = [ line, details.last ].compact
      elsif events.one? && event.event_type == "timekeeping_kiosk_pin_conflict"
        site = safe_display_text(event.metadata["site_name"])
        line = site ? "A shared PIN was refused at #{site}." : "A shared PIN was refused at a site kiosk."
        details = [ line, details.last ].compact
      elsif events.one? && event.event_type == "timekeeping_kiosk_pin_probe"
        line = case event.metadata["kind"]
        when "in_use" then "One person got many \"PIN already in use\" answers in an hour."
        when "in_use_day" then "One person got several \"PIN already in use\" answers today."
        when "near_cap" then "One person or company used most of today's limit for typed PINs."
        when "generate_day" then "One person or company used up the daily limit for new PINs."
        when "generate_hour" then "One person or company used up the hourly limit for new PINs."
        when "bulk_hour", "bulk_rotate_hour" then "One person or company ran Give PINs too many times this hour."
        when "bulk_day", "bulk_rotate_day" then "One person or company ran Give PINs too many times today."
        when "day" then "One person or company used up the daily limit for typed PINs."
        else "One person or company used up the hourly limit for typed PINs."
        end
        details = [ line, details.last ].compact
      elsif events.one? && event.event_type == "timekeeping_kiosk_renewal_due"
        tablet = safe_display_text(event.metadata["device_name"]) || "A time clock"
        site = safe_display_text(event.metadata["site_name"])
        days = event.metadata["window"] == "1d" ? "1 day" : "7 days"
        line = site ? "#{tablet} at #{site}: setup ends in #{days}." : "#{tablet}: setup ends in #{days}."
        advice = if event.metadata["renewable"] == false
          "It has reached its 1-year limit and can't be renewed. Set it up again in Site kiosks with a new code before it ends."
        else
          details.last
        end
        details = [ line, advice ].compact
      elsif events.one? && event.event_type == "w4_received" && event.metadata["received_on"]
        date = Date.iso8601(event.metadata.fetch("received_on")).strftime("%b %-d, %Y")
        details = [ "We received your Form W-4 on #{date}." ]
      elsif events.one? && event.event_type == "w4_lapsed" && event.metadata["effective_on"]
        effective_on = Date.iso8601(event.metadata.fetch("effective_on"))
        verb = effective_on > PayrollBusinessClock.today ? "will be" : "is"
        details = [ "Your exemption from withholding ended. Starting #{effective_on.strftime('%b %-d, %Y')}, income tax withholding #{verb} figured with the standard calculation, and the amount depends on your pay." ]
      elsif events.one? && event.event_type == "w4_renewal_reminder" && event.metadata["deadline"]
        date = Date.iso8601(event.metadata.fetch("deadline")).strftime("%b %-d, %Y")
        details = [ "Your exemption from withholding ends after #{date}. If your employer does not receive a new Form W-4 by #{date}, income tax withholding will be figured with the standard calculation, and the amount depends on your pay." ]
      elsif received_forms_batch?(events)
        # A worker's new W-4 or W-9: who sent which form, and where to review
        # it. Nothing from the form itself.
        # A form reviewed before this email went out isn't waiting any more.
        w4 = event.event_type == "w4_status_changed"
        waiting = events.select { |entry| form_still_waiting?(entry) }
        count = waiting.map { |entry| [ entry.subject_type, entry.subject_id ] }.uniq.size
        if count.zero?
          heading = w4 ? "Form W-4 update" : "Form W-9 update"
          details = [ "#{w4 ? 'A Form W-4' : 'A Form W-9'} you would have been told about has since been reviewed. Open Employees for its status." ]
        elsif count == 1
          heading = w4 ? "W-4 received" : "W-9 received"
          name = received_form_sender(waiting.first.subject&.employee, w4: w4)
          details = [ w4 ? "#{name} signed a new Form W-4. It's waiting for review and doesn't change withholding until it's applied." :
            "#{name} sent a Form W-9. It's waiting for review." ]
        else
          heading = w4 ? "#{count} W-4s waiting for review" : "#{count} W-9s waiting for review"
          details = [ w4 ? "#{count} employees signed a new Form W-4. They're waiting for review and don't change withholding until they're applied." :
            "#{count} contractors sent a Form W-9. They're waiting for review." ]
        end
      elsif events.any? { |entry| self.class.form_received?(entry) }
        # Only an older batch mixes received forms with reviewed ones.
        heading = "Tax form updates"
        details = [ "Some tax forms were received and some were reviewed. Open the portal for each form's status." ]
      elsif events.one? && event.event_type == "w4_invalid"
        reason = W4ReviewDecision::INVALID_REASONS[event.metadata["invalid_reason"]]
        details = [ "#{reason}. Your withholding hasn't changed. #{details.first}" ] if reason
      end
      details << (routine&.last || (events.all?(&:message_event?) ? MESSAGE_LINE : UPDATE_LINE)) if has_generic_updates
      brand = portal_brand(
        audience: audience,
        events: events,
        subtitle: audience == "staff" ? "Account team" : "Portal"
      )

      subject_heading = case event.event_type
      when "employee_verification_returned" then "Action needed on employee details"
      when "lifecycle_mode_activation_blocked" then "Scheduled Client-managed mode activation blocked"
      else heading
      end
      subject = "#{subject_heading} — #{context}"
      footer_lines = [ footer ]
      if event.company.demo?
        subject = "[Demo] #{subject}" unless subject.start_with?("[Demo] ")
        footer_lines.unshift("Demo company. Not a real payroll record.")
      end

      EmployeeEmails::Message.new(
        brand: brand, subject: subject, preheader: "#{heading} for #{context}.",
        heading: heading, paragraphs: [ context, *details, SIGN_IN_LINE ],
        action: { label: "Open portal", url: portal_url(audience, events) }, footer_lines: footer_lines
      )
    end

    # The title and first line for a batch about one routine thing. Files that
    # were confirmed and then used in the same few minutes read as the later
    # step, but only when they are the same files: staff can use an earlier set.
    def routine_copy(events)
      types = events.map(&:event_type).uniq
      if types.sort == %w[payroll_submission_acknowledged payroll_submission_imported]
        submissions = events.map { |event| event.metadata["submission_id"] }.uniq
        types = [ "payroll_submission_imported" ] if submissions.one? && submissions.first
      end
      return unless types.one?

      types = [ "payroll_submission_updated" ] if types == %w[payroll_submission_sent] && events.all? { |event| event.metadata["revision"].to_i > 1 }
      ROUTINE_COPY[types.first]&.map do |line|
        text = line.gsub("%{firm}") { @delivery_firm || "your payroll firm" }
        @delivery_firm ? text : text.upcase_first
      end
    end

    # A file request, told plainly: who asked (the firm, by its own name),
    # that it is a file request, and by when. Never the request's title,
    # which staff type and could be private. The link opens that request.
    def build_file_request_message(audience:, events:)
      event = events.first
      company = event.company
      firm = @delivery_firm
      company_name = safe_display_text(company.name) || "your company"
      request = PortalFileRequest.find_by(id: event.metadata["file_request_id"], company_id: event.company_id)
      due = request&.due_on ? "It's needed by #{request.due_on.strftime('%b %-d, %Y')}." : "It has no due date."
      heading = "#{firm || 'Your payroll firm'} asked for a file"
      subject = "#{heading} — #{company_name}"
      footer_lines = [ footer ]
      if company.demo?
        subject = "[Demo] #{subject}"
        footer_lines.unshift("Demo company. Not a real payroll record.")
      end

      EmployeeEmails::Message.new(
        brand: portal_brand(audience: audience, events: events, subtitle: "Portal"),
        subject: subject, preheader: "A file request for #{company_name}. #{due}",
        heading: heading,
        paragraphs: [ company_name, "#{firm || 'Your payroll firm'} sent you a file request in the portal. #{due}",
                      "Open the request to see which file is needed and send it." ],
        action: { label: "Open the request", url: portal_url(audience, events) }, footer_lines: footer_lines
      )
    end

    # One kind of received form: all W-4s or all W-9s. The dispatcher batches
    # them on their own (destination_group), so a mix only comes from an
    # older batch, which reads as a general update.
    def received_forms_batch?(events)
      events.all? { |entry| self.class.form_received?(entry) } && events.map(&:event_type).uniq.one?
    end

    def form_still_waiting?(event)
      subject = event.subject
      case event.event_type
      when "w4_status_changed" then subject.is_a?(EmployeeChangeRequest) && subject.pending?
      when "w9_status_changed" then subject.is_a?(EmployeeW9ReviewRequest) && subject.pending?
      else false
      end
    end

    # The review page, only for a recipient its controller would let in
    # (ClientFormReviewAccess): the form switch and hr.form_requests gate on,
    # and ClientManagerPolicy allowing this manager to review. Anyone else,
    # or a batch with nothing left to review, gets Employees.
    def received_review_link?(events)
      event = events.first
      return false unless @recipient && events.any? { |entry| form_still_waiting?(entry) }

      w4 = event.event_type == "w4_status_changed"
      action = w4 ? :review_w4 : :review_w9
      company = event.company
      ModuleSwitch.on?(company, w4 ? W4PaperEntryService::KEY : W9Digital::KEY) &&
        ClientManagerPolicy.gate_open?(company, action) &&
        ClientManagerPolicy.denial_reason(@recipient, action, company: company).nil?
    end

    # A batch whose events point to different pages goes to the most general
    # one they share, not wherever the first event points.
    def portal_url(audience, events)
      event = events.first
      if audience != "employee" && received_forms_batch?(events) && !received_review_link?(events)
        return "#{self.class.frontend_url}/companies/#{event.company_id}/employees"
      end

      groups = events.map { |entry| self.class.destination_group(entry) }.uniq
      return scoped_url(audience, event) if groups.one? || audience == "employee"

      form_groups = %i[w4_received w9_received w4_status w9_status]
      if groups.all? { |group| group.is_a?(Array) && group.first.in?(form_groups) && group.last == event.company_id }
        return "#{self.class.frontend_url}/companies/#{event.company_id}/employees"
      end

      scoped_url(audience, event)
    end

    def received_form_sender(employee, w4:)
      name = safe_display_text(employee&.full_name)
      name = nil if HrTaskEvidence.normalize_for_scan(name)&.match?(HrTaskEvidence::SSN_PATTERN)
      name.presence || (w4 ? "An employee" : "A contractor")
    end

    def scoped_url(audience, event)
      return self.class.employee_portal_url(event.company) if audience == "employee"

      group = self.class.destination_group(event)
      base = "#{self.class.frontend_url}/companies/#{event.company_id}"
      if event.event_type == "payroll_commit_receipt"
        period_id = event.subject.is_a?(PayrollRunReceipt) ? event.subject.pay_period_id : event.metadata["pay_period_id"]
        return "#{payroll_review_url(audience: 'staff', company_id: event.company_id, pay_period_id: period_id)}#commit-receipt"
      end
      if event.event_type.in?(%w[payroll_committed payroll_reopened])
        # Voided originals are hidden in the client portal.
        return "#{base}/pay-runs" if event.event_type == "payroll_reopened" && audience == "client"

        return payroll_review_url(audience: audience, company_id: event.company_id, pay_period_id: event.subject_id)
      end
      if group.is_a?(Array)
        if group.first == :file_requested
          query = { thread_id: event.metadata["thread_id"], request: event.metadata["file_request_id"] }.compact.to_query
          return "#{base}/messages#{query.present? ? "?#{query}" : ''}"
        end
        return "#{base}/year-end?year=#{group.last}" if group.first.in?(%i[tax_form_paper w2_posting])
        return "#{base}/contact-changes-to-confirm" if group.first == :contact_confirmation
        return "#{base}/employees/#{group.last}" if group.first.in?(%i[w9_link_reported w4_link_reported])

        group = group.first
      end

      path = case group
      when :admin_override then "pay-runs"
      when :employee_verification_queued then "verifications"
      when :employee_verification_returned then "employees?filter=needs_attention"
      when :lifecycle_mode_activation_blocked then "settings/operating-profile"
      when :employee_rollout then "employee-app/rollout"
      when :messages, :file_requests then audience == "staff" ? "client-messages" : "messages"
      when :payroll
        list = audience == "staff" ? "payroll-submissions" : "payroll-files"
        # The alert is about one pay period, so it opens that one.
        event.subject.is_a?(PayrollSubmissionPeriod) ? "#{list}/#{event.subject.ref}" : list
      when :changes then audience == "staff" ? "client-change-requests" : "change-requests"
      when :w4_reviews then "employees/w4-reviews"
      when :w4_renewals then "employees/w4-exempt-renewals"
      when :w4_status then "employees"
      when :w4_received then "employees/w4-reviews"
      when :w9_reviews then "employees/w9-reviews"
      when :w9_status then "employees"
      when :w9_received then "employees/w9-reviews"
      when :contact_changes then "change-requests?view=contact"
      when :credentials then "credentials"
      when :timekeeping_kiosks then "timekeeping-kiosks"
      else audience == "staff" ? "client-documents" : "documents"
      end
      "#{base}/#{path}"
    end

    def build_payroll_commit_receipt_message(event:)
      receipt = event.subject
      company = event.company
      company_name = safe_display_text(company&.name) || "your client"
      demo = company&.demo? == true
      demo_prefix = demo ? "[Demo] " : ""
      brand = portal_brand(audience: "staff", events: [ event ], subtitle: "Account team")

      unless receipt.is_a?(PayrollRunReceipt)
        return build_portal_message(audience: "staff", delivery_mode: "immediate", events: [ event ])
      end

      data = PayrollRunReceipts::Presenter.call(receipt, audience: :staff)
      totals = data[:totals] || {}
      approval = data[:approval] || {}
      snapshot_period = data[:pay_period] || {}
      period_text = format_iso_period_range(snapshot_period["start_date"], snapshot_period["end_date"])
      pay_date_text = format_iso_date(snapshot_period["pay_date"])
      period_suffix = period_text ? " (#{period_text})" : ""
      heading = "#{data[:title]} #{receipt.receipt_number}"
      subject = "#{demo_prefix}#{heading} — #{company_name}#{period_suffix}"

      gross = format_receipt_currency(totals["gross_pay"])
      net = format_receipt_currency(totals["net_pay"])
      total_cost = format_receipt_currency(totals["total_payroll_cost"])
      non_disbursed = BigDecimal(totals["non_disbursed_adjustment"].to_s.presence || "0")

      paragraphs = [
        "#{company_name}#{period_text ? " · Pay period #{period_text}" : ''}#{pay_date_text ? " · Pay date #{pay_date_text}" : ''}.",
        "Paychecks: #{totals['paycheck_count'].to_i} · Gross pay: #{gross} · Net pay: #{net} · Total payroll cost: #{total_cost}."
      ]
      if non_disbursed.nonzero?
        disbursed = BigDecimal(totals["check_disbursement_total"].to_s.presence || "0") +
          BigDecimal(totals["direct_deposit_disbursement_total"].to_s.presence || "0")
        paragraphs << "Disbursed: #{format_receipt_currency(disbursed)} · Non-disbursed adjustment: #{format_receipt_currency(non_disbursed)}."
      end
      paragraphs << "Approval method: #{approval[:approval_method_label]} · Committed: #{data.dig(:lifecycle, :committed, :at_chst) || data[:issued_at_chst]}."

      footer_lines = [ "Employee details stay behind sign-in." ]
      footer_lines << "Demo company. Not a real payroll record." if demo
      footer_lines << footer

      EmployeeEmails::Message.new(
        brand: brand,
        subject: subject,
        preheader: "#{heading} for #{company_name}#{period_suffix}.",
        heading: heading,
        paragraphs: paragraphs,
        action: { label: "View commit receipt", url: scoped_url("staff", event) },
        footer_lines: footer_lines
      )
    end

    def format_receipt_currency(raw)
      amount = BigDecimal(raw.to_s.presence || "0").round(2)
      sign = amount.negative? ? "-" : ""
      whole, frac = format("%.2f", amount.abs).split(".")
      whole_with_commas = whole.reverse.gsub(/(\d{3})(?=\d)/, '\\1,').reverse
      "#{sign}$#{whole_with_commas}.#{frac}"
    rescue ArgumentError
      "$0.00"
    end

    def build_payroll_review_message(audience:, events:)
      company = events.first.company
      company_id = events.first.company_id
      company_name = safe_display_text(company&.name) || "your client"
      demo = company&.demo? == true
      demo_prefix = demo ? "[Demo] " : ""
      periods = resolved_pay_periods(events)
      period_ids = events.filter_map { |event| self.class.pay_period_id_for(event) }.uniq
      single_period = periods.one? ? periods.first : nil
      single_period_id = period_ids.one? ? period_ids.first : nil
      period_text = format_period_range(single_period)
      pay_date_text = single_period&.pay_date&.strftime("%b %-d, %Y")
      url = payroll_review_url(audience: audience, company_id: company_id, pay_period_id: single_period_id)
      subtitle = audience == "staff" ? "Account team" : "Client portal"
      brand = portal_brand(audience: audience, events: events, subtitle: subtitle)

      copy = if events.all? { |event| event.event_type == "payroll_review_published" }
        published_copy(
          demo_prefix: demo_prefix, company_name: company_name, periods: periods,
          single_period: single_period, period_text: period_text, pay_date_text: pay_date_text, url: url
        )
      else
        decided_copy(
          audience: audience, demo_prefix: demo_prefix, company_name: company_name, events: events, periods: periods,
          single_period: single_period, period_text: period_text, pay_date_text: pay_date_text, url: url
        )
      end

      footer_lines = [ copy.fetch(:privacy_line) ]
      footer_lines << "Demo company. Not a real payroll record." if demo
      footer_lines << footer

      EmployeeEmails::Message.new(
        brand: brand,
        subject: copy.fetch(:subject),
        preheader: copy.fetch(:preheader),
        heading: copy.fetch(:heading),
        paragraphs: copy.fetch(:paragraphs),
        action: copy.fetch(:action),
        footer_lines: footer_lines
      )
    end

    def published_copy(demo_prefix:, company_name:, periods:, single_period:, period_text:, pay_date_text:, url:)
      if single_period && period_text
        paragraphs = [
          "#{@delivery_firm || 'Your payroll firm'} prepared the payroll preview for #{company_name} for the pay period #{period_text}.",
          ("Pay date: #{pay_date_text}." if pay_date_text),
          "Sign in to review the preview and approve it or request changes."
        ].compact
        {
          subject: "#{demo_prefix}Payroll ready for approval — #{company_name} (#{period_text})",
          preheader: "Review and approve payroll for #{company_name} (#{period_text}).",
          heading: "Payroll is ready for your approval",
          paragraphs: paragraphs,
          action: { label: "Review payroll", url: url },
          privacy_line: "Amounts and employee details stay behind sign-in."
        }
      else
        period_labels = periods.filter_map { |period| format_period_range(period) }.uniq
        paragraphs = [
          "#{@delivery_firm || 'Your payroll firm'} prepared #{periods.size > 1 ? "#{periods.size} payroll previews" : "a payroll preview"} for #{company_name}.",
          ("Pay periods: #{period_labels.join(', ')}." if period_labels.any?),
          "Sign in to review and approve payroll."
        ].compact
        {
          subject: "#{demo_prefix}Payroll ready for approval — #{company_name}",
          preheader: "Payroll previews are ready for your review for #{company_name}.",
          heading: "Payroll is ready for your approval",
          paragraphs: paragraphs,
          action: { label: "Review payroll", url: url },
          privacy_line: "Amounts and employee details stay behind sign-in."
        }
      end
    end

    def decided_copy(audience:, demo_prefix:, company_name:, events:, periods:, single_period:, period_text:, pay_date_text:, url:)
      decisions = events.filter_map { |event| event.metadata["decision"] }.uniq

      if (decisions & %w[cornerstone_override self_override]).any?
        firm = audience == "staff" ? "Cornerstone" : @delivery_firm || "Your payroll firm"
        heading = decisions == [ "self_override" ] ? "Payroll self-override recorded" : "#{firm} approved payroll for the client"
        subject_suffix = period_text ? " (#{period_text})" : ""
        {
          subject: "#{demo_prefix}#{heading} — #{company_name}#{subject_suffix}",
          preheader: "#{heading} for #{company_name}#{subject_suffix}.",
          heading: heading,
          paragraphs: [ "#{company_name}#{subject_suffix}", "Sign in to view the payroll decision." ],
          action: { label: "Open pay run", url: url },
          privacy_line: "Payroll details and approval reasons stay behind sign-in."
        }
      elsif single_period && period_text && decisions == [ "approved" ]
        paragraphs = [
          "#{company_name} approved the payroll preview for the pay period #{period_text}.",
          ("Pay date: #{pay_date_text}." if pay_date_text),
          "Sign in to open the pay run and continue processing."
        ].compact
        {
          subject: "#{demo_prefix}Client approved payroll — #{company_name} (#{period_text})",
          preheader: "#{company_name} approved payroll for #{period_text}.",
          heading: "Client approved payroll",
          paragraphs: paragraphs,
          action: { label: "Open pay run", url: url },
          privacy_line: "Amounts, employee details, and approval notes stay behind sign-in."
        }
      elsif single_period && period_text && decisions == [ "changes_requested" ]
        paragraphs = [
          "#{company_name} requested changes to the payroll preview for the pay period #{period_text}.",
          ("Pay date: #{pay_date_text}." if pay_date_text),
          "Sign in to view the request and update the pay run."
        ].compact
        {
          subject: "#{demo_prefix}Changes requested on payroll — #{company_name} (#{period_text})",
          preheader: "#{company_name} requested changes on payroll for #{period_text}.",
          heading: "Client requested payroll changes",
          paragraphs: paragraphs,
          action: { label: "Open pay run", url: url },
          privacy_line: "Amounts, employee details, and change-request notes stay behind sign-in."
        }
      elsif single_period && period_text && decisions == [ "change_request_withdrawn" ]
        # History, not an instruction: they may have asked again since.
        taken_back_at = events.map(&:occurred_at).compact.max&.in_time_zone(PayrollBusinessClock::TIME_ZONE)
        paragraphs = [
          "#{company_name} took back their change request on the payroll preview for the pay period #{period_text}" \
            "#{taken_back_at ? " on #{taken_back_at.strftime('%b %-d, %Y at %-l:%M %p')} ChST" : ''}.",
          ("Pay date: #{pay_date_text}." if pay_date_text),
          "Open the pay run to see where it stands."
        ].compact
        {
          subject: "#{demo_prefix}Change request taken back — #{company_name} (#{period_text})",
          preheader: "#{company_name} took back their change request on payroll for #{period_text}.",
          heading: "Client took back their change request",
          paragraphs: paragraphs,
          action: { label: "Open pay run", url: url },
          privacy_line: "Amounts, employee details, and change-request notes stay behind sign-in."
        }
      else
        period_labels = periods.filter_map { |period| format_period_range(period) }.uniq
        subject_suffix = period_text ? " (#{period_text})" : ""
        paragraphs = [
          "#{company_name} recorded payroll review updates in Cornerstone Payroll.",
          ("Pay periods: #{period_labels.join(', ')}." if period_labels.any?),
          "Sign in to review the client's decision and continue processing."
        ].compact
        {
          subject: "#{demo_prefix}Payroll review updates — #{company_name}#{subject_suffix}",
          preheader: "Client payroll review updates are waiting for #{company_name}.",
          heading: "Payroll review updates",
          paragraphs: paragraphs,
          action: { label: single_period ? "Open pay run" : "Open pay runs", url: url },
          privacy_line: "Amounts, employee details, and client notes stay behind sign-in."
        }
      end
    end

    def resolved_pay_periods(events)
      loaded = []
      missing_ids = []
      events.each do |event|
        if event.subject.is_a?(PayPeriod)
          loaded << event.subject
        elsif (period_id = self.class.pay_period_id_for(event)).present?
          missing_ids << period_id
        end
      end
      if missing_ids.any? && events.first.company_id.present?
        loaded.concat(PayPeriod.where(company_id: events.first.company_id, id: missing_ids.uniq).to_a)
      end
      loaded.uniq(&:id)
    end

    def payroll_review_url(audience:, company_id:, pay_period_id:)
      base = self.class.frontend_url
      return "#{base}/pay-periods" unless company_id.present?
      return "#{base}/companies/#{company_id}/pay-runs" unless pay_period_id.present?

      tab = audience == "staff" ? "work" : "overview"
      "#{base}/companies/#{company_id}/pay-runs/#{pay_period_id}/#{tab}"
    end

    def format_period_range(pay_period)
      return unless pay_period&.start_date && pay_period&.end_date

      if pay_period.start_date.year == pay_period.end_date.year
        "#{pay_period.start_date.strftime('%b %-d')} – #{pay_period.end_date.strftime('%b %-d, %Y')}"
      else
        "#{pay_period.start_date.strftime('%b %-d, %Y')} – #{pay_period.end_date.strftime('%b %-d, %Y')}"
      end
    end

    def format_iso_period_range(start_iso, end_iso)
      return unless start_iso.present? && end_iso.present?

      start_date = Date.iso8601(start_iso.to_s)
      end_date = Date.iso8601(end_iso.to_s)
      if start_date.year == end_date.year
        "#{start_date.strftime('%b %-d')} – #{end_date.strftime('%b %-d, %Y')}"
      else
        "#{start_date.strftime('%b %-d, %Y')} – #{end_date.strftime('%b %-d, %Y')}"
      end
    rescue ArgumentError
      nil
    end

    def format_iso_date(iso)
      return if iso.blank?

      Date.iso8601(iso.to_s).strftime("%b %-d, %Y")
    rescue ArgumentError
      nil
    end

    def safe_display_text(value)
      value.to_s.gsub(EmployeeEmails::Message::UNSAFE_HEADER_CHARACTERS, " ").squish.presence
    end

    def portal_brand(audience:, events:, subtitle:)
      company = events.first&.company if audience == "client" && events.map(&:company_id).uniq.one?
      logo_url = EmployeeEmails::Brand.logo_url_for(company) if company
      if logo_url
        branding = company.branding.is_a?(Hash) ? company.branding.stringify_keys : {}
        company_name = TenantSubdomainRegistry.display_text(branding["display_name"], TenantSubdomainRegistry::DISPLAY_NAME_MAX) ||
          safe_display_text(company.name)
      end
      workspace = audience == "employee" ? "Employee app" : "Client portal"
      name = audience == "staff" ? EmployeeEmails::Message::PRODUCT : company_name || @delivery_firm || workspace

      EmployeeEmails::Brand.new(
        name: name,
        app_name: (logo_url && @delivery_firm) || subtitle,
        logo_url: logo_url,
        primary_color: CORNERSTONE_BLUE,
        help_email: nil
      )
    end

    def path_for(audience, events, legacy: false)
      groups = events.map { |event| legacy ? legacy_destination_group(event) : self.class.destination_group(event) }.uniq
      group = groups.one? ? groups.first : :general
      if group.is_a?(Array) && group.first == :contact_confirmation
        return "/companies/#{group.last}/contact-changes-to-confirm"
      end

      if group.is_a?(Array) && group.first == :tax_form_paper
        return "/companies/#{group[1]}/year-end?year=#{group[2]}"
      end

      case [ audience == "staff", group ]
      when [ true, :pay_runs ], [ false, :pay_runs ] then "/pay-periods"
      when [ true, :payroll ], [ true, :file_requests ] then "/app/client-inbox"
      when [ false, :file_requests ] then "/messages"
      when [ false, :payroll ] then "/payroll-files"
      when [ true, :changes ] then "/settings/client-change-requests"
      when [ false, :contact_changes ] then "/change-requests?view=contact"
      when [ false, :changes ] then "/change-requests"
      when [ true, :general ] then "/settings/client-documents"
      else "/documents"
      end
    end

    def legacy_destination_group(event)
      return :pay_runs if event.event_type.start_with?("payroll_review_")

      return :payroll if event.subject_type == "PayrollSubmissionPeriod"
      # Before each request had its own email, they shared one that opened Messages.
      return :file_requests if FILE_REQUEST_EVENTS.include?(event.event_type)
      return :general if event.message_event?

      self.class.destination_group(event)
    end

    def h(value)
      CGI.escapeHTML(value.to_s)
    end
  end
end
