# frozen_string_literal: true

require "rails_helper"

RSpec.describe "Pay-period submissions", type: :request do
  include ActiveSupport::Testing::TimeHelpers
  let(:org) { create(:organization) }
  let(:company) { create(:company, organization: org, payroll_intake_source_types: [ "mosa_revel" ]) }
  let(:other_company) { create(:company, organization: org, payroll_intake_source_types: [ "mosa_revel" ]) }
  let(:client) { create(:user, company: company, organization: org, role: "client", created_at: 1.year.ago) }
  let(:staff) { create(:user, company: company, organization: org, role: "accountant", created_at: 1.year.ago, name: "Dafne Staff") }
  let(:employee) { create(:employee, company: company) }
  let(:foreign_employee) { create(:employee, company: other_company) }
  let!(:schedule) { manual_biweekly_schedule!(company) }
  let!(:pay_period) { create(:pay_period, company: company, start_date: Date.new(2026, 11, 2), end_date: Date.new(2026, 11, 15), pay_date: Date.new(2026, 11, 20)) }
  let(:ref) { "2026-11-02_2026-11-15" }
  let(:client_base) { "/api/v1/client/payroll_submission_periods" }
  let(:staff_base) { "/api/v1/admin/payroll_submission_periods" }

  before do
    travel_to Time.zone.parse("2026-11-17 02:00:00 UTC") # Nov 17, noon in Guam
    allow(ClientPortalThreadChannel).to receive(:broadcast_thread)
    create(:company_assignment, user: staff, company: company)
    create(:company_assignment, user: client, company: company)
    as_client
  end

  it "exposes revision grouping only in the authorized company document list" do
    send_package(workbook_choice: "none")
    submission = PayrollSubmission.last
    [ [ Api::V1::Client::DocumentsController, client, "/api/v1/client/documents" ],
      [ Api::V1::Admin::ClientDocumentsController, staff, "/api/v1/admin/client_documents" ] ].each do |controller, actor, path|
      stub_portal_user(controller, actor, company)
      get path
      expect(response).to have_http_status(:ok)
      expect(response.parsed_body.fetch("data").flat_map { |row| row.fetch("submission_groups") }).to include(a_hash_including(
        "id" => submission.id, "label" => "Pay period files · #{submission.period.label} · revision 1", "submitted_at" => submission.submitted_at.as_json))
      stub_portal_user(controller, actor, other_company)
      get path
      expect(response).to have_http_status(:forbidden)
      expect(response.parsed_body).not_to have_key("data")
    end
  end

  it "scopes pay run client file details to the authorized company" do
    send_package(workbook_choice: "none")
    stub_portal_user(Api::V1::Admin::PayPeriodsController, staff, company)
    get "/api/v1/admin/pay_periods/#{pay_period.id}"
    expect(response).to have_http_status(:ok)
    expect(response.parsed_body.dig("pay_period", "client_files")).to include("revision" => 1, "status" => "waiting", "blocks_calculation" => true)
    create(:company_assignment, user: staff, company: other_company)
    stub_portal_user(Api::V1::Admin::PayPeriodsController, staff, other_company)
    get "/api/v1/admin/pay_periods/#{pay_period.id}"
    expect(response).to have_http_status(:not_found)
  end

  after { travel_back }

  def as_client(user = client, target = company)
    stub_portal_user(Api::V1::Client::PayrollSubmissionPeriodsController, user, target)
  end

  def as_staff(user = staff, target = company)
    stub_portal_user(Api::V1::Admin::PayrollSubmissionPeriodsController, user, target)
  end

  def send_package(target_ref = ref, **params)
    post "#{client_base}/#{target_ref}/submissions", params: { revel_payroll: synthetic_pdf, no_changes: !params.key?(:changes), workbook_choice: params[:changes_workbook] ? "attach" : params[:changes_link_url] ? "link" : "none" }.merge(params)
  end

  def data
    response.parsed_body.fetch("data")
  end

  describe "offered periods" do
    it "offers the pay periods Cornerstone created when the schedule has no anchor" do
      create(:pay_period, company: other_company, start_date: Date.new(2026, 11, 2), end_date: Date.new(2026, 11, 16), pay_date: Date.new(2026, 11, 20))
      get client_base
      expect(response).to have_http_status(:ok)
      expect(data.map { |row| row["ref"] }).to eq([ ref ])
      expect(data.first).to include("pay_date" => "2026-11-20", "status" => "waiting_for_files", "open_for_files" => true)
      expect(data.first).not_to have_key("pay_period_id")
      expect(response.parsed_body.dig("meta", "derives_from_schedule")).to be(false)
    end

    it "derives periods from the schedule once an anchor date is set" do
      schedule.update!(ends_on: Date.new(2026, 11, 1))
      manual_biweekly_schedule!(company, anchor: Date.new(2026, 10, 19), effective_on: Date.new(2026, 11, 2))
      get client_base
      refs = data.map { |row| row["ref"] }
      expect(refs.first).to eq("2026-11-16_2026-11-29")
      expect(refs).to include(ref)
      expect(data.first["open_for_files"]).to be(false)
      expect(response.parsed_body.dig("meta", "derives_from_schedule")).to be(true)
    end

    it "lists and accepts files for an unanchored weekly period without a pay run" do
      schedule.update!(ends_on: Date.new(2026, 11, 8))
      weekly_schedule = create(:company_pay_schedule, company: company, frequency: "weekly", period_rule: "weekly",
        period_start_weekday: 1, period_anchor_date: nil, effective_on: Date.new(2026, 11, 9))

      weekly_ref = "2026-11-09_2026-11-15"
      get client_base
      expect(response).to have_http_status(:ok)
      expect(response.parsed_body.dig("meta", "derives_from_schedule")).to be(true)
      expect(data).to include(a_hash_including("ref" => weekly_ref, "pay_date" => "2026-11-20", "open_for_files" => true))

      send_package(weekly_ref)
      expect(response).to have_http_status(:created)
      expect(PayrollSubmission.last.period).to have_attributes(
        company_pay_schedule: weekly_schedule, source: "schedule", pay_period_id: nil
      )
    end

    it "refuses periods the schedule does not offer and other companies' periods" do
      get "#{client_base}/2026-11-03_2026-11-16"
      expect(response).to have_http_status(:not_found)
      foreign = PayrollSubmissionPeriod.create!(company: other_company, start_date: pay_period.start_date, end_date: pay_period.end_date, source: "pay_period")
      get "#{client_base}/#{foreign.id}"
      expect(response).to have_http_status(:not_found)
      send_package(foreign.id.to_s)
      expect(response).to have_http_status(:not_found)
      expect(foreign.submissions.count).to eq(0)
    end

    it "keeps a period closed for files until it has ended" do
      future = create(:pay_period, company: company, start_date: Date.new(2026, 11, 16), end_date: Date.new(2026, 11, 29), pay_date: Date.new(2026, 12, 4))
      send_package("#{future.start_date}_#{future.end_date}")
      expect(response).to have_http_status(:unprocessable_entity)
      expect(response.parsed_body["error"]).to include("opens for files on Nov 29")
      expect(PayrollSubmissionPeriod.count).to eq(0)
    end
  end

  describe "sending a package" do
    it "offers a company-scoped Excel change template with the period dates" do
      employee
      foreign_employee
      get "#{client_base}/#{ref}"
      slot = data.dig("intake_descriptor", "files").find { |file| file["portal_role"] == "changes_workbook" }
      expect(slot).to include("template_formats" => [ "xlsx" ], "accept" => [ ".xlsx" ])

      get "#{client_base}/#{ref}/template", params: { file_format: "xlsx" }
      expect(response).to have_http_status(:ok)
      expect(response.headers["Content-Disposition"]).to include("payroll-changes-2026-11-15.xlsx")
      Tempfile.create([ "harbor-finch-changes", ".xlsx" ]) do |file|
        file.binmode
        file.write(response.body)
        file.flush
        xlsx = Roo::Excelx.new(file.path)
        expect(xlsx.sheet("START HERE").row(5)).to eq([ "Company ID", company.id ])
        expect(xlsx.sheet("START HERE").row(9)).to eq([ "Pay date", pay_period.pay_date ])
        expect(xlsx.sheet("EMPLOYEE CHANGES").column(1)).to eq([ "Employee ID", employee.id ])
      end

      as_client(client, other_company)
      get "#{client_base}/#{ref}/template"
      expect(response).to have_http_status(:forbidden)
    end

    it "uses the new portal format and stops submissions from a stale upload form" do
      company.update!(payroll_intake_source_types: %w[mosa_revel cornerstone_workbook], payroll_intake_primary_portal_source: "cornerstone_workbook")
      get "#{client_base}/#{ref}"
      expect(data.dig("intake_descriptor", "key")).to eq("cornerstone_workbook")

      send_package(intake_source_type: "mosa_revel")
      expect(response).to have_http_status(:conflict)
      expect(response.parsed_body["error"]).to include("format changed")
      expect(PayrollSubmission.count).to eq(0)
    end

    it "refuses a legacy .xls file in the change workbook slot" do
      send_package(changes_workbook: synthetic_workbook("changes.xls"))
      expect(response).to have_http_status(:unprocessable_entity)
      expect(response.parsed_body.dig("details", "changes_workbook")).to include(a_string_including(".xlsx"))
    end
    it "saves a complete package as revision 1 without touching payroll or employee records" do
      changes = [
        { kind: "extra_hours", employee_id: employee.id, employee_wage_rate_id: create(:employee_wage_rate, employee: employee).id, regular_hours: "6.5", overtime_hours: "0", note: "Not in Revel" },
        { kind: "owner_pay", employee_id: create(:employee, :salary, company: company, salary_type: "variable").id, amount: "1200" },
        { kind: "paid_leave", employee_id: employee.id, hours: "35" },
        { kind: "new_hire", name: "Synthetic New Hire", starting_wage: "12.50", wage_unit: "hourly", start_date: "2026-11-10" },
        { kind: "wage_change", employee_id: employee.id, new_wage: "13", wage_unit: "hourly" },
        { kind: "deduction", employee_id: employee.id, deduction_action: "continue", description: "Auto insurance", amount: "40" },
        { kind: "direct_deposit_addition", employee_id: employee.id }
      ]
      employee_before = employee.reload.attributes
      expect do
        send_package(changes: with_shown_rates(changes, end_date: pay_period.end_date).to_json, notes: "Thanks!", changes_workbook: synthetic_workbook,
          attachments: [ synthetic_pdf("timesheet.pdf") ], idempotency_key: "send-1")
      end.to change(PayrollSubmission, :count).by(1).and change(ClientDocument, :count).by(3)
        .and change { PortalNotificationEvent.where(event_type: "payroll_submission_sent").count }.by(1)
      expect(response).to have_http_status(:created)
      expect(data).to include("status" => "submitted", "current_revision" => 1, "allowed_actions" => %w[submit message])
      revision = data["submissions"].first
      expect(revision).to include("revision" => 1, "current" => true, "notes" => "Thanks!", "no_changes" => false)
      expect(revision["documents"].map { |d| d["role"] }).to eq(%w[revel_payroll changes_workbook attachment])
      expect(revision["documents"].first).not_to have_key("sha256")
      expect(revision["changes"].map { |c| c["kind"] }).to eq(changes.map { |c| c[:kind] })
      expect(revision["changes"].first).to include("employee_name" => employee.full_name, "hours" => "6.5")
      expect(revision["changes"].second).to include("employee_id" => changes.second[:employee_id], "amount" => "1200.00")
      expect(employee.reload.attributes.except("updated_at")).to eq(employee_before.except("updated_at"))
      expect(pay_period.reload.payroll_items).to be_empty
      period = PayrollSubmissionPeriod.find(data["id"])
      expect(period.pay_period).to eq(pay_period)
      expect(period.status_events.map(&:event)).to eq(%w[submit])
      expect(AuditLog.where(action: "payroll_submissions#create", record_id: period.id).count).to eq(1)
      expect(AuditLogPresenter.new(AuditLog.find_by(action: "payroll_submissions#create")).headline).to eq("#{client.name} sent payroll files for Nov 2–15, 2026 payroll")
    end

    it "records an explicit no-changes package" do
      send_package(no_changes: true)
      expect(response).to have_http_status(:created)
      expect(data["submissions"].first).to include("no_changes" => true, "changes" => [])
      send_package(no_changes: true, changes: [ { kind: "paid_leave", employee_id: employee.id, hours: "8" } ].to_json)
      expect(response).to have_http_status(:unprocessable_entity)
    end

    it "requires exactly one Revel PDF and rejects non-PDF Revel files" do
      post "#{client_base}/#{ref}/submissions", params: { no_changes: true }
      expect(response).to have_http_status(:unprocessable_entity)
      expect(response.parsed_body.dig("details", "revel_payroll")).to eq([ "Attach the Revel payroll PDF" ])
      post "#{client_base}/#{ref}/submissions", params: { no_changes: true, revel_payroll: synthetic_workbook("payroll.xlsx") }
      expect(response).to have_http_status(:unprocessable_entity)
      expect(response.parsed_body.dig("details", "revel_payroll").join).to include("must be a PDF")
      expect(ClientDocument.count).to eq(0)
    end

    it "rejects forged employees, statuses, actors and carried-forward documents" do
      send_package(changes: [ { kind: "paid_leave", employee_id: foreign_employee.id, hours: "8" } ].to_json)
      expect(response).to have_http_status(:unprocessable_entity)
      expect(response.parsed_body.dig("details", "changes.1").join).to include("choose an employee from this company")

      foreign_doc = create(:client_document, company: other_company)
      send_package(keep_document_ids: [ foreign_doc.id ])
      expect(response).to have_http_status(:unprocessable_entity)

      send_package(status: "paid", submitted_by_id: staff.id, acknowledged_by_id: staff.id, revision: 9)
      expect(response).to have_http_status(:created)
      submission = PayrollSubmission.last
      expect([ submission.revision, submission.submitted_by_id, submission.acknowledged_by_id ]).to eq([ 1, client.id, nil ])
      expect(submission.period.status).to eq("submitted")
    end

    it "replays a retry, refuses a reused key and treats an identical package as a duplicate" do
      pdf_bytes = "%PDF-1.4\n% same bytes\n%%EOF\n"
      upload = -> { portal_upload("payroll.pdf", pdf_bytes, "application/pdf") }
      post "#{client_base}/#{ref}/submissions", params: { workbook_choice: "none", revel_payroll: upload.call, no_changes: true, idempotency_key: "k1" }
      expect(response).to have_http_status(:created)
      expect do
        post "#{client_base}/#{ref}/submissions", params: { workbook_choice: "none", revel_payroll: upload.call, no_changes: true, idempotency_key: "k1" }
      end.not_to change(ClientDocument, :count)
      expect(response).to have_http_status(:ok)
      expect(response.parsed_body["outcome"]).to eq("replayed")

      post "#{client_base}/#{ref}/submissions", params: { workbook_choice: "none", revel_payroll: upload.call, no_changes: true, notes: "different", idempotency_key: "k1" }
      expect(response).to have_http_status(:conflict)

      expect do
        post "#{client_base}/#{ref}/submissions", params: { workbook_choice: "none", revel_payroll: upload.call, no_changes: true, idempotency_key: "k2" }
      end.not_to change(PayrollSubmission, :count)
      expect(response.parsed_body["outcome"]).to eq("duplicate")
      expect(data["current_revision"]).to eq(1)
    end

    it "replaces the Revel PDF as a new revision and keeps the earlier one visible" do
      send_package(attachments: [ synthetic_pdf("timesheet.pdf") ], no_changes: true)
      first = data["submissions"].first
      first_revel = first["documents"].first.dig("document", "id")
      attachment = first["documents"].last.dig("document", "id")

      send_package(keep_document_ids: [ attachment ], no_changes: true, based_on_revision: 1)
      expect(response).to have_http_status(:created)
      expect(data["submissions"].map { |s| [ s["revision"], s["current"], s["superseded"] ] }).to eq([ [ 2, true, false ], [ 1, false, true ] ])
      current = data["submissions"].first["documents"]
      expect(current.map { |d| d["role"] }).to eq(%w[revel_payroll attachment])
      expect(current.find { |d| d["role"] == "attachment" }.dig("document", "id")).to eq(attachment)
      expect(ClientDocument.find(first_revel)).to be_present
      expect(data["submissions"].last["documents"].first.dig("document", "id")).to eq(first_revel)

      send_package(based_on_revision: 1, no_changes: true)
      expect(response).to have_http_status(:conflict)
    end

    it "requires the base revision for a correction, but still reports an identical resend as a duplicate" do
      send_package(no_changes: true)
      send_package(no_changes: true, notes: "correction without a base")
      expect(response).to have_http_status(:conflict)
      expect(PayrollSubmission.count).to eq(1)
    end

    it "accepts workbook or link independently of no structured changes and carries both source slots forward" do
      send_package(no_changes: true, workbook_choice: "attach", changes_workbook: synthetic_workbook)
      expect(response).to have_http_status(:created), response.body
      first = data["submissions"].first
      ids = first["documents"].map { |doc| doc.dig("document", "id") }
      post "#{client_base}/#{ref}/submissions", params: { no_changes: true, workbook_choice: "attach", keep_document_ids: ids, based_on_revision: 1, notes: "updated" }
      expect(response).to have_http_status(:created), response.body
      expect(data["submissions"].first["documents"].map { |doc| doc.dig("document", "id") }).to eq(ids)
      expect(data["submissions"].first).to include("workbook_choice" => "attach", "no_changes" => true)
      send_package(no_changes: true, workbook_choice: "link", changes_link_url: "https://example.test/sheet", based_on_revision: 2)
      expect(response).to have_http_status(:created), response.body
      expect(data["submissions"].first).to include("workbook_choice" => "link", "no_changes" => true)
    end

    it "requires exactly one satisfied workbook choice" do
      [ {}, { workbook_choice: "attach" }, { workbook_choice: "link" }, { workbook_choice: "bogus" },
        { workbook_choice: "none", changes_workbook: synthetic_workbook },
        { workbook_choice: "none", changes_link_url: "https://example.test/sheet" },
        { workbook_choice: "link", changes_link_url: "http://example.test/sheet" } ].each do |answers|
        post "#{client_base}/#{ref}/submissions", params: { revel_payroll: synthetic_pdf, no_changes: true, **answers }
        expect(response).to have_http_status(:unprocessable_entity), response.body
        # The same words as the form: the Excel file, never "workbook".
        expect(response.parsed_body["details"].values.flatten.join(" ")).not_to match(/workbook/i)
      end
      expect(PayrollSubmission.count).to eq(0)
      post "#{client_base}/#{ref}/submissions", params: { revel_payroll: synthetic_pdf, no_changes: true }
      expect(response.parsed_body.dig("details", "workbook_choice")).to eq([ "Choose: attach the Excel file, send a link, or no tips or loans this period" ])
      post "#{client_base}/#{ref}/submissions", params: { revel_payroll: synthetic_pdf, no_changes: true, workbook_choice: "none", changes_workbook: synthetic_workbook }
      expect(response.parsed_body.dig("details", "workbook_choice")).to eq([ "Choose exactly one: attach the Excel file, send a link, or no tips or loans" ])
    end

    it "requires changes or an explicit no-changes answer independently of workbook evidence" do
      send_package(no_changes: false)
      expect(response).to have_http_status(:unprocessable_entity)
      expect(response.parsed_body.dig("details", "changes")).to include('Answer "Anything else changed?": choose No, or choose Yes and add what changed.')
      expect(PayrollSubmission.count).to eq(0)
      send_package(no_changes: true)
      expect(response).to have_http_status(:created), response.body
    end

    it "refuses a new Excel attachment even when the old workbook is kept, then accepts a replacement" do
      send_package(changes_workbook: synthetic_workbook)
      ids = data["submissions"].first["documents"].map { |doc| doc.dig("document", "id") }
      post "#{client_base}/#{ref}/submissions", params: { no_changes: true, keep_document_ids: ids, based_on_revision: 1,
        workbook_choice: "attach", attachments: [ synthetic_workbook("corrected.xlsx") ] }
      expect(response).to have_http_status(:unprocessable_entity)
      expect(response.parsed_body.dig("details", "attachment").join).to eq("Is this the tips & loans Excel file? Use it as the tips & loans Excel file, or confirm it is supporting material.")
      expect(PayrollSubmission.count).to eq(1)
      post "#{client_base}/#{ref}/submissions", params: { no_changes: true, keep_document_ids: [ ids.first ], based_on_revision: 1,
        workbook_choice: "attach", changes_workbook: portal_upload("corrected.xlsx", office_zip(extra: { "correction.txt" => "corrected tips" }), "application/vnd.openxmlformats-officedocument.spreadsheetml.sheet") }
      expect(response).to have_http_status(:created), response.body
      expect(data["submissions"].first["documents"].map { |doc| doc["file_name"] }).to include("corrected.xlsx")
      expect(data["submissions"].second["documents"].map { |doc| doc.dig("document", "id") }).to eq(ids)
    end

    it "allows Excel supporting material only with an explicit answer when keeping the workbook" do
      send_package(changes_workbook: synthetic_workbook)
      ids = data["submissions"].first["documents"].map { |doc| doc.dig("document", "id") }
      post "#{client_base}/#{ref}/submissions", params: { no_changes: true, keep_document_ids: ids, based_on_revision: 1,
        workbook_choice: "attach", attachments: [ synthetic_workbook("timesheet.xlsx") ], excel_attachments_supporting: true }
      expect(response).to have_http_status(:created), response.body
      expect(data["submissions"].first["documents"].map { |doc| doc["role"] }).to eq(%w[revel_payroll changes_workbook attachment])
    end

    it "authenticates the client before checking its payroll-file capability" do
      allow_any_instance_of(Api::V1::Client::PayrollSubmissionPeriodsController).to receive(:current_user).and_return(nil)
      get client_base
      expect(response).to have_http_status(:forbidden)
      expect(PayrollSubmission.count).to eq(0)
    end

    it "allows non-MoSa clients to read periods but refuses sending files through the API and service" do
      company.update!(payroll_intake_source_types: [])
      send_package(workbook_choice: "none")
      expect(response).to have_http_status(:forbidden)
      get client_base
      expect(response).to have_http_status(:ok)
      get "#{client_base}/#{ref}"
      expect(response).to have_http_status(:ok)
      expect(data["accepts_files"]).to be(false)
      expect(data["status_label"]).to eq("Messages and drafts")
      expect(data["allowed_actions"]).to eq([ "message" ])
      catalog = PayrollSubmissions::Catalog.new(company: company)
      expect do
        PayrollSubmissions::CreateRevision.new(company: company, actor: client, catalog: catalog,
          entry: catalog.resolve(ref), params: { workbook_choice: "none", revel_payroll: synthetic_pdf }).call
      end.to raise_error(PayrollSubmissions::FileSet::Invalid, /not enabled/)
      expect(PayrollSubmission.count).to eq(0)
    end

    it "retires manual draft posting for non-intake clients too" do
      company.update!(payroll_intake_source_types: [])
      as_staff
      expect do
        post "#{staff_base}/#{ref}/drafts", params: { paycheck_pdf: synthetic_pdf("fixed-pay-draft.pdf"), post: true }
      end.not_to change(PayrollSubmissionDraft, :count)
      expect(response).to have_http_status(:unprocessable_entity)
      expect(response.parsed_body["error"]).to include("preview on the pay run")
    end

    it "still serializes legacy revisions without inventing a no-tips declaration" do
      send_package(workbook_choice: "none")
      PayrollSubmission.last.update_columns(workbook_choice: nil, no_changes: false)
      get "#{client_base}/#{data['id']}"
      expect(response).to have_http_status(:ok)
      expect(data["submissions"].first).to include("workbook_choice" => nil, "no_changes" => false)
    end

    it "removes every stored object when an upload fails part-way through a package" do
      calls = 0
      written = []
      allow_any_instance_of(R2StorageService).to receive(:upload).and_wrap_original do |original, key, *args, **opts|
        calls += 1
        original.call(key, *args, **opts)
        written << key
        raise R2StorageService::UploadError, "connection reset after write" if calls == 2
      end
      send_package(no_changes: true, attachments: [ synthetic_pdf("timesheet.pdf") ])
      expect(response).to have_http_status(:unprocessable_entity)
      expect(written.size).to eq(2)
      expect(written.map { |key| R2StorageService.new.download(key) }).to all(be_nil)
      expect([ ClientDocument.count, PayrollSubmission.count ]).to eq([ 0, 0 ])
    end

    it "keeps submitted files as retained evidence when the client deletes them from the library" do
      send_package(no_changes: true)
      document = ClientDocument.last
      allow_any_instance_of(Api::V1::Client::DocumentsController).to receive(:current_user) { User.find(client.id) }
      allow_any_instance_of(Api::V1::Client::DocumentsController).to receive(:current_company_id).and_return(company.id)
      delete "/api/v1/client/documents/#{document.id}"
      expect(response).to have_http_status(:ok)
      expect(document.reload).to be_archived
    end

    it "rolls back the revision, documents and stored files when the audit write fails" do
      uploaded = []
      allow_any_instance_of(R2StorageService).to receive(:upload).and_wrap_original { |m, key, *args, **opts| uploaded << key; m.call(key, *args, **opts) }
      allow(PayrollSubmissions::Audit).to receive(:record!).and_raise(ActiveRecord::StatementInvalid, "audit unavailable")
      expect do
        send_package(no_changes: true)
      rescue ActiveRecord::StatementInvalid
        nil
      end.not_to change { [ PayrollSubmission.count, ClientDocument.count, PayrollSubmissionStatusEvent.count, PortalNotificationEvent.count ] }
      expect(uploaded).not_to be_empty
      expect(uploaded.map { |key| R2StorageService.new.download(key) }).to all(be_nil)
    end
    # Round 9 review of #720: the revision is saved, so the client sees it with
    # a notice instead of an error a retry would only repeat.
    it "returns the saved revision, and keeps its stored files, when the workbook recheck fails after commit" do
      uploaded = []
      allow_any_instance_of(R2StorageService).to receive(:upload).and_wrap_original { |m, key, *args, **opts| uploaded << key; m.call(key, *args, **opts) }
      expect_any_instance_of(PayrollSubmissions::CreateRevision).to receive(:sent_workbook_notices).and_raise(ActiveRecord::StatementInvalid, "workweek lookup failed")
      expect { send_package(no_changes: true) }.to change(PayrollSubmission, :count).by(1)
      expect(response).to have_http_status(:created), response.body
      expect(response.parsed_body["notices"]).to eq([ PayrollSubmissions::CreateRevision::NOTICES_UNAVAILABLE ])
      expect(uploaded).not_to be_empty
      expect(ClientDocument.where(file_key: uploaded).count).to eq(uploaded.size)
      expect(uploaded.map { |key| R2StorageService.new.download(key) }).to all(be_present)
    end
  end

  describe "staff review" do
    before do
      send_package(no_changes: true)
      as_staff
    end

    let(:period) { PayrollSubmissionPeriod.last }

    it "lists the period for staff with the linked pay run, and acknowledges the exact revision" do
      get staff_base
      expect(data.first).to include("ref" => period.id.to_s, "pay_period_id" => pay_period.id, "unread" => true)

      post "#{staff_base}/#{period.id}/acknowledge", params: { submission_id: period.submissions.first.id }
      expect(response).to have_http_status(:ok)
      expect(data["status"]).to eq("received")
      expect(data["submissions"].first).to include("acknowledged_by_name" => "Dafne Staff")
      expect(data["history"].last).to include("event" => "acknowledge", "actor_name" => "Dafne Staff", "actor_audience" => "staff")
      expect(PortalNotificationEvent.where(event_type: "payroll_submission_acknowledged").count).to eq(1)

      post "#{staff_base}/#{period.id}/acknowledge", params: { submission_id: period.submissions.first.id }
      expect(response).to have_http_status(:ok)
      expect(period.status_events.count).to eq(2)
    end

    it "refuses a stale or forged revision when acknowledging" do
      first = period.submissions.first
      as_client
      send_package(no_changes: true, notes: "corrected", based_on_revision: 1)
      as_staff
      post "#{staff_base}/#{period.id}/acknowledge", params: { submission_id: first.id }
      expect(response).to have_http_status(:conflict)
      other = PayrollSubmissionPeriod.create!(company: other_company, start_date: Date.new(2026, 1, 1), end_date: Date.new(2026, 1, 14), source: "pay_period")
      post "#{staff_base}/#{other.id}/acknowledge", params: { submission_id: first.id }
      expect(response).to have_http_status(:not_found)
    end

    it "marks only the client update that was displayed as seen" do
      shown = period.latest_client_event
      get "#{staff_base}/#{period.id}"
      expect(data["latest_client_event_id"]).to eq(shown.id)
      as_client
      send_package(no_changes: true, notes: "arrived while staff had the page open", based_on_revision: 1)
      as_staff
      post "#{staff_base}/#{period.id}/seen", params: { foreground: true, displayed_event_id: shown.id }
      expect(response).to have_http_status(:no_content)
      get staff_base
      expect(data.first["unread"]).to be(true)
      post "#{staff_base}/#{period.id}/seen", params: { foreground: true, displayed_event_id: period.latest_client_event.id }
      get staff_base
      expect(data.first["unread"]).to be(false)
      post "#{staff_base}/#{period.id}/seen", params: { foreground: true, displayed_event_id: shown.id }
      expect(period.read_receipts.find_by(user: staff).last_seen_event_id).to eq(period.latest_client_event.id)

      post "#{staff_base}/#{period.id}/seen", params: { displayed_event_id: shown.id }
      expect(response).to have_http_status(:unprocessable_entity)
      other = PayrollSubmissionPeriod.create!(company: company, start_date: Date.new(2026, 1, 5), end_date: Date.new(2026, 1, 18), source: "pay_period")
      other_event = other.with_lock { other.transition!("submit", actor: client) }
      post "#{staff_base}/#{period.id}/seen", params: { foreground: true, displayed_event_id: other_event.id }
      expect(response).to have_http_status(:not_found)
    end

    it "retires manual draft uploads, posting, decisions and mark-paid without writing evidence" do
      as_staff
      expect do
        post "#{staff_base}/#{period.id}/drafts", params: { paycheck_pdf: synthetic_pdf }
        expect(response).to have_http_status(:unprocessable_entity)
        post "#{staff_base}/#{period.id}/drafts/123/post"
        expect(response).to have_http_status(:unprocessable_entity)
        post "#{staff_base}/#{period.id}/mark_paid"
        expect(response).to have_http_status(:unprocessable_entity)
        as_client
        post "#{client_base}/#{period.id}/decision", params: { decision: "approve", draft_id: 123 }
        expect(response).to have_http_status(:unprocessable_entity)
      end.not_to change { [ ClientDocument.count, PayrollSubmissionDraft.count, period.status_events.count ] }
    end

    it "keeps earlier posted drafts readable and staff-only drafts hidden" do
      posted = create(:client_document, company: company, uploaded_by: staff, visible_to_client: true)
      hidden = create(:client_document, company: company, uploaded_by: staff, visible_to_client: false)
      period.drafts.create!(company: company, revision: 1, request_fingerprint: "a" * 64, created_by: staff, posted_by: staff,
        posted_at: Time.current, paycheck_document: posted, note: "Earlier shared draft")
      period.drafts.create!(company: company, revision: 2, request_fingerprint: "b" * 64, created_by: staff, paycheck_document: hidden, note: "Internal check")
      as_client
      get "#{client_base}/#{period.id}"
      expect(response).to have_http_status(:ok)
      expect(data["drafts"].map { |draft| draft["revision"] }).to eq([ 1 ])
      expect(data["allowed_actions"]).not_to include("approve", "request_changes")
      expect(response.body).not_to include("Internal check")
      as_staff
      get "#{staff_base}/#{period.id}"
      expect(data["drafts"].size).to eq(2)
      expect(data["allowed_actions"]).not_to include("post_draft", "save_draft", "mark_paid")
    end

    it "shows the pay-run preview decision instead of the earlier manual draft approval" do
      company.update!(client_payroll_approval_required: true)
      ensure_verified_test_tax_years(2026)
      period.update!(status: "approved", pay_period: pay_period)
      period.with_lock { period.transition!("resolve_source", actor: staff, submission: period.current_submission, note: "Synthetic source reviewed") }
      pay_period.update!(status: "calculated")
      create(:payroll_item, company: company, pay_period: pay_period, employee: employee, gross_pay: 100, net_pay: 90)
      pay_period.update!(status: "approved")
      review = PayrollReview::RevisionService.new(pay_period: pay_period, actor: staff).publish!
      as_client
      get "#{client_base}/#{period.id}"
      expect(data["status"]).to eq("draft_ready")
      expect(data["status_label"]).to eq("Payroll preview ready for review")
      PayrollReview::RevisionService.new(pay_period: pay_period, actor: client).request_changes!(revision_id: review.id, note: "Correct the hours")
      get "#{client_base}/#{period.id}"
      expect(data["status"]).to eq("changes_requested")
    end

    %w[draft_ready approved changes_requested paid].each do |original_status|
      it "preserves #{original_status} for an old period with no run" do
        period.update!(status: original_status, pay_period: nil, start_date: "2026-09-01", end_date: "2026-09-15")
        as_client
        get "#{client_base}/#{period.id}"
        expect(data["status"]).to eq(original_status)
        expect(data["status_label"]).to eq(PayrollSubmissionPeriod::STATUS_LABELS.fetch(original_status))
        expect(data["review_pay_period_id"]).to be_nil
      end
    end

    it "preserves paid for a committed then voided linked run" do
      period.update!(status: "paid", pay_period: pay_period)
      pay_period.update_columns(status: "committed", committed_at: Time.current, correction_status: "voided")
      as_client
      get "#{client_base}/#{period.id}"
      expect(data["status"]).to eq("paid")
      expect(data["review_pay_period_id"]).to be_nil
    end

    it "allows corrected source files for a legacy-paid period with an uncommitted live run" do
      period.update!(status: "paid", pay_period: pay_period)
      as_client
      get "#{client_base}/#{period.id}"
      expect(data["allowed_actions"]).to include("submit")
      send_package(notes: "Corrected hours", based_on_revision: period.current_submission.revision, idempotency_key: "legacy-correction")
      expect(response).to have_http_status(:created), response.body
      expect(period.reload.status).to eq("submitted")
    end

    it "derives paid status only from the actual pay run commit" do
      period.update!(status: "paid", pay_period: pay_period)
      as_client
      get "#{client_base}/#{period.id}"
      expect(data["status"]).to eq("in_review")
      # Client approval is off for this company, so no preview will be published.
      expect(data["status_label"]).to eq("Payroll in progress")
      pay_period.update_columns(status: "committed", committed_at: Time.current)
      get "#{client_base}/#{period.id}"
      expect(data["status"]).to eq("paid")
      expect(data["review_pay_period_id"]).to eq(pay_period.id)
      expect(data["allowed_actions"]).to eq([ "message" ])
    end

    it "rejects corrected source files once the linked run is committed" do
      period.update!(status: "paid", pay_period: pay_period)
      pay_period.update_columns(status: "committed", committed_at: Time.current)
      as_client
      expect {
        send_package(notes: "Too late", based_on_revision: period.current_submission.revision, idempotency_key: "post-commit-correction")
      }.not_to change { period.reload.submissions.count }
      expect(response).not_to have_http_status(:created)
      expect(response.status).to be_between(400, 499)
      expect(period.reload.status).to eq("paid")
    end

    it "rolls back an acknowledgement when its audit write fails" do
      allow(PayrollSubmissions::Audit).to receive(:record!).and_raise(ActiveRecord::StatementInvalid, "audit unavailable")
      expect do
        post "#{staff_base}/#{period.id}/acknowledge", params: { submission_id: period.submissions.first.id }
      rescue ActiveRecord::StatementInvalid
        nil
      end.not_to change { [ period.reload.status, period.status_events.count, period.submissions.first.acknowledged_at ] }
    end

    it "keeps period questions in one conversation linked to the period" do
      post "#{staff_base}/#{period.id}/messages", params: { body: "Split of the auto insurance?", idempotency_key: "q1" }
      expect(response).to have_http_status(:created)
      thread_id = response.parsed_body["thread_id"]
      post "#{staff_base}/#{period.id}/messages", params: { body: "Split of the auto insurance?", idempotency_key: "q1" }
      expect(response).to have_http_status(:ok)
      as_client
      post "#{client_base}/#{period.id}/messages", params: { body: "Yes, they continue." }
      expect(response.parsed_body["thread_id"]).to eq(thread_id)
      expect(period.reload.client_portal_thread.messages.count).to eq(2)
      get "#{client_base}/#{period.id}"
      expect(data["thread_id"]).to eq(thread_id)
    end

    it "lets a client start a period-linked conversation with attachments via the period message endpoint" do
      doc = ClientDocument.create!(
        company: company, uploaded_by: client, title: "Period note", file_name: "note.pdf",
        content_type: "application/pdf", file_size: 100, file_key: "test/period-note.pdf",
        category: "misc", visible_to_client: true, scan_status: "clean"
      )
      as_client
      post "#{client_base}/#{period.id}/messages", params: {
        body: "Attached our adjustment memo.", document_ids: [ doc.id ], idempotency_key: "attach-1"
      }
      expect(response).to have_http_status(:created)
      thread_id = response.parsed_body["thread_id"]
      expect(period.reload.client_portal_thread_id).to eq(thread_id)
      expect(response.parsed_body.dig("data", "documents").map { |d| d["id"] }).to eq([ doc.id ])
      post "#{client_base}/#{period.id}/messages", params: {
        body: "Attached our adjustment memo.", document_ids: [ doc.id ], idempotency_key: "attach-1"
      }
      expect(response).to have_http_status(:ok)
      expect(period.client_portal_thread.messages.count).to eq(1)
    end
  end

  describe "Client Inbox" do
    before do
      allow_any_instance_of(Api::V1::Admin::ClientInboxController).to receive(:current_user) { User.find(staff.id) }
    end

    it "shows new submissions and approvals as waiting staff work, without listing the files separately" do
      send_package(no_changes: true, attachments: [ synthetic_pdf("timesheet.pdf") ])
      period = PayrollSubmissionPeriod.last
      get "/api/v1/admin/client_inbox", params: { status: "all" }
      rows = response.parsed_body["data"]
      expect(rows.map { |r| r["kind"] }).to eq([ "payroll_submission" ])
      expect(rows.first).to include("id" => period.id, "title" => "Payroll Nov 2–15, 2026", "waiting" => true, "unread" => true, "sender_name" => client.name)

      as_staff
      post "#{staff_base}/#{period.id}/seen", params: { foreground: true, displayed_event_id: period.latest_client_event.id }
      expect(response).to have_http_status(:no_content)
      get "/api/v1/admin/client_inbox", params: { status: "all" }
      expect(response.parsed_body["data"].first).to include("unread" => false, "waiting" => true)
      post "#{staff_base}/#{period.id}/acknowledge", params: { submission_id: period.submissions.first.id }
      # Confirmed is not done: the files wait until they are in a payroll or set aside.
      get "/api/v1/admin/client_inbox/counts"
      expect(response.parsed_body.dig("data", "waiting_payroll")).to eq(1)
      get "/api/v1/admin/client_inbox", params: { status: "all" }
      expect(response.parsed_body["data"].first).to include("waiting" => true, "state_label" => "Received · not in a payroll yet")
    end
  end
  describe "every-period defaults" do
    let!(:owner) { create(:employee, :salary, company: company, salary_type: "variable", pay_rate: 0) }
    let!(:default) { PayrollStandingChange.create!(company: company, employee: owner, kind: "owner_pay", required: true) }

    it "offers blank per-person defaults, refuses omission, and records a filled default as a change" do
      get "#{client_base}/#{ref}"
      expect(response).to have_http_status(:ok)
      expect(data.fetch("standing_changes").sole).to include("standing_change_id" => default.id, "employee_id" => owner.id)
      expect(data.fetch("standing_changes").sole).not_to have_key("amount")
      send_package(no_changes: true)
      expect(response).to have_http_status(:unprocessable_entity)
      send_package(changes: [ { kind: "owner_pay", standing_change_id: default.id, employee_id: owner.id, amount: "4500.00" } ].to_json)
      expect(response).to have_http_status(:created), response.body
      expect(data.fetch("submissions").first.fetch("changes").sole).to include("amount" => "4500.00")
      expect(PayrollItem.count).to eq(0)
    end

    it "hides unavailable mappings from clients while flagging them to staff" do
      send_package(changes: [ { kind: "owner_pay", standing_change_id: default.id, employee_id: owner.id, amount: "10" } ].to_json)
      expect(response).to have_http_status(:created)
      owner.update!(status: "inactive")
      get "#{client_base}/#{ref}"
      expect(data.fetch("standing_changes")).to be_empty
      expect(data.fetch("submissions").first.fetch("changes").sole).not_to have_key("availability_error")
      as_staff
      get "#{staff_base}/#{ref}"
      expect(data.fetch("standing_changes").sole.fetch("availability_error")).to include("inactive")
      expect(data.fetch("submissions").first.fetch("changes").sole.fetch("availability_error")).to include("inactive")
    end

    it "records configured values independently of No changes and preserves explicit none" do
      row = { kind: "owner_pay", standing_change_id: default.id, employee_id: owner.id }
      send_package(no_changes: true, changes: [ row.merge(amount: "1") ].to_json)
      expect(response).to have_http_status(:created), response.body
      send_package(no_changes: true, based_on_revision: 1, changes: [ row.merge(skipped: true) ].to_json)
      expect(response).to have_http_status(:created), response.body
      expect(data.fetch("submissions").first).to include("no_changes" => true, "changes" => [ include("skipped" => true) ])
      expect(default.reload).to be_active
    end
  end

  describe "organization transfer between authorization and lock acquisition" do
    it "returns 409 organization_changed with zero persisted submission or document rows and discards uploaded files" do
      destination_org = create(:organization)
      discard_called = false
      allow_any_instance_of(PayrollSubmissions::FileSet).to receive(:upload!).and_wrap_original do |original, *args|
        result = original.call(*args)
        Company.where(id: company.id).update_all(organization_id: destination_org.id)
        result
      end
      allow_any_instance_of(PayrollSubmissions::FileSet).to receive(:discard!).and_wrap_original do |original, *args|
        discard_called = true
        original.call(*args)
      end

      expect do
        send_package(workbook_choice: "none")
      end.not_to change {
        [ PayrollSubmission.count, PayrollSubmissionPeriod.count, PayrollSubmissionDocument.count, ClientDocument.count ]
      }

      expect(response).to have_http_status(:conflict)
      expect(response.parsed_body.fetch("code")).to eq("organization_changed")
      expect(discard_called).to be(true)
    end

    it "forwards the request-bound organization_id to CreateRevision when the company lookup sees the new organization" do
      destination_org = create(:organization)
      observed_company_org_id = nil
      allow_any_instance_of(Api::V1::Client::PayrollSubmissionPeriodsController).to receive(:set_period_entry).and_wrap_original do |original, *args|
        result = original.call(*args)
        Company.where(id: company.id).update_all(organization_id: destination_org.id)
        result
      end
      allow(PayrollSubmissions::CreateRevision).to receive(:new).and_wrap_original do |original, **kwargs|
        observed_company_org_id = kwargs.fetch(:company).organization_id
        original.call(**kwargs)
      end

      expect do
        send_package(workbook_choice: "none")
      end.not_to change {
        [ PayrollSubmission.count, PayrollSubmissionPeriod.count, PayrollSubmissionDocument.count, ClientDocument.count ]
      }

      expect(observed_company_org_id).to eq(destination_org.id)
      expect(response).to have_http_status(:conflict)
      expect(response.parsed_body.fetch("code")).to eq("organization_changed")
    end

    it "returns 409 organization_changed on admin seen with unchanged read receipts and audit logs" do
      send_package(workbook_choice: "none")
      expect(response).to have_http_status(:created)
      period = PayrollSubmissionPeriod.last
      destination_org = create(:organization)

      as_staff
      allow_any_instance_of(Api::V1::Admin::PayrollSubmissionPeriodsController).to receive(:set_period_entry).and_wrap_original do |original, *args|
        result = original.call(*args)
        Company.where(id: company.id).update_all(organization_id: destination_org.id)
        result
      end

      expect do
        post "#{staff_base}/#{period.id}/seen", params: { foreground: true, displayed_event_id: period.latest_client_event.id }
      end.not_to change {
        [
          PayrollSubmissionPeriodReadReceipt.count,
          period.read_receipts.where(user_id: staff.id).pluck(:last_seen_event_id, :seen_at),
          AuditLog.count
        ]
      }

      expect(response).to have_http_status(:conflict)
      expect(response.parsed_body.fetch("code")).to eq("organization_changed")
    end
  end
end
