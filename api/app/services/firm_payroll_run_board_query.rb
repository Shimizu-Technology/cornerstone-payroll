# frozen_string_literal: true

# C-03 firm-wide Payroll Run Board: every accessible payroll.firm_ops client's
# next or active uncommitted regular run, plus overdue uncommitted runs, with
# C-01 firm dates, a stage derived from Payroll's own records, the next owner,
# the Account lead/backup contact and structured blockers. Recently committed
# runs stay on the board while they have open post-commit fulfillment steps
# or pending custom checklist items, with "done of applicable" progress, the
# active step and its owner, and overdue or blocked step blockers.
#
# Companies come from ClientInboxQuery#companies (current access only, so an
# expired assignment shows no rows and no counts), narrowed to operating
# companies with payroll.firm_ops open. Practice copies never qualify. Demo
# companies are listed with is_demo and left out of the summary counters.
#
# Every source is loaded for all board companies at once, so the query count
# does not grow with the number of companies or runs. The whole pass is held
# to TIME_BUDGET_SECONDS, matching RemittanceQueueQuery.
class FirmPayrollRunBoardQuery
  TIME_BUDGET_SECONDS = 15
  PRE_COMMIT_STAGES = %w[awaiting_files changes_requested draft awaiting_approval ready_to_commit].freeze
  # A committed run's stage is its first open core step; checklist_pending
  # means only custom checklist items are left.
  POST_COMMIT_STAGES = %w[tax_checks_pending payroll_checks_pending delivery_pending checklist_pending].freeze
  STAGES = (PRE_COMMIT_STAGES + POST_COMMIT_STAGES).freeze
  STEP_STAGES = {
    "prep_tax_checks" => "tax_checks_pending",
    "drop_tax_checks" => "tax_checks_pending",
    "prep_payroll_checks" => "payroll_checks_pending",
    "deliver_payroll_checks" => "delivery_pending"
  }.freeze
  NEXT_OWNERS = %w[client cornerstone approver].freeze
  UNCOMMITTED_STATUSES = %w[draft calculated approved].freeze
  FILES_RECEIVED_STATUSES = %w[submitted received in_review draft_ready approved changes_requested paid].freeze
  STALE_INTAKE_STATUSES = %w[submitted received].freeze
  # Uncommitted runs and portal periods that ended this long ago still show.
  OVERDUE_LOOKBACK_DAYS = 90
  # Schedule-derived cycles with no run or portal period yet.
  SCHEDULE_LOOKBACK_DAYS = 35
  STALE_INTAKE_DAYS = 2

  # Each rule reads one preloaded signal and returns a blocker or nil. These
  # apply to uncommitted runs; committed runs use COMMITTED_BLOCKER_RULES,
  # which leave out company-wide blockers (statutory deposits, notices,
  # employee readiness) so blocked_count never counts one company problem on
  # both of its rows. A committed row still shows its tax deposit status.
  BLOCKER_RULES = %i[
    pay_date_blocker
    files_blocker
    approval_blocker
    client_review_blocker
    stale_intake_blocker
    lifecycle_blocker
    readiness_blocker
    tax_deposit_blocker
    agency_notice_blocker
  ].freeze
  COMMITTED_BLOCKER_RULES = %i[
    overdue_fulfillment_blocker
    blocked_fulfillment_blocker
  ].freeze

  SUMMARY_KEYS = %w[
    total_active_runs overdue_count awaiting_files_count awaiting_files_now_count awaiting_files_later_count changes_requested_count draft_count
    awaiting_approval_count ready_to_commit_count waiting_on_client_count blocked_count unassigned_count
    fulfillment_count fulfillment_overdue_count
  ].freeze

  Run = Struct.new(:company, :start_date, :end_date, :pay_date, :pay_period, :submission, :schedule, :source, keyword_init: true)

  class TimeBudgetExceeded < StandardError; end

  def initialize(user:, today: PayrollBusinessClock.today)
    @user = User.find(user.id)
    @today = today
  end

  def companies
    @companies ||= begin
      if @user.payroll_access_allowed? && StaffRolePolicy.allowed?(@user, :payroll_operations)
        candidates = ClientInboxQuery.new(user: @user).companies.where(Company::OPERATING_SQL).to_a
        enabled = ModuleSwitch.enabled_company_ids(candidates, ModuleSwitch::FIRM_OPS_KEY).to_set
        candidates.select { |company| enabled.include?(company.id) }.sort_by { |company| [ company.name.to_s.downcase, company.id ] }
      else
        []
      end
    end
  end

  def enabled?
    companies.any?
  end

  def call
    return empty_payload unless enabled?

    @deadline = Process.clock_gettime(Process::CLOCK_MONOTONIC) + TIME_BUDGET_SECONDS
    runs = build_runs
    check_budget!
    packages = review_packages(runs)
    check_budget!
    rows = runs.map { |run| serialize(run, packages[run.pay_period&.id]) }
    check_budget!
    rows_by_key = rows.index_by { |row| row[:key] }
    committed_rows.each { |row| rows_by_key[row[:key]] = row }
    rows = rows_by_key.values
    rows.sort_by! { |row| [ row[:overdue] ? 0 : 1, row[:pay_date] || "9999-12-31", row[:company_name].to_s.downcase, row[:key] ] }
    check_budget!

    {
      enabled: true,
      data: rows,
      summary: summarize(rows.reject { |row| row[:is_demo] }),
      meta: {
        as_of: @today.iso8601,
        enabled_company_count: companies.size,
        live_company_count: companies.count { |company| !company.demo? },
        demo_run_count: rows.count { |row| row[:is_demo] },
        stages: STAGES,
        next_owners: NEXT_OWNERS
      }
    }
  end

  private

  def empty_payload
    { enabled: false, data: [], summary: SUMMARY_KEYS.index_with(0),
      meta: { as_of: @today.iso8601, enabled_company_count: 0, live_company_count: 0, demo_run_count: 0, stages: STAGES, next_owners: NEXT_OWNERS } }
  end

  def check_budget!
    raise TimeBudgetExceeded unless Process.clock_gettime(Process::CLOCK_MONOTONIC) < @deadline
  end

  def company_ids
    @company_ids ||= companies.map(&:id)
  end

  REGULAR_FAMILY_SUBQUERY = <<~SQL.squish.freeze
    pay_periods.id IN (
      WITH RECURSIVE board_family AS (
        SELECT pay_periods.id FROM pay_periods
        WHERE pay_periods.company_id IN (?) AND pay_periods.cycle = 'regular' AND pay_periods.run_purpose = 'regular'
          AND pay_periods.test_workspace_role IS NULL AND pay_periods.parallel_run = FALSE
          AND (pay_periods.correction_status IS NULL OR pay_periods.correction_status = 'voided')
        UNION
        SELECT child.id FROM pay_periods child
        JOIN pay_periods parent ON parent.id = child.source_pay_period_id
        JOIN board_family ON board_family.id = parent.id
        WHERE child.company_id = parent.company_id AND child.run_purpose = 'correction'
          AND child.correction_status IN ('correction', 'voided') AND child.parallel_run = FALSE
          AND child.test_workspace_role IS NULL
      )
      SELECT id FROM board_family
    )
  SQL

  # Regular runs (the family Catalog offers for portal submissions) plus the
  # correction runs that replace a voided regular run, however many times it
  # was redone. Voided runs stay in so a portal period linked to one is known.
  # Off-cycle runs and their corrections never qualify.
  def regular_runs
    @regular_runs ||= PayPeriod.where(REGULAR_FAMILY_SUBQUERY, company_ids)
      .where("end_date >= ?", @today - OVERDUE_LOOKBACK_DAYS)
      .order(:end_date, :id).to_a
  end

  def build_runs
    periods_by_company = regular_runs.group_by(&:company_id)
    submissions_by_company = PayrollSubmissionPeriod.where(company_id: company_ids)
      .where("end_date >= ?", @today - OVERDUE_LOOKBACK_DAYS).order(:end_date, :id).to_a.group_by(&:company_id)
    schedules_by_company = schedules.group_by(&:company_id)

    companies.flat_map do |company|
      check_budget!
      company_runs(company, periods_by_company.fetch(company.id, []), submissions_by_company.fetch(company.id, []),
        schedules_by_company.fetch(company.id, []))
    end
  end

  def schedules
    @schedules ||= CompanyPaySchedule.where(company_id: company_ids).order(:company_id, effective_on: :desc).to_a
  end

  def schedules_by_id
    @schedules_by_id ||= schedules.index_by(&:id)
  end

  def company_runs(company, periods, submissions, company_schedules)
    live = periods.reject { |period| period.correction_status == "voided" }
    periods_by_id = periods.index_by(&:id)
    uncommitted = live.select { |period| UNCOMMITTED_STATUSES.include?(period.status) }
    by_dates = uncommitted.group_by { |period| [ period.start_date, period.end_date ] }
    claimed = Set.new
    runs = []

    uncommitted.each do |period|
      submission = submissions.find { |candidate| candidate.pay_period_id == period.id }
      submission ||= submissions.find do |candidate|
        unlinked = candidate.pay_period_id.nil? || periods_by_id[candidate.pay_period_id]&.correction_status == "voided"
        unlinked && [ candidate.start_date, candidate.end_date ] == [ period.start_date, period.end_date ] &&
          by_dates.fetch([ period.start_date, period.end_date ]).one?
      end
      claimed << submission.id if submission
      runs << Run.new(company: company, start_date: period.start_date, end_date: period.end_date, pay_date: period.pay_date,
        pay_period: period, submission: submission, schedule: schedules_by_id[period.company_pay_schedule_id], source: "pay_period")
    end

    finished_dates = live.reject { |period| UNCOMMITTED_STATUSES.include?(period.status) }.map { |period| [ period.start_date, period.end_date ] }.to_set
    submissions.each do |submission|
      next if claimed.include?(submission.id) || submission.status == "paid"

      linked = periods_by_id[submission.pay_period_id]
      next if linked && linked.correction_status != "voided"
      next if finished_dates.include?([ submission.start_date, submission.end_date ])

      runs << Run.new(company: company, start_date: submission.start_date, end_date: submission.end_date, pay_date: submission.pay_date,
        submission: submission, schedule: schedules_by_id[submission.company_pay_schedule_id], source: "submission_period")
    end

    covered = (live + submissions).map { |record| record.start_date..record.end_date }
    catalog = PayrollSubmissions::Catalog.new(company: company, today: @today)
    company_schedules.flat_map do |schedule|
      catalog.scheduled_cycles(schedule, from: @today - SCHEDULE_LOOKBACK_DAYS, through: @today)
    end.uniq { |entry| [ entry.start_date, entry.end_date ] }.each do |entry|
      next if entry.pay_date.nil? || entry.schedule.payday_exception_expired_for?(entry.end_date)
      next if covered.any? { |range| range.overlap?(entry.start_date..entry.end_date) }

      runs << Run.new(company: company, start_date: entry.start_date, end_date: entry.end_date, pay_date: entry.pay_date,
        schedule: entry.schedule, source: "schedule")
    end

    runs
  end

  def review_packages(runs)
    ids = runs.filter_map { |run| run.pay_period&.id }
    return {} if ids.empty?

    PayrollReviewPackage.summary.current.where(pay_period_id: ids).order(:pay_period_id, revision: :desc).to_a
      .group_by(&:pay_period_id).transform_values(&:first)
  end

  # Company-level signals, each loaded once for every board company.
  def signals
    @signals ||= {
      contacts: FirmPayrollRunBoard::StaffContacts.new(companies).by_company,
      tax_deposits: FirmPayrollRunBoard::TaxDepositStatus.new(companies, today: @today).by_company,
      pending_verifications: pending_verification_counts,
      readiness_gaps: readiness_gap_counts,
      overdue_agency_notices: overdue_agency_notice_counts
    }
  end

  def pending_verification_counts
    return {} unless StaffEmployeeLifecycle.unlocked?

    EmployeeVerificationItem.pending_verification.where(company_id: company_ids).group(:company_id).count
  end

  # Gated (new client hire) employees who are not yet ready to be paid. The
  # SQL scope mirrors EmployeeReadinessEvaluator; the run's own preflight
  # still makes the final call.
  def readiness_gap_counts
    Employee.active.where(company_id: company_ids, readiness_gate_enforced: true)
      .readiness_incomplete_for_period(rates_on: @today, w4_on: @today)
      .group(:company_id).count
  end

  # Open overdue Employer Payroll Agency Notices for board companies where
  # Phase 1 (payroll.filing_corrections_and_notices) is also active. Loaded in
  # one batch so the query count stays O(1) across companies.
  def overdue_agency_notice_counts
    eligible = companies.reject(&:legacy_demo?)
    enabled_ids = ModuleSwitch.enabled_company_ids(eligible, ModuleSwitch::FILING_CORRECTIONS_AND_NOTICES_KEY)
    return {} if enabled_ids.empty?

    AgencyNotice.overdue(@today).where(company_id: enabled_ids).group(:company_id).count
  end

  def stage_for(run, package)
    period = run.pay_period
    if period&.approved?
      approval_required = period.client_approval_retained? || run.company.client_payroll_approval_required?
      return [ "ready_to_commit", "cornerstone" ] unless approval_required

      published = package if package&.published_at
      return [ "awaiting_approval", "cornerstone" ] unless published
      return [ "changes_requested", "cornerstone" ] if published.change_request_open?
      return [ "ready_to_commit", "cornerstone" ] if published.approved?

      return [ "awaiting_approval", "approver" ]
    end
    return [ "changes_requested", "cornerstone" ] if run.submission&.status == "changes_requested"

    portal_files = run.company.portal_payroll_files_enabled?
    files_in = FILES_RECEIVED_STATUSES.include?(run.submission&.status)
    return [ "draft", "cornerstone" ] if files_in || (period && (period.status == "calculated" || !portal_files))

    [ "awaiting_files", portal_files ? "client" : "cornerstone" ]
  end

  def serialize(run, package)
    company = run.company
    schedule = run.schedule || schedules.find do |candidate|
      candidate.company_id == company.id && candidate.effective_on <= run.end_date && (candidate.ends_on.nil? || candidate.ends_on >= run.end_date)
    end
    dates = PayrollOperationalDeadlines.call(end_date: run.end_date, pay_date: run.pay_date, schedule: schedule,
      files_due_on: run.submission&.files_due_on, approval_due_on: run.submission&.approval_due_on)
    stage, next_owner = stage_for(run, package)
    context = { run: run, company: company, dates: dates, stage: stage, next_owner: next_owner, package: package }
    blockers = BLOCKER_RULES.filter_map { |rule| send(rule, context) }
    overdue = blockers.any? { |blocker| blocker[:overdue] }
    tax_deposits = signals[:tax_deposits][company.id] || { active: false }

    {
      key: row_key(run),
      company_id: company.id,
      company_name: company.name,
      is_demo: company.demo?,
      source: run.source,
      pay_period_id: run.pay_period&.id,
      pay_period_status: run.pay_period&.status,
      correction_run: run.pay_period&.correction_status == "correction",
      submission_period_id: run.submission&.id,
      submission_status: run.submission&.status,
      start_date: run.start_date.iso8601,
      end_date: run.end_date.iso8601,
      period_label: PayrollSubmissions::PeriodLabel.call(run.start_date, run.end_date),
      files_open: @today >= run.end_date,
      files_due_on: dates.files_due_on&.iso8601,
      approval_due_on: dates.approval_due_on&.iso8601,
      pay_date: dates.pay_date&.iso8601,
      files_due_overridden: dates.files_due_overridden,
      approval_due_overridden: dates.approval_due_overridden,
      warnings: dates.warnings,
      stage: stage,
      next_owner: next_owner,
      portal_files_enabled: company.portal_payroll_files_enabled?,
      staff_contact: signals[:contacts][company.id],
      blockers: blockers,
      overdue: overdue,
      tax_deposits: tax_deposits,
      links: links(run),
      fulfillment: nil
    }
  end

  # Committed, non-voided runs paid or committed within the fulfillment
  # window that still have an open core step or a pending custom item.
  def committed_runs
    cutoff = @today - FulfillmentSteps::Initializer::WINDOW_DAYS
    PayPeriod.where(company_id: company_ids, status: "committed", voided_at: nil, test_workspace_role: nil)
      .where("pay_periods.correction_status IS NULL OR pay_periods.correction_status <> 'voided'")
      .where("pay_periods.pay_date >= :cutoff OR pay_periods.committed_at >= :since", cutoff: cutoff,
        since: PayrollBusinessClock.zone.local(cutoff.year, cutoff.month, cutoff.day))
      .where(
        "EXISTS (SELECT 1 FROM pay_period_fulfillment_steps s WHERE s.pay_period_id = pay_periods.id AND s.company_id = pay_periods.company_id " \
        "AND s.status IN (:open)) OR EXISTS (SELECT 1 FROM pay_period_custom_checklist_items i WHERE i.pay_period_id = pay_periods.id " \
        "AND i.company_id = pay_periods.company_id AND i.status = 'pending')",
        open: PayPeriodFulfillmentStep::OPEN_STATUSES
      )
      .order(:pay_date, :id).to_a
  end

  # Every committed run's steps, items and step owners load in three
  # queries, whatever the number of companies or runs.
  def committed_rows
    periods = committed_runs
    return [] if periods.empty?

    ids = periods.map(&:id)
    steps = PayPeriodFulfillmentStep.where(company_id: company_ids, pay_period_id: ids).ordered.to_a.group_by(&:pay_period_id)
    items = PayPeriodCustomChecklistItem.where(company_id: company_ids, pay_period_id: ids).ordered.to_a.group_by(&:pay_period_id)
    owners = step_owner_names(steps.values.flatten)
    companies_by_id = companies.index_by(&:id)
    periods.map do |period|
      check_budget!
      serialize_committed(period, companies_by_id.fetch(period.company_id), steps.fetch(period.id, []), items.fetch(period.id, []), owners)
    end
  end

  # Owners named only when they belong to the company's own organization.
  def step_owner_names(steps)
    ids = steps.filter_map(&:assigned_to_id).uniq
    return {} if ids.empty?

    organization_ids = companies.map(&:organization_id).uniq
    User.where(id: ids, organization_id: organization_ids).pluck(:id, :organization_id, :name, :email)
      .to_h { |id, organization_id, name, email| [ id, { organization_id: organization_id, name: name.presence || email } ] }
  end

  def serialize_committed(period, company, steps, items, owners)
    progress = FulfillmentSteps::Progress.call(steps, items)
    active = steps.find(&:open?)
    open_due = steps.select(&:open?).filter_map(&:due_on) + items.select(&:pending?).filter_map(&:due_on)
    owner = active&.assigned_to_id && owners[active.assigned_to_id]
    owner = nil if owner && owner[:organization_id] != company.organization_id
    context = { company: company, steps: steps, items: items }
    blockers = COMMITTED_BLOCKER_RULES.filter_map { |rule| send(rule, context) }
    base = "/companies/#{company.id}/pay-runs/#{period.id}"

    {
      key: "pay_period:#{period.id}",
      company_id: company.id,
      company_name: company.name,
      is_demo: company.demo?,
      source: "committed",
      pay_period_id: period.id,
      pay_period_status: period.status,
      correction_run: period.correction_status == "correction",
      submission_period_id: nil,
      submission_status: nil,
      start_date: period.start_date.iso8601,
      end_date: period.end_date.iso8601,
      period_label: PayrollSubmissions::PeriodLabel.call(period.start_date, period.end_date),
      files_open: true,
      files_due_on: nil,
      approval_due_on: nil,
      pay_date: period.pay_date&.iso8601,
      files_due_overridden: false,
      approval_due_overridden: false,
      warnings: steps.filter_map(&:calendar_warning).uniq,
      stage: active ? STEP_STAGES.fetch(active.step_key) : "checklist_pending",
      next_owner: "cornerstone",
      portal_files_enabled: company.portal_payroll_files_enabled?,
      staff_contact: signals[:contacts][company.id],
      blockers: blockers,
      overdue: blockers.any? { |blocker| blocker[:overdue] },
      tax_deposits: signals[:tax_deposits][company.id] || { active: false },
      links: { primary: "#{base}/checks", pay_period: "#{base}/work", submission_period: nil },
      fulfillment: {
        progress: progress,
        active_step: active && {
          id: active.id, step_key: active.step_key, label: active.label, status: active.status,
          due_on: active.due_on&.iso8601, calendar_warning: active.calendar_warning,
          assigned_to: active.assigned_to_id && { id: active.assigned_to_id, name: owner&.fetch(:name) }
        },
        earliest_due_on: open_due.min&.iso8601
      }
    }
  end

  def row_key(run)
    if run.pay_period then "pay_period:#{run.pay_period.id}"
    elsif run.submission then "submission_period:#{run.submission.id}"
    else "cycle:#{run.company.id}:#{PayrollSubmissionPeriod.ref_for(run.start_date, run.end_date)}"
    end
  end

  def links(run)
    base = "/companies/#{run.company.id}"
    submission_ref = run.submission&.id || PayrollSubmissionPeriod.ref_for(run.start_date, run.end_date)
    pay_period = "#{base}/pay-runs/#{run.pay_period.id}/work" if run.pay_period
    submission = "#{base}/payroll-submissions/#{submission_ref}"
    { primary: pay_period || submission, pay_period: pay_period, submission_period: submission }
  end

  def blocker(kind, label, severity:, overdue: false, **details)
    { kind: kind, label: label, severity: severity, overdue: overdue, **details.compact }
  end

  def pay_date_blocker(context)
    pay_date = context[:dates].pay_date
    return unless pay_date && pay_date < @today

    blocker("pay_date_passed", "Pay date passed and the run isn't committed", severity: "danger", overdue: true, due_on: pay_date.iso8601)
  end

  # A passed Files due date reads as late until the files are in: while the
  # run waits on the client's files, and while a run with no portal files in
  # (files sent some other way, or not at all) is still an uncalculated draft.
  def files_blocker(context)
    due = context[:dates].files_due_on
    return unless due && due < @today

    if context[:stage] == "awaiting_files"
      return blocker("files_overdue", "Payroll files are overdue", severity: "danger", overdue: true, due_on: due.iso8601)
    end
    return unless context[:stage] == "draft" && files_date_late_for_draft?(context[:run])

    blocker("files_overdue", "Files due date passed and payroll isn't calculated yet", severity: "danger", overdue: true,
      due_on: due.iso8601)
  end

  def files_date_late_for_draft?(run)
    return false if FILES_RECEIVED_STATUSES.include?(run.submission&.status)

    run.pay_period.nil? || run.pay_period.status == "draft"
  end

  def approval_blocker(context)
    due = context[:dates].approval_due_on
    return unless due && due < @today && !%w[awaiting_files ready_to_commit].include?(context[:stage])

    blocker("approval_overdue", "Approve-by date passed", severity: "danger", overdue: true, due_on: due.iso8601)
  end

  def client_review_blocker(context)
    return unless context[:stage] == "awaiting_approval" && context[:next_owner] == "approver"

    sent_at = context[:package]&.published_at
    blocker("pending_client_review", "Waiting on client approval", severity: "warning", since: sent_at&.iso8601)
  end

  def stale_intake_blocker(context)
    submission = context[:run].submission
    return unless submission && STALE_INTAKE_STATUSES.include?(submission.status)
    return unless %w[awaiting_files draft changes_requested].include?(context[:stage])

    changed_at = submission.status_changed_at || submission.updated_at
    return unless changed_at <= STALE_INTAKE_DAYS.days.ago

    blocker("stale_intake", "Client files not picked up for #{STALE_INTAKE_DAYS}+ days", severity: "warning", since: changed_at.iso8601)
  end

  def lifecycle_blocker(context)
    count = signals[:pending_verifications][context[:company].id].to_i
    return unless count.positive?

    blocker("unverified_lifecycle_changes", "#{count} employee #{count == 1 ? 'update' : 'updates'} to verify",
      severity: "warning", count: count, link: "/companies/#{context[:company].id}/verifications")
  end

  def readiness_blocker(context)
    count = signals[:readiness_gaps][context[:company].id].to_i
    return unless count.positive?

    blocker("employee_readiness", "#{count} new #{count == 1 ? 'employee' : 'employees'} not ready to pay",
      severity: "warning", count: count, link: "/companies/#{context[:company].id}/employees")
  end

  def tax_deposit_blocker(context)
    status = signals[:tax_deposits][context[:company].id]
    return unless status && status[:overdue_count].positive?

    count = status[:overdue_count]
    blocker("tax_deposit_overdue", "#{count} statutory tax #{count == 1 ? 'deposit' : 'deposits'} overdue",
      severity: "danger", count: count)
  end

  def agency_notice_blocker(context)
    count = signals[:overdue_agency_notices][context[:company].id].to_i
    return unless count.positive?

    blocker(
      "overdue_agency_notices",
      "#{count} overdue agency #{count == 1 ? 'notice' : 'notices'}",
      severity: "danger",
      count: count,
      link: "/app/agency-notices?status=overdue&company_id=#{context[:company].id}"
    )
  end

  def overdue_fulfillment_blocker(context)
    overdue = context[:steps].select { |step| step.open? && step.due_on && step.due_on < @today } +
      context[:items].select { |item| item.pending? && item.due_on && item.due_on < @today }
    return if overdue.empty?

    count = overdue.size
    blocker("overdue_fulfillment_step", "#{count} overdue fulfillment #{count == 1 ? 'step' : 'steps'}",
      severity: "danger", overdue: true, count: count, due_on: overdue.map(&:due_on).min.iso8601)
  end

  def blocked_fulfillment_blocker(context)
    blocked = context[:steps].select { |step| step.status == "blocked" }
    return if blocked.empty?

    label = blocked.one? ? "Blocked: #{blocked.first.label}" : "#{blocked.size} fulfillment steps blocked"
    blocker("blocked_fulfillment_step", label, severity: "warning", count: blocked.size)
  end

  # A committed run is unassigned when its active step has no owner; one with
  # only checklist items left has no step to own.
  def unassigned?(row)
    return row[:staff_contact].nil? unless row[:fulfillment]

    active = row.dig(:fulfillment, :active_step)
    active.present? && active[:assigned_to].nil?
  end

  def summarize(rows)
    stage_counts = rows.group_by { |row| row[:stage] }.transform_values(&:size)
    fulfillment = rows.select { |row| row[:fulfillment] }
    {
      "total_active_runs" => rows.size,
      "overdue_count" => rows.count { |row| row[:overdue] },
      "awaiting_files_count" => stage_counts.fetch("awaiting_files", 0),
      # This payday's files (the period has ended) apart from later paydays
      # whose periods are still open.
      "awaiting_files_now_count" => rows.count { |row| row[:stage] == "awaiting_files" && row[:files_open] },
      "awaiting_files_later_count" => rows.count { |row| row[:stage] == "awaiting_files" && !row[:files_open] },
      "changes_requested_count" => stage_counts.fetch("changes_requested", 0),
      "draft_count" => stage_counts.fetch("draft", 0),
      "awaiting_approval_count" => stage_counts.fetch("awaiting_approval", 0),
      "ready_to_commit_count" => stage_counts.fetch("ready_to_commit", 0),
      "waiting_on_client_count" => rows.count { |row| %w[client approver].include?(row[:next_owner]) },
      "blocked_count" => rows.count { |row| row[:blockers].any? },
      "unassigned_count" => rows.count { |row| unassigned?(row) },
      "fulfillment_count" => fulfillment.size,
      "fulfillment_overdue_count" => fulfillment.count { |row| row[:overdue] }
    }
  end
end
