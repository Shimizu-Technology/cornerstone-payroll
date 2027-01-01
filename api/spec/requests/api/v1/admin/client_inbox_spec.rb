# frozen_string_literal: true

require "rails_helper"

RSpec.describe "Staff Client Inbox", type: :request do
  include EmployeeLifecyclePr4Helpers

  let(:org) { create(:organization) }
  let(:company) { create(:company, organization: org) }
  let(:second) { create(:company, organization: org) }
  let(:staff) { create(:user, company: company, organization: org, role: "org_admin", platform_owner: false, created_at: 1.year.ago) }
  let(:client) { create(:user, company: company, organization: org, role: "client", platform_owner: false) }

  before do
    actor = staff
    allow_any_instance_of(Api::V1::Admin::ClientInboxController).to receive(:current_user) { User.find(actor.id) }
  end

  def message_for(target)
    thread = create(:client_portal_thread, company: target, created_by: client)
    create(:client_portal_message, company: target, client_portal_thread: thread, author: client)
    thread
  end

  def rows(params = {})
    get "/api/v1/admin/client_inbox", params: params
    expect(response).to have_http_status(:ok), response.body
    response.parsed_body.fetch("data")
  end

  it "counts an unread client message after another staff member replies" do
    thread = message_for(company)
    responder = create(:user, company: company, organization: org, role: "manager")
    create(:client_portal_message, company: company, client_portal_thread: thread, author: responder)

    get "/api/v1/admin/client_inbox/counts"
    expect(response).to have_http_status(:ok), response.body
    expect(response.parsed_body.fetch("data")).to include("unread_count" => 1, "unread_not_waiting" => 1, "waiting_count" => 0)
  end

  def file_requested_from(target)
    thread = create(:client_portal_thread, company: target, created_by: staff)
    PortalFileRequest.create!(company: target, client_portal_thread: thread, title: "Weekly timesheet", category: "payroll_source", status: "requested")
  end

  def waiting_on_client(**params)
    get "/api/v1/admin/client_inbox/counts", params: { include_waiting_on_client: "true", **params }
    expect(response).to have_http_status(:ok), response.body
    response.parsed_body.fetch("waiting_on_client")
  end

  it "only shows requests from the user's firm and assigned clients" do
    assigned = file_requested_from(company)
    unassigned = file_requested_from(second)
    other_firm = file_requested_from(create(:company, organization: create(:organization)))

    expect(waiting_on_client.map { |item| item["company_id"] }).to contain_exactly(assigned.company_id, unassigned.company_id)
    expect(waiting_on_client(company_id: other_firm.company_id)).to be_empty

    manager = create(:user, company: company, organization: org, role: "manager")
    create(:company_assignment, user: manager, company: company)
    allow_any_instance_of(Api::V1::Admin::ClientInboxController).to receive(:current_user).and_return(manager)

    expect(waiting_on_client).to contain_exactly(include("company_id" => company.id))
    expect(waiting_on_client(company_id: second.id)).to be_empty
    expect(waiting_on_client(company_id: other_firm.company_id)).to be_empty
  end

  it "uses the same company labels for work sent to practice copies and legacy demos as for Inbox rows" do
    workspace = { organization: org, payroll_environment: "migration_rehearsal",
      migration_rehearsal_status: "ready", migration_source_company: company }
    practice = create(:company, **workspace, test_workspace_purpose: "sandbox", test_workspace_expires_at: 30.days.from_now)
    demo = create_demo_company(organization: org)
    file_requested_from(practice)
    file_requested_from(demo)

    labels = %w[company_id demo practice_copy]
    expect(waiting_on_client.map { |item| item.slice(*labels) }).to match_array(rows(kind: "file_request", status: "all").map { |row| row.slice(*labels) })
    expect(waiting_on_client).to contain_exactly(
      include("company_id" => practice.id, "practice_copy" => true, "demo" => false),
      include("company_id" => demo.id, "practice_copy" => false, "demo" => true)
    )
  end

  it "keeps confirmed client files waiting until they're used in a payroll or set aside" do
    period = PayrollSubmissionPeriod.create!(company: company, source: "pay_period", start_date: Date.new(2026, 12, 14),
      end_date: Date.new(2026, 12, 27), pay_date: Date.new(2026, 12, 31))
    submission = period.submissions.create!(company: company, revision: 1, submitted_by: client, submitted_at: Time.current,
      content_fingerprint: SecureRandom.hex(32), request_fingerprint: SecureRandom.hex(32), no_changes: true, change_rows: [])
    period.transition!("submit", actor: client, submission: submission)
    expect(rows(status: "waiting").sole).to include("kind" => "payroll_submission", "id" => period.id, "waiting" => true)
    expect(rows(status: "waiting").sole["state_label"]).to be_nil

    period.transition!("acknowledge", actor: staff, submission: submission)
    expect(period.reload.status).to eq("received")
    expect(rows(status: "waiting").sole).to include("id" => period.id, "state" => "received", "state_label" => ClientInboxQuery::RECEIVED_NOT_IN_PAYROLL_LABEL)
    # The item says what clears it: confirming receipt doesn't.
    expect(rows(status: "waiting").sole["state_label"]).to include("To finish this, use these files in the payroll, or record why you won't.")

    period.transition!("resolve_source", actor: staff, submission: submission, note: "Entered by hand")
    expect(rows(status: "waiting")).to be_empty
    expect(rows(status: "handled").map { |row| row["id"] }).to include(period.id)
  end

  def received_files(start_date: Date.new(2026, 11, 1), end_date: Date.new(2026, 11, 14))
    period = PayrollSubmissionPeriod.create!(company: company, source: "pay_period", start_date: start_date, end_date: end_date,
      pay_date: end_date + 6)
    submission = period.submissions.create!(company: company, revision: 1, submitted_by: client, submitted_at: Time.current,
      content_fingerprint: SecureRandom.hex(32), request_fingerprint: SecureRandom.hex(32), no_changes: true, change_rows: [])
    period.transition!("submit", actor: client, submission: submission)
    period.transition!("acknowledge", actor: staff, submission: submission)
    [ period, submission ]
  end

  it "keeps confirmed files waiting when the payroll that covered them was voided" do
    period, = received_files
    run = create(:pay_period, company: company, start_date: period.start_date, end_date: period.end_date, pay_date: period.pay_date)
    expect(period.reload.pay_period_id).to eq(run.id)
    run.update_columns(status: "committed", committed_at: Time.current)
    expect(rows(status: "waiting")).to be_empty
    run.update_columns(correction_status: "voided")
    expect(rows(status: "waiting").sole).to include("id" => period.id, "state_label" => ClientInboxQuery::RECEIVED_NOT_IN_PAYROLL_LABEL)
  end

  it "counts one payday once when its approved payroll's client review is already waiting" do
    ensure_verified_test_tax_years(2026)
    company.update!(client_payroll_approval_required: true)
    create(:company_assignment, user: client, company: company)
    period, submission = received_files
    run = create(:pay_period, :calculated, company: company, start_date: period.start_date, end_date: period.end_date, pay_date: period.pay_date)
    expect(period.reload.pay_period_id).to eq(run.id)
    create(:payroll_item, company: company, pay_period: run, employee: create(:employee, company: company), gross_pay: 1_200, net_pay: 1_000)
    period.transition!("resolve_source", actor: staff, submission: submission, note: "Entered by hand")
    PayPeriodLifecycleService.new(pay_period: run, actor: staff).approve!
    PayrollReview::RevisionService.new(pay_period: run, actor: client).approve!(
      approver: client, recorded_by: client, method: "client_portal",
      revision_id: run.payroll_review_packages.current.first!.id, acknowledgement: PayrollReviewPackage::APPROVAL_ACKNOWLEDGEMENT)
    # The client then sends a newer revision that staff have confirmed: the
    # files and the approved review are the same payday, counted once.
    period.submissions.create!(company: company, revision: 2, submitted_by: client, submitted_at: Time.current,
      content_fingerprint: SecureRandom.hex(32), request_fingerprint: SecureRandom.hex(32), no_changes: true, change_rows: [])
    period.update_columns(status: "received")
    get "/api/v1/admin/client_inbox/counts"
    expect(response.parsed_body["data"]).to include("waiting_payroll" => 1)
    expect(rows(status: "waiting").map { |row| row["kind"] }).to eq([ "payroll_review" ])
  end

  it "says what to do when the files' dates match two payrolls, and clears once staff decide" do
    2.times { create(:pay_period, company: company, start_date: Date.new(2026, 11, 1), end_date: Date.new(2026, 11, 14), pay_date: Date.new(2026, 11, 20)) }
    period, submission = received_files
    expect(period.reload.pay_period_id).to be_nil
    expect(rows(status: "waiting").sole).to include("id" => period.id,
      "state_label" => "Received · these dates match more than one payroll. Open the right one and use the files there.")
    period.transition!("resolve_source", actor: staff, submission: submission, note: "Used in the Nov 20 payroll")
    expect(rows(status: "waiting")).to be_empty
  end

  it "spans clients, ignores selected-company headers, and excludes other organizations/inactive clients" do
    threads = [ message_for(company), message_for(second) ]
    message_for(create(:company))
    second.update!(active: false)
    get "/api/v1/admin/client_inbox", headers: { "X-Company-Id" => second.id.to_s }
    expect(response).to have_http_status(:ok)
    expect(response.parsed_body["data"].map { |r| r["id"] }).to eq([ threads.first.id ])
    second.update!(active: true)
    expect(rows.map { |r| r["company_id"] }).to contain_exactly(company.id, second.id)
  end

  it "includes and labels accessible practice copies but excludes expired or unassigned copies" do
    practice = create(:company, organization: org, payroll_environment: "migration_rehearsal", test_workspace_purpose: "sandbox",
      migration_source_company: company, migration_rehearsal_status: "ready", test_workspace_expires_at: 1.day.from_now)
    message_for(practice)
    expect(rows.sole).to include("company_id" => practice.id, "practice_copy" => true)
    staff.update!(role: "accountant")
    create(:company_assignment, user: staff, company: company)
    expect(rows).to be_empty
    create(:company_assignment, user: staff, company: practice, workspace_access_level: "operator")
    expect(rows.sole).to include("practice_copy" => true)
    practice.update_columns(test_workspace_expires_at: 1.minute.ago)
    expect(rows).to be_empty
  end

  it "keeps practice activity out of live workload counts and excludes sealed copies" do
    practice = create(:company, organization: org, payroll_environment: "migration_rehearsal", test_workspace_purpose: "sandbox",
      migration_source_company: company, migration_rehearsal_status: "ready", test_workspace_expires_at: 1.day.from_now)
    message_for(practice)
    message_for(company)
    expect(rows.size).to eq(2)
    get "/api/v1/admin/client_inbox/counts"
    expect(response.parsed_body["data"]).to include("unread_count" => 1, "waiting_count" => 1, "unread_messages" => 1)
    practice.update_columns(test_workspace_sealed_at: Time.current)
    expect(rows.map { |row| row["company_id"] }).to eq([ company.id ])
  end

  it "denies client users and cross-organization context, including super admins" do
    allow_any_instance_of(Api::V1::Admin::ClientInboxController).to receive(:current_user).and_return(client)
    get "/api/v1/admin/client_inbox/counts"
    expect(response).to have_http_status(:forbidden)
    allow_any_instance_of(Api::V1::Admin::ClientInboxController).to receive(:current_user).and_return(staff)
    get "/api/v1/admin/client_inbox", headers: { "X-Organization-Id" => create(:organization).id.to_s }
    expect(response).to have_http_status(:forbidden)
    staff.update!(role: "super_admin")
    get "/api/v1/admin/client_inbox", headers: { "X-Organization-Id" => create(:organization).id.to_s }
    expect(response).to have_http_status(:forbidden)
    foreign_company = create(:company)
    message_for(foreign_company)
    expect(rows(company_id: foreign_company.id)).to be_empty
  end

  it "lists a blocked scheduled activation only for companies the staff member can access" do
    [ company, create(:company) ].each do |target|
      profile = create_client_managed_profile!(target)
      profile.update!(lifecycle_mode_activated_at: nil, lifecycle_mode_activation_failed_at: 1.minute.ago,
        lifecycle_mode_activation_blockers: { "qualifying_staff_notification_recipients_count" => 0 })
    end
    expect(rows(kind: "lifecycle_activation_blocked", status: "waiting").sole).to include(
      "company_id" => company.id, "kind" => "lifecycle_activation_blocked", "waiting" => true
    )
    expect(rows(kind: "lifecycle_activation_blocked", status: "handled")).to be_empty

    stub_const("CompanyFeatures::LOCKED_OFF", CompanyFeatures::LOCKED_OFF + [ "client_portal.employee_lifecycle_mode" ])
    expect(rows(kind: "lifecycle_activation_blocked", status: "waiting")).to be_empty
    expect(rows(status: "waiting").pluck("kind")).not_to include("lifecycle_activation_blocked")
  end

  it "limits accountants to assignments and employee changes to client-management grants" do
    staff.update!(role: "accountant")
    first_assignment = create(:company_assignment, user: staff, company: company)
    create(:company_assignment, user: staff, company: second)
    [ company, second ].each do |target|
      message_for(target)
      create(:employee_change_request, company: target, employee: create(:employee, company: target), requested_by: client)
    end
    expect(rows.map { |r| r["kind"] }).to eq(%w[message message])
    # Existing grant shape is covered by the capability specs.
    first_assignment.update_columns(client_management: true, granted_by_id: client.id)
    expect(rows(kind: "employee_change").map { |r| r["company_id"] }).to eq([ company.id ])
    first_assignment.update_columns(expires_at: 1.minute.ago)
    expect(rows.map { |r| r["company_id"] }).to eq([ second.id ])
  end

  it "does not restore expired home-company assignments through fallback" do
    staff.update!(role: "manager")
    create(:company_assignment, user: staff, company: company, expires_at: 1.minute.ago)
    message_for(company)
    expect(rows).to be_empty
  end

  it "counts all pages across clients and separates personal unread from waiting on staff" do
    201.times { message_for(company) }
    201.times { create(:client_document, company: second, uploaded_by: client) }
    thread = message_for(second)
    create(:client_portal_message, company: second, client_portal_thread: thread, author: staff)
    get "/api/v1/admin/client_inbox/counts", params: { per_page: 2 }
    expect(response.parsed_body["data"]).to include("unread_count" => 403, "waiting_count" => 402, "unread_messages" => 202, "unread_documents" => 201)
    expect(rows(per_page: 2).size).to eq(2)
    expect(rows(status: "handled").first).to include("sender_name" => staff.name)
  end

  it "seeks through tied rows once and excludes new work until refreshed" do
    threads = 4.times.map { message_for(company) }
    ClientPortalMessage.update_all(created_at: 1.minute.ago.change(usec: 0))
    first = rows(per_page: 2)
    cursor = response.parsed_body.dig("meta", "next_cursor")
    create(:client_portal_message, company: company, client_portal_thread: threads.first, author: client)
    newest = message_for(second)
    rest = rows(per_page: 2, cursor: cursor)
    expect((first + rest).map { |r| r["id"] }).to eq(threads.map(&:id).reverse)
    expect(rows.map { |r| r["id"] }).to include(newest.id)
    get "/api/v1/admin/client_inbox", params: { cursor: cursor, kind: "document" }
    expect(response).to have_http_status(:unprocessable_entity)
  end

  it "treats a new client reply after resolution as work waiting on staff" do
    thread = message_for(company)
    thread.update!(status: "resolved", resolved_at: Time.current, resolved_by: staff)
    expect(rows(status: "waiting")).to be_empty
    create(:client_portal_message, company: company, client_portal_thread: thread, author: client)
    expect(rows(status: "waiting").map { |r| r["id"] }).to eq([ thread.id ])
  end

  it "shows subject-only client conversations as waiting work without inventing unread messages" do
    thread = create(:client_portal_thread, company: company, created_by: client, subject: "Subject only")
    create(:client_portal_thread, company: company, created_by: staff, subject: "Staff-only draft")
    expect(rows(status: "waiting").map { |r| r["id"] }).to eq([ thread.id ])
    get "/api/v1/admin/client_inbox/counts"
    expect(response.parsed_body["data"]).to include("unread_count" => 0, "waiting_count" => 1)
    thread.update!(status: "resolved", resolved_at: Time.current, resolved_by: staff)
    expect(rows(status: "waiting")).to be_empty
  end

  it "retains client work and sender identity after the author changes role or is deleted" do
    original_name = client.name
    thread = message_for(company)
    client.update!(role: "accountant")
    expect(rows(status: "waiting").first).to include("id" => thread.id, "unread" => true, "sender_name" => original_name)
    client.destroy!
    expect(rows(status: "waiting").first).to include("id" => thread.id, "unread" => true, "sender_name" => original_name)
    expect(thread.messages.first.reload.author_id).to be_nil
    expect(thread.messages.first.author_audience).to eq("client")
  end

  it "preserves microsecond cursor precision across pages" do
    threads = 4.times.map { message_for(company) }
    base = 1.minute.ago.change(usec: 100_000)
    threads.each_with_index { |thread, index| thread.messages.update_all(created_at: base + index * 0.01) }
    first = rows(per_page: 2)
    cursor = response.parsed_body.dig("meta", "next_cursor")
    second_page = rows(per_page: 2, cursor: cursor)
    expect((first + second_page).map { |r| r["id"] }).to eq(threads.map(&:id).reverse)
  end

  it "filters kind/status/client and rejects invalid filters/cursors" do
    message_for(company)
    create(:client_document, company: second, uploaded_by: client, reviewed_at: Time.current)
    expect(rows(kind: "document", company_id: second.id, status: "handled").size).to eq(1)
    expect(rows(kind: "document", status: "waiting")).to be_empty
    get "/api/v1/admin/client_inbox", params: { cursor: "bad" }
    expect(response).to have_http_status(:unprocessable_entity)
    get "/api/v1/admin/client_inbox/counts", params: { kind: "bad" }
    expect(response).to have_http_status(:unprocessable_entity)
  end

  it "shows company-scoped payroll review approvals and change requests in Client Inbox and marks them handled after commit or unapprove" do
    ensure_verified_test_tax_years(2026)
    company.update!(client_payroll_approval_required: true)
    second.update!(client_payroll_approval_required: true)
    create(:company_assignment, user: client, company: company)
    second_client = create(:user, company: second, organization: org, role: "client")
    create(:company_assignment, user: second_client, company: second)

    emp1 = create(:employee, company: company)
    period1 = create(:pay_period, :calculated, company: company,
      start_date: Date.new(2026, 11, 1), end_date: Date.new(2026, 11, 14), pay_date: Date.new(2026, 11, 20))
    create(:payroll_item, company: company, pay_period: period1, employee: emp1, gross_pay: 1_200, net_pay: 1_000)
    PayPeriodLifecycleService.new(pay_period: period1, actor: staff).approve!

    emp2 = create(:employee, company: second)
    period2 = create(:pay_period, :calculated, company: second,
      start_date: Date.new(2026, 11, 1), end_date: Date.new(2026, 11, 14), pay_date: Date.new(2026, 11, 20))
    create(:payroll_item, company: second, pay_period: period2, employee: emp2, gross_pay: 900, net_pay: 750)
    PayPeriodLifecycleService.new(pay_period: period2, actor: staff).approve!

    # Published-only reviews without a client decision do not appear yet.
    expect(rows(kind: "payroll_review")).to be_empty

    PayrollReview::RevisionService.new(pay_period: period1, actor: client).approve!(
      approver: client, recorded_by: client, method: "client_portal",
      revision_id: period1.payroll_review_packages.current.first!.id,
      acknowledgement: PayrollReviewPackage::APPROVAL_ACKNOWLEDGEMENT
    )
    PayrollReview::RevisionService.new(pay_period: period2, actor: second_client).request_changes!(
      revision_id: period2.payroll_review_packages.current.first!.id,
      note: "Adjust hours"
    )

    inbox = rows(kind: "payroll_review", status: "waiting")
    expect(inbox.size).to eq(2)
    approved_row = inbox.find { |r| r["company_id"] == company.id }
    changes_row = inbox.find { |r| r["company_id"] == second.id }
    expect(approved_row).to include(
      "kind" => "payroll_review",
      "pay_period_id" => period1.id,
      "state" => "approved",
      "state_label" => "Approved — ready to commit",
      "sender_name" => client.name,
      "waiting" => true
    )
    expect(changes_row).to include(
      "kind" => "payroll_review",
      "pay_period_id" => period2.id,
      "state" => "changes_requested",
      "state_label" => "Changes requested",
      "sender_name" => second_client.name,
      "waiting" => true
    )

    get "/api/v1/admin/client_inbox/counts"
    expect(response.parsed_body["data"]).to include("waiting_count" => 2, "waiting_payroll" => 2)

    # Company scoping respects staff assignments.
    staff.update!(role: "accountant")
    create(:company_assignment, user: staff, company: company)
    expect(rows(kind: "payroll_review").map { |r| r["company_id"] }).to eq([ company.id ])
    staff.update!(role: "org_admin")

    # Committing period1 and unapproving period2 move both entries from waiting to handled.
    PayPeriodLifecycleService.new(pay_period: period1.reload, actor: staff).commit!
    PayPeriodLifecycleService.new(pay_period: period2.reload, actor: staff).unapprove!(reason: "Fixture payroll approval correction")

    expect(rows(kind: "payroll_review", status: "waiting")).to be_empty
    handled = rows(kind: "payroll_review", status: "handled")
    expect(handled.map { |r| [ r["company_id"], r["state"] ] }).to contain_exactly(
      [ company.id, "approved" ],
      [ second.id, "changes_requested" ]
    )
  end

  describe "W-4 forms waiting for staff" do
    def digital_w4_on!(target)
      CompanyModuleSwitch.create!(company: target, key: W4PaperEntryService::KEY, turned_on_at: Time.current, turned_on_by: staff)
    end

    def pending_w4!(target)
      create(:employee_change_request, company: target, employee: create(:employee, company: target), requested_by: staff)
        .tap { |request| request.update_columns(request_kind: "w4") }
    end

    # The totals in data, with the by-client list that sits beside them.
    def counts(params = {})
      get "/api/v1/admin/client_inbox/counts", params: params
      expect(response).to have_http_status(:ok), response.body
      body = response.parsed_body
      body.fetch("data").merge(body.slice("w4_forms_waiting_by_company"))
    end

    it "counts pending W-4s by client, only for live clients the person can open with Digital W-4 on" do
      [ company, second ].each { |target| digital_w4_on!(target) }
      2.times { pending_w4!(company) }
      pending_w4!(second)
      pending_w4!(second).update_columns(status: EmployeeChangeRequest.statuses.fetch("approved"))
      off = create(:company, organization: org, name: "Switch Off Diner")
      pending_w4!(off)
      demo = create(:company, organization: org, demo: true)
      digital_w4_on!(demo)
      pending_w4!(demo)
      foreign = create(:company)
      digital_w4_on!(foreign)
      pending_w4!(foreign)

      data = counts
      expect(data["w4_forms_waiting"]).to eq(3)
      expect(data["w4_forms_waiting_by_company"]).to contain_exactly(
        { "company_id" => company.id, "company_name" => company.name, "count" => 2 },
        { "company_id" => second.id, "company_name" => second.name, "count" => 1 }
      )
      # The Inbox shows W-4s as a group above its activity rows.
      expect(data["waiting_count"]).to eq(3)
      expect(response.parsed_body.fetch("data").values).to all(be_an(Integer))
      expect(counts(company_id: second.id)).to include("w4_forms_waiting" => 1, "waiting_count" => 1)
      expect(counts(company_id: foreign.id)).to include("waiting_count" => 0)
      # Looking at one kind, or at handled work, counts only what that list shows.
      expect(counts(kind: "message", status: "all")).to include("w4_forms_waiting" => 3, "waiting_count" => 0)
      expect(counts(status: "handled")).to include("waiting_count" => 0)
      expect(counts(status: "all")).to include("waiting_count" => 3)

      # An accountant sees only the clients assigned to them.
      staff.update!(role: "accountant")
      create(:company_assignment, user: staff, company: second)
      assigned = counts
      expect(assigned["w4_forms_waiting_by_company"].map { |entry| entry["company_id"] }).to eq([ second.id ])
      expect(assigned["waiting_count"]).to eq(1)
      expect(counts(company_id: company.id)).to include("waiting_count" => 0)
    end

    it "keeps the counts' shape while Digital W-4 is off for every client" do
      pending_w4!(company)
      get "/api/v1/admin/client_inbox/counts"
      expect(response).to have_http_status(:ok)
      expect(response.body).not_to include("w4_forms_waiting")
    end

    it "refuses client and employee logins" do
      digital_w4_on!(company)
      pending_w4!(company)
      viewer = create(:user, company: company, organization: org, role: "client", client_access_level: "viewer", platform_owner: false)
      employee = create(:user, company: company, organization: org, role: "employee", platform_owner: false)
      worker = create(:user, company: company, organization: org, role: "portal_employee", platform_owner: false)
      [ client, viewer, employee, worker ].each do |login|
        allow_any_instance_of(Api::V1::Admin::ClientInboxController).to receive(:current_user) { User.find(login.id) }
        get "/api/v1/admin/client_inbox/counts"
        expect(response).to have_http_status(:forbidden), login.role
        expect(response.body).not_to include("w4_forms_waiting")
      end
    end
  end
end
