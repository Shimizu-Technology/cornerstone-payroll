# frozen_string_literal: true

require "rails_helper"

RSpec.describe "B-04 client dashboard summary", type: :request do
  include ActiveSupport::Testing::TimeHelpers

  let(:organization) { create(:organization) }
  let(:company) { create(:company, organization: organization, payroll_intake_source_types: [ "mosa_revel" ]) }
  let(:other_company) { create(:company, organization: organization, payroll_intake_source_types: [ "mosa_revel" ]) }
  let(:staff) { create(:user, company: company, organization: organization, role: "admin") }
  let(:manager) { create(:user, company: company, organization: organization, role: "client", created_at: 1.year.ago) }
  let(:viewer) { create(:user, company: company, organization: organization, role: "client", client_access_level: "viewer", created_at: 1.year.ago) }
  let(:employee) { create(:employee, company: company) }
  let(:path) { "/api/v1/client/dashboard_summary" }

  # Biweekly from Sunday Nov 1, 2026; payday six days after the period ends.
  # Nov 29 - Dec 12 pays Dec 18: Files due Mon Dec 14, Approve by Wed Dec 16.
  let!(:schedule) do
    company.company_pay_schedules.create!(frequency: "biweekly", period_rule: "biweekly", period_start_weekday: 0,
      period_anchor_date: Date.new(2026, 11, 1), pay_date_rule: "days_after_period_end", pay_date_offset_days: 6,
      timezone: "Pacific/Guam", effective_on: Date.new(2026, 11, 1))
  end

  before do
    allow(ClientPortalThreadChannel).to receive(:broadcast_thread)
    create(:company_assignment, user: manager, company: company)
    create(:company_assignment, user: viewer, company: company)
    travel_to Time.find_zone!("Pacific/Guam").local(2026, 12, 7, 9)
    as(manager)
  end

  after { travel_back }

  def as(user, target = company)
    stub_portal_user(Api::V1::Client::DashboardSummariesController, user, target)
  end

  def turn_on_firm_ops!(target = company)
    CompanyModuleSwitch.create!(company: target, key: ModuleSwitch::FIRM_OPS_KEY, turned_on_at: Time.current, turned_on_by: staff)
  end

  def summary(params = {})
    get path, params: params
    expect(response).to have_http_status(:ok), response.body
    response.parsed_body.fetch("data")
  end

  def next_action(params = {})
    summary(params).fetch("next_action")
  end

  def on_guam_date(year, month, day)
    travel_to Time.find_zone!("Pacific/Guam").local(year, month, day, 9)
  end

  # An approved run for Nov 29 - Dec 12 with a published, pending preview.
  def publish_review!(pay_date: Date.new(2026, 12, 18), **attributes)
    ensure_verified_test_tax_years(2026)
    company.update!(client_payroll_approval_required: true)
    run = create(:pay_period, company: company, status: "calculated", calculated_at: Time.current,
      start_date: Date.new(2026, 11, 29), end_date: Date.new(2026, 12, 12), pay_date: pay_date, **attributes)
    create(:payroll_item, pay_period: run, company: company, employee: employee, gross_pay: 900, net_pay: 730)
    package = PayrollReview::RevisionService.new(pay_period: run, actor: nil).issue!
    run.update!(status: "approved")
    PayrollReview::RevisionService.new(pay_period: run).publish!
    [ run, package ]
  end

  def send_files!(ref = "2026-11-29_2026-12-12")
    stub_portal_user(Api::V1::Client::PayrollSubmissionPeriodsController, manager, company)
    post "/api/v1/client/payroll_submission_periods/#{ref}/submissions",
      params: { revel_payroll: synthetic_pdf, no_changes: true, workbook_choice: "none" }
    expect(response).to have_http_status(:created), response.body
  end

  describe "switch boundary" do
    it "answers only enabled: false while payroll.firm_ops is off, even with work waiting" do
      create(:employee_change_request, company: company, employee: employee, requested_by: manager)

      # The schedule isn't confirmed, so there's no next payday to show.
      expect(summary).to eq("enabled" => false, "next_payday" => nil, "open_file_requests" => [])
      expect(summary(fields: "counts")).to eq("enabled" => false)
    end

    it "answers enabled: false on a practice copy" do
      turn_on_firm_ops!
      allow_any_instance_of(Company).to receive(:practice_copy?).and_return(true)

      expect(summary).to eq("enabled" => false, "next_payday" => nil, "open_file_requests" => [])
    end

    it "agrees with the client's next payroll on payday, once that day's run is paid" do
      schedule.update!(source: "operator_confirmed", confirmation_status: "confirmed", confirmed_by: staff,
        confirmed_at: Time.current, notes: "Confirmed biweekly calendar")
      create(:pay_period, company: company, company_pay_schedule: schedule, status: "committed", committed_at: Time.current,
        start_date: Date.new(2026, 11, 29), end_date: Date.new(2026, 12, 12), pay_date: Date.new(2026, 12, 18))
      on_guam_date(2026, 12, 18)

      next_payday = summary.fetch("next_payday")
      expect(next_payday).to eq("date" => "2027-01-01", "expected" => true)
      stub_portal_user(Api::V1::Client::PayPeriodsController, manager, company)
      get "/api/v1/client/pay_periods", params: { status: "approved", per_page: 100 }
      expect(response).to have_http_status(:ok), response.body
      expect(response.parsed_body.dig("open_period", "pay_date")).to eq(next_payday.fetch("date"))
    end

    it "gives the confirmed schedule's expected payday while firm_ops is off, until a real pay period exists" do
      schedule.update!(source: "operator_confirmed", confirmation_status: "confirmed", confirmed_by: staff,
        confirmed_at: Time.current, notes: "Confirmed biweekly calendar")
      expect(summary).to eq("enabled" => false, "next_payday" => { "date" => "2026-12-18", "expected" => true }, "open_file_requests" => [])

      create(:pay_period, company: company, company_pay_schedule: schedule, status: "draft",
        start_date: Date.new(2026, 11, 29), end_date: Date.new(2026, 12, 12), pay_date: Date.new(2026, 12, 17))
      expect(summary).to eq("enabled" => false, "next_payday" => { "date" => "2026-12-17", "expected" => false }, "open_file_requests" => [])
    end

    it "refuses a company the client cannot access and never counts its records" do
      turn_on_firm_ops!
      turn_on_firm_ops!(other_company)
      other_employee = create(:employee, company: other_company)
      create(:employee_change_request, company: other_company, employee: other_employee, requested_by: manager)

      as(manager, other_company)
      get path
      expect(response).to have_http_status(:forbidden)
      expect(response.parsed_body).not_to have_key("data")

      as(manager)
      expect(summary).to include("enabled" => true, "pending_changes" => 0, "attention_items" => [])
    end
  end

  describe "open file requests" do
    def file_request!(title:, target: company, status: "requested", due_on: nil, period: nil)
      thread = create(:client_portal_thread, company: target)
      PortalFileRequest.create!(company: target, client_portal_thread: thread, payroll_submission_period: period, title: title,
        category: "payroll_source", requested_by: staff, status: status, due_on: due_on,
        resolved_at: (Time.current if %w[accepted withdrawn].include?(status)), resolved_by: (staff if %w[accepted withdrawn].include?(status)))
    end

    def listed
      summary.fetch("open_file_requests").pluck("title")
    end

    it "lists what the firm asked for, soonest due first, with or without a pay period, whether or not firm_ops is on" do
      record = PayrollSubmissionPeriod.create!(company: company, start_date: Date.new(2026, 11, 15), end_date: Date.new(2026, 11, 28), source: "schedule")
      undated = file_request!(title: "Signed W-4 for the new cook")
      later = file_request!(title: "Signed timesheet", due_on: Date.new(2026, 12, 30), period: record)
      sooner = file_request!(title: "Insurance card", due_on: Date.new(2026, 12, 9))
      file_request!(title: "Already sent", status: "responded")
      file_request!(title: "Closed", status: "accepted")
      file_request!(title: "Not needed", status: "withdrawn")
      file_request!(title: "Another company's file", target: other_company)

      expect(listed).to eq([ "Insurance card", "Signed timesheet", "Signed W-4 for the new cook" ])
      expect(summary.fetch("open_file_requests").first).to eq(
        "id" => sooner.id, "title" => "Insurance card", "due_on" => "2026-12-09", "thread_id" => sooner.client_portal_thread_id,
        "employee_name" => nil, "payroll_submission_period_label" => nil, "requested_at" => sooner.created_at.as_json
      )
      expect(summary.fetch("open_file_requests").second).to include("id" => later.id, "payroll_submission_period_label" => record.label)
      expect(summary.fetch("open_file_requests").third).to include("id" => undated.id, "due_on" => nil)

      turn_on_firm_ops!
      expect(listed).to eq([ "Insurance card", "Signed timesheet", "Signed W-4 for the new cook" ])
      # The portal badge refresh stays as it was.
      expect(summary(fields: "counts")).not_to have_key("open_file_requests")

      # Asked again: back on the list.
      PortalFileRequest.find_by!(title: "Already sent").update_columns(status: "requested")
      expect(listed).to include("Already sent")
    end

    it "shows a view-only client the same list, refuses another company, and refuses an employee" do
      file_request!(title: "Signed timesheet")
      file_request!(title: "Another company's file", target: other_company)

      as(viewer)
      expect(listed).to eq([ "Signed timesheet" ])

      as(manager, other_company)
      get path
      expect(response).to have_http_status(:forbidden)
      expect(response.parsed_body).not_to have_key("data")

      employee_user = create(:user, company: company, organization: organization, role: "employee")
      as(employee_user)
      get path
      expect(response).to have_http_status(:forbidden)
      expect(response.parsed_body).not_to have_key("data")
    end
  end

  describe "next action ladder" do
    before { turn_on_firm_ops! }

    it "shows an unopened period as read-only schedule info with firm dates in Guam time" do
      data = summary
      expect(data).to include("enabled" => true, "can_act" => true, "accepts_files" => true,
        "time_zone" => "Pacific/Guam", "time_zone_label" => "Guam time")
      expect(data.fetch("next_action")).to include(
        "kind" => "schedule_only", "status" => "not_open", "can_act" => false, "period_ref" => nil,
        "start_date" => "2026-11-29", "end_date" => "2026-12-12", "opens_on" => "2026-12-12", "pay_date" => "2026-12-18"
      )
      expect(data.dig("next_action", "firm_schedule")).to include(
        "files_due_on" => "2026-12-14", "approval_due_on" => "2026-12-16", "pay_date" => "2026-12-18", "warnings" => []
      )
    end

    it "asks for files once the period opens, then says Files sent after upload without a second card" do
      on_guam_date(2026, 12, 14)
      action = next_action
      expect(action).to include("kind" => "send_files", "status" => "waiting_for_files", "status_label" => "Nothing sent yet",
        "can_act" => true, "period_ref" => "2026-11-29_2026-12-12", "start_date" => "2026-11-29")
      expect(action.dig("firm_schedule", "files_due_on")).to eq("2026-12-14")

      send_files!
      as(manager)
      action = next_action
      expect(action).to include("kind" => "waiting_on_cornerstone", "status" => "files_sent", "status_label" => "Files sent",
        "can_act" => false, "start_date" => "2026-11-29", "end_date" => "2026-12-12")
      expect(action.fetch("period_ref")).to eq(PayrollSubmissionPeriod.find_by!(company: company, start_date: Date.new(2026, 11, 29)).id.to_s)
      expect(action.fetch("last_submitted_at")).to be_present
    end

    it "skips Send payroll files when portal files are off and says Being prepared" do
      company.update!(payroll_intake_source_types: [])
      on_guam_date(2026, 12, 14)
      data = summary
      expect(data.fetch("accepts_files")).to be(false)
      expect(data.fetch("next_action")).to include("kind" => "waiting_on_cornerstone", "status" => "being_prepared",
        "status_label" => "Being prepared", "start_date" => "2026-11-29")
    end

    it "puts a pending payroll approval first, then waits on Cornerstone once the client approves" do
      on_guam_date(2026, 12, 14)
      run, package = publish_review!

      data = summary
      expect(data.fetch("next_action")).to include("kind" => "approve_payroll", "status" => "awaiting_approval",
        "status_label" => "Ready for your approval", "can_act" => true, "pay_period_id" => run.id,
        "start_date" => "2026-11-29", "end_date" => "2026-12-12", "pay_date" => "2026-12-18", "run_purpose" => "regular")
      expect(data.dig("next_action", "firm_schedule")).to include("files_due_on" => "2026-12-14", "approval_due_on" => "2026-12-16")
      expect(data.fetch("attention_items")).to contain_exactly(
        { "kind" => "payroll_approvals", "count" => 1, "can_act" => true, "pay_period_id" => run.id }
      )

      PayrollReview::RevisionService.new(pay_period: run, actor: manager).approve!(
        approver: manager, recorded_by: manager, method: "client_portal",
        acknowledgement: PayrollReviewPackage::APPROVAL_ACKNOWLEDGEMENT, revision_id: package.id
      )
      data = summary
      expect(data.fetch("next_action")).to include("kind" => "waiting_on_cornerstone", "status" => "approved", "pay_period_id" => run.id)
      expect(data.fetch("pending_changes")).to eq(0)
    end

    it "asks for requested files on a sent period instead of saying Files sent" do
      on_guam_date(2026, 12, 14)
      send_files!
      record = PayrollSubmissionPeriod.find_by!(company: company, start_date: Date.new(2026, 11, 29))
      thread = create(:client_portal_thread, company: company)
      request = PortalFileRequest.create!(company: company, payroll_submission_period: record, title: "Signed timesheet", category: "payroll_source",
        client_portal_thread: thread, requested_by: staff, status: "requested")

      as(manager)
      action = next_action
      expect(action).to include("kind" => "send_files", "status" => "files_requested", "status_label" => "Requested file needed",
        "can_act" => true, "requested_count" => 1, "thread_id" => thread.id, "period_ref" => record.id.to_s)
      expect(action.fetch("status")).not_to eq("files_sent")

      # Once the client replies, the request is with Cornerstone.
      request.update_columns(status: "responded")
      expect(next_action).to include("kind" => "waiting_on_cornerstone", "status" => "files_sent", "status_label" => "Files sent")
    end

    it "keeps an overdue period whose requested file was sent but not yet accepted" do
      record = PayrollSubmissionPeriod.create!(company: company, company_pay_schedule: schedule, source: "schedule",
        start_date: Date.new(2026, 11, 15), end_date: Date.new(2026, 11, 28), pay_date: Date.new(2026, 12, 4))
      PortalFileRequest.create!(company: company, payroll_submission_period: record, title: "Signed timesheet", category: "payroll_source",
        client_portal_thread: create(:client_portal_thread, company: company), requested_by: staff, status: "responded")

      expect(next_action).to include("kind" => "send_files", "status" => "waiting_for_files", "start_date" => "2026-11-15")
    end

    it "waits on Cornerstone after the client requests changes to the preview" do
      on_guam_date(2026, 12, 14)
      run, package = publish_review!
      PayrollReview::RevisionService.new(pay_period: run, actor: manager).request_changes!(revision_id: package.id, note: "One employee is missing hours.")

      data = summary
      expect(data.fetch("next_action")).to include("kind" => "waiting_on_cornerstone", "status" => "changes_requested",
        "status_label" => "Changes requested", "pay_period_id" => run.id)
      expect(data.fetch("attention_items")).to eq([])
    end

    # Lane 5: after the client asks for a change to a shared draft, the firm is
    # working on it. Nobody is asked to send files again; a viewer reads the same.
    it "never asks for files again after the client asks for a change to the draft" do
      on_guam_date(2026, 12, 14)
      send_files!
      record = PayrollSubmissionPeriod.find_by!(company: company, start_date: Date.new(2026, 11, 29))
      record.update_columns(status: "changes_requested")

      [ manager, viewer ].each do |user|
        as(user)
        action = next_action
        expect(action).to include("kind" => "waiting_on_cornerstone", "status" => "changes_requested",
          "status_label" => "Changes requested", "client_state" => "changes_requested", "can_act" => false)
      end

      as(manager, other_company)
      get path
      expect(response).to have_http_status(:forbidden)

      worker = create(:user, company: company, organization: organization, role: "employee")
      create(:company_assignment, user: worker, company: company)
      as(worker)
      get path
      expect(response).to have_http_status(:forbidden)
    end

    it "keeps an overdue uncommitted run after payday and drops a period nothing started on" do
      # Nov 15 - 28 paid Dec 4; today is Dec 7. With no run it has dropped off.
      expect(next_action).to include("kind" => "schedule_only", "start_date" => "2026-11-29")

      create(:pay_period, company: company, status: "draft", start_date: Date.new(2026, 11, 15), end_date: Date.new(2026, 11, 28), pay_date: Date.new(2026, 12, 4))
      expect(next_action).to include("kind" => "send_files", "start_date" => "2026-11-15", "pay_date" => "2026-12-04")
    end

    it "treats a legacy paid period with no run as finished" do
      PayrollSubmissionPeriod.create!(company: company, company_pay_schedule: schedule, source: "schedule", status: "paid",
        start_date: Date.new(2026, 11, 29), end_date: Date.new(2026, 12, 12), pay_date: Date.new(2026, 12, 18))
      on_guam_date(2026, 12, 14)

      expect(next_action).to include("kind" => "schedule_only", "start_date" => "2026-12-13")
    end

    it "picks the oldest pay date among pending approvals and gives an off-cycle run no firm dates" do
      on_guam_date(2026, 12, 14)
      regular, = publish_review!
      bonus, = publish_review!(pay_date: Date.new(2026, 12, 16), run_purpose: "bonus")

      data = summary
      expect(data.fetch("next_action")).to include("kind" => "approve_payroll", "pay_period_id" => bonus.id, "run_purpose" => "bonus",
        "pay_date" => "2026-12-16", "firm_schedule" => nil)
      expect(data.fetch("attention_items")).to contain_exactly(
        { "kind" => "payroll_approvals", "count" => 2, "can_act" => true, "pay_period_id" => bonus.id }
      )
      expect(regular.reload).to be_approved
    end

    it "ignores a voided run's pending preview" do
      on_guam_date(2026, 12, 14)
      run, = publish_review!
      run.update_columns(correction_status: "voided")

      data = summary
      expect(data.fetch("attention_items")).to eq([])
      expect(data.fetch("next_action")).to include("kind" => "send_files", "start_date" => "2026-11-29", "pay_period_id" => nil)
    end

    it "is quiet when no cycle is active or scheduled" do
      schedule.delete
      expect(next_action).to eq("kind" => "none")
    end
  end

  describe "client viewer" do
    before { turn_on_firm_ops! }

    it "sees the same next action read-only" do
      on_guam_date(2026, 12, 14)
      as(viewer)
      expect(summary).to include("can_act" => false)
      expect(next_action).to include("kind" => "send_files", "can_act" => false)

      run, = publish_review!
      data = summary
      expect(data.fetch("next_action")).to include("kind" => "approve_payroll", "can_act" => false,
        "status_label" => "Waiting for approval", "pay_period_id" => run.id)
      expect(data.fetch("attention_items")).to contain_exactly(a_hash_including("kind" => "payroll_approvals", "can_act" => false))
    end
  end

  describe "View As" do
    before { turn_on_firm_ops! }

    it "reads only, like a viewer" do
      on_guam_date(2026, 12, 14)
      result = Current.set(view_as_grant: instance_double(ViewAsGrant)) do
        ClientDashboardSummary.new(company: company, user: User.find(manager.id)).call
      end
      expect(result).to include(enabled: true, can_act: false)
      expect(result.fetch(:next_action)).to include(kind: "send_files", can_act: false)
    end
  end

  describe "pending changes" do
    before { turn_on_firm_ops! }

    def unlock_and_enable_client_managed!
      stub_const("OperatingProfileCatalog::LOCKED_TOGGLE_MILESTONES",
        OperatingProfileCatalog::LOCKED_TOGGLE_MILESTONES.except("client_portal.employee_lifecycle_mode"))
      stub_const("OperatingProfileCatalog::M4_TO_M6_TOGGLE_IDS",
        OperatingProfileCatalog::M4_TO_M6_TOGGLE_IDS - [ "client_portal.employee_lifecycle_mode" ])
      stub_const("CompanyFeatures::LOCKED_OFF", CompanyFeatures::LOCKED_OFF - [ "client_portal.employee_lifecycle_mode" ])
      ClientOperatingProfile.create!(
        ClientOperatingProfiles::LegacyProfileBuilder.attributes_for(company, effective_on: Date.new(2026, 1, 1)).merge(
          client_portal_enabled: true, options: { "client_portal" => { "employee_lifecycle_mode" => "client_managed" } },
          lifecycle_mode_activated_at: Time.current
        )
      )
    end

    def address_request!(**attributes)
      # One pending request per employee, so each gets its own.
      create(:employee_change_request, company: company, employee: create(:employee, company: company), requested_by: manager, **attributes).tap do |request|
        request.update_columns(own_record: true, proposed_changes: { "address_line1" => "100 Example Way" }, original_values: { "address_line1" => "1 Old Road" })
      end
    end

    it "counts approvals, address changes the client can decide and returned employee updates live" do
      on_guam_date(2026, 12, 14)
      run, = publish_review!
      # Cornerstone reviews these, so they never count against the client.
      create(:employee_change_request, company: company, employee: create(:employee, company: company), requested_by: manager)
      create(:employee_change_request, company: company, employee: create(:employee, company: company), requested_by: manager).update_columns(request_kind: "w4")
      address_request!
      address_request!.update_columns(status: EmployeeChangeRequest.statuses.fetch("approved"))
      other_employee = create(:employee, company: other_company)
      create(:employee_change_request, company: other_company, employee: other_employee, requested_by: manager)
        .update_columns(own_record: true, proposed_changes: { "city" => "Elsewhere" })
      EmployeeVerificationItem.create!(company: company, employee: employee, event_kind: "new_hire", status: "returned_to_client", source_actor: manager)
      EmployeeVerificationItem.create!(company: company, employee: employee, event_kind: "new_hire", status: "pending_verification", source_actor: manager)

      # Address requests count only while profile requests are on; returned
      # updates only under client-managed lifecycle.
      expect(summary(fields: "counts")).to eq(
        "enabled" => true, "can_act" => true, "pending_changes" => 1,
        "attention_items" => [ { "kind" => "payroll_approvals", "count" => 1, "can_act" => true, "pay_period_id" => run.id } ]
      )

      allow_any_instance_of(CompanyFeatures).to receive(:employee_portal_feature?).and_call_original
      allow_any_instance_of(CompanyFeatures).to receive(:employee_portal_feature?).with(:profile_requests).and_return(true)
      unlock_and_enable_client_managed!
      data = summary
      expect(data.fetch("pending_changes")).to eq(3)
      expect(data.fetch("attention_items").map { |item| [ item["kind"], item["count"] ] }).to eq(
        [ [ "payroll_approvals", 1 ], [ "employee_change_requests", 1 ], [ "returned_employee_updates", 1 ] ]
      )
      expect(data.dig("next_action", "kind")).to eq("approve_payroll")

      EmployeeVerificationItem.where(company: company).returned_to_client.update_all(status: "pending_verification")
      expect(summary(fields: "counts").fetch("pending_changes")).to eq(2)
    end
  end

  describe "C-01 firm dates" do
    before { turn_on_firm_ops! }

    it "honors a per-period override and keeps the dates in order" do
      PayrollSubmissionPeriod.create!(company: company, company_pay_schedule: schedule, source: "schedule",
        start_date: Date.new(2026, 11, 29), end_date: Date.new(2026, 12, 12), pay_date: Date.new(2026, 12, 18),
        files_due_on: Date.new(2026, 12, 17))
      on_guam_date(2026, 12, 14)

      dates = next_action.fetch("firm_schedule")
      # Approve by moves up to the later Files due so the order holds.
      expect(dates).to include("files_due_on" => "2026-12-17", "approval_due_on" => "2026-12-17", "pay_date" => "2026-12-18",
        "files_due_overridden" => true, "approval_due_overridden" => false)

      run, = publish_review!
      expect(next_action).to include("kind" => "approve_payroll", "pay_period_id" => run.id)
      expect(next_action.fetch("firm_schedule")).to include("files_due_on" => "2026-12-17", "files_due_overridden" => true)
    end

    it "clamps computed dates to the period end when payday is close" do
      schedule.update_columns(pay_date_offset_days: 1)
      on_guam_date(2026, 12, 12)

      expect(next_action.fetch("firm_schedule")).to include(
        "files_due_on" => "2026-12-12", "approval_due_on" => "2026-12-12", "pay_date" => "2026-12-13"
      )
    end
  end
end
