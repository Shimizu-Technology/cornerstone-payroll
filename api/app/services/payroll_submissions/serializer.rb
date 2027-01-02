# frozen_string_literal: true

module PayrollSubmissions
  # One projection for both audiences. Client output never includes staff-only
  # drafts or their files. Published review links expose no calculated amounts.
  class Serializer
    FILE_STATES = { "submitted" => "files_sent", "received" => "files_received", "in_review" => "files_in_review" }.freeze

    def initialize(current_user:, catalog:)
      @user = current_user
      @catalog = catalog
      @staff = current_user&.staff_member?
      @documents = ClientPortalThreadSerializer.new(current_user: current_user)
    end

    def summaries(entries)
      @catalog.preload_live_pay_periods(entries)
      ids = entries.filter_map { |entry| @catalog.live_pay_period(entry)&.id }
      @published_reviews = ids.index_with { nil }
      PayrollReviewPackage.summary.current.where(pay_period_id: ids).where.not(published_at: nil).find_each do |package|
        @published_reviews[package.pay_period_id] = package
      end
      ActiveRecord::Associations::Preloader.new(records: entries.filter_map(&:record),
        associations: [ :submissions, :status_events, :read_receipts, :file_requests ]).call
      entries.map { |entry| @staff ? summary(entry).merge(raises_waiting(entry)) : summary(entry) }
    end

    def summary(entry)
      record = entry.record
      current = record&.current_submission
      payload = {
        ref: entry.ref, id: record&.id, start_date: entry.start_date, end_date: entry.end_date,
        label: PeriodLabel.call(entry.start_date, entry.end_date), pay_date: pay_date_for(entry),
        status: record&.status || "waiting_for_files",
        status_label: !@catalog.company.portal_payroll_files_enabled? && (!record || record.status == "waiting_for_files") ? "Messages and drafts" : PayrollSubmissionPeriod::STATUS_LABELS.fetch(record&.status || "waiting_for_files"),
        accepts_files: @catalog.company.portal_payroll_files_enabled?,
        open_for_files: @catalog.open_for_files?(entry), opens_on: entry.end_date,
        current_revision: current&.revision, last_submitted_at: current&.submitted_at,
        status_changed_at: record&.status_changed_at
      }
      payload[:firm_schedule] = firm_schedule(entry) if firm_ops?
      pay_period = @catalog.live_pay_period(entry)
      approval_required = pay_period&.client_approval_retained? || @catalog.company.client_payroll_approval_required?
      if pay_period && record&.status.in?(%w[draft_ready approved changes_requested paid]) && !pay_period.client_finished?
        payload[:status] = "in_review"
        payload[:status_label] = approval_required ? "Awaiting payroll preview" : "Payroll in progress"
      end
      if pay_period
        @published_reviews ||= {}
        published = if @published_reviews.key?(pay_period.id)
          @published_reviews[pay_period.id]
        else
          @published_reviews[pay_period.id] = pay_period.payroll_review_packages.summary.current.where.not(published_at: nil).first
        end
        published = nil unless approval_required
        visible = @staff || pay_period.client_finished? || (pay_period.approved? && published)
        payload[:review_pay_period_id] = pay_period.id if visible
        if pay_period.client_finished?
          payload[:status] = "paid"
          payload[:status_label] = "Paid"
        elsif pay_period.approved? && published
          payload[:status], payload[:status_label] = if published.change_request_open?
            [ "changes_requested", "Changes requested on payroll preview" ]
          elsif published.approved?
            [ "approved", published.cornerstone_override? ? override_approval_label : "Client approved payroll preview" ]
          else
            [ "draft_ready", "Payroll preview ready for review" ]
          end
        end
      end
      unless @staff
        payload[:client_payroll_status] = case payload[:status]
        when "paid" then pay_period&.client_finished? ? "committed" : "preparing"
        when "draft_ready" then payload[:review_pay_period_id] ? "pending" : "preparing"
        when "approved", "changes_requested" then payload[:review_pay_period_id] ? payload[:status] : "preparing"
        else "preparing"
        end
        payload.merge!(client_state_fields(entry, payload))
        payload[:still_needed] = still_needed(entry)
      end
      if payload[:status] == "paid" && record && record.file_requests.any?(&:outstanding?)
        payload[:status] = "in_review"
        payload[:status_label] = "Requested files outstanding"
      end
      if @staff
        link_warning = @catalog.retired_link_warning(entry)
        payload[:pay_period_link_error] = link_warning if link_warning
        ambiguous_ids = @catalog.ambiguous_pay_period_ids(entry)
        if ambiguous_ids.any?
          payload[:pay_period_link_error] = "Payroll files match multiple pay runs (#{ambiguous_ids.join(', ')}). Import the files into the correct pay run, or withdraw the open file requests, before committing."
        end
        payload[:pay_period_id] = pay_period&.id
        payload[:source] = entry.source
        payload[:unread] = record ? unread?(record) : false
        payload[:latest_client_event_id] = record ? latest_client_event(record)&.id || 0 : 0
      end
      payload
    end

    # C-01 firm dates (Files due, Approve by, Pay date) while payroll.firm_ops
    # is on. These are Cornerstone's working deadlines, not tax deposit dates.
    def firm_schedule(entry)
      record = entry.record
      schedule = CompanyPaySchedule.for_date(@catalog.company.id, entry.end_date) || entry.schedule
      PayrollOperationalDeadlines.call(end_date: entry.end_date, pay_date: pay_date_for(entry), schedule: schedule,
        files_due_on: record&.files_due_on, approval_due_on: record&.approval_due_on).as_json
    end

    def firm_ops?
      return @firm_ops if defined?(@firm_ops)

      @firm_ops = ModuleSwitch.on?(@catalog.company, ModuleSwitch::FIRM_OPS_KEY)
    end

    def detail(entry)
      record = entry.record
      descriptor = @catalog.company.portal_submittable_intake_descriptor
      payload = summary(entry).merge(
        schedule_note: schedule_note,
        intake_descriptor: serialized_portal_descriptor(entry),
        extra_hours_config: PayrollIntake::ExtraHoursPolicy.period_config(
          company: @catalog.company,
          start_date: entry.start_date,
          end_date: entry.end_date,
          pay_period: @catalog.live_pay_period(entry),
          source_type: descriptor&.key
        ).merge(overtime_past_40_only: CompanyWorkweek.only_weekly_forty?(@catalog.company.id, entry.start_date, entry.end_date)),
        standing_changes: StandingChanges.new(company: @catalog.company, before_pay_date: @catalog.pay_date_for(entry), rates_on: entry.end_date).rows.reject { |row| !@staff && row[:availability_error].present? },
        thread_id: record&.client_portal_thread_id,
        file_requests: record ? file_requests(record) : [],
        submissions: [], drafts: [], history: [],
        allowed_actions: allowed_actions(entry)
      )
      return payload unless record

      submissions = record.submissions.includes(:submitted_by, :acknowledged_by, submission_documents: { client_document: %i[employee uploaded_by] }).to_a
      @standing_fields = if @staff
        PayrollStandingChange.where(company_id: record.company_id, id: submissions.flat_map { |s| s.change_rows.pluck("standing_change_id") }.compact.uniq)
          .includes(:employee, :employee_wage_rate).index_by(&:id)
      else
        {}
      end
      employee_names = Employee.where(company_id: record.company_id, id: submissions.flat_map { |s| s.change_rows.flat_map { |row| [ row["employee_id"], *Array(row["employee_ids"]) ] } }.compact.uniq)
        .to_h { |employee| [ employee.id, employee.full_name ] }
      raises = Raises.new(period: record)
      @raise_answers = raises.answers
      payload[:hand_changes] = HandChanges.new(record).rows if @staff
      payload[:raises_waiting] = raises.waiting.size if @staff && raises.any?
      payload[:submissions] = submissions.each_with_index.map { |submission, index| submission(submission, current: index.zero?, employee_names: employee_names) }
      drafts = record.drafts.includes(paycheck_document: %i[employee uploaded_by], direct_deposit_document: %i[employee uploaded_by]).to_a
      drafts = drafts.select(&:posted?) unless @staff
      current_draft = drafts.find(&:posted?)
      payload[:drafts] = drafts.map { |draft| draft(draft, current: draft == current_draft) }
      payload[:history] = record.status_events.map { |event| history(event) }
      payload
    end

    def allowed_actions(entry)
      # A Client viewer reads the period; ClientPortalAccess refuses its writes.
      return [] if @user&.client_viewer?

      record = entry.record
      status = record&.status || "waiting_for_files"
      run = @catalog.live_pay_period(entry)
      finished = run ? run.client_finished? : status == "paid"
      return [ "message" ] if finished

      if @staff
        actions = []
        actions << "acknowledge" if status == "submitted"
        actions << "start_review" if %w[received changes_requested].include?(status)
        actions << "message"
        actions
      else
        actions = []
        actions << "submit" if @catalog.company.portal_payroll_files_enabled? && !finished && @catalog.open_for_files?(entry)
        actions << "message"
        actions
      end
    end

    private

    # Raises on the client's latest files that staff still have to decide, so
    # other staff pages can point to them. A finished payroll has none to do.
    def raises_waiting(entry)
      record = entry.record
      rows = Array(record&.current_submission&.change_rows)
      return {} unless rows.any? { |row| row["kind"] == "wage_change" }

      run = @catalog.live_pay_period(entry)
      return {} if run ? run.client_finished? : record.status == "paid"

      count = Raises.new(period: record).waiting.size
      count.positive? ? { raises_waiting: count } : {}
    end

    # Entries the client said they'd send later, until they send them or staff
    # settle them on the payroll. Nothing to add up unless one was marked.
    def still_needed(entry)
      later = Array(entry.record&.current_submission&.change_rows).select { |row| row["later"] }
      return [] if later.empty?

      run = @catalog.live_pay_period(entry)
      return [] if run ? run.client_finished? : entry.record.status == "paid"

      # Only what they can still send: not an entry staff filled, settled or
      # took off, nor one whose job or pay setup changed.
      open_ids = if run
        PayrollExpectedEntries.new(run).payload[:fields].select { |field| field[:status] == "missing" && field[:availability_error].blank? }.pluck(:id)
      else
        PayrollStandingChange.active.where(company_id: entry.record.company_id, id: later.pluck("standing_change_id"))
          .select { |item| item.availability_error(rates_on: entry.end_date).nil? }.map(&:id)
      end
      names = Employee.where(company_id: entry.record.company_id, id: later.pluck("employee_id")).to_h { |employee| [ employee.id, employee.full_name ] }
      later.select { |row| open_ids.include?(row["standing_change_id"]) }.filter_map do |row|
        name = names[row["employee_id"]]
        { standing_change_id: row["standing_change_id"], kind: row["kind"], employee_name: name, text: ChangeRows.owed_words(row["kind"], name) } if name
      end
    end

    # Clients see a voided run's own pay date, here and in its firm dates,
    # never one the schedule would give a new run.
    def pay_date_for(entry)
      return @catalog.pay_date_for(entry) if @staff || !@catalog.voided_pay_period?(entry)

      @catalog.existing_pay_periods(entry).first.pay_date
    end

    # The one status every client screen shows. The web app keeps the wording
    # (clientPeriodState.ts). pay_date_expected: no pay period that exists has
    # this date, so it only comes from the schedule.
    def client_state_fields(entry, payload)
      existing = @catalog.existing_pay_periods(entry)
      pay_date = payload[:pay_date]
      {
        client_state: client_state(entry, payload, started: existing.any?),
        pay_date_expected: pay_date.present? && existing.none? { |period| period.pay_date == pay_date }
      }
    end

    def client_state(entry, payload, started:)
      record = entry.record
      pay_period = @catalog.live_pay_period(entry)
      return "voided" if @catalog.voided_pay_period?(entry)
      return "committed" if pay_period&.client_finished?

      review = payload[:client_payroll_status]
      return "pending" if review == "pending"
      return "files_requested" if record&.file_requests&.any? { |request| request.status == "requested" }
      return review if review.in?(%w[approved changes_requested])

      status = record&.status || "waiting_for_files"
      return { "draft_ready" => "draft_shared" }.fetch(status, status) if !pay_period && status.in?(%w[draft_ready approved changes_requested paid])
      return FILE_STATES.fetch(status) if FILE_STATES.key?(status) && payload[:current_revision]
      return payload[:open_for_files] ? "waiting_for_files" : "not_open" if status == "waiting_for_files" && payload[:accepts_files]

      started ? "preparing" : "not_started"
    end

    def override_approval_label
      @staff ? "Approved by Cornerstone for the client" : "Approved by Cornerstone on your behalf"
    end

    # Requests for this period, newest first. Both sides see their state.
    def file_requests(record)
      requests = record.file_requests.includes(:employee, :requested_by, :responded_by, :resolved_by, :payroll_submission_period)
        .order(created_at: :desc, id: :desc).to_a
      @documents.preload_file_request_marks(requests.map(&:id))
      requests.map { |request| @documents.file_request(request) }
    end

    def submission(submission, current:, employee_names:)
      {
        id: submission.id, revision: submission.revision, current: current, superseded: !current,
        submitted_at: submission.submitted_at, submitted_by_name: submission.submitted_by&.name || submission.submitted_by_name_snapshot,
        acknowledged_at: submission.acknowledged_at, acknowledged_by_name: submission.acknowledged_by&.name,
        imported_at: submission.submission_imports.maximum(:applied_at),
        imports: (@staff ? submission.submission_imports.includes(:payroll_import, :staff_workbook_document, :staff_workbook_attached_by).map { |link| { id: link.payroll_import_id, pay_period_id: link.payroll_import.pay_period_id, status: link.payroll_import.status, source_route: link.source_route, staff_workbook: link.staff_workbook_evidence } } : nil),
        workbook_choice: submission.workbook_choice, no_changes: submission.no_changes, notes: submission.notes, changes_link_url: submission.changes_link_url,
        changes: submission.change_rows.map do |row|
          row.except("availability_error").merge(
            "availability_error" => (@standing_fields[row["standing_change_id"]]&.availability_error(rates_on: submission.period.end_date) if @staff),
            "label" => row["label"].presence || ChangeRows.label_for(row["kind"], source_type: portal_source_type),
            "employee_name" => row["employee_id"] && employee_names[row["employee_id"]],
            "employee_names" => row["employee_ids"] && row["employee_ids"].map { |id| employee_names[id] },
            "answer" => (raise_answer(row, submission) if current)
          ).compact
        end,
        documents: submission.submission_documents.filter_map do |link|
          next unless @documents.document_visible?(link.client_document)

          { role: link.role, sha256: (link.sha256 if @staff), file_name: link.file_name_snapshot, file_size: link.file_size_snapshot,
            document: @documents.document(link.client_document) }.compact
        end
      }
    end

    # Approved or declined, once staff have decided a raise on these files.
    def raise_answer(row, submission)
      @raise_answers[Raises.key(row, period_start: submission.period.start_date)] if row["kind"] == "wage_change"
    end

    def draft(draft, current:)
      payload = {
        id: draft.id, revision: draft.revision, current: current, superseded: draft.posted? && !current,
        posted: draft.posted?, posted_at: draft.posted_at, posted_by_name: draft.posted_by&.name, note: draft.note,
        paycheck_document: @documents.document(draft.paycheck_document),
        direct_deposit_document: @documents.document(draft.direct_deposit_document)
      }
      payload[:created_by_name] = draft.created_by&.name if @staff
      payload
    end

    def history(event)
      {
        id: event.id, event: event.event, from_status: event.from_status, to_status: event.to_status,
        to_status_label: event.to_status == "waiting_for_files" && !@catalog.company.portal_payroll_files_enabled? ? "Messages and drafts" : PayrollSubmissionPeriod::STATUS_LABELS.fetch(event.to_status),
        actor_name: event.actor&.name || event.actor_name_snapshot || "Former portal user", actor_audience: event.actor_audience,
        note: event.note, submission_id: event.payroll_submission_id, draft_id: event.payroll_submission_draft_id,
        created_at: event.created_at
      }
    end

    def portal_source_type
      @portal_source_type ||= @catalog.company.portal_submittable_intake_descriptor&.key
    end

    def serialized_portal_descriptor(entry)
      descriptor = @catalog.company.portal_submittable_intake_descriptor
      return nil unless descriptor

      effective = PayrollIntake::EffectiveSettings.for(
        company: @catalog.company,
        source_type: descriptor.key,
        on: entry.end_date
      )
      descriptor.serialize(
        # Client portal required slots stay governed by descriptor defaults, not
        # staff-side intake.required_sources completeness overrides.
        required_sources: descriptor.default_required_source_roles,
        tips_default: effective.tips_default,
        overtime_mode: effective.overtime_mode,
        workweek_alignment: effective.workweek_alignment,
        audience: @staff ? :staff : :client
      )
    end

    def schedule_note
      if @catalog.derives_from_schedule?
        "Periods follow the company pay schedule."
      else
        "Periods are the pay periods Cornerstone has set up."
      end
    end

    def latest_client_event(record)
      record.status_events.select { |event| event.actor_audience == "client" }.max_by(&:id)
    end

    def unread?(record)
      latest = latest_client_event(record)
      return false unless latest && latest.created_at >= @user.created_at

      seen = record.read_receipts.find { |receipt| receipt.user_id == @user.id }&.last_seen_event_id || 0
      latest.id > seen
    end
  end
end
