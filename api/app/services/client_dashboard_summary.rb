# frozen_string_literal: true

# B-04 client dashboard while payroll.firm_ops is on: one server-chosen next
# action, what is waiting on the client, and the firm schedule dates (Files
# due, Approve by, Pay date) for the cycle the action is about. Firm dates are
# Cornerstone's working deadlines in Guam time, never statutory tax deposit
# dates. While firm_ops is off it answers only the next payday. Read only: it
# takes no locks and writes nothing.
#
# The next action is the first that applies:
#   approve_payroll        a published payroll preview awaits client approval
#   send_files             Cornerstone requested files for a period, or portal
#                          payroll files are on and an open period waits for files
#   waiting_on_cornerstone the client's files are with Cornerstone ("Files sent"),
#                          or Cornerstone is preparing payroll without them ("Being prepared")
#   schedule_only          the next period has not opened yet: dates only, no upload link
#   none                   nothing active or scheduled
#
# A client viewer, or anyone signed in through View As, gets the same answer
# with can_act false; the client namespace refuses their writes anyway. The
# W-4 and W-9 review counts are left out for them entirely.
class ClientDashboardSummary
  TIME_ZONE = PayrollSubmissions::Catalog::TIME_ZONE
  TIME_ZONE_LABEL = "Guam time"
  # After the client asks for a change, the firm is working on it: the home
  # page never asks for files again (payroll usability Lane 5).
  SEND_FILES_STATUSES = %w[waiting_for_files].freeze

  def initialize(company:, user:, catalog: nil)
    @company = company
    @user = user
    @catalog = catalog || PayrollSubmissions::Catalog.new(company: company)
  end

  def enabled?
    return @enabled if defined?(@enabled)

    @enabled = ModuleSwitch.on?(@company, ModuleSwitch::FIRM_OPS_KEY)
  end

  # counts_only: just pending_changes and attention_items, for the portal
  # badge refresh, without walking the pay period catalog.
  def call(counts_only: false)
    return { enabled: false } if !enabled? && counts_only
    # Without firm_ops the dashboard still shows the next payday, and the
    # files the firm asked for.
    return { enabled: false, next_payday: next_payday, open_file_requests: open_file_requests } unless enabled?

    items = attention_items
    payload = { enabled: true, can_act: can_act?, pending_changes: items.sum { |item| item[:count] }, attention_items: items }
    return payload if counts_only

    payload.merge(
      next_action: next_action,
      open_file_requests: open_file_requests,
      accepts_files: files_enabled?,
      time_zone: TIME_ZONE,
      time_zone_label: TIME_ZONE_LABEL
    )
  end

  private

  # The next regular payday: a real pay period's settled date, or the date
  # the confirmed pay schedule expects (PaySchedule::NextPayday).
  def next_payday
    result = PaySchedule::NextPayday.for(@company)
    { date: result.pay_date.iso8601, expected: result.expected } if result
  end

  # Files the firm asked this company for that it hasn't sent yet, with or
  # without a pay period: what, by when, and the conversation that holds the
  # request. Soonest due first; no due date last. A sent file is with the firm
  # (and an "ask again" puts the request back here).
  OPEN_FILE_REQUESTS_SHOWN = 10

  def open_file_requests
    PortalFileRequest.where(company_id: @company.id, status: "requested").includes(:employee, :payroll_submission_period)
      .order(Arel.sql("due_on IS NULL, due_on, created_at, id")).limit(OPEN_FILE_REQUESTS_SHOWN).map do |request|
      {
        id: request.id, title: request.title, due_on: request.due_on, thread_id: request.client_portal_thread_id,
        employee_name: request.employee&.full_name, payroll_submission_period_label: request.payroll_submission_period&.label,
        requested_at: request.created_at
      }
    end
  end

  # Matches PayrollReview::RevisionService.client_can_decide?: View As reads only.
  def can_act?
    !@user.client_viewer? && Current.view_as_grant.nil?
  end

  def files_enabled?
    @company.portal_payroll_files_enabled?
  end

  def attention_items
    approvals = pending_approvals
    items = []
    if approvals.any?
      items << { kind: "payroll_approvals", count: approvals.size, can_act: approvals.any? { |_, package| can_decide?(package) },
                 pay_period_id: approvals.first.first.id }
    end
    changes = decidable_change_requests
    items << { kind: "employee_change_requests", count: changes, can_act: can_act? } if changes.positive?
    returned = returned_employee_updates
    items << { kind: "returned_employee_updates", count: returned, can_act: can_act? } if returned.positive?
    w4_reviews = reviewable_w4_count
    items << { kind: "w4_reviews", count: w4_reviews, can_act: true } if w4_reviews.positive?
    w9_reviews = reviewable_w9_count
    items << { kind: "w9_reviews", count: w9_reviews, can_act: true } if w9_reviews.positive?
    items
  end

  # Onboarding slice 3: W-4s and W-9s this client manager may review. None
  # while the company's form requests gate is off or the policy refuses (a
  # viewer, View As, Sign in as, the setting off), so nothing changes for a
  # client until the gate opens.
  def reviewable_w4_count
    return 0 unless ClientManagerPolicy.allowed?(@user, :review_w4, company: @company)
    return 0 unless ModuleSwitch.on?(@company, W4PaperEntryService::KEY)

    EmployeeChangeRequest.w4.for_company(@company.id).where(status: :pending)
      .includes(:company, :employee, :employee_w4_signature, :requested_by_link)
      .count { |request| reviewable?(request) }
  end

  def reviewable_w9_count
    return 0 unless ClientManagerPolicy.allowed?(@user, :review_w9, company: @company)
    return 0 unless ModuleSwitch.on?(@company, W9Digital::KEY)

    EmployeeW9ReviewRequest.where(company_id: @company.id).pending
      .includes(:company, :employee, submission: %i[employee_account_link invite])
      .count { |review| reviewable?(review) }
  end

  # The review screen explains an identity check it can't finish; the count
  # still shows the form.
  def reviewable?(record)
    record.reviewable_by?(@user)
  rescue EmployeeProfileIdentity::LinkCheckUnavailable
    true
  end

  # Only the pending requests a client manager can decide: employee address
  # requests while Employee App profile requests are on (the same rule as
  # Client::EmployeeChangeRequestsController#decide). Other requests and W-4s
  # are Cornerstone's to review, so they never count against the client.
  def decidable_change_requests
    return 0 unless CompanyFeatures.for(@company).employee_portal_feature?(:profile_requests)

    EmployeeChangeRequest.for_company(@company.id).profile_addresses.where(status: :pending).count
  end

  # Client-managed lifecycle readiness: employee updates Cornerstone sent back
  # for the client to fix (the Employees "Needs attention" filter).
  def returned_employee_updates
    return 0 unless CompanyFeatures.for(@company).client_managed_employee_lifecycle?

    EmployeeVerificationItem.where(company_id: @company.id).returned_to_client.count
  end

  # Approved runs waiting on the client (PayrollReview::ClientDecisionStage):
  # the same runs the client pay period list offers for a decision and the
  # firm run board shows as waiting on the approver. Oldest pay date first.
  def pending_approvals
    @pending_approvals ||= begin
      periods = PayPeriod.reportable_periods.includes(:company).where(company_id: @company.id, status: "approved")
        .order(:pay_date, :id).to_a
      packages = PayrollReviewPackage.summary.current.where(pay_period_id: periods.map(&:id))
        .order(:revision).index_by(&:pay_period_id)
      periods.filter_map do |period|
        package = packages[period.id]
        [ period, package ] if PayrollReview::ClientDecisionStage.waiting_on_client?(period, package, company: period.company)
      end
    end
  end

  def can_decide?(package)
    PayrollReview::RevisionService.client_can_decide?(package, @user) == true
  end

  def next_action
    if (approval = pending_approvals.first)
      return approve_payroll(*approval)
    end

    pairs = active_pairs
    requested = pairs.find { |entry, _| requested_files(entry).any? }
    return files_requested(*requested) if requested

    open_pairs, upcoming_pairs = pairs.partition { |_, row| row[:open_for_files] }
    if files_enabled?
      waiting = open_pairs.find { |_, row| SEND_FILES_STATUSES.include?(row[:status]) && row[:client_state] != "changes_requested" }
      return send_files(waiting.last) if waiting
    end
    return waiting_on_cornerstone(open_pairs.first.last) if open_pairs.any?
    return schedule_only(upcoming_pairs.first.last) if upcoming_pairs.any?

    { kind: "none" }
  end

  # Regular periods that still need work, soonest first, each with its client
  # summary row. Voided and finished periods drop out. A past payday drops
  # only a period nothing has started on (no run, and no files sent or
  # requested); a live run or files with Cornerstone stay until committed.
  def active_pairs
    entries = @catalog.entries
    @catalog.preload_live_pay_periods(entries)
    ActiveRecord::Associations::Preloader.new(records: entries.filter_map(&:record), associations: :file_requests).call
    entries = entries.reject do |entry|
      live = @catalog.live_pay_period(entry)
      next true if @catalog.voided_pay_period?(entry)
      next true if live ? live.client_finished? : entry.record&.status == "paid"

      untouched = live.nil? && (entry.record.nil? || (entry.record.status == "waiting_for_files" && entry.record.file_requests.none?(&:outstanding?)))
      untouched && (@catalog.pay_date_for(entry) || entry.end_date) < @catalog.today
    end.sort_by { |entry| [ entry.end_date, entry.start_date ] }
    rows = PayrollSubmissions::Serializer.new(current_user: @user, catalog: @catalog).summaries(entries)
    entries.zip(rows)
  end

  # Staff file requests still waiting on the client, oldest first. A
  # "responded" request is with Cornerstone, so it no longer asks anything of
  # the client (it still keeps an overdue period on the dashboard above).
  def requested_files(entry)
    return [] unless entry.record

    entry.record.file_requests.select { |request| request.status == "requested" }.sort_by(&:id)
  end

  def approve_payroll(period, package)
    can_decide = can_decide?(package)
    {
      kind: "approve_payroll", status: "awaiting_approval",
      status_label: can_decide ? "Ready for your approval" : "Waiting for approval",
      can_act: can_decide,
      start_date: period.start_date, end_date: period.end_date, pay_date: period.pay_date,
      run_purpose: period.run_purpose, pay_period_id: period.id, period_ref: nil,
      firm_schedule: approval_firm_schedule(period)
    }
  end

  # Cornerstone is waiting on requested files, whatever the period status, so
  # the client is never told nothing is needed. Requests are answered in the
  # period's conversation in Messages.
  def files_requested(entry, row)
    requests = requested_files(entry)
    {
      kind: "send_files", status: "files_requested",
      status_label: requests.one? ? "Requested file needed" : "Requested files needed",
      can_act: can_act?, requested_count: requests.size, thread_id: requests.first.client_portal_thread_id,
      **period_fields(row), period_ref: row[:ref]
    }
  end

  def send_files(row)
    {
      kind: "send_files", status: row[:status],
      status_label: "Nothing sent yet",
      can_act: can_act?,
      **period_fields(row), period_ref: row[:ref]
    }
  end

  def waiting_on_cornerstone(row)
    status, label = if row[:client_payroll_status] == "approved"
      [ "approved", "Payroll approved" ]
    elsif row[:client_payroll_status] == "changes_requested" || row[:client_state] == "changes_requested"
      [ "changes_requested", "Changes requested" ]
    else
      row[:current_revision] ? [ "files_sent", "Files sent" ] : [ "being_prepared", "Being prepared" ]
    end
    {
      kind: "waiting_on_cornerstone", status: status, status_label: label,
      # The client can still add what they said they'd send later.
      can_act: row[:still_needed].present? && files_enabled? && can_act?, still_needed: row[:still_needed],
      **period_fields(row), period_ref: row[:ref], last_submitted_at: row[:last_submitted_at]
    }
  end

  # The period has not ended, so it is not taking files yet. No link: there
  # is nothing to upload until it opens.
  def schedule_only(row)
    { kind: "schedule_only", status: "not_open", status_label: "Not open yet", can_act: false, **period_fields(row), period_ref: nil }
  end

  def period_fields(row)
    {
      start_date: row[:start_date], end_date: row[:end_date], pay_date: row[:pay_date], opens_on: row[:opens_on],
      pay_period_id: row[:review_pay_period_id], firm_schedule: row[:firm_schedule],
      client_state: row[:client_state], pay_date_expected: row[:pay_date_expected]
    }
  end

  # A regular run's firm dates honor its portal period's overrides. Off-cycle
  # runs have no files cycle, so they get no firm dates.
  def approval_firm_schedule(period)
    return unless period.cycle == "regular" && period.run_purpose == "regular"

    # Unique per (company, start_date, end_date), so at most a linked row and a same-dates row.
    records = PayrollSubmissionPeriod.where(company_id: @company.id)
      .where("pay_period_id = :id OR (start_date = :start AND end_date = :end)", id: period.id, start: period.start_date, end: period.end_date).to_a
    record = records.find { |candidate| candidate.pay_period_id == period.id } || records.first
    schedule = record&.company_pay_schedule || period.company_pay_schedule || CompanyPaySchedule.for_date(@company.id, period.end_date)
    PayrollOperationalDeadlines.call(end_date: period.end_date, pay_date: period.pay_date, schedule: schedule,
      files_due_on: record&.files_due_on, approval_due_on: record&.approval_due_on).as_json
  end
end
