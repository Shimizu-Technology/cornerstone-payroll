# frozen_string_literal: true

require "rails_helper"

RSpec.describe "C-03 firm Payroll Run Board", type: :request do
  include ActiveSupport::Testing::TimeHelpers

  let(:path) { "/api/v1/admin/client_inbox/run_board" }
  let(:org) { create(:organization) }
  let(:company_a) { create(:company, organization: org, name: "Alpha Reef Bakery") }
  let(:company_b) { create(:company, organization: org, name: "Bravo Tide Rentals") }
  let(:foreign_org) { create(:organization) }
  let(:foreign_company) { create(:company, organization: foreign_org, name: "Foreign Lagoon Supply") }
  let(:admin) { create(:user, company: company_a, organization: org, role: "org_admin", platform_owner: false, created_at: 1.year.ago) }
  let(:accountant) { create(:user, company: company_a, organization: org, role: "accountant", platform_owner: false, created_at: 1.year.ago) }
  let(:actor_ref) { { user: admin } }

  around { |example| travel_to(Time.find_zone!("Pacific/Guam").local(2026, 12, 7, 9)) { example.run } }

  before do
    ref = actor_ref
    allow_any_instance_of(Api::V1::Admin::ClientInboxController).to receive(:current_user) { User.find(ref[:user].id) }
    allow_any_instance_of(Api::V1::CompaniesController).to receive(:current_user) { User.find(ref[:user].id) }
  end

  def firm_ops_on!(company)
    CompanyModuleSwitch.create!(company: company, key: ModuleSwitch::FIRM_OPS_KEY, turned_on_at: Time.current, turned_on_by: admin)
  end

  def notices_on!(company)
    CompanyModuleSwitch.create!(company: company, key: ModuleSwitch::FILING_CORRECTIONS_AND_NOTICES_KEY, turned_on_at: Time.current, turned_on_by: admin)
  end

  def agency_notice!(company, status: "open", response_due_on: Date.new(2026, 12, 1), notice_code: "CP161", title: "Form 941 balance notice")
    attributes = {
      company: company,
      agency: "irs",
      notice_code: notice_code,
      title: title,
      notice_date: Date.new(2026, 11, 20),
      received_on: Date.new(2026, 11, 22),
      response_due_on: response_due_on,
      status: status,
      created_by: admin
    }
    if AgencyNotice::CLOSED_STATUSES.include?(status)
      attributes.merge!(disposition: "resolved_no_balance", resolved_by: admin, resolved_at: 1.hour.ago)
    end
    AgencyNotice.create!(attributes)
  end

  # Biweekly from Sun Nov 1, 2026, paid six days after the period ends:
  # Nov 1-14 (Nov 20), Nov 15-28 (Dec 4), Nov 29-Dec 12 (Dec 18).
  def schedule!(company, files: nil, approval: nil)
    company.company_pay_schedules.create!(frequency: "biweekly", period_rule: "biweekly", period_start_weekday: 0,
      period_anchor_date: Date.new(2026, 11, 1), pay_date_rule: "days_after_period_end", pay_date_offset_days: 6,
      timezone: "Pacific/Guam", effective_on: Date.new(2026, 11, 1),
      client_files_due_days_before_payday: files, client_approval_due_days_before_payday: approval)
  end

  # Commits the two cycles before the current one, leaving Nov 29-Dec 12 open.
  def commit_history!(company)
    create(:pay_period, :committed, company: company, start_date: Date.new(2026, 11, 1), end_date: Date.new(2026, 11, 14), pay_date: Date.new(2026, 11, 20))
    create(:pay_period, :committed, company: company, start_date: Date.new(2026, 11, 15), end_date: Date.new(2026, 11, 28), pay_date: Date.new(2026, 12, 4))
  end

  def scheduled_board_company!(company)
    firm_ops_on!(company)
    schedule!(company)
    commit_history!(company)
    company
  end

  def portal_files!(company)
    company.update!(payroll_intake_source_types: %w[cornerstone_workbook], payroll_intake_primary_portal_source: "cornerstone_workbook")
  end

  def board(user: nil)
    actor_ref[:user] = user if user
    get path, headers: { "X-Company-Id" => "999999" }
    expect(response).to have_http_status(:ok), response.body
    response.parsed_body
  end

  def rows_for(body, company)
    body.fetch("data").select { |row| row.fetch("company_id") == company.id }
  end

  def package!(period, status: "pending", published: true, changes_requested: false, approver: nil)
    attributes = { company: period.company, pay_period: period, revision: 1, schema_version: "v1",
      calculation_checksum: PayrollReview::CalculationSnapshot.new(pay_period: period).call.fetch(:checksum), generated_at: 1.day.ago, status: status,
      published_at: (published ? 1.day.ago : nil) }
    if changes_requested
      attributes.merge!(changes_requested_at: 2.hours.ago, changes_requested_by: approver, change_request_note: "Fix overtime")
    end
    if status == "approved"
      attributes.merge!(approved_at: 1.hour.ago, approved_by: approver, approval_recorded_by: approver,
        approval_method: "client_portal", approval_acknowledgement: PayrollReviewPackage::APPROVAL_ACKNOWLEDGEMENT)
    end
    PayrollReviewPackage.create!(attributes)
  end

  it "runs under RLS context guard in raise mode" do
    expect(RlsContextGuard.mode).to eq("raise")
  end

  describe "authorization and visibility" do
    %w[manager viewer].each do |level|
      it "refuses client users with #{level} access" do
        actor_ref[:user] = create(:user, :with_client_assignment, company: company_a, role: "client", client_access_level: level, platform_owner: false)
        get path
        expect(response).to have_http_status(:forbidden)
      end
    end

    it "refuses employees" do
      actor_ref[:user] = create(:user, company: company_a, organization: org, role: "employee", platform_owner: false)
      get path
      expect(response).to have_http_status(:forbidden)
    end

    it "is not available inside a support view-as session" do
      scheduled_board_company!(company_a)
      allow(Current).to receive(:view_as_grant).and_return(instance_double(ViewAsGrant, company_id: company_a.id))
      get path
      expect(response).to have_http_status(:not_found)
    end

    it "answers enabled false with no rows or counts when no accessible company has payroll.firm_ops on" do
      schedule!(company_a)
      body = board
      expect(body).to include("enabled" => false, "data" => [])
      expect(body.fetch("summary").values).to all(eq(0))
      expect(body.dig("meta", "enabled_company_count")).to eq(0)

      get "/api/v1/companies"
      expect(response.parsed_body.fetch("companies").map(&:keys).flatten).not_to include("firm_ops_enabled")
    end

    it "shows only companies the user can access right now, never other organizations or switch-off companies" do
      scheduled_board_company!(company_a)
      scheduled_board_company!(company_b)
      scheduled_board_company!(foreign_company)
      switch_off = create(:company, organization: org, name: "Coral Switch Off")
      schedule!(switch_off)
      create(:company_assignment, user: accountant, company: company_a)
      create(:company_assignment, user: accountant, company: company_b, expires_at: 1.minute.ago)

      admin_body = board(user: admin)
      expect(admin_body.fetch("data").map { |row| row.fetch("company_id") }.uniq).to contain_exactly(company_a.id, company_b.id)
      expect(admin_body.dig("summary", "total_active_runs")).to eq(2)

      accountant_body = board(user: accountant)
      expect(accountant_body.fetch("data").map { |row| row.fetch("company_id") }.uniq).to eq([ company_a.id ])
      expect(accountant_body.dig("summary", "total_active_runs")).to eq(1)
      expect(accountant_body.dig("meta", "enabled_company_count")).to eq(1)

      get "/api/v1/companies"
      flagged = response.parsed_body.fetch("companies").select { |company| company["firm_ops_enabled"] }.map { |company| company["id"] }
      expect(flagged).to eq([ company_a.id ])
    end

    it "never lists practice copies even if a switch row exists" do
      scheduled_board_company!(company_a)
      practice = create(:company, organization: org, payroll_environment: "migration_rehearsal", test_workspace_purpose: "sandbox",
        migration_source_company: company_a, migration_rehearsal_status: "ready", test_workspace_expires_at: 1.day.from_now)
      schedule!(practice)
      CompanyModuleSwitch.insert_all!([ { company_id: practice.id, key: ModuleSwitch::FIRM_OPS_KEY, turned_on_at: Time.current,
        turned_on_by_id: admin.id } ])

      body = board
      expect(rows_for(body, practice)).to be_empty
      expect(body.fetch("data").map { |row| row.fetch("company_id") }.uniq).to eq([ company_a.id ])

      # The tab hint agrees with the board: no practice copy is flagged.
      get "/api/v1/companies"
      flagged = response.parsed_body.fetch("companies").select { |company| company["firm_ops_enabled"] }.map { |company| company["id"] }
      expect(flagged).to eq([ company_a.id ])
    end

    it "badges demo companies and keeps them out of live counters" do
      scheduled_board_company!(company_a)
      demo = create(:company, organization: org, name: "Sample Demo Diner", payroll_environment: "live", demo: true,
        test_workspace_manifest: { "version" => 1, "purpose" => "demo", "demo_fixture_key" => "sample-demo-diner" })
      ModuleSwitch.turn_on_for_demo!(demo, ModuleSwitch::FIRM_OPS_KEY, actor: User.find(admin.id), expected_id: nil)
      schedule!(demo)
      create(:pay_period, :calculated, company: demo, start_date: Date.new(2026, 11, 15), end_date: Date.new(2026, 11, 28), pay_date: Date.new(2026, 12, 4))
      # The demo also carries an R4 switch row; R4/R3 are live-payroll only, so it stays inactive.
      CompanyModuleSwitch.insert_all!([ { company_id: demo.id, key: RemittanceTaxDepositDates::SWITCH_KEY, turned_on_at: Time.current,
        turned_on_by_id: admin.id } ])

      body = board
      demo_rows = rows_for(body, demo)
      expect(demo_rows).not_to be_empty
      expect(demo_rows).to all(include("is_demo" => true, "tax_deposits" => { "active" => false }))
      expect(rows_for(body, company_a)).to all(include("is_demo" => false))
      expect(body.dig("summary", "total_active_runs")).to eq(1)
      expect(body.dig("summary", "overdue_count")).to eq(0)
      expect(body.dig("meta", "demo_run_count")).to eq(demo_rows.size)
      expect(body.dig("meta", "live_company_count")).to eq(1)
    end
  end

  describe "stages, next owner and links" do
    let(:portal_co) { create(:company, organization: org, name: "Portal Files Cafe", client_payroll_approval_required: true) }
    let(:manual_co) { create(:company, organization: org, name: "Manual Hours Shop") }

    before do
      portal_files!(portal_co)
      firm_ops_on!(portal_co)
      firm_ops_on!(manual_co)
    end

    # Short future periods (no schedule, so no derived cycles).
    def period_dates(day)
      { start_date: Date.new(2026, 12, day), end_date: Date.new(2026, 12, day + 1), pay_date: Date.new(2026, 12, 28) }
    end

    def stage_of(body, key)
      row = body.fetch("data").find { |candidate| candidate.fetch("key") == key }
      expect(row).to be_present, "missing #{key}"
      row.values_at("stage", "next_owner")
    end

    it "shows current file status only for open portal paydays" do
      waiting = create(:pay_period, company: portal_co, **period_dates(1))
      sent = PayrollSubmissionPeriod.create!(source: "schedule", company: portal_co, status: "submitted", **period_dates(2))
      sent.submissions.create!(company: portal_co, revision: 1, submitted_at: Time.current,
        content_fingerprint: "synthetic-content", request_fingerprint: "synthetic-request")
      create(:pay_period, company: manual_co, **period_dates(3))

      result = board
      rows = rows_for(result, portal_co)
      expect(rows.find { |row| row["pay_period_id"] == waiting.id }).to include("client_files_status" => "not_sent")
      expect(rows.find { |row| row["submission_period_id"] == sent.id }).to include("client_files_status" => "waiting")
      expect(rows_for(result, manual_co).sole).not_to have_key("client_files_status")
    end

    it "waits for files applied only to a voided payroll with or without a correction run" do
      dates = period_dates(1)
      original = create(:pay_period, :committed, company: portal_co, **dates)
      files = PayrollSubmissionPeriod.create!(company: portal_co, pay_period: original, source: "pay_period", status: "submitted", **dates)
      revision = files.submissions.create!(company: portal_co, revision: 1, submitted_at: Time.current,
        content_fingerprint: "synthetic-content", request_fingerprint: "synthetic-request")
      import = PayrollImportRecord.create!(pay_period: original, status: "applied")
      PayrollSubmissionImport.create!(payroll_submission: revision, current_submission: revision, payroll_import: import,
        source_route: "portal", selected_by: admin, applied_at: Time.current)
      original.update_columns(correction_status: "voided", voided_at: Time.current, void_reason: "Synthetic void")

      expect(rows_for(board, portal_co).sole).to include("source" => "submission_period",
        "pay_period_id" => nil, "submission_period_id" => files.id, "client_files_status" => "waiting")

      correction = create(:pay_period, company: portal_co, correction_status: "correction", run_purpose: "correction",
        run_purpose_source: "system_correction", source_pay_period: original, **dates)
      original.update_columns(superseded_by_id: correction.id)
      expect(rows_for(board, portal_co).sole).to include("source" => "pay_period",
        "pay_period_id" => correction.id, "submission_period_id" => files.id, "client_files_status" => "waiting")
    end

    it "derives each pre-commit stage from authoritative Payroll records" do
      client = create(:user, company: portal_co, organization: org, role: "client", platform_owner: false)
      waiting = create(:pay_period, company: portal_co, **period_dates(1))
      waiting_files = PayrollSubmissionPeriod.create!(source: "schedule", company: portal_co, pay_period: waiting, **period_dates(1))
      sent = PayrollSubmissionPeriod.create!(source: "schedule", company: portal_co, status: "submitted", status_changed_at: 1.hour.ago, **period_dates(2))
      revise = PayrollSubmissionPeriod.create!(source: "schedule", company: portal_co, status: "changes_requested", **period_dates(3))
      calculated = create(:pay_period, :calculated, company: portal_co, **period_dates(4))
      unsent = create(:pay_period, :approved, company: portal_co, **period_dates(5))
      pending = create(:pay_period, :approved, company: portal_co, **period_dates(6))
      package!(pending)
      approved = create(:pay_period, :approved, company: portal_co, **period_dates(7))
      package!(approved, status: "approved", approver: client)
      bounced = create(:pay_period, :approved, company: portal_co, **period_dates(8))
      package!(bounced, changes_requested: true, approver: client)
      # Shared, then the payroll changed: the client's approval would be
      # refused, so staff act first, as the reminder and Client overview say.
      changed = create(:pay_period, :approved, company: portal_co, **period_dates(12))
      package!(changed).update_column(:calculation_checksum, "0" * 64)
      manual_draft = create(:pay_period, company: manual_co, **period_dates(9))
      manual_ready = create(:pay_period, :approved, company: manual_co, **period_dates(10))
      manual_waiting = PayrollSubmissionPeriod.create!(source: "schedule", company: manual_co, **period_dates(11))

      body = board
      expect(stage_of(body, "pay_period:#{waiting.id}")).to eq(%w[awaiting_files client])
      expect(stage_of(body, "submission_period:#{sent.id}")).to eq(%w[draft cornerstone])
      expect(stage_of(body, "submission_period:#{revise.id}")).to eq(%w[changes_requested cornerstone])
      expect(stage_of(body, "pay_period:#{calculated.id}")).to eq(%w[draft cornerstone])
      expect(stage_of(body, "pay_period:#{unsent.id}")).to eq(%w[awaiting_approval cornerstone])
      expect(stage_of(body, "pay_period:#{pending.id}")).to eq(%w[awaiting_approval approver])
      expect(stage_of(body, "pay_period:#{approved.id}")).to eq(%w[ready_to_commit cornerstone])
      expect(stage_of(body, "pay_period:#{bounced.id}")).to eq(%w[changes_requested cornerstone])
      expect(stage_of(body, "pay_period:#{changed.id}")).to eq(%w[awaiting_approval cornerstone])
      expect(body.fetch("data").find { |row| row["key"] == "pay_period:#{changed.id}" }.fetch("blockers").pluck("kind"))
        .not_to include("pending_client_review")
      expect(stage_of(body, "pay_period:#{manual_draft.id}")).to eq(%w[draft cornerstone])
      expect(stage_of(body, "pay_period:#{manual_ready.id}")).to eq(%w[ready_to_commit cornerstone])
      # Portal payroll files off: Cornerstone gathers the hours.
      expect(stage_of(body, "submission_period:#{manual_waiting.id}")).to eq(%w[awaiting_files cornerstone])

      waiting_row = body.fetch("data").find { |row| row["key"] == "pay_period:#{waiting.id}" }
      expect(waiting_row).to include("submission_period_id" => waiting_files.id, "portal_files_enabled" => true)
      expect(waiting_row.fetch("links")).to eq(
        "primary" => "/companies/#{portal_co.id}/pay-runs/#{waiting.id}/work",
        "pay_period" => "/companies/#{portal_co.id}/pay-runs/#{waiting.id}/work",
        "submission_period" => "/companies/#{portal_co.id}/payroll-submissions/#{waiting_files.id}"
      )
      pending_row = body.fetch("data").find { |row| row["key"] == "pay_period:#{pending.id}" }
      expect(pending_row.fetch("blockers").map { |blocker| blocker["kind"] }).to include("pending_client_review")

      summary = body.fetch("summary")
      # The changed run counts as awaiting approval, not as waiting on the client.
      expect(summary).to include("total_active_runs" => 12, "awaiting_files_count" => 2, "changes_requested_count" => 2,
        "draft_count" => 3, "awaiting_approval_count" => 3, "ready_to_commit_count" => 2, "waiting_on_client_count" => 2,
        "overdue_count" => 0, "unassigned_count" => 12)
    end

    it "follows correction runs that replace voided regular runs and ignores off-cycle runs" do
      schedule!(manual_co)
      create(:pay_period, :committed, company: manual_co, start_date: Date.new(2026, 11, 1), end_date: Date.new(2026, 11, 14), pay_date: Date.new(2026, 11, 20))
      # Nov 15-28: voided, then replaced by a committed correction run.
      voided_done = create(:pay_period, :voided, company: manual_co, start_date: Date.new(2026, 11, 15), end_date: Date.new(2026, 11, 28), pay_date: Date.new(2026, 12, 4))
      replaced = create(:pay_period, :committed, company: manual_co, start_date: voided_done.start_date, end_date: voided_done.end_date,
        pay_date: voided_done.pay_date, correction_status: "correction", run_purpose: "correction", run_purpose_source: "system_correction",
        source_pay_period: voided_done)
      voided_done.update_columns(superseded_by_id: replaced.id)
      # Nov 29-Dec 12: voided, replacement correction run still in draft.
      voided_open = create(:pay_period, :voided, company: manual_co, start_date: Date.new(2026, 11, 29), end_date: Date.new(2026, 12, 12), pay_date: Date.new(2026, 12, 18))
      draft_redo = create(:pay_period, company: manual_co, start_date: voided_open.start_date, end_date: voided_open.end_date, pay_date: voided_open.pay_date,
        correction_status: "correction", run_purpose: "correction", run_purpose_source: "system_correction", source_pay_period: voided_open)
      voided_open.update_columns(superseded_by_id: draft_redo.id)
      # An off-cycle bonus run in the same window never shows, nor does the
      # correction run that replaces a voided bonus run.
      bonus_dates = { start_date: Date.new(2026, 12, 1), end_date: Date.new(2026, 12, 5), pay_date: Date.new(2026, 12, 10) }
      create(:pay_period, company: manual_co, run_purpose: "bonus", **bonus_dates)
      voided_bonus = create(:pay_period, :voided, company: manual_co, run_purpose: "bonus", **bonus_dates)
      create(:pay_period, company: manual_co, correction_status: "correction", run_purpose: "correction",
        run_purpose_source: "system_correction", source_pay_period: voided_bonus, **bonus_dates)

      rows = rows_for(board, manual_co)
      expect(rows.map { |row| row["key"] }).to eq([ "pay_period:#{draft_redo.id}" ])
      expect(rows.sole).to include("correction_run" => true, "stage" => "draft", "next_owner" => "cornerstone", "overdue" => false,
        "start_date" => "2026-11-29", "end_date" => "2026-12-12", "pay_date" => "2026-12-18")
      expect(rows.sole.dig("links", "primary")).to eq("/companies/#{manual_co.id}/pay-runs/#{draft_redo.id}/work")

      # Once the replacement commits, its dates stay covered: no phantom schedule row.
      draft_redo.update_columns(status: "committed", committed_at: Time.current)
      body = board
      expect(rows_for(body, manual_co)).to be_empty
      expect(body.dig("summary", "overdue_count")).to eq(0)
    end

    it "lists an unanchored weekly cycle before its pay run or submission period exists" do
      firm_ops_on!(company_a)
      create(:company_pay_schedule, company: company_a, confirmed_by: admin, frequency: "weekly", period_rule: "weekly",
        period_start_weekday: 0, period_anchor_date: nil, effective_on: Date.new(2026, 12, 6))

      expect(rows_for(board, company_a).sole).to include(
        "source" => "schedule", "start_date" => "2026-12-06", "end_date" => "2026-12-12", "pay_date" => "2026-12-17",
        "stage" => "awaiting_files", "pay_period_id" => nil
      )
    end

    it "skips committed and voided runs and lists a scheduled cycle with no records yet" do
      scheduled_board_company!(company_a)
      voided = create(:pay_period, :voided, company: company_a, **period_dates(20))
      PayrollSubmissionPeriod.create!(source: "schedule", company: company_a, pay_period: voided, status: "paid", **period_dates(20))

      rows = rows_for(board, company_a)
      expect(rows.size).to eq(1)
      expect(rows.sole).to include("source" => "schedule", "start_date" => "2026-11-29", "end_date" => "2026-12-12",
        "pay_date" => "2026-12-18", "files_due_on" => "2026-12-14", "approval_due_on" => "2026-12-16",
        "stage" => "awaiting_files", "next_owner" => "cornerstone", "files_open" => false, "pay_period_id" => nil,
        "key" => "cycle:#{company_a.id}:2026-11-29_2026-12-12")
      expect(rows.sole.dig("links", "primary")).to eq("/companies/#{company_a.id}/payroll-submissions/2026-11-29_2026-12-12")
    end
  end

  describe "a shared run whose clock time changed after staff approved" do
    include PayrollSourceFreshnessFixture

    def stage(key)
      board.fetch("data").find { |row| row.fetch("key") == key }&.values_at("stage", "next_owner")
    end

    it "is staff's turn, read from the real time, not the client's" do
      ensure_verified_test_tax_years(2026)
      company = native_company!(organization: org, name: "Clock Change Cafe", client_payroll_approval_required: true)
      scheduled_board_company!(company)
      actor = create(:user, company: company, organization: org, role: "admin")
      activation = native_activation!(company, actor)
      employee = native_employee!(company)
      subject_row = clock_subject!(company, employee)
      native_shift!(company: company, subject: subject_row, activation: activation, work_date: Date.new(2026, 12, 1))
      period = TenantScope.with_company(company.id) do
        create(:pay_period, company: company, start_date: Date.new(2026, 11, 29), end_date: Date.new(2026, 12, 12),
          pay_date: Date.new(2026, 12, 18), status: "draft").tap do |run|
          run.payroll_items.create!(company: company, employee: employee, employment_type: employee.employment_type,
            pay_rate: employee.pay_rate, hours_worked: 8, payment_delivery_method: "paper_check").calculate!
          run.update!(status: "calculated", calculated_at: Time.current, calculated_by_id: actor.id)
          lifecycle(run, actor).approve!
        end
      end
      expect(stage("pay_period:#{period.id}")).to eq(%w[awaiting_approval approver])

      native_shift!(company: company, subject: subject_row, activation: activation, work_date: Date.new(2026, 12, 2))
      expect(stage("pay_period:#{period.id}")).to eq(%w[awaiting_approval cornerstone])
    end
  end

  describe "Account contact" do
    let(:lead) { create(:user, company: company_a, organization: org, role: "accountant", platform_owner: false, name: "Lead Staffer") }
    let(:backup) { create(:user, company: company_a, organization: org, role: "manager", platform_owner: false, name: "Backup Staffer") }

    before do
      scheduled_board_company!(company_a)
      create(:company_assignment, user: lead, company: company_a)
      create(:company_assignment, user: backup, company: company_a)
      PortalNotificationRecipient.create!(company: company_a, user: lead, team_role: "lead")
      PortalNotificationRecipient.create!(company: company_a, user: backup, team_role: "backup")
    end

    def contact
      rows_for(board, company_a).sole.fetch("staff_contact")
    end

    it "uses the active lead, then the backup, then nobody" do
      expect(contact).to eq("user_id" => lead.id, "name" => "Lead Staffer", "team_role" => "lead")

      lead.update_columns(active: false)
      expect(contact).to include("user_id" => backup.id, "team_role" => "backup")

      lead.update_columns(active: true)
      CompanyAssignment.find_by!(user: lead, company: company_a).update_columns(expires_at: 1.minute.ago)
      expect(contact).to include("user_id" => backup.id, "team_role" => "backup")

      backup.update_columns(organization_id: foreign_org.id)
      expect(contact).to be_nil
      expect(board.dig("summary", "unassigned_count")).to eq(1)
    end

    it "keeps an organization admin lead without a company assignment" do
      owner = create(:user, company: company_b, organization: org, role: "org_admin", platform_owner: false, name: "Firm Owner")
      PortalNotificationRecipient.find_by!(company: company_a, team_role: "lead").update!(user: owner)
      expect(contact).to include("user_id" => owner.id, "team_role" => "lead")
    end
  end

  describe "firm schedule dates" do
    it "clamps computed dates to the period and honors per-period overrides" do
      firm_ops_on!(company_a)
      schedule!(company_a, files: 10, approval: 2)
      commit_history!(company_a)

      row = rows_for(board, company_a).sole
      # Dec 18 minus 10 days is Dec 8, before the Dec 12 period end, so it clamps.
      expect(row).to include("files_due_on" => "2026-12-12", "approval_due_on" => "2026-12-16", "pay_date" => "2026-12-18",
        "files_due_overridden" => false, "warnings" => [])

      PayrollSubmissionPeriod.create!(source: "schedule", company: company_a, start_date: Date.new(2026, 11, 29), end_date: Date.new(2026, 12, 12),
        pay_date: Date.new(2026, 12, 18), files_due_on: Date.new(2026, 12, 15), approval_due_on: Date.new(2026, 12, 17))
      row = rows_for(board, company_a).sole
      expect(row).to include("source" => "submission_period", "files_due_on" => "2026-12-15", "approval_due_on" => "2026-12-17",
        "files_due_overridden" => true, "approval_due_overridden" => true)
    end

    it "warns instead of failing for pay dates in years without loaded Guam holidays" do
      firm_ops_on!(company_a)
      period = create(:pay_period, company: company_a, start_date: Date.new(2028, 1, 1), end_date: Date.new(2028, 1, 14), pay_date: Date.new(2028, 1, 20))
      row = rows_for(board, company_a).find { |candidate| candidate["pay_period_id"] == period.id }
      expect(row.fetch("warnings").join).to include("2028")
    end
  end

  describe "blockers" do
    before do
      portal_files!(company_a)
      firm_ops_on!(company_a)
      schedule!(company_a)
      create(:pay_period, :committed, company: company_a, start_date: Date.new(2026, 11, 1), end_date: Date.new(2026, 11, 14), pay_date: Date.new(2026, 11, 20))
    end

    it "flags overdue files, a passed pay date, stale intake and unverified employee updates" do
      late = create(:pay_period, company: company_a, start_date: Date.new(2026, 11, 15), end_date: Date.new(2026, 11, 28), pay_date: Date.new(2026, 12, 4))
      PayrollSubmissionPeriod.create!(source: "schedule", company: company_a, pay_period: late, start_date: late.start_date, end_date: late.end_date, pay_date: late.pay_date)
      stale = PayrollSubmissionPeriod.create!(source: "schedule", company: company_a, start_date: Date.new(2026, 11, 29), end_date: Date.new(2026, 12, 12),
        pay_date: Date.new(2026, 12, 18), status: "submitted", status_changed_at: 3.days.ago)
      employee = create(:employee, company: company_a)
      EmployeeVerificationItem.create!(company: company_a, employee: employee, event_kind: "new_hire", status: "pending_verification", source_actor: admin)

      body = board
      late_row = body.fetch("data").find { |row| row["pay_period_id"] == late.id }
      kinds = late_row.fetch("blockers").map { |blocker| blocker["kind"] }
      expect(kinds).to include("pay_date_passed", "files_overdue", "unverified_lifecycle_changes")
      expect(kinds).not_to include("tax_deposit_overdue")
      expect(late_row.fetch("blockers").find { |blocker| blocker["kind"] == "files_overdue" })
        .to include("severity" => "danger", "overdue" => true, "due_on" => "2026-11-30")
      expect(late_row.fetch("blockers").find { |blocker| blocker["kind"] == "unverified_lifecycle_changes" })
        .to include("count" => 1, "link" => "/companies/#{company_a.id}/verifications")
      expect(late_row).to include("overdue" => true, "stage" => "awaiting_files", "next_owner" => "client")
      expect(late_row.fetch("tax_deposits")).to eq("active" => false)

      stale_row = body.fetch("data").find { |row| row["submission_period_id"] == stale.id }
      expect(stale_row.fetch("blockers").map { |blocker| blocker["kind"] }).to include("stale_intake")
      expect(stale_row).to include("overdue" => false, "stage" => "draft")
      # Overdue rows sort first.
      expect(body.fetch("data").first.fetch("pay_period_id")).to eq(late.id)
      expect(body.dig("summary", "overdue_count")).to eq(1)
      expect(body.dig("summary", "blocked_count")).to eq(2)
    end

    it "reads a passed files date as late on a draft run with no files in, until payroll is calculated" do
      no_portal = company_b
      firm_ops_on!(no_portal)
      schedule!(no_portal)
      create(:pay_period, :committed, company: no_portal, start_date: Date.new(2026, 11, 1), end_date: Date.new(2026, 11, 14), pay_date: Date.new(2026, 11, 20))
      late = create(:pay_period, company: no_portal, start_date: Date.new(2026, 11, 15), end_date: Date.new(2026, 11, 28), pay_date: Date.new(2026, 12, 8))

      row = board.fetch("data").find { |candidate| candidate["pay_period_id"] == late.id }
      expect(row).to include("stage" => "draft", "overdue" => true)
      expect(row.fetch("blockers").find { |blocker| blocker["kind"] == "files_overdue" })
        .to include("label" => "Files due date passed and payroll isn't calculated yet", "due_on" => "2026-12-04", "overdue" => true)

      late.update_columns(status: "calculated")
      row = board.fetch("data").find { |candidate| candidate["pay_period_id"] == late.id }
      expect(row.fetch("blockers").map { |blocker| blocker["kind"] }).not_to include("files_overdue")
    end

    it "counts this payday's missing files apart from later paydays still open" do
      PayrollSubmissionPeriod.create!(source: "schedule", company: company_a, start_date: Date.new(2026, 11, 15), end_date: Date.new(2026, 11, 28),
        pay_date: Date.new(2026, 12, 4))
      body = board
      rows = rows_for(body, company_a).select { |row| row["stage"] == "awaiting_files" }
      expect(rows.map { |row| row["files_open"] }).to include(true, false)
      expect(body.fetch("summary")).to include(
        "awaiting_files_count" => rows.size,
        "awaiting_files_now_count" => rows.count { |row| row["files_open"] },
        "awaiting_files_later_count" => rows.count { |row| !row["files_open"] }
      )
    end

    it "links statutory tax deposit status only while R4/R3 is active" do
      create(:pay_period, :committed, company: company_a, start_date: Date.new(2026, 11, 15), end_date: Date.new(2026, 11, 28), pay_date: Date.new(2026, 12, 4))
      posted = create(:pay_period, :committed, company: company_a, start_date: Date.new(2026, 10, 18), end_date: Date.new(2026, 10, 31), pay_date: Date.new(2026, 11, 6))
      create(:payroll_item, company: company_a, pay_period: posted, employee: create(:employee, company: company_a),
        gross_pay: 1_000, net_pay: 850, withholding_tax: 100)
      PayrollLiabilityPostingService.post!(pay_period: posted, actor: admin)
      authorities = PayrollLiabilityEntry.where(company: company_a, authority: RemittanceTaxDepositDates::AUTHORITIES).distinct.pluck(:authority)
      expect(authorities).not_to be_empty
      authorities.each do |authority|
        PayrollLiabilityObligationDueDate.create!(company: company_a, pay_period: posted, authority: authority,
          due_date: Date.new(2026, 11, 13), updated_by: admin)
      end

      inactive = rows_for(board, company_a).sole
      expect(inactive.fetch("tax_deposits")).to eq("active" => false)
      expect(inactive.fetch("blockers").map { |blocker| blocker["kind"] }).not_to include("tax_deposit_overdue")

      CompanyModuleSwitch.create!(company: company_a, key: RemittanceEstimateReadiness::KEY, turned_on_at: Time.current, turned_on_by: admin,
        checks: [ { "key" => "earlier_terms", "recipients" => {} } ])
      CompanyModuleSwitch.create!(company: company_a, key: RemittanceTaxDepositDates::SWITCH_KEY, turned_on_at: Time.current, turned_on_by: admin)

      active = rows_for(board, company_a).sole
      parent = CompanyModuleSwitch.find_by!(company: company_a, key: RemittanceEstimateReadiness::KEY)
      expect(active.fetch("tax_deposits")).to include("active" => true, "status" => "overdue", "overdue_count" => authorities.size, "undated_count" => 0)
      expect(active.fetch("blockers").find { |blocker| blocker["kind"] == "tax_deposit_overdue" })
        .to include("severity" => "danger", "count" => authorities.size)
      # Firm dates stay separate from statutory deposit dates.
      expect(active).to include("files_due_on" => "2026-12-14", "approval_due_on" => "2026-12-16", "pay_date" => "2026-12-18")

      # R4 still open but its parent estimates switch off: inactive, like the remittance queue.
      parent.update_columns(turned_off_at: Time.current, turned_off_by_id: admin.id, off_reason: "Pause estimates")
      expect(rows_for(board, company_a).sole.fetch("tax_deposits")).to eq("active" => false)
    end

    it "surfaces open overdue agency notices when Phase 1 is on and degrades cleanly when Phase 1 is off or notices are not overdue" do
      create(:pay_period, :committed, company: company_a, start_date: Date.new(2026, 11, 15), end_date: Date.new(2026, 11, 28), pay_date: Date.new(2026, 12, 4))
      notices_on!(company_a)

      # Non-overdue and non-response-pending notices never produce blockers.
      agency_notice!(company_a, status: "response_sent", response_due_on: Date.new(2026, 12, 1), notice_code: "CP-SENT")
      agency_notice!(company_a, status: "resolved", response_due_on: Date.new(2026, 12, 1), notice_code: "CP-RES")
      agency_notice!(company_a, status: "closed_no_action", response_due_on: Date.new(2026, 12, 1), notice_code: "CP-CLOSED")
      agency_notice!(company_a, status: "open", response_due_on: Date.new(2026, 12, 7), notice_code: "CP-TODAY")
      agency_notice!(company_a, status: "open", response_due_on: Date.new(2026, 12, 15), notice_code: "CP-FUTURE")
      agency_notice!(company_a, status: "open", response_due_on: nil, notice_code: "CP-NODUE")

      clean_body = board
      clean_row = rows_for(clean_body, company_a).sole
      expect(clean_row.fetch("blockers").map { |blocker| blocker["kind"] }).not_to include("overdue_agency_notices")
      expect(clean_body.dig("summary", "blocked_count")).to eq(0)

      # One open overdue notice -> singular label, danger severity, direct deep link, counted in blocked_count.
      agency_notice!(company_a, status: "open", response_due_on: Date.new(2026, 12, 6), notice_code: "CP-OPEN")
      one_body = board
      one_row = rows_for(one_body, company_a).sole
      expect(one_row.fetch("blockers")).to include(
        "kind" => "overdue_agency_notices",
        "label" => "1 overdue agency notice",
        "severity" => "danger",
        "overdue" => false,
        "count" => 1,
        "link" => "/app/agency-notices?status=overdue&company_id=#{company_a.id}"
      )
      expect(one_body.dig("summary", "blocked_count")).to eq(1)
      expect(one_body.dig("summary", "overdue_count")).to eq(0)

      # Second in_progress overdue notice -> plural label and count 2.
      agency_notice!(company_a, status: "in_progress", response_due_on: Date.new(2026, 12, 2), notice_code: "CP-PROG")
      two_body = board
      two_row = rows_for(two_body, company_a).sole
      expect(two_row.fetch("blockers")).to include(
        "kind" => "overdue_agency_notices",
        "label" => "2 overdue agency notices",
        "severity" => "danger",
        "overdue" => false,
        "count" => 2,
        "link" => "/app/agency-notices?status=overdue&company_id=#{company_a.id}"
      )

      # Turning Phase 1 off degrades cleanly: existing overdue rows produce zero notice blockers.
      CompanyModuleSwitch.find_by!(company: company_a, key: ModuleSwitch::FILING_CORRECTIONS_AND_NOTICES_KEY)
        .update_columns(turned_off_at: Time.current, turned_off_by_id: admin.id, off_reason: "Pause notices")
      off_body = board
      expect(rows_for(off_body, company_a).sole.fetch("blockers").map { |blocker| blocker["kind"] }).not_to include("overdue_agency_notices")
      expect(off_body.dig("summary", "blocked_count")).to eq(0)
    end

    it "shows overdue agency notice blockers on demo company rows while keeping live firm counters unchanged" do
      create(:pay_period, :committed, company: company_a, start_date: Date.new(2026, 11, 15), end_date: Date.new(2026, 11, 28), pay_date: Date.new(2026, 12, 4))
      demo = create(:company, organization: org, name: "Sample Demo Notice Co", payroll_environment: "live", demo: true,
        test_workspace_manifest: { "version" => 1, "purpose" => "demo", "demo_fixture_key" => "sample-demo-notice-co" })
      ModuleSwitch.turn_on_for_demo!(demo, ModuleSwitch::FIRM_OPS_KEY, actor: User.find(admin.id), expected_id: nil)
      ModuleSwitch.turn_on_for_demo!(demo, ModuleSwitch::FILING_CORRECTIONS_AND_NOTICES_KEY, actor: User.find(admin.id), expected_id: nil)
      schedule!(demo)
      commit_history!(demo)
      agency_notice!(demo, status: "open", response_due_on: Date.new(2026, 12, 3), notice_code: "CP-DEMO")

      body = board
      demo_row = rows_for(body, demo).sole
      expect(demo_row).to include("is_demo" => true)
      expect(demo_row.fetch("blockers")).to include(
        "kind" => "overdue_agency_notices",
        "label" => "1 overdue agency notice",
        "severity" => "danger",
        "overdue" => false,
        "count" => 1,
        "link" => "/app/agency-notices?status=overdue&company_id=#{demo.id}"
      )
      expect(body.dig("summary", "total_active_runs")).to eq(1)
      expect(body.dig("summary", "blocked_count")).to eq(0)
    end
  end

  describe "query budget" do
    def board_queries
      count = 0
      counter = lambda do |*, payload|
        count += 1 unless payload[:cached] || %w[SCHEMA TRANSACTION].include?(payload[:name]) || payload[:sql].match?(/\A\s*(SAVEPOINT|RELEASE|ROLLBACK|BEGIN|COMMIT|SET)/i)
      end
      ActiveSupport::Notifications.subscribed(counter, "sql.active_record") { board }
      count
    end

    def busy_company!(name)
      company = create(:company, organization: org, name: name, client_payroll_approval_required: true)
      portal_files!(company)
      scheduled_board_company!(company)
      notices_on!(company)
      staff = create(:user, company: company, organization: org, role: "accountant", platform_owner: false)
      create(:company_assignment, user: staff, company: company)
      PortalNotificationRecipient.create!(company: company, user: staff, team_role: "lead")
      approved = create(:pay_period, :approved, company: company, start_date: Date.new(2026, 12, 20), end_date: Date.new(2026, 12, 21), pay_date: Date.new(2026, 12, 28))
      2.times { create(:payroll_item, company: company, pay_period: approved, employee: create(:employee, company: company)) }
      package!(approved)
      PayrollSubmissionPeriod.create!(source: "schedule", company: company, status: "submitted", status_changed_at: 3.days.ago,
        start_date: Date.new(2026, 12, 22), end_date: Date.new(2026, 12, 23), pay_date: Date.new(2026, 12, 29))
      EmployeeVerificationItem.create!(company: company, employee: create(:employee, company: company), event_kind: "new_hire",
        status: "pending_verification", source_actor: admin)
      agency_notice!(company, status: "open", response_due_on: Date.new(2026, 12, 2), notice_code: "CP-QUERY")
      company
    end

    # Checking that a waiting run's client approval would still be accepted
    # reads that run's payroll, as approving it does (ClientDecisionStage
    # .staff_step). It runs for real, once per waiting run, with real pay
    # lines; everything outside it stays flat.
    it "checks each waiting run for real, and uses the same number of other queries for one company as for several" do
      checks = 0
      inside = false
      allow(PayrollReview::ClientDecisionStage).to receive(:staff_step).and_wrap_original do |original, *args, **kwargs|
        checks += 1
        inside = true
        original.call(*args, **kwargs)
      ensure
        inside = false
      end
      other_queries = lambda do
        count = 0
        counter = lambda do |*, payload|
          next if inside || payload[:cached] || %w[SCHEMA TRANSACTION].include?(payload[:name])

          count += 1 unless payload[:sql].match?(/\A\s*(SAVEPOINT|RELEASE|ROLLBACK|BEGIN|COMMIT|SET)/i)
        end
        ActiveSupport::Notifications.subscribed(counter, "sql.active_record") { board }
        count
      end

      busy_company!("Query One Foods")
      board # warm schema and type caches
      one = other_queries.call
      busy_company!("Query Two Foods")
      busy_company!("Query Three Foods")
      three = other_queries.call
      checks = 0
      payload = board
      expect(payload.dig("summary", "total_active_runs")).to eq(9)
      expect(payload.fetch("data")).to all(satisfy { |row| row.fetch("blockers").any? { |b| b["kind"] == "overdue_agency_notices" } })
      expect(checks).to eq(3)
      expect(payload.fetch("data").count { |row| row.values_at("stage", "next_owner") == %w[awaiting_approval approver] }).to eq(3)
      expect(three).to eq(one)
    end

    it "answers 503 when the firm-wide pass runs past its time budget" do
      scheduled_board_company!(company_a)
      stub_const("FirmPayrollRunBoardQuery::TIME_BUDGET_SECONDS", -1)
      get path
      expect(response).to have_http_status(:service_unavailable)
      expect(response.parsed_body.fetch("error")).to match(/took too long/)
    end
  end
end
