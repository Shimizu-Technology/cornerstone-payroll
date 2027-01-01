# frozen_string_literal: true

# The same authorized SQL projection backs both list and counters. Pagination
# freezes activity at a signed snapshot and seeks by (activity_at, kind, id),
# so new messages cannot move a row across pages during a traversal.
class ClientInboxQuery
  KINDS = %w[message document employee_change employee_verification lifecycle_activation_blocked payroll_submission payroll_review file_request].freeze
  # Confirming receipt doesn't finish sent files; the item says what does (files_not_in_payroll_sql).
  RECEIVED_NOT_IN_PAYROLL_LABEL = "Received · not in a payroll yet. To finish this, use these files in the payroll, or record why you won't."
  STATUSES = %w[all unread waiting handled].freeze

  def initialize(user:, params: {})
    @user = User.find(user.id)
    @params = params
    if params[:kind].present? && !KINDS.include?(params[:kind]) &&
        !(params[:kind] == "hr_task" && hr_task_company_ids.any?)
      raise ArgumentError, "Invalid kind"
    end
    raise ArgumentError, "Invalid status" if params[:status].present? && !STATUSES.include?(params[:status])
    if (owner_party = hr_owner_party) && !HrTaskCatalog::OWNER_PARTIES.include?(owner_party)
      raise ArgumentError, "Invalid owner party"
    end
  end

  def companies
    scope = Company.active.joins(:organization).where(organizations: { status: "active" }).where(organization_id: @user.organization_id, test_workspace_archived_at: nil, test_workspace_sealed_at: nil)
    scope = scope.where("companies.test_workspace_expires_at IS NULL OR companies.test_workspace_expires_at > ?", Time.current)
    # Operating companies (real live clients plus demo companies) and ready
    # sandboxes appear in inbox rows; summary counters stay live-only (NOT demo).
    scope = scope.where("#{Company::OPERATING_SQL} OR (companies.test_workspace_purpose = 'sandbox' AND companies.migration_rehearsal_status = 'ready')")
    scope = scope.where(id: accessible_ids) unless @user.organization_admin?
    scope
  end

  def summary
    scoped_companies = inbox_companies
    verification_ids = verification_company_ids(scoped_companies)
    hr_task_ids = hr_task_company_ids
    now = Time.current
    today = PayrollBusinessClock.date_for(now)
    week_end = today + FirmHrTaskQueueQuery::DUE_WINDOW_DAYS
    verification_count = if verification_ids.any?
      ", COUNT(*) FILTER (WHERE kind = 'employee_verification' AND waiting) AS pending_verifications"
    end
    hr_task_join = hr_task_ids.any? ? " LEFT JOIN employee_hr_tasks hr_t ON inbox.kind = 'hr_task' AND hr_t.id = inbox.id" : ""
    hr_task_counts = if hr_task_ids.any?
      sanitize(
        ", COUNT(*) FILTER (WHERE inbox.kind = 'hr_task' AND hr_t.due_on < ?) AS hr_tasks_overdue" \
        ", COUNT(*) FILTER (WHERE inbox.kind = 'hr_task' AND hr_t.due_on >= ? AND hr_t.due_on <= ?) AS hr_tasks_due_this_week" \
        ", COUNT(*) FILTER (WHERE inbox.kind = 'hr_task' AND hr_t.owner_party = 'client') AS hr_tasks_waiting_on_client",
        today, today, week_end
      )
    end
    sql = to_sql(now, scoped_companies: scoped_companies, verification_ids: verification_ids, hr_task_ids: hr_task_ids, actionable_reviews_only: true)
    # unread_not_waiting: unread rows the default "Waiting on staff" list leaves
    # out, so the page can say where they are (Dec 29 blind test).
    row = connection.select_one("SELECT COUNT(*) FILTER (WHERE unread) AS unread_count, COUNT(*) FILTER (WHERE unread AND NOT waiting) AS unread_not_waiting, COUNT(*) FILTER (WHERE waiting) AS waiting_count, COUNT(*) FILTER (WHERE kind = 'message' AND unread) AS unread_messages, COUNT(*) FILTER (WHERE kind = 'document' AND unread) AS unread_documents, COUNT(*) FILTER (WHERE kind = 'employee_change' AND waiting) AS pending_changes, COUNT(*) FILTER (WHERE kind IN ('payroll_submission', 'payroll_review') AND waiting) AS waiting_payroll, COUNT(*) FILTER (WHERE kind = 'file_request' AND waiting) AS waiting_file_requests#{verification_count}#{hr_task_counts} FROM (#{sql}) inbox JOIN companies counted_company ON counted_company.id = inbox.company_id#{hr_task_join} WHERE counted_company.payroll_environment = 'live' AND counted_company.demo = FALSE")
    totals = row.transform_values(&:to_i)
    @w4_forms_waiting_by_company = w4_forms_waiting(scoped_companies)
    if @w4_forms_waiting_by_company
      totals["w4_forms_waiting"] = @w4_forms_waiting_by_company.sum { |entry| entry[:count] }
      # W-4s aren't inbox rows, so a count for one kind or status leaves them out like the list does.
      totals["waiting_count"] += totals["w4_forms_waiting"] if @params[:kind].blank? && !@params[:status].in?(%w[unread handled])
    end
    totals
  end

  WAITING_ON_CLIENT_LIMIT = 10

  # Work the firm already sent and the client hasn't answered: payroll sent for
  # the client's approval, and files the firm asked for. Shown when nothing
  # waits on staff, so an empty list still says what is pending. Read only.
  def waiting_on_client
    ids = inbox_companies.select(:id)
    reviews = PayrollReviewPackage.summary.current.preload(:pay_period, :company)
      .joins(:pay_period, :company)
      .where(company_id: ids, status: "pending", pay_periods: { status: "approved" })
      .where("pay_periods.client_approval_retained = TRUE OR companies.client_payroll_approval_required = TRUE")
      .where.not(published_at: nil)
      .where("payroll_review_packages.changes_requested_at IS NULL OR payroll_review_packages.change_request_withdrawn_at IS NOT NULL")
      .where("pay_periods.correction_status IS DISTINCT FROM 'voided'")
      .order(published_at: :desc, id: :desc).limit(WAITING_ON_CLIENT_LIMIT)
    files = PortalFileRequest.where(company_id: ids, status: "requested").preload(:company)
      .order(created_at: :desc, id: :desc).limit(WAITING_ON_CLIENT_LIMIT)
    items = reviews.map do |package|
      period = package.pay_period
      start_format = period.start_date.year == period.end_date.year ? "%b %-d" : "%b %-d, %Y"
      waiting_client_item(package.company, "payroll_review", package.id,
        title: "Payroll #{period.start_date.strftime(start_format)} – #{period.end_date.strftime('%b %-d, %Y')}",
        detail: "Sent for the client's approval", since: package.published_at, pay_period_id: period.id)
    end
    items += files.map do |request|
      waiting_client_item(request.company, "file_request", request.id,
        title: "File request: #{request.title}", detail: "Asked the client for a file",
        since: request.created_at, thread_id: request.client_portal_thread_id)
    end
    items.sort_by { |item| item[:since] }.reverse.first(WAITING_ON_CLIENT_LIMIT).map do |item|
      item.merge(since: item[:since].iso8601)
    end
  end

  # Set by #summary: the clients behind its w4_forms_waiting total, or nil
  # when Digital W-4 is off for every client it counted.
  attr_reader :w4_forms_waiting_by_company

  # W-4 forms waiting for staff review, by client. They are reviewed on each
  # client's W-4 reviews page and shown as a group above the inbox rows.
  # Count live clients the user can open with Digital W-4 on, for staff who can
  # review W-4s. Return nil while the switch is off for all of those clients.
  def w4_forms_waiting(scoped_companies = inbox_companies)
    return nil unless StaffRolePolicy.allowed?(@user, :payroll_operations)

    live = scoped_companies.where(payroll_environment: "live", demo: false).to_a
    enabled = ModuleSwitch.enabled_company_ids(live, W4PaperEntryService::KEY).to_set
    live.select! { |company| enabled.include?(company.id) }
    return nil if live.empty?

    counts = EmployeeChangeRequest.w4.pending.where(company_id: live.map(&:id)).group(:company_id).count
    live.filter_map do |company|
      count = counts[company.id].to_i
      { company_id: company.id, company_name: company.name, count: count } if count.positive?
    end.sort_by { |entry| [ entry[:company_name].to_s.downcase, entry[:company_id] ] }
  end

  def page
    per_page = @params[:per_page].to_i.clamp(1, 100)
    per_page = 25 unless @params[:per_page].to_i.positive?
    cursor = decode_cursor
    snapshot = cursor ? Time.iso8601(cursor.fetch("snapshot")) : Time.current
    today = PayrollBusinessClock.date_for(snapshot)
    sql = "SELECT * FROM (#{to_sql(snapshot)}) inbox"
    if cursor
      sql += sanitize(" WHERE (activity_at, kind, id) < (?, ?, ?)", Time.iso8601(cursor.fetch("at")), cursor.fetch("kind"), cursor.fetch("id"))
    end
    rows = connection.select_all("#{sql} ORDER BY activity_at DESC, kind DESC, id DESC LIMIT #{(per_page + 1).to_i}").to_a
    more = rows.size > per_page
    rows = rows.first(per_page)
    last = rows.last
    next_cursor = if more
      verifier.generate({ snapshot: snapshot.iso8601(6), at: last.fetch("activity_at").to_time.iso8601(6), kind: last.fetch("kind"), id: last.fetch("id") }, purpose: cursor_purpose, expires_in: 1.hour)
    end
    requests = PortalFileRequest.where(id: rows.select { |row| row["kind"] == "file_request" }.map { |row| row["id"] }).index_by(&:id)
    review_packages = PayrollReviewPackage.summary.where(id: rows.select { |row| row["kind"] == "payroll_review" }.map { |row| row["id"] }).index_by(&:id)
    @sent_again_at = sent_again_times(review_packages.values)
    hr_task_ids = rows.select { |row| row["kind"] == "hr_task" }.map { |row| row["id"] }
    hr_tasks = hr_task_ids.any? ? EmployeeHrTask.includes(:employee).where(id: hr_task_ids).index_by(&:id) : {}
    received = PayrollSubmissionPeriod.where(id: rows.select { |row| row["kind"] == "payroll_submission" && row["waiting"] }.map { |row| row["id"] },
      status: %w[received in_review]).to_a
    @received_period_ids = received.map(&:id).to_set
    # Unlinked files whose dates match more than one run: staff pick the run.
    @ambiguous_period_ids = received.select { |period| period.pay_period_id.nil? && PayrollSubmissions::LinkPayPeriod.candidates(period).limit(2).count > 1 }
      .map(&:id).to_set
    { data: rows.map { |row| serialize(row, requests, review_packages, hr_tasks, today) }, meta: { next_cursor: next_cursor, per_page: per_page } }
  rescue ActiveSupport::MessageVerifier::InvalidSignature, KeyError, ArgumentError => error
    raise ArgumentError, "Invalid inbox cursor" if @params[:cursor].present?

    raise error
  end

  private

  def waiting_client_item(company, kind, id, **details)
    { id: "#{kind}:#{id}", kind: kind, company_id: company.id, company_name: company.name,
      demo: company.demo?, practice_copy: company.practice_copy?, **details }
  end

  def accessible_ids
    # Unlike the legacy home-company fallback, an expired or deleted explicit
    # operating-company assignment must never restore access to that same
    # company in the global inbox.
    assignments = @user.company_assignments
    if @user.governed_by_explicit_assignments?
      assignments.active_access.select(:company_id)
    else
      active_ids = assignments.active_access.pluck(:company_id)
      active_ids.presence || [ @user.company_id ]
    end
  end

  def inbox_companies
    @params[:company_id].present? ? companies.where(id: @params[:company_id]) : companies
  end

  # Values are quoted through sanitize_sql_array; company subqueries are
  # compiled by ActiveRecord rather than assembled from request strings.
  def to_sql(snapshot, scoped_companies: inbox_companies, verification_ids: nil, hr_task_ids: nil, actionable_reviews_only: false)
    ids = scoped_companies.select(:id).to_sql
    review_ids = if StaffRolePolicy.allowed?(@user, :manage_client_configuration)
      ids
    else
      scoped_companies.where(id: @user.company_assignments.active_access.where(client_management: true).select(:company_id)).select(:id).to_sql
    end
    review_actionable_filter = if actionable_reviews_only || @params[:status] == "waiting"
      "AND prp.superseded_at IS NULL AND pp.status = 'approved'"
    else
      ""
    end
    sql = sanitize(<<~SQL, @user.id, @user.created_at, @user.id, snapshot, @user.id, @user.created_at, snapshot, snapshot, @user.created_at, snapshot, @user.id, snapshot, @user.created_at, @user.id, snapshot, snapshot)
      SELECT t.id, t.company_id, 'message' AS kind, t.subject AS title,
        COALESCE(MAX(m.created_at), t.created_at) AS activity_at,
        COALESCE((SELECT COALESCE(x.author_name_snapshot, a.name, 'Former portal user') FROM client_portal_messages x LEFT JOIN users a ON a.id = x.author_id WHERE x.client_portal_thread_id = t.id AND x.kind <> 'file_response' AND x.created_at <= #{connection.quote(snapshot)} ORDER BY x.id DESC LIMIT 1), t.created_by_name_snapshot, creator.name, 'Former portal user') AS sender_name,
        COALESCE(BOOL_OR(m.author_audience <> 'staff' AND m.id > GREATEST(t.read_baseline_message_id, COALESCE(r.last_displayed_message_id, 0)) AND m.author_id IS DISTINCT FROM ? AND m.created_at >= ?), FALSE) AS unread,
        ((t.status = 'open' OR COALESCE(MAX(m.created_at), t.created_at) > t.resolved_at) AND COALESCE((SELECT x.author_audience <> 'staff' FROM client_portal_messages x WHERE x.client_portal_thread_id = t.id AND x.kind <> 'file_response' AND x.created_at <= #{connection.quote(snapshot)} ORDER BY x.id DESC LIMIT 1), t.created_by_audience <> 'staff')) AS waiting
      FROM client_portal_threads t
      LEFT JOIN client_portal_messages m ON m.client_portal_thread_id = t.id AND m.kind <> 'file_response' AND m.created_at <= #{connection.quote(snapshot)}
      LEFT JOIN users creator ON creator.id = t.created_by_id
      LEFT JOIN portal_thread_read_receipts r ON r.client_portal_thread_id = t.id AND r.user_id = ?
      WHERE t.company_id IN (#{ids}) AND t.created_at <= ?
      GROUP BY t.id, r.last_displayed_message_id, creator.name
      HAVING COALESCE(BOOL_OR(m.author_audience <> 'staff'), FALSE) OR t.created_by_audience <> 'staff'
      UNION ALL
      SELECT d.id, d.company_id, 'document', d.title, d.created_at, uploader.name,
        (NOT EXISTS (SELECT 1 FROM portal_document_read_receipts r WHERE r.client_document_id = d.id AND r.user_id = ?) AND d.created_at >= ?),
        (d.reviewed_at IS NULL)
      FROM client_documents d LEFT JOIN users uploader ON uploader.id = d.uploaded_by_id
      WHERE d.company_id IN (#{ids}) AND d.shared_by_staff = FALSE AND d.archived_at IS NULL AND d.created_at <= ?
        AND NOT EXISTS (SELECT 1 FROM payroll_submission_documents psd WHERE psd.client_document_id = d.id)
        AND NOT (d.uploaded_for_message AND EXISTS (SELECT 1 FROM portal_message_attachments pma JOIN client_portal_messages pm ON pm.id = pma.client_portal_message_id
          WHERE pma.client_document_id = d.id AND pm.author_id = d.uploaded_by_id))
      UNION ALL
      SELECT e.id, e.company_id, 'employee_change',
        CASE WHEN e.request_kind = 'termination' THEN CONCAT_WS(' ', worker.first_name, worker.last_name) || ' left: last day ' || to_char(e.requested_effective_on, 'Mon FMDD, YYYY')
          WHEN e.request_kind = 'rehire' THEN 'Bring back ' || CONCAT_WS(' ', worker.first_name, worker.last_name) || ' on ' || to_char(e.requested_effective_on, 'Mon FMDD, YYYY')
          WHEN e.requested_effective_on IS NOT NULL THEN 'Raise for ' || CONCAT_WS(' ', worker.first_name, worker.last_name) || ' from ' || to_char(e.requested_effective_on, 'Mon FMDD, YYYY')
          ELSE 'Employee change request' END,
        e.created_at, requester.name, FALSE, (e.status = #{EmployeeChangeRequest.statuses.fetch('pending')})
      FROM employee_change_requests e LEFT JOIN users requester ON requester.id = e.requested_by_id
      LEFT JOIN employees worker ON worker.id = e.employee_id WHERE e.company_id IN (#{review_ids}) AND e.created_at <= ? AND e.request_kind <> 'w4'
      UNION ALL
      SELECT p.id, p.company_id, 'payroll_submission',
        'Payroll ' || CASE
          WHEN EXTRACT(YEAR FROM p.start_date) <> EXTRACT(YEAR FROM p.end_date) THEN to_char(p.start_date, 'Mon FMDD, YYYY') || ' – ' || to_char(p.end_date, 'Mon FMDD, YYYY')
          WHEN EXTRACT(MONTH FROM p.start_date) <> EXTRACT(MONTH FROM p.end_date) THEN to_char(p.start_date, 'Mon FMDD') || ' – ' || to_char(p.end_date, 'Mon FMDD, YYYY')
          ELSE to_char(p.start_date, 'Mon FMDD') || '–' || to_char(p.end_date, 'FMDD, YYYY') END,
        latest.created_at, COALESCE(actor.name, latest.actor_name_snapshot, 'Former portal user'),
        (latest.created_at >= ? AND latest.id > COALESCE(r.last_seen_event_id, 0)),
        (p.status IN ('submitted', 'approved', 'changes_requested') OR (p.status IN ('received', 'in_review') AND #{files_not_in_payroll_sql}))
      FROM payroll_submission_periods p
      JOIN LATERAL (SELECT e.id, e.created_at, e.actor_id, e.actor_name_snapshot FROM payroll_submission_status_events e
        WHERE e.payroll_submission_period_id = p.id AND e.actor_audience = 'client' AND e.created_at <= ?
        ORDER BY e.id DESC LIMIT 1) latest ON TRUE
      LEFT JOIN users actor ON actor.id = latest.actor_id
      LEFT JOIN payroll_submission_period_read_receipts r ON r.payroll_submission_period_id = p.id AND r.user_id = ?
      WHERE p.company_id IN (#{ids}) AND p.created_at <= ?
      UNION ALL
      SELECT f.id, f.company_id, 'file_request', 'File request: ' || f.title,
        CASE WHEN f.responded_at <= #{connection.quote(snapshot)} THEN f.responded_at ELSE f.created_at END,
        CASE WHEN f.responded_at <= #{connection.quote(snapshot)} THEN COALESCE(responder.name, 'Former portal user') ELSE COALESCE(requester.name, f.requested_by_name_snapshot, 'Former portal user') END,
        (f.status = 'responded' AND f.responded_at <= #{connection.quote(snapshot)} AND f.responded_at >= ?
          AND f.last_response_message_id > GREATEST(ft.read_baseline_message_id, COALESCE(fr.last_displayed_message_id, 0))),
        (f.status = 'responded')
      FROM portal_file_requests f
      JOIN client_portal_threads ft ON ft.id = f.client_portal_thread_id
      LEFT JOIN users responder ON responder.id = f.responded_by_id
      LEFT JOIN users requester ON requester.id = f.requested_by_id
      LEFT JOIN portal_thread_read_receipts fr ON fr.client_portal_thread_id = ft.id AND fr.user_id = ?
      WHERE f.company_id IN (#{ids}) AND f.created_at <= ?
      UNION ALL
      SELECT prp.id, prp.company_id, 'payroll_review',
        CASE
          WHEN prp.approval_method = 'cornerstone_override' THEN 'Cornerstone approved for client · '
          WHEN prp.approved_at IS NOT NULL THEN 'Payroll approved · '
          WHEN prp.change_request_withdrawn_at IS NOT NULL THEN 'Payroll change request taken back · '
          ELSE 'Payroll changes requested · '
        END ||
        CASE
          WHEN EXTRACT(YEAR FROM pp.start_date) <> EXTRACT(YEAR FROM pp.end_date) THEN to_char(pp.start_date, 'Mon FMDD, YYYY') || ' – ' || to_char(pp.end_date, 'Mon FMDD, YYYY')
          WHEN EXTRACT(MONTH FROM pp.start_date) <> EXTRACT(MONTH FROM pp.end_date) THEN to_char(pp.start_date, 'Mon FMDD') || ' – ' || to_char(pp.end_date, 'Mon FMDD, YYYY')
          ELSE to_char(pp.start_date, 'Mon FMDD') || '–' || to_char(pp.end_date, 'FMDD, YYYY') END,
        COALESCE(prp.approved_at, prp.change_request_withdrawn_at, prp.changes_requested_at),
        COALESCE(decider.name, 'Former portal user'),
        FALSE,
        (prp.superseded_at IS NULL AND pp.status = 'approved')
      FROM payroll_review_packages prp
      JOIN pay_periods pp ON pp.id = prp.pay_period_id
      LEFT JOIN users decider ON decider.id = COALESCE(prp.approved_by_id, prp.change_request_withdrawn_by_id, prp.changes_requested_by_id)
      WHERE prp.company_id IN (#{ids})
        AND prp.published_at IS NOT NULL
        #{review_actionable_filter}
        AND pp.correction_status IS DISTINCT FROM 'voided'
        AND (prp.approved_at IS NOT NULL OR prp.changes_requested_at IS NOT NULL)
        AND COALESCE(prp.approved_at, prp.change_request_withdrawn_at, prp.changes_requested_at) <= ?
    SQL
    if @params[:kind].blank? || @params[:kind] == "employee_verification"
      sql += verification_sql(verification_ids || verification_company_ids(scoped_companies), snapshot)
    end
    if @params[:kind].blank? || @params[:kind] == "lifecycle_activation_blocked"
      sql += lifecycle_activation_sql(ids, snapshot)
    end
    if includes_hr_kind?
      sql += hr_task_sql(hr_task_ids || hr_task_company_ids, snapshot)
    end
    conditions = []
    conditions << sanitize("kind = ?", @params[:kind]) if @params[:kind].present?
    case @params[:status]
    when "unread" then conditions << "unread"
    when "waiting" then conditions << "waiting"
    when "handled"
      conditions << "NOT waiting"
      conditions << "kind <> 'hr_task'" if includes_hr_kind? && hr_task_company_ids.any?
    end
    "SELECT inbox.*, c.name AS company_name, (c.payroll_environment = 'migration_rehearsal' AND c.test_workspace_purpose IS DISTINCT FROM 'demo') AS practice_copy, (c.demo = TRUE OR (c.payroll_environment = 'migration_rehearsal' AND c.test_workspace_purpose = 'demo')) AS demo FROM (#{sql}) inbox JOIN companies c ON c.id = inbox.company_id#{conditions.any? ? " WHERE #{conditions.join(' AND ')}" : ''}"
  end

  # Confirmed files still wait on staff until they are used in a payroll or
  # set aside: the latest revision has no applied import into a live run and
  # no recorded reason for not using it, and no finished payroll covers the
  # period. A voided run clears nothing. When the linked run is approved and
  # its client review already waits in the Inbox, the payday counts once.
  def files_not_in_payroll_sql
    <<~SQL.squish
      EXISTS (SELECT 1 FROM payroll_submissions cur WHERE cur.payroll_submission_period_id = p.id
        AND cur.revision = (SELECT MAX(s2.revision) FROM payroll_submissions s2 WHERE s2.payroll_submission_period_id = p.id)
        AND NOT EXISTS (SELECT 1 FROM payroll_submission_imports psi JOIN payroll_imports pi ON pi.id = psi.payroll_import_id
          JOIN pay_periods ip ON ip.id = pi.pay_period_id
          WHERE psi.current_submission_id = cur.id AND psi.applied_at IS NOT NULL AND ip.correction_status IS DISTINCT FROM 'voided')
        AND NOT EXISTS (SELECT 1 FROM payroll_submission_status_events rs WHERE rs.payroll_submission_period_id = p.id
          AND rs.event = 'resolve_source' AND rs.payroll_submission_id = cur.id))
      AND NOT EXISTS (SELECT 1 FROM pay_periods lp WHERE lp.id = p.pay_period_id AND lp.correction_status IS DISTINCT FROM 'voided'
        AND (lp.status = 'committed' OR (lp.status = 'approved' AND EXISTS (SELECT 1 FROM payroll_review_packages rp
          WHERE rp.pay_period_id = lp.id AND rp.published_at IS NOT NULL AND rp.superseded_at IS NULL
            AND (rp.approved_at IS NOT NULL OR #{PayrollReviewPackage.open_change_request_sql('rp')})))))
    SQL
  end

  def verification_company_ids(scoped_companies)
    return [] unless StaffEmployeeLifecycle.unlocked?
    return [] unless StaffRolePolicy.allowed?(@user, :payroll_operations)

    StaffEmployeeLifecycle.companies(scoped_companies).pluck(:id)
  end

  def lifecycle_activation_sql(company_ids_sql, snapshot)
    return "" if CompanyFeatures::LOCKED_OFF.include?("client_portal.employee_lifecycle_mode")
    return "" unless StaffRolePolicy.allowed?(@user, :payroll_operations)

    today = PayrollBusinessClock.today
    sanitize(<<~SQL, snapshot, today, today)
      UNION ALL
      SELECT p.id, p.company_id, 'lifecycle_activation_blocked', 'Scheduled employee lifecycle switch blocked',
        p.lifecycle_mode_activation_failed_at, NULL, FALSE, TRUE
      FROM client_operating_profiles p
      WHERE p.company_id IN (#{company_ids_sql}) AND p.lifecycle_mode_activation_failed_at <= ?
        AND p.effective_on <= ? AND (p.ends_on IS NULL OR p.ends_on >= ?)
        AND p.lifecycle_mode_activated_at IS NULL AND p.client_portal_enabled
        AND p.options -> 'client_portal' ->> 'employee_lifecycle_mode' = 'client_managed'
    SQL
  end

  def verification_sql(company_ids, snapshot)
    return "" if company_ids.empty?

    sanitize(<<~SQL, company_ids, snapshot)
      UNION ALL
      SELECT v.id, v.company_id, 'employee_verification', 'Employee update to verify', v.updated_at,
        actor.name, FALSE, (v.status = 'pending_verification')
      FROM employee_verification_items v
      LEFT JOIN users actor ON actor.id = v.source_actor_id
      WHERE v.company_id IN (?) AND v.updated_at <= ? AND v.status <> 'superseded'
    SQL
  end

  def hr_task_company_ids
    return [] unless StaffRolePolicy.allowed?(@user, :payroll_operations)

    @hr_task_company_ids ||= FirmHrTaskQueueQuery.enabled_company_ids(inbox_companies)
  end

  def includes_hr_kind?
    @params[:kind].blank? || @params[:kind] == "hr_task"
  end

  def hr_owner_party
    owner = @params[:owner_party].presence
    owner if owner && includes_hr_kind? && hr_task_company_ids.any?
  end

  def hr_task_sql(company_ids, snapshot)
    FirmHrTaskQueueQuery.inbox_union_sql(
      company_ids: company_ids,
      snapshot: snapshot,
      owner_party: hr_owner_party
    )
  end

  def serialize(row, requests = {}, review_packages = {}, hr_tasks = {}, today = PayrollBusinessClock.today)
    payload = { id: row["id"].to_i, key: "#{row['kind']}:#{row['id']}", company_id: row["company_id"].to_i,
      company_name: row["company_name"], practice_copy: row["practice_copy"], demo: row["demo"], sender_name: row["sender_name"], kind: row["kind"], title: row["title"],
      activity_at: row["activity_at"], unread: row["unread"], waiting: row["waiting"] }
    if (request = requests[row["id"].to_i]) && row["kind"] == "file_request"
      payload.merge!(thread_id: request.client_portal_thread_id, state: request.status, state_label: request.status_label)
    elsif (package = review_packages[row["id"].to_i]) && row["kind"] == "payroll_review"
      state = if package.approved_at.present? then "approved"
      elsif package.change_request_withdrawn? then "change_request_withdrawn"
      else "changes_requested"
      end
      handled_at = nil
      state_label = if state == "change_request_withdrawn"
        "Request taken back"
      elsif row["waiting"]
        state == "approved" ? "Approved — ready to commit" : "Changes requested"
      elsif state == "approved"
        "Approved · Handled"
      elsif (handled_at = @sent_again_at&.dig(package.id))
        # Say why a change request is handled: a newer payroll went to the client.
        "Changes requested · Handled: the payroll was sent to the client again"
      elsif package.superseded_at && package.supersession_reason == PayrollReview::RevisionService::STAFF_UNAPPROVED_REASON
        handled_at = package.superseded_at
        "Changes requested · Handled: your firm took the payroll back to make changes"
      else
        "Changes requested · Handled"
      end
      payload.merge!(pay_period_id: package.pay_period_id, state: state, state_label: state_label)
      payload[:handled_at] = handled_at.iso8601 if handled_at
    elsif row["kind"] == "payroll_submission" && @received_period_ids&.include?(row["id"].to_i)
      payload.merge!(state: "received", state_label: @ambiguous_period_ids.include?(row["id"].to_i) ?
        "Received · these dates match more than one payroll. Open the right one and use the files there." : RECEIVED_NOT_IN_PAYROLL_LABEL)
    elsif (task = hr_tasks[row["id"].to_i]) && row["kind"] == "hr_task"
      definition = HrTaskCatalog.fetch(task.task_key)
      employee_name = task.employee.full_name
      bucket = FirmHrTaskQueueQuery.due_bucket(task.due_on, today)
      payload.merge!(
        title: "#{definition.label} — #{employee_name}",
        employee_id: task.employee_id,
        employee_name: employee_name,
        task_key: task.task_key,
        lifecycle_kind: task.lifecycle_kind,
        owner_party: task.owner_party,
        due_on: task.due_on.iso8601,
        due_basis: task.due_basis,
        due_date_label: FirmHrTaskQueueQuery.due_date_label(task),
        due_bucket: bucket,
        state: bucket,
        state_label: FirmHrTaskQueueQuery.state_label(task.due_on, task.owner_party, today)
      )
    end
    payload
  end

  # When a newer revision of the same payroll was sent to the client after a
  # change request: the first later published revision, by package id.
  def sent_again_times(packages)
    asked = packages.select { |package| package.changes_requested_at && package.superseded_at }
    return {} if asked.empty?

    later = PayrollReviewPackage.where(pay_period_id: asked.map(&:pay_period_id)).where.not(published_at: nil)
      .pluck(:pay_period_id, :revision, :published_at).group_by(&:first)
    asked.each_with_object({}) do |package, times|
      first = later.fetch(package.pay_period_id, []).select { |_, revision, _| revision > package.revision }.min_by { |_, revision, _| revision }
      times[package.id] = first[2] if first
    end
  end

  def decode_cursor
    verifier.verify(@params[:cursor], purpose: cursor_purpose) if @params[:cursor].present?
  end

  def cursor_purpose
    parts = [ "client-inbox", @user.id, @params[:company_id], @params[:kind], @params[:status] ]
    parts << owner if (owner = hr_owner_party)
    parts.join(":")
  end

  def verifier
    Rails.application.message_verifier("client-inbox")
  end

  def connection
    ApplicationRecord.connection
  end

  def sanitize(sql, *values)
    ApplicationRecord.sanitize_sql_array([ sql, *values ])
  end
end
