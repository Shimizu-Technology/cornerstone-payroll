# frozen_string_literal: true

require "rails_helper"

RSpec.describe "Api::V1::Admin::AgencyNotices", type: :request do
  include UploadScanHelpers
  include ActiveSupport::Testing::TimeHelpers

  let!(:organization) { create(:organization, status: "active") }
  let!(:other_organization) { create(:organization, status: "active") }
  let!(:company_a) { create(:company, organization: organization, name: "Pacific Crest Builders") }
  let!(:company_b) { create(:company, organization: organization, name: "Pacific Bakery LLC") }
  let!(:demo_company) do
    create(
      :company,
      organization: organization,
      name: "Coral Reef Demo Co",
      payroll_environment: "live",
      demo: true,
      test_workspace_manifest: { "version" => 1, "purpose" => "demo", "demo_fixture_key" => "agency-notice-demo" }
    )
  end
  let!(:practice_copy) do
    create(
      :company,
      organization: organization,
      name: "Pacific Crest Practice Sandbox",
      payroll_environment: "migration_rehearsal",
      migration_source_company: company_a,
      migration_rehearsal_status: "ready",
      test_workspace_purpose: "sandbox",
      test_workspace_expires_at: 7.days.from_now
    )
  end
  let!(:foreign_company) { create(:company, organization: other_organization, name: "Other Org Client") }

  let!(:org_admin) { create(:user, role: :org_admin, organization: organization, company: company_a, name: "Admin Operator") }
  let!(:accountant) { create(:user, role: :accountant, organization: organization, company: company_a, name: "Assigned Accountant") }
  let!(:client_user) { create(:user, :with_client_assignment, role: :client, organization: organization, company: company_a, name: "Client Manager") }
  let!(:foreign_admin) { create(:user, role: :org_admin, organization: other_organization, company: foreign_company) }

  let(:fixture_path) { Rails.root.join("spec/fixtures/files/client_portal_upload.txt") }

  around { |example| travel_to(Time.utc(2026, 12, 10, 2, 0, 0)) { example.run } } # 2026-12-10 12:00 ChST

  before do
    FileUtils.rm_rf(R2StorageService::LOCAL_STORAGE_ROOT)
    create(:company_assignment, user: accountant, company: company_a)
    ModuleSwitch.turn_on!(company_a, AgencyNotice::SWITCH_KEY, actor: org_admin, expected_id: nil)
    ModuleSwitch.turn_on!(company_b, AgencyNotice::SWITCH_KEY, actor: org_admin, expected_id: nil)
    ModuleSwitch.turn_on_for_demo!(demo_company, AgencyNotice::SWITCH_KEY, actor: org_admin, expected_id: nil)
    act_as(org_admin)
  end

  def act_as(user, company_id: nil)
    @acting_user = user
    @acting_company_id = company_id || user.company_id
    allow_any_instance_of(Api::V1::Admin::AgencyNoticesController).to receive(:current_user) { User.find(@acting_user.id) }
    allow_any_instance_of(Api::V1::Admin::ClientDocumentsController).to receive(:current_user) { User.find(@acting_user.id) }
    allow_any_instance_of(Api::V1::Admin::ClientDocumentsController).to receive(:current_company_id) { @acting_company_id }
    allow_any_instance_of(Api::V1::Client::DocumentsController).to receive(:current_user) { User.find(@acting_user.id) }
    allow_any_instance_of(Api::V1::Client::DocumentsController).to receive(:current_user_id) { @acting_user.id }
    allow_any_instance_of(Api::V1::Client::DocumentsController).to receive(:current_company_id) { @acting_company_id }
  end

  def upload_file
    Rack::Test::UploadedFile.new(fixture_path, "text/plain")
  end

  describe "strict client isolation (403 on admin notices, 404 on staff-only tax_notice documents)" do
    it "forbids client users from every /api/v1/admin/agency_notices endpoint and hides staff-only tax_notice files from client documents" do
      post "/api/v1/admin/agency_notices", params: {
        company_id: company_a.id,
        agency: "irs",
        notice_code: "CP161",
        title: "Form 941 balance due",
        tax_year: 2026,
        quarter: 3,
        notice_date: "2026-12-01",
        received_on: "2026-12-05",
        response_due_on: "2026-12-20"
      }
      expect(response).to have_http_status(:created), response.body
      notice_id = response.parsed_body.dig("data", "id")

      post "/api/v1/admin/agency_notices/#{notice_id}/documents", params: {
        file: upload_file,
        title: "IRS CP161 Scan",
        role: "notice_copy"
      }
      expect(response).to have_http_status(:created), response.body
      doc_id = response.parsed_body.dig("data", "documents", 0, "client_document_id")
      doc = ClientDocument.find(doc_id)
      expect(doc).to have_attributes(category: "tax_notice", visible_to_client: false, evidence_retained: true)

      # Switch to client user for company_a
      act_as(client_user, company_id: company_a.id)

      get "/api/v1/admin/agency_notices"
      expect(response).to have_http_status(:forbidden)

      post "/api/v1/admin/agency_notices", params: { company_id: company_a.id, agency: "irs", notice_code: "CP161", title: "Test", notice_date: "2026-12-01", received_on: "2026-12-05" }
      expect(response).to have_http_status(:forbidden)

      get "/api/v1/admin/agency_notices/#{notice_id}"
      expect(response).to have_http_status(:forbidden)

      patch "/api/v1/admin/agency_notices/#{notice_id}", params: { status: "in_progress" }
      expect(response).to have_http_status(:forbidden)

      post "/api/v1/admin/agency_notices/#{notice_id}/notes", params: { note: "Client note" }
      expect(response).to have_http_status(:forbidden)

      post "/api/v1/admin/agency_notices/#{notice_id}/documents", params: { client_document_id: doc_id }
      expect(response).to have_http_status(:forbidden)

      delete "/api/v1/admin/agency_notices/#{notice_id}/documents/#{doc_id}"
      expect(response).to have_http_status(:forbidden)

      get "/api/v1/admin/agency_notices/#{notice_id}/documents/#{doc_id}/download"
      expect(response).to have_http_status(:forbidden)

      # Client Documents endpoints must NOT expose or enumerate the staff-only tax_notice file
      get "/api/v1/client/documents"
      expect(response).to have_http_status(:ok)
      expect(response.parsed_body.fetch("data").map { |d| d["id"] }).not_to include(doc_id)

      get "/api/v1/client/documents/#{doc_id}/download"
      expect(response).to have_http_status(:not_found)

      get "/api/v1/client/documents/#{doc_id}/preview"
      expect(response).to have_http_status(:not_found)

      delete "/api/v1/client/documents/#{doc_id}"
      expect(response).to have_http_status(:not_found)
    end
  end

  describe "firm-wide cross-company queue, ChST urgency sorting, ET cutoff, demo exclusion, and filters (J1.3)" do
    it "sorts overdue then soonest ChST deadline, flags IRS/SSA ET cutoff, badges demos while excluding them from live overdue counters, and filters cleanly" do
      today_chst = PayrollBusinessClock.today # 2026-12-10
      service = AgencyNotices::NoticeService.new(actor: org_admin)

      overdue_irs = service.create!(
        company: company_a,
        attributes: {
          agency: "irs",
          notice_code: "CP161",
          title: "Form 941 Q2 overdue notice",
          tax_year: 2026,
          quarter: 2,
          notice_date: today_chst - 20,
          received_on: today_chst - 15,
          response_due_on: today_chst - 3,
          assigned_to_id: accountant.id
        }
      )
      due_soon_drt = service.create!(
        company: company_b,
        attributes: {
          agency: "guam_drt",
          notice_code: "DRT-W1",
          title: "Guam W-1 income tax withheld inquiry",
          tax_year: 2026,
          quarter: 3,
          notice_date: today_chst - 10,
          received_on: today_chst - 5,
          response_due_on: today_chst + 2
        }
      )
      later_ssa = service.create!(
        company: company_a,
        attributes: {
          agency: "ssa",
          notice_code: "CAWR-2026",
          title: "W-2GU wage mismatch",
          tax_year: 2026,
          notice_date: today_chst - 5,
          received_on: today_chst - 1,
          response_due_on: today_chst + 20,
          assigned_to_id: org_admin.id
        }
      )
      demo_overdue = service.create!(
        company: demo_company,
        attributes: {
          agency: "irs",
          notice_code: "CP210",
          title: "Demo Form 941 overdue notice",
          notice_date: today_chst - 15,
          received_on: today_chst - 10,
          response_due_on: today_chst - 5
        }
      )
      resolved_notice = service.create!(
        company: company_a,
        attributes: {
          agency: "guam_dol",
          notice_code: "DOL-1",
          title: "Guam DOL wage verification",
          notice_date: today_chst - 30,
          received_on: today_chst - 25,
          response_due_on: today_chst - 10
        }
      )
      service.update!(
        notice: resolved_notice,
        attributes: {
          status: "resolved",
          disposition: "resolved_no_balance",
          resolution_summary: "Verified payroll register submitted",
          lock_version: resolved_notice.lock_version
        }
      )

      get "/api/v1/admin/agency_notices"
      expect(response).to have_http_status(:ok), response.body
      body = response.parsed_body

      # Urgency ordering: overdue oldest first (demo -5d, irs -3d), then due soon (+2d), then later (+20d), then closed
      expect(body.fetch("data").map { |r| r["id"] }).to eq([
        demo_overdue.id,
        overdue_irs.id,
        due_soon_drt.id,
        later_ssa.id,
        resolved_notice.id
      ])

      # Live summary counters exclude demo_overdue!
      expect(body.fetch("summary")).to eq(
        "overdue_count" => 1,
        "due_soon_count" => 1,
        "open_count" => 3,
        "demo_open_count" => 1
      )

      rows_by_id = body.fetch("data").index_by { |r| r["id"] }
      expect(rows_by_id[demo_overdue.id]["is_demo"]).to be(true)
      expect(rows_by_id[overdue_irs.id]["is_demo"]).to be(false)
      expect(rows_by_id[overdue_irs.id]["overdue"]).to be(true)
      expect(rows_by_id[overdue_irs.id]["eastern_time_cutoff_warning"]).to be(true)
      expect(rows_by_id[overdue_irs.id]["eastern_time_cutoff_message"]).to include("Eastern Time")
      expect(rows_by_id[later_ssa.id]["eastern_time_cutoff_warning"]).to be(true)
      expect(rows_by_id[due_soon_drt.id]["eastern_time_cutoff_warning"]).to be(false)
      expect(rows_by_id[due_soon_drt.id]["routing_warning"]).to be(false)
      expect(rows_by_id[resolved_notice.id]["eastern_time_cutoff_warning"]).to be(false)
      expect(body.dig("meta", "eligible_companies").map { |c| c["id"] }).not_to include(practice_copy.id)

      # Filter by agency
      get "/api/v1/admin/agency_notices", params: { agency: "guam_drt" }
      expect(response.parsed_body.fetch("data").map { |r| r["id"] }).to eq([ due_soon_drt.id ])

      # Filter by unassigned
      get "/api/v1/admin/agency_notices", params: { assigned_to_id: "unassigned", status: "active" }
      expect(response.parsed_body.fetch("data").map { |r| r["id"] }).to contain_exactly(due_soon_drt.id, demo_overdue.id)

      # Filter by company & search
      get "/api/v1/admin/agency_notices", params: { company_id: company_a.id, search: "CAWR" }
      expect(response.parsed_body.fetch("data").map { |r| r["id"] }).to eq([ later_ssa.id ])

      # Accountant only sees assigned company_a
      act_as(accountant, company_id: company_a.id)
      get "/api/v1/admin/agency_notices"
      expect(response).to have_http_status(:ok)
      expect(response.parsed_body.fetch("data").map { |r| r["company_id"] }.uniq).to eq([ company_a.id ])
    end
  end

  describe "non-blocking Payroll-vs.-Tax routing warning, lifecycle, optimistic locking, and assignees endpoint" do
    it "allows saving combined letters with routing_warning=true, tracks full lifecycle, and enforces optimistic locking" do
      post "/api/v1/admin/agency_notices", params: {
        company_id: company_a.id,
        agency: "irs",
        notice_code: "CP2000",
        title: "1120-S CP2000 combined notice",
        tax_year: 2026,
        notice_date: "2026-12-01",
        received_on: "2026-12-04",
        assigned_to_id: accountant.id
      }
      expect(response).to have_http_status(:created), response.body
      notice = response.parsed_body.fetch("data")
      expect(notice["routing_warning"]).to be(true)
      expect(notice["routing_warning_message"]).to include("Cornerstone Tax")
      expect(notice["events"].map { |e| e["event_type"] }).to eq(%w[created assigned])

      # Add note
      post "/api/v1/admin/agency_notices/#{notice['id']}/notes", params: { note: "Cross-referenced in Cornerstone Tax." }
      expect(response).to have_http_status(:created)

      # Mark response_sent with receipt reference
      patch "/api/v1/admin/agency_notices/#{notice['id']}", params: {
        status: "response_sent",
        receipt_reference: "IRS-EFX-9901",
        lock_version: notice["lock_version"]
      }
      expect(response).to have_http_status(:ok)
      updated = response.parsed_body.fetch("data")
      expect(updated["status"]).to eq("response_sent")
      expect(updated["receipt_reference"]).to eq("IRS-EFX-9901")

      # Stale lock_version -> 409 Conflict
      patch "/api/v1/admin/agency_notices/#{notice['id']}", params: {
        status: "in_progress",
        lock_version: notice["lock_version"]
      }
      expect(response).to have_http_status(:conflict)

      # Resolving without disposition -> 422
      patch "/api/v1/admin/agency_notices/#{notice['id']}", params: {
        status: "resolved",
        lock_version: updated["lock_version"]
      }
      expect(response).to have_http_status(:unprocessable_content)

      # Resolving with disposition -> 200
      patch "/api/v1/admin/agency_notices/#{notice['id']}", params: {
        status: "resolved",
        disposition: "routed_to_tax",
        resolution_summary: "Payroll portion cleared; tax portion tracked in Cornerstone Tax",
        lock_version: updated["lock_version"]
      }
      expect(response).to have_http_status(:ok)
      resolved = response.parsed_body.fetch("data")
      expect(resolved["disposition"]).to eq("routed_to_tax")
      expect(resolved["resolved_by_id"]).to eq(org_admin.id)

      # Reopen -> 200 and clears disposition while keeping resolved event in append-only history
      patch "/api/v1/admin/agency_notices/#{notice['id']}", params: {
        status: "in_progress",
        note: "Agency sent follow-up",
        lock_version: resolved["lock_version"]
      }
      expect(response).to have_http_status(:ok)
      reopened = response.parsed_body.fetch("data")
      expect(reopened["disposition"]).to be_nil
      expect(reopened["events"].map { |e| e["event_type"] }).to eq(%w[created assigned note_added response_recorded resolved reopened])

      # Assignees endpoint returns only eligible staff via CompanyStaffAccess
      expired_staff = create(:user, role: :accountant, organization: organization, company: company_a, name: "Expired Staff")
      create(:company_assignment, user: expired_staff, company: company_a, expires_at: 1.minute.ago)

      get "/api/v1/admin/agency_notices/assignees", params: { company_id: company_a.id }
      expect(response).to have_http_status(:ok)
      assignee_ids = response.parsed_body.fetch("data").map { |u| u["id"] }
      expect(assignee_ids).to include(org_admin.id, accountant.id)
      expect(assignee_ids).not_to include(client_user.id, expired_staff.id, foreign_admin.id)
    end
  end

  describe "retained proof history, unlinking, and switch-off read/download access" do
    it "preserves unlinked and uploaded proof documents against deletion/archival and keeps history & downloads working after switch-off" do
      # Create a client-uploaded document in company_a
      client_doc = create(
        :client_document,
        company: company_a,
        uploaded_by: client_user,
        title: "Client Scan of IRS Letter",
        category: "misc",
        visible_to_client: true,
        scan_status: "clean",
        file_name: "client_letter.txt",
        content_type: "text/plain"
      )
      R2StorageService.new.upload(client_doc.file_key, StringIO.new("client letter bytes"), content_type: "text/plain")

      post "/api/v1/admin/agency_notices", params: {
        company_id: company_a.id,
        agency: "irs",
        notice_code: "LTR 2645C",
        title: "Interim response letter for Form 941",
        tax_year: 2026,
        quarter: 1,
        notice_date: "2026-12-01",
        received_on: "2026-12-03"
      }
      expect(response).to have_http_status(:created)
      notice_id = response.parsed_body.dig("data", "id")

      # Upload new staff-only tax_notice file
      post "/api/v1/admin/agency_notices/#{notice_id}/documents", params: {
        file: upload_file,
        title: "Staff Response Packet",
        role: "response_packet"
      }
      expect(response).to have_http_status(:created)
      uploaded_doc_id = response.parsed_body.dig("data", "documents", 0, "client_document_id")

      # Link existing client-uploaded document
      post "/api/v1/admin/agency_notices/#{notice_id}/documents", params: {
        client_document_id: client_doc.id,
        role: "notice_copy"
      }
      expect(response).to have_http_status(:created)
      expect(client_doc.reload.evidence_retained).to be(true)

      # Unlink the client document from active links
      delete "/api/v1/admin/agency_notices/#{notice_id}/documents/#{client_doc.id}", params: { note: "Superseded scan" }
      expect(response).to have_http_status(:ok)
      detail = response.parsed_body.fetch("data")
      expect(detail["documents"].map { |d| d["client_document_id"] }).to eq([ uploaded_doc_id ])
      expect(detail["proof_history_documents"].map { |d| [ d["client_document_id"], d["active"] ] }).to contain_exactly(
        [ uploaded_doc_id, true ],
        [ client_doc.id, false ]
      )

      # Unlinked document STILL cannot be deleted or archived via ClientDocumentsController
      delete "/api/v1/admin/client_documents/#{client_doc.id}"
      expect(response).to have_http_status(:unprocessable_content)

      # Turn payroll.filing_corrections_and_notices OFF for company_a
      activation = CompanyModuleSwitch.open.find_by!(company: company_a, key: AgencyNotice::SWITCH_KEY)
      ModuleSwitch.turn_off!(company_a, AgencyNotice::SWITCH_KEY, actor: org_admin, expected_id: activation.id, reason: "Testing switch-off retention")

      # Mutations are blocked when switch is OFF
      post "/api/v1/admin/agency_notices", params: {
        company_id: company_a.id,
        agency: "irs",
        notice_code: "CP161",
        title: "Blocked after switch off",
        notice_date: "2026-12-01",
        received_on: "2026-12-03"
      }
      expect(response).to have_http_status(:forbidden)

      patch "/api/v1/admin/agency_notices/#{notice_id}", params: { status: "in_progress" }
      expect(response).to have_http_status(:forbidden)

      post "/api/v1/admin/agency_notices/#{notice_id}/notes", params: { note: "Should be blocked" }
      expect(response).to have_http_status(:forbidden)

      # Read queue, detail, and BOTH active + historically unlinked proof downloads STILL work when switch is OFF!
      get "/api/v1/admin/agency_notices"
      expect(response).to have_http_status(:ok)
      expect(response.parsed_body.fetch("data").map { |r| r["id"] }).to include(notice_id)

      get "/api/v1/admin/agency_notices/#{notice_id}"
      expect(response).to have_http_status(:ok)
      expect(response.parsed_body.dig("data", "module_enabled")).to be(false)
      expect(response.parsed_body.dig("data", "proof_history_documents").size).to eq(2)

      # Download unlinked historical proof document after switch-off
      expect do
        get "/api/v1/admin/agency_notices/#{notice_id}/documents/#{client_doc.id}/download"
      end.to change { AuditLog.where(action: "agency_notices#download_document", event_category: "document_access").count }.by(1)
      expect(response).to have_http_status(:ok)
      expect(response.headers["Cache-Control"]).to eq("private, no-store")
      expect(response.body).to eq("client letter bytes")

      # Download active proof document after switch-off
      get "/api/v1/admin/agency_notices/#{notice_id}/documents/#{uploaded_doc_id}/download"
      expect(response).to have_http_status(:ok)
      expect(response.headers["Cache-Control"]).to eq("private, no-store")

      # Even after switch-off, retained proof document STILL refuses delete/archive!
      delete "/api/v1/admin/client_documents/#{uploaded_doc_id}"
      expect(response).to have_http_status(:unprocessable_content)
    end

    it "pairs unlinked proof_history_documents with the latest attach/unlink role after reattachment" do
      client_doc = create(
        :client_document,
        company: company_a,
        uploaded_by: client_user,
        title: "Reclassified Agency Letter",
        category: "misc",
        visible_to_client: true,
        scan_status: "clean",
        file_name: "reclassified.txt",
        content_type: "text/plain"
      )

      post "/api/v1/admin/agency_notices", params: {
        company_id: company_a.id,
        agency: "irs",
        notice_code: "CP161",
        title: "Role reclassification history check",
        tax_year: 2026,
        quarter: 1,
        notice_date: "2026-12-01",
        received_on: "2026-12-03"
      }
      expect(response).to have_http_status(:created)
      notice_id = response.parsed_body.dig("data", "id")

      # Attach with role A (notice_copy), unlink, reattach with role B (response_packet), unlink again
      post "/api/v1/admin/agency_notices/#{notice_id}/documents", params: {
        client_document_id: client_doc.id,
        role: "notice_copy"
      }
      expect(response).to have_http_status(:created)

      delete "/api/v1/admin/agency_notices/#{notice_id}/documents/#{client_doc.id}", params: { note: "Wrong initial role" }
      expect(response).to have_http_status(:ok)

      post "/api/v1/admin/agency_notices/#{notice_id}/documents", params: {
        client_document_id: client_doc.id,
        role: "response_packet"
      }
      expect(response).to have_http_status(:created)

      travel 1.minute
      second_unlinked_at = Time.current
      delete "/api/v1/admin/agency_notices/#{notice_id}/documents/#{client_doc.id}", params: { note: "Superseded response packet" }
      expect(response).to have_http_status(:ok)

      get "/api/v1/admin/agency_notices/#{notice_id}"
      expect(response).to have_http_status(:ok)
      body = response.parsed_body.fetch("data")
      unlinked_times = body.fetch("events").select { |e| e["event_type"] == "document_unlinked" }.map { |e| e["occurred_at"] }
      expect(unlinked_times.uniq.size).to eq(2)
      proof_entry = body.fetch("proof_history_documents").find { |d| d["client_document_id"] == client_doc.id }
      expect(proof_entry).to include(
        "active" => false,
        "role" => "response_packet",
        "last_unlinked_at" => second_unlinked_at.iso8601
      )
      expect(proof_entry["last_unlinked_at"]).to eq(unlinked_times.max)
    end
  end

  describe "security, optimistic locking, atomic upload, action authorization, and pagination" do
    it "rejects cross-firm X-Organization-Id headers even for super_admin and denies show/download when company transfers firms" do
      super_admin = create(:user, role: :super_admin, organization: organization, company: company_a, name: "Platform Super Admin")
      notice = AgencyNotices::NoticeService.new(actor: org_admin).create!(
        company: company_a,
        attributes: {
          agency: "irs",
          notice_code: "CP161",
          title: "Firm isolation notice",
          notice_date: "2026-12-01",
          received_on: "2026-12-03"
        }
      )
      link = AgencyNotices::NoticeService.new(actor: org_admin).upload_document!(
        notice: notice,
        file: upload_file,
        title: "Confidential Proof",
        role: "notice_copy"
      )

      act_as(super_admin, company_id: company_a.id)
      get "/api/v1/admin/agency_notices", headers: { "X-Organization-Id" => other_organization.id.to_s }
      expect(response).to have_http_status(:forbidden)

      get "/api/v1/admin/agency_notices/#{notice.id}", headers: { "X-Organization-Id" => other_organization.id.to_s }
      expect(response).to have_http_status(:forbidden)

      # Own organization header is allowed
      get "/api/v1/admin/agency_notices/#{notice.id}", headers: { "X-Organization-Id" => organization.id.to_s }
      expect(response).to have_http_status(:ok)

      # Simulate company transferred to another organization: show and download must both deny (404) and never stream bytes
      company_a.update_columns(organization_id: other_organization.id)

      get "/api/v1/admin/agency_notices/#{notice.id}"
      expect(response).to have_http_status(:not_found)

      get "/api/v1/admin/agency_notices/#{notice.id}/documents/#{link.client_document_id}/download"
      expect(response).to have_http_status(:not_found)
    end

    it "refuses downloading a proof document whose scan_status is blocked" do
      notice = AgencyNotices::NoticeService.new(actor: org_admin).create!(
        company: company_a,
        attributes: {
          agency: "irs",
          notice_code: "CP161",
          title: "Scan check notice",
          notice_date: "2026-12-01",
          received_on: "2026-12-03"
        }
      )
      link = AgencyNotices::NoticeService.new(actor: org_admin).upload_document!(
        notice: notice,
        file: upload_file,
        title: "Initially Clean Proof",
        role: "notice_copy"
      )
      link.client_document.update_columns(scan_status: "infected")

      get "/api/v1/admin/agency_notices/#{notice.id}/documents/#{link.client_document_id}/download"
      expect(response).to have_http_status(:unprocessable_content)
    end

    it "commits upload atomically and cleans up only unreferenced R2 keys on transaction failure without ever deleting a committed document blob" do
      notice = AgencyNotices::NoticeService.new(actor: org_admin).create!(
        company: company_a,
        attributes: {
          agency: "irs",
          notice_code: "CP161",
          title: "Atomic upload notice",
          notice_date: "2026-12-01",
          received_on: "2026-12-03"
        }
      )

      storage = R2StorageService.new
      uploaded_keys = []
      allow(R2StorageService).to receive(:new).and_return(storage)
      allow(storage).to receive(:upload).and_wrap_original do |orig, key, *args, **kwargs|
        uploaded_keys << key
        orig.call(key, *args, **kwargs)
      end

      # Simulate failure inside the atomic transaction (e.g., write access revoked right after upload)
      expect do
        AgencyNotices::NoticeService.new(actor: org_admin).upload_document!(
          notice: notice,
          file: upload_file,
          title: "Rolled Back Proof",
          role: "notice_copy"
        ) { raise Api::V1::Admin::AgencyNoticesController::CompanyWriteAccessChanged }
      end.to raise_error(Api::V1::Admin::AgencyNoticesController::CompanyWriteAccessChanged)
        .and change(ClientDocument, :count).by(0)
        .and change(AgencyNoticeDocument, :count).by(0)

      expect(uploaded_keys.size).to eq(1)
      expect(storage.download(uploaded_keys.first)).to be_nil

      # Now succeed an upload and verify cleanup helper NEVER deletes an R2 key referenced by a committed ClientDocument
      link = AgencyNotices::NoticeService.new(actor: org_admin).upload_document!(
        notice: notice,
        file: upload_file,
        title: "Committed Proof",
        role: "notice_copy"
      )
      committed_key = link.client_document.file_key
      expect(storage.download(committed_key)).to be_present

      AgencyNotices::NoticeService.new(actor: org_admin).send(:cleanup_unreferenced_upload_key!, storage, committed_key)
      expect(storage.download(committed_key)).to be_present
    end

    it "enforces :payroll_operations for read actions and :manage_filing_review for mutation actions" do
      %w[index show assignees linkable_documents filing_records download_document].each do |action_name|
        expect(StaffRolePolicy.capability_for(controller_path: "api/v1/admin/agency_notices", action_name: action_name)).to eq(:payroll_operations)
      end
      %w[create update create_note attach_document unlink_document].each do |action_name|
        expect(StaffRolePolicy.capability_for(controller_path: "api/v1/admin/agency_notices", action_name: action_name)).to eq(:manage_filing_review)
      end

      notice = AgencyNotices::NoticeService.new(actor: org_admin).create!(
        company: company_a,
        attributes: {
          agency: "irs",
          notice_code: "CP161",
          title: "Action capability test",
          notice_date: "2026-12-01",
          received_on: "2026-12-03"
        }
      )
      link = AgencyNotices::NoticeService.new(actor: org_admin).upload_document!(
        notice: notice,
        file: upload_file,
        title: "Read-only download check",
        role: "notice_copy"
      )

      act_as(accountant, company_id: company_a.id)
      allow(StaffRolePolicy).to receive(:allowed?).and_wrap_original do |orig, user, capability, **kwargs|
        next false if capability == :manage_filing_review

        orig.call(user, capability, **kwargs)
      end

      # Reads succeed with :payroll_operations
      get "/api/v1/admin/agency_notices"
      expect(response).to have_http_status(:ok)
      get "/api/v1/admin/agency_notices/#{notice.id}"
      expect(response).to have_http_status(:ok)
      get "/api/v1/admin/agency_notices/#{notice.id}/documents/#{link.client_document_id}/download"
      expect(response).to have_http_status(:ok)

      # Mutations are forbidden without :manage_filing_review
      post "/api/v1/admin/agency_notices", params: {
        company_id: company_a.id, agency: "irs", notice_code: "CP162", title: "Blocked write",
        notice_date: "2026-12-01", received_on: "2026-12-03"
      }
      expect(response).to have_http_status(:forbidden)

      patch "/api/v1/admin/agency_notices/#{notice.id}", params: { status: "in_progress", lock_version: notice.lock_version }
      expect(response).to have_http_status(:forbidden)

      post "/api/v1/admin/agency_notices/#{notice.id}/notes", params: { note: "Blocked note" }
      expect(response).to have_http_status(:forbidden)

      delete "/api/v1/admin/agency_notices/#{notice.id}/documents/#{link.client_document_id}"
      expect(response).to have_http_status(:forbidden)
    end

    it "requires a valid non-negative integer lock_version on PATCH (422 for missing/non-numeric/negative, 409 for stale)" do
      notice = AgencyNotices::NoticeService.new(actor: org_admin).create!(
        company: company_a,
        attributes: {
          agency: "irs",
          notice_code: "CP161",
          title: "Lock version validation notice",
          notice_date: "2026-12-01",
          received_on: "2026-12-03"
        }
      )

      # Omitted lock_version -> 422
      patch "/api/v1/admin/agency_notices/#{notice.id}", params: { status: "in_progress" }
      expect(response).to have_http_status(:unprocessable_content)

      # Malformed / non-strict decimal lock_version values -> 422
      [ "abc", "0_0", "+0", " 0 ", "", -1, "-1" ].each do |invalid_version|
        patch "/api/v1/admin/agency_notices/#{notice.id}", params: { status: "in_progress", lock_version: invalid_version }
        expect(response).to have_http_status(:unprocessable_content), "Expected 422 for lock_version=#{invalid_version.inspect}"
      end

      # Valid current lock_version -> 200
      patch "/api/v1/admin/agency_notices/#{notice.id}", params: { status: "in_progress", lock_version: notice.lock_version }
      expect(response).to have_http_status(:ok)

      # Stale valid integer -> 409 Conflict
      patch "/api/v1/admin/agency_notices/#{notice.id}", params: { status: "response_sent", lock_version: 0 }
      expect(response).to have_http_status(:conflict)
    end

    it "rechecks company transfer, staff revocation, and document scan status AFTER R2 fetch before sending bytes or logging download" do
      service = AgencyNotices::NoticeService.new(actor: org_admin)
      notice = service.create!(
        company: company_a,
        attributes: {
          agency: "irs",
          notice_code: "CP161-DL",
          title: "Post-R2-fetch recheck notice",
          notice_date: "2026-12-01",
          received_on: "2026-12-03"
        }
      )
      link = service.upload_document!(
        notice: notice,
        file: upload_file,
        title: "Sensitive IRS Notice",
        role: "notice_copy"
      )
      doc = link.client_document

      # Case 1: Company transfers to another organization during R2 fetch -> 404, no bytes, no download audit log
      allow_any_instance_of(R2StorageService).to receive(:download).and_wrap_original do |orig, key|
        bytes = orig.call(key)
        Company.where(id: company_a.id).update_all(organization_id: other_organization.id)
        bytes
      end
      expect do
        get "/api/v1/admin/agency_notices/#{notice.id}/documents/#{doc.id}/download"
      end.not_to change { AuditLog.where(action: "agency_notices#download_document").count }
      expect(response).to have_http_status(:not_found)
      expect(response.body).not_to include("client portal upload")
      Company.where(id: company_a.id).update_all(organization_id: organization.id)

      # Case 2: Staff company assignment revoked during R2 fetch -> 404, no bytes, no download audit log
      act_as(accountant, company_id: company_a.id)
      allow_any_instance_of(R2StorageService).to receive(:download).and_wrap_original do |orig, key|
        bytes = orig.call(key)
        CompanyAssignment.where(user_id: accountant.id, company_id: company_a.id).update_all(expires_at: 1.minute.ago)
        bytes
      end
      expect do
        get "/api/v1/admin/agency_notices/#{notice.id}/documents/#{doc.id}/download"
      end.not_to change { AuditLog.where(action: "agency_notices#download_document").count }
      expect(response).to have_http_status(:not_found)
      expect(response.body).not_to include("client portal upload")
      CompanyAssignment.where(user_id: accountant.id, company_id: company_a.id).update_all(expires_at: nil)

      # Case 3: Document scan_status flips to infected during R2 fetch -> 422, no bytes, no download audit log
      act_as(org_admin, company_id: company_a.id)
      allow_any_instance_of(R2StorageService).to receive(:download).and_wrap_original do |orig, key|
        bytes = orig.call(key)
        ClientDocument.where(id: doc.id).update_all(scan_status: "infected")
        bytes
      end
      expect do
        get "/api/v1/admin/agency_notices/#{notice.id}/documents/#{doc.id}/download"
      end.not_to change { AuditLog.where(action: "agency_notices#download_document").count }
      expect(response).to have_http_status(:unprocessable_content)
      expect(response.body).not_to include("client portal upload")
    end

    it "re-verifies live authorization on linkable_documents and filing_records pickers so a mid-request firm transfer returns 404 and leaks no metadata" do
      create(:client_document, company: company_a, uploaded_by: org_admin, title: "Secret Firm Doc", file_name: "secret.txt", scan_status: "clean")
      PayrollFilingRecord.create!(
        company: company_a, filing_type: "w1", tax_year: 2026, quarter: 1,
        submitted_at: Time.current, confirmation_number: "DRT-SECRET-99", source_fingerprint: "c" * 64
      )

      allow_any_instance_of(Api::V1::Admin::AgencyNoticesController).to receive(:resolve_accessible_company!).and_wrap_original do |orig, raw_id|
        resolved = orig.call(raw_id)
        Company.where(id: company_a.id).update_all(organization_id: other_organization.id) if resolved
        resolved
      end

      get "/api/v1/admin/agency_notices/linkable_documents", params: { company_id: company_a.id }
      expect(response).to have_http_status(:not_found)
      expect(response.body).not_to include("Secret Firm Doc")

      Company.where(id: company_a.id).update_all(organization_id: organization.id)
      get "/api/v1/admin/agency_notices/filing_records", params: { company_id: company_a.id }
      expect(response).to have_http_status(:not_found)
      expect(response.body).not_to include("DRT-SECRET-99")
    end

    it "supports queue pagination, consistent closed due-date ordering, and searchable paginated document/filing pickers" do
      today_chst = PayrollBusinessClock.today
      service = AgencyNotices::NoticeService.new(actor: org_admin)

      closed_earlier_due = service.create!(
        company: company_a,
        attributes: {
          agency: "guam_drt", notice_code: "DRT-1", title: "Closed earlier due",
          notice_date: today_chst - 20, received_on: today_chst - 18, response_due_on: today_chst - 10
        }
      )
      closed_later_due = service.create!(
        company: company_a,
        attributes: {
          agency: "guam_drt", notice_code: "DRT-2", title: "Closed later due",
          notice_date: today_chst - 20, received_on: today_chst - 18, response_due_on: today_chst - 2
        }
      )
      service.update!(notice: closed_earlier_due, attributes: { status: "resolved", disposition: "resolved_no_balance", lock_version: 0 })
      service.update!(notice: closed_later_due, attributes: { status: "resolved", disposition: "resolved_no_balance", lock_version: 0 })

      get "/api/v1/admin/agency_notices", params: { status: "closed", per_page: 1, page: 1 }
      expect(response).to have_http_status(:ok)
      expect(response.parsed_body.dig("meta", "total_pages")).to eq(2)
      expect(response.parsed_body.fetch("data").map { |r| r["id"] }).to eq([ closed_earlier_due.id ])

      get "/api/v1/admin/agency_notices", params: { status: "closed", per_page: 1, page: 2 }
      expect(response).to have_http_status(:ok)
      expect(response.parsed_body.fetch("data").map { |r| r["id"] }).to eq([ closed_later_due.id ])

      # Searchable paginated linkable_documents picker
      doc1 = create(:client_document, company: company_a, uploaded_by: org_admin, title: "Alpha Q1 Filing Packet", file_name: "alpha_q1.txt", scan_status: "clean")
      create(:client_document, company: company_a, uploaded_by: org_admin, title: "Beta Q2 Filing Packet", file_name: "beta_q2.txt", scan_status: "clean")

      get "/api/v1/admin/agency_notices/linkable_documents", params: { company_id: company_a.id, search: "Alpha", page: 1, per_page: 1 }
      expect(response).to have_http_status(:ok)
      expect(response.parsed_body.fetch("data").map { |d| d["id"] }).to eq([ doc1.id ])
      expect(response.parsed_body.dig("meta", "total_count")).to eq(1)
      expect(response.parsed_body.dig("meta", "total_pages")).to eq(1)

      # Searchable paginated filing_records picker
      filing1 = PayrollFilingRecord.create!(
        company: company_a, filing_type: "w1", tax_year: 2026, quarter: 1,
        submitted_at: Time.current, confirmation_number: "DRT-MATCH-101", source_fingerprint: "a" * 64
      )
      PayrollFilingRecord.create!(
        company: company_a, filing_type: "w1", tax_year: 2026, quarter: 2,
        submitted_at: Time.current, confirmation_number: "DRT-OTHER-202", source_fingerprint: "b" * 64
      )

      get "/api/v1/admin/agency_notices/filing_records", params: { company_id: company_a.id, search: "MATCH-101", page: 1, per_page: 1 }
      expect(response).to have_http_status(:ok)
      expect(response.parsed_body.fetch("data").map { |r| r["id"] }).to eq([ filing1.id ])
      expect(response.parsed_body.dig("meta", "total_count")).to eq(1)
      expect(response.parsed_body.dig("meta", "total_pages")).to eq(1)
    end

    it "returns 404 and leaks no rows from linkable_documents and filing_records if the actor is deactivated, demoted, or revoked mid-request" do
      create(:client_document, company: company_a, uploaded_by: org_admin, title: "Live Auth Doc", file_name: "live.txt", scan_status: "clean")
      PayrollFilingRecord.create!(
        company: company_a, filing_type: "w1", tax_year: 2026, quarter: 1,
        submitted_at: Time.current, confirmation_number: "DRT-LIVE-AUTH", source_fingerprint: "d" * 64
      )

      # Case 1: Org admin deactivated in DB immediately after resolve_accessible_company!
      allow_any_instance_of(Api::V1::Admin::AgencyNoticesController).to receive(:resolve_accessible_company!).and_wrap_original do |orig, raw_id|
        resolved = orig.call(raw_id)
        User.where(id: org_admin.id).update_all(active: false) if resolved
        resolved
      end

      get "/api/v1/admin/agency_notices/linkable_documents", params: { company_id: company_a.id }
      expect(response).to have_http_status(:not_found)
      expect(response.body).not_to include("Live Auth Doc")

      User.where(id: org_admin.id).update_all(active: true)
      get "/api/v1/admin/agency_notices/filing_records", params: { company_id: company_a.id }
      expect(response).to have_http_status(:not_found)
      expect(response.body).not_to include("DRT-LIVE-AUTH")
      User.where(id: org_admin.id).update_all(active: true)

      # Case 2: Org admin demoted to client right before picker SQL executes
      allow_any_instance_of(Api::V1::Admin::AgencyNoticesController).to receive(:resolve_accessible_company!).and_wrap_original do |orig, raw_id|
        resolved = orig.call(raw_id)
        User.where(id: org_admin.id).update_all(role: User.roles.fetch("client")) if resolved
        resolved
      end

      get "/api/v1/admin/agency_notices/linkable_documents", params: { company_id: company_a.id }
      expect(response).to have_http_status(:not_found)
      expect(response.body).not_to include("Live Auth Doc")

      User.where(id: org_admin.id).update_all(role: User.roles.fetch("org_admin"))
      get "/api/v1/admin/agency_notices/filing_records", params: { company_id: company_a.id }
      expect(response).to have_http_status(:not_found)
      expect(response.body).not_to include("DRT-LIVE-AUTH")
      User.where(id: org_admin.id).update_all(role: User.roles.fetch("org_admin"))

      # Case 3: Non-admin accountant loses company assignment right before picker SQL executes
      act_as(accountant, company_id: company_a.id)
      allow_any_instance_of(Api::V1::Admin::AgencyNoticesController).to receive(:resolve_accessible_company!).and_wrap_original do |orig, raw_id|
        resolved = orig.call(raw_id)
        CompanyAssignment.where(user_id: accountant.id, company_id: company_a.id).update_all(expires_at: 1.minute.ago) if resolved
        resolved
      end

      get "/api/v1/admin/agency_notices/linkable_documents", params: { company_id: company_a.id }
      expect(response).to have_http_status(:not_found)
      expect(response.body).not_to include("Live Auth Doc")
    end

    it "returns 404 and leaks no staff names or emails from assignees when the requester is deactivated, demoted, or revoked mid-request" do
      # Case 1: Org admin deactivated right after resolve_accessible_company!
      allow_any_instance_of(Api::V1::Admin::AgencyNoticesController).to receive(:resolve_accessible_company!).and_wrap_original do |orig, raw_id|
        resolved = orig.call(raw_id)
        User.where(id: org_admin.id).update_all(active: false) if resolved
        resolved
      end

      get "/api/v1/admin/agency_notices/assignees", params: { company_id: company_a.id }
      expect(response).to have_http_status(:not_found)
      expect(response.body).not_to include(accountant.email)
      expect(response.body).not_to include(org_admin.email)
      expect(AgencyNotices::EligibleAssigneesQuery.call(company: company_a, actor: org_admin, organization_id: organization.id)).to eq([])
      User.where(id: org_admin.id).update_all(active: true)

      # Case 2: Org admin demoted to client right after resolve_accessible_company!
      allow_any_instance_of(Api::V1::Admin::AgencyNoticesController).to receive(:resolve_accessible_company!).and_wrap_original do |orig, raw_id|
        resolved = orig.call(raw_id)
        User.where(id: org_admin.id).update_all(role: User.roles.fetch("client")) if resolved
        resolved
      end

      get "/api/v1/admin/agency_notices/assignees", params: { company_id: company_a.id }
      expect(response).to have_http_status(:not_found)
      expect(response.body).not_to include(accountant.email)
      User.where(id: org_admin.id).update_all(role: User.roles.fetch("org_admin"))

      # Case 3: Accountant loses company assignment right after resolve_accessible_company!
      act_as(accountant, company_id: company_a.id)
      allow_any_instance_of(Api::V1::Admin::AgencyNoticesController).to receive(:resolve_accessible_company!).and_wrap_original do |orig, raw_id|
        resolved = orig.call(raw_id)
        CompanyAssignment.where(user_id: accountant.id, company_id: company_a.id).update_all(expires_at: 1.minute.ago) if resolved
        resolved
      end

      get "/api/v1/admin/agency_notices/assignees", params: { company_id: company_a.id }
      expect(response).to have_http_status(:not_found)
      expect(response.body).not_to include(org_admin.email)
      expect(AgencyNotices::EligibleAssigneesQuery.call(company: company_a, actor: accountant, organization_id: organization.id)).to eq([])
    end

    it "rejects non-canonical and whitespace-only assigned_to_id values with 422 without clearing the existing owner" do
      [ "   ", "\t", "0#{accountant.id}", "#{accountant.id}abc", "0", "-1", " #{accountant.id} " ].each do |malformed|
        post "/api/v1/admin/agency_notices", params: {
          company_id: company_a.id,
          agency: "irs",
          notice_code: "CP161-BAD-ID",
          title: "Malformed assignee create",
          notice_date: "2026-12-01",
          received_on: "2026-12-03",
          assigned_to_id: malformed
        }
        expect(response).to have_http_status(:unprocessable_content), "Expected 422 on POST for assigned_to_id=#{malformed.inspect}"
        expect(response.parsed_body["error"]).to eq("Invalid assignee ID")
      end

      # Canonical decimal string succeeds and persists exact integer ID
      post "/api/v1/admin/agency_notices", params: {
        company_id: company_a.id,
        agency: "irs",
        notice_code: "CP161-GOOD-ID",
        title: "Canonical assignee create",
        notice_date: "2026-12-01",
        received_on: "2026-12-03",
        assigned_to_id: accountant.id.to_s
      }
      expect(response).to have_http_status(:created)
      notice_id = response.parsed_body.dig("data", "id")
      expect(response.parsed_body.dig("data", "assigned_to_id")).to eq(accountant.id)

      # PATCH rejects whitespace-only and malformed assigned_to_id values with 422 and preserves existing owner
      [ "   ", "\t", "0#{org_admin.id}", "#{org_admin.id}abc", "0", "-1", " #{org_admin.id} " ].each do |malformed|
        patch "/api/v1/admin/agency_notices/#{notice_id}", params: {
          assigned_to_id: malformed,
          lock_version: 0
        }
        expect(response).to have_http_status(:unprocessable_content), "Expected 422 on PATCH for assigned_to_id=#{malformed.inspect}"
        expect(response.parsed_body["error"]).to eq("Invalid assignee ID")
        expect(AgencyNotice.find(notice_id).assigned_to_id).to eq(accountant.id)
      end

      # PATCH accepts canonical decimal string
      patch "/api/v1/admin/agency_notices/#{notice_id}", params: {
        assigned_to_id: org_admin.id.to_s,
        lock_version: 0
      }
      expect(response).to have_http_status(:ok)
      expect(response.parsed_body.dig("data", "assigned_to_id")).to eq(org_admin.id)

      # Strictly empty string "" clears owner
      patch "/api/v1/admin/agency_notices/#{notice_id}", params: {
        assigned_to_id: "",
        lock_version: 1
      }
      expect(response).to have_http_status(:ok)
      expect(response.parsed_body.dig("data", "assigned_to_id")).to be_nil
    end

    it "revalidates explicitly submitted unchanged assigned_to_id on PATCH after the owner is deactivated, while allowing edits that omit assigned_to_id" do
      notice = AgencyNotices::NoticeService.new(actor: org_admin).create!(
        company: company_a,
        attributes: {
          agency: "irs",
          notice_code: "CP161-REVAL",
          title: "Deactivated owner revalidation",
          notice_date: "2026-12-01",
          received_on: "2026-12-03",
          assigned_to_id: accountant.id
        }
      )

      User.where(id: accountant.id).update_all(active: false)

      # Explicitly re-submitting the unchanged deactivated owner returns 422
      patch "/api/v1/admin/agency_notices/#{notice.id}", params: {
        status: "in_progress",
        assigned_to_id: accountant.id,
        lock_version: notice.lock_version
      }
      expect(response).to have_http_status(:unprocessable_content)
      expect(response.parsed_body["error"]).to include("active staff member")

      # Omitting assigned_to_id on an unrelated edit still succeeds
      patch "/api/v1/admin/agency_notices/#{notice.id}", params: {
        resolution_summary: "Called IRS practitioner priority line",
        lock_version: notice.lock_version
      }
      expect(response).to have_http_status(:ok)
      expect(response.parsed_body.dig("data", "assigned_to_id")).to eq(accountant.id)

      # Clearing or reassigning to an active owner succeeds
      patch "/api/v1/admin/agency_notices/#{notice.id}", params: {
        assigned_to_id: org_admin.id,
        lock_version: notice.reload.lock_version
      }
      expect(response).to have_http_status(:ok)
      expect(response.parsed_body.dig("data", "assigned_to_id")).to eq(org_admin.id)
    end

    it "rejects non-scalar JSON arrays, objects, and booleans for assigned_to_id on POST and PATCH with 422 and zero writes" do
      non_scalar_values = [ [ accountant.id ], [], { id: accountant.id }, {}, true, false ]

      non_scalar_values.each do |bad_value|
        expect do
          post "/api/v1/admin/agency_notices", params: {
            company_id: company_a.id,
            agency: "irs",
            notice_code: "CP161-NON-SCALAR",
            title: "Non-scalar assignee create",
            notice_date: "2026-12-01",
            received_on: "2026-12-03",
            assigned_to_id: bad_value
          }, as: :json
        end.not_to change(AgencyNotice, :count)

        expect(response).to have_http_status(:unprocessable_content), "Expected 422 on POST for assigned_to_id=#{bad_value.inspect}"
        expect(response.parsed_body["error"]).to eq("Invalid assignee ID")
      end

      # Also verify nested agency_notice payload on POST
      expect do
        post "/api/v1/admin/agency_notices", params: {
          company_id: company_a.id,
          agency_notice: {
            agency: "irs",
            notice_code: "CP161-NESTED",
            title: "Nested non-scalar assignee create",
            notice_date: "2026-12-01",
            received_on: "2026-12-03",
            assigned_to_id: { id: accountant.id }
          }
        }, as: :json
      end.not_to change(AgencyNotice, :count)
      expect(response).to have_http_status(:unprocessable_content)
      expect(response.parsed_body["error"]).to eq("Invalid assignee ID")

      notice = AgencyNotices::NoticeService.new(actor: org_admin).create!(
        company: company_a,
        attributes: {
          agency: "irs",
          notice_code: "CP161-PATCH-SCALAR",
          title: "Original title",
          notice_date: "2026-12-01",
          received_on: "2026-12-03",
          assigned_to_id: accountant.id
        }
      )

      non_scalar_values.each do |bad_value|
        patch "/api/v1/admin/agency_notices/#{notice.id}", params: {
          title: "Should not persist",
          status: "in_progress",
          assigned_to_id: bad_value,
          lock_version: notice.lock_version
        }, as: :json

        expect(response).to have_http_status(:unprocessable_content), "Expected 422 on PATCH for assigned_to_id=#{bad_value.inspect}"
        expect(response.parsed_body["error"]).to eq("Invalid assignee ID")
        notice.reload
        expect(notice.title).to eq("Original title")
        expect(notice.status).to eq("open")
        expect(notice.assigned_to_id).to eq(accountant.id)
        expect(notice.lock_version).to eq(0)
      end

      # Omitting assigned_to_id on JSON PATCH keeps existing owner untouched
      patch "/api/v1/admin/agency_notices/#{notice.id}", params: {
        status: "in_progress",
        lock_version: notice.lock_version
      }, as: :json
      expect(response).to have_http_status(:ok)
      expect(notice.reload.assigned_to_id).to eq(accountant.id)
      expect(notice.status).to eq("in_progress")

      # Explicit JSON null clears owner
      patch "/api/v1/admin/agency_notices/#{notice.id}", params: {
        assigned_to_id: nil,
        lock_version: notice.lock_version
      }, as: :json
      expect(response).to have_http_status(:ok)
      expect(notice.reload.assigned_to_id).to be_nil
    end
  end

  describe "W-2c batch and Form 941-X correction linkage (p1.11 / #848)" do
    let!(:w2c_a) { W2cCorrectionBatch.create!(company: company_a, tax_year: 2025, sequence_number: 1, target_agencies: %w[ssa drt]) }
    let!(:w2c_a_second) { W2cCorrectionBatch.create!(company: company_a, tax_year: 2025, sequence_number: 2, target_agencies: %w[ssa]) }
    let!(:w2c_b) { W2cCorrectionBatch.create!(company: company_b, tax_year: 2025, sequence_number: 1, target_agencies: %w[ssa drt]) }
    let!(:f941x_a) do
      Form941xCorrection.create!(
        company: company_a, tax_year: 2026, quarter: 2, sequence_number: 1,
        process_type: "underreported", amendment_track: "adjustment"
      )
    end
    let!(:f941x_b) do
      Form941xCorrection.create!(
        company: company_b, tax_year: 2026, quarter: 2, sequence_number: 1,
        process_type: "underreported", amendment_track: "adjustment"
      )
    end

    it "lists only same-company linkable amendments and enforces client/company isolation" do
      get "/api/v1/admin/agency_notices/linkable_amendments", params: { company_id: company_a.id }
      expect(response).to have_http_status(:ok), response.body
      body = response.parsed_body.fetch("data")
      expect(body.fetch("w2c_batches").map { |b| b["id"] }).to eq([ w2c_a_second.id, w2c_a.id ])
      expect(body.fetch("w2c_batches").first).to include(
        "tax_year" => 2025,
        "sequence_number" => 2,
        "target_agencies" => %w[ssa],
        "status" => "draft",
        "label" => "W-2c batch 2025-2"
      )
      expect(body.fetch("form_941x_corrections").map { |c| c["id"] }).to eq([ f941x_a.id ])
      expect(body.fetch("form_941x_corrections").first).to include(
        "tax_year" => 2026,
        "quarter" => 2,
        "sequence_number" => 1,
        "process_type" => "underreported",
        "amendment_track" => "adjustment",
        "status" => "draft",
        "irs_disposition" => "pending",
        "label" => "Form 941-X Q2 2026 #1"
      )

      # Accountant assigned only to company_a cannot enumerate company_b amendments
      act_as(accountant, company_id: company_a.id)
      get "/api/v1/admin/agency_notices/linkable_amendments", params: { company_id: company_b.id }
      expect(response).to have_http_status(:not_found)

      # Client user is forbidden
      act_as(client_user, company_id: company_a.id)
      get "/api/v1/admin/agency_notices/linkable_amendments", params: { company_id: company_a.id }
      expect(response).to have_http_status(:forbidden)
    end

    it "links same-company amendments on create/update, records timeline events, unlinks cleanly, and stays readable after switch-off" do
      post "/api/v1/admin/agency_notices", params: {
        company_id: company_a.id,
        agency: "irs",
        notice_code: "CP161",
        title: "Form 941 Q2 & W-2 wage mismatch",
        tax_year: 2026,
        quarter: 2,
        notice_date: "2026-12-01",
        received_on: "2026-12-05",
        response_due_on: "2026-12-20",
        linked_w2c_batch_id: w2c_a.id,
        linked_form_941x_id: f941x_a.id
      }, as: :json
      expect(response).to have_http_status(:created), response.body

      created = response.parsed_body.fetch("data")
      expect(created["linked_w2c_batch_id"]).to eq(w2c_a.id)
      expect(created["linked_w2c_batch"]).to include(
        "id" => w2c_a.id,
        "tax_year" => 2025,
        "sequence_number" => 1,
        "target_agencies" => %w[ssa drt],
        "status" => "draft",
        "label" => "W-2c batch 2025-1"
      )
      expect(created["linked_form_941x_id"]).to eq(f941x_a.id)
      expect(created["linked_form_941x"]).to include(
        "id" => f941x_a.id,
        "tax_year" => 2026,
        "quarter" => 2,
        "sequence_number" => 1,
        "process_type" => "underreported",
        "amendment_track" => "adjustment",
        "status" => "draft",
        "irs_disposition" => "pending",
        "label" => "Form 941-X Q2 2026 #1"
      )
      created_event = created.fetch("events").find { |e| e["event_type"] == "created" }
      expect(created_event.fetch("metadata")).to include(
        "linked_w2c_batch_id" => w2c_a.id,
        "linked_w2c_batch_label" => "W-2c batch 2025-1",
        "linked_form_941x_id" => f941x_a.id,
        "linked_form_941x_label" => "Form 941-X Q2 2026 #1"
      )

      # Queue index includes both linked amendment summaries
      get "/api/v1/admin/agency_notices", params: { company_id: company_a.id }
      expect(response).to have_http_status(:ok)
      row = response.parsed_body.fetch("data").find { |r| r["id"] == created["id"] }
      expect(row["linked_w2c_batch"]).to include("id" => w2c_a.id, "label" => "W-2c batch 2025-1")
      expect(row["linked_form_941x"]).to include("id" => f941x_a.id, "label" => "Form 941-X Q2 2026 #1")

      # Update to swap W-2c batch and unlink Form 941-X
      patch "/api/v1/admin/agency_notices/#{created['id']}", params: {
        linked_w2c_batch_id: w2c_a_second.id,
        linked_form_941x_id: nil,
        lock_version: created["lock_version"]
      }, as: :json
      expect(response).to have_http_status(:ok), response.body
      updated = response.parsed_body.fetch("data")
      expect(updated["linked_w2c_batch_id"]).to eq(w2c_a_second.id)
      expect(updated.dig("linked_w2c_batch", "label")).to eq("W-2c batch 2025-2")
      expect(updated["linked_form_941x_id"]).to be_nil
      expect(updated["linked_form_941x"]).to be_nil

      link_event = updated.fetch("events").last
      expect(link_event["event_type"]).to eq("note_added")
      expect(link_event["note"]).to include("Linked W-2c batch 2025-2", "Unlinked Form 941-X correction")
      expect(link_event["metadata"]).to include(
        "from_linked_w2c_batch_id" => w2c_a.id,
        "to_linked_w2c_batch_id" => w2c_a_second.id,
        "from_linked_form_941x_id" => f941x_a.id,
        "to_linked_form_941x_id" => nil
      )

      # Re-link Form 941-X while changing status to confirm non-note events preserve link metadata
      patch "/api/v1/admin/agency_notices/#{created['id']}", params: {
        status: "in_progress",
        linked_form_941x_id: f941x_a.id,
        lock_version: updated["lock_version"]
      }, as: :json
      expect(response).to have_http_status(:ok)
      relocked = response.parsed_body.fetch("data")
      status_event = relocked.fetch("events").last
      expect(status_event["event_type"]).to eq("status_changed")
      expect(status_event.fetch("metadata")).to include(
        "from_linked_form_941x_id" => nil,
        "to_linked_form_941x_id" => f941x_a.id,
        "to_linked_form_941x_label" => "Form 941-X Q2 2026 #1"
      )

      # Turn off Phase 1 switch -> reads keep linked summaries, writes are blocked
      activation = CompanyModuleSwitch.open.find_by!(company: company_a, key: AgencyNotice::SWITCH_KEY)
      ModuleSwitch.turn_off!(company_a, AgencyNotice::SWITCH_KEY, actor: org_admin, expected_id: activation.id, reason: "Testing switch-off readability")

      get "/api/v1/admin/agency_notices/#{created['id']}"
      expect(response).to have_http_status(:ok), response.body
      read_only = response.parsed_body.fetch("data")
      expect(read_only["module_enabled"]).to be(false)
      expect(read_only.dig("linked_w2c_batch", "id")).to eq(w2c_a_second.id)
      expect(read_only.dig("linked_form_941x", "id")).to eq(f941x_a.id)

      get "/api/v1/admin/agency_notices", params: { company_id: company_a.id }
      expect(response).to have_http_status(:ok)
      read_only_row = response.parsed_body.fetch("data").find { |r| r["id"] == created["id"] }
      expect(read_only_row.dig("linked_w2c_batch", "id")).to eq(w2c_a_second.id)
      expect(read_only_row.dig("linked_form_941x", "id")).to eq(f941x_a.id)

      patch "/api/v1/admin/agency_notices/#{created['id']}", params: {
        linked_w2c_batch_id: nil,
        lock_version: relocked["lock_version"]
      }, as: :json
      expect(response).to have_http_status(:forbidden)
      expect(response.parsed_body["code"]).to eq("module_switch_off")
    end

    it "rejects forged cross-company and nonexistent amendment IDs identically with 422 and rejects non-scalar JSON payloads" do
      post "/api/v1/admin/agency_notices", params: {
        company_id: company_a.id,
        agency: "ssa",
        notice_code: "CAWR-2025",
        title: "Forged cross-company W-2c link",
        notice_date: "2026-12-01",
        received_on: "2026-12-05",
        linked_w2c_batch_id: w2c_b.id
      }, as: :json
      expect(response).to have_http_status(:unprocessable_content)
      cross_w2c_error = response.parsed_body["error"]

      post "/api/v1/admin/agency_notices", params: {
        company_id: company_a.id,
        agency: "ssa",
        notice_code: "CAWR-2025",
        title: "Nonexistent W-2c link",
        notice_date: "2026-12-01",
        received_on: "2026-12-05",
        linked_w2c_batch_id: 999_999_999
      }, as: :json
      expect(response).to have_http_status(:unprocessable_content)
      expect(response.parsed_body["error"]).to eq(cross_w2c_error)

      post "/api/v1/admin/agency_notices", params: {
        company_id: company_a.id,
        agency: "irs",
        notice_code: "CP161",
        title: "Forged cross-company 941-X link",
        notice_date: "2026-12-01",
        received_on: "2026-12-05",
        linked_form_941x_id: f941x_b.id
      }, as: :json
      expect(response).to have_http_status(:unprocessable_content)
      cross_941x_error = response.parsed_body["error"]

      post "/api/v1/admin/agency_notices", params: {
        company_id: company_a.id,
        agency: "irs",
        notice_code: "CP161",
        title: "Nonexistent 941-X link",
        notice_date: "2026-12-01",
        received_on: "2026-12-05",
        linked_form_941x_id: 999_999_999
      }, as: :json
      expect(response).to have_http_status(:unprocessable_content)
      expect(response.parsed_body["error"]).to eq(cross_941x_error)

      post "/api/v1/admin/agency_notices", params: {
        company_id: company_a.id,
        agency: "irs",
        notice_code: "CP161",
        title: "Non-scalar amendment link",
        notice_date: "2026-12-01",
        received_on: "2026-12-05",
        linked_w2c_batch_id: [ w2c_a.id ]
      }, as: :json
      expect(response).to have_http_status(:unprocessable_content)
      expect(response.parsed_body["error"]).to eq("Invalid W-2c batch ID")

      # PATCH forged cross-company and nonexistent IDs on an existing company-A notice
      post "/api/v1/admin/agency_notices", params: {
        company_id: company_a.id,
        agency: "irs",
        notice_code: "CP161",
        title: "Existing notice for PATCH forged-ID check",
        notice_date: "2026-12-01",
        received_on: "2026-12-05",
        linked_w2c_batch_id: w2c_a.id,
        linked_form_941x_id: f941x_a.id
      }, as: :json
      expect(response).to have_http_status(:created), response.body
      notice = AgencyNotice.find(response.parsed_body.dig("data", "id"))
      original_lock_version = notice.lock_version

      patch "/api/v1/admin/agency_notices/#{notice.id}", params: {
        linked_w2c_batch_id: w2c_b.id,
        lock_version: original_lock_version
      }, as: :json
      expect(response).to have_http_status(:unprocessable_content)
      patch_cross_w2c_error = response.parsed_body["error"]
      expect(patch_cross_w2c_error).to eq(cross_w2c_error)
      notice.reload
      expect(notice.lock_version).to eq(original_lock_version)
      expect(notice.linked_w2c_batch_id).to eq(w2c_a.id)

      patch "/api/v1/admin/agency_notices/#{notice.id}", params: {
        linked_w2c_batch_id: 999_999_999,
        lock_version: original_lock_version
      }, as: :json
      expect(response).to have_http_status(:unprocessable_content)
      expect(response.parsed_body["error"]).to eq(patch_cross_w2c_error)
      notice.reload
      expect(notice.lock_version).to eq(original_lock_version)
      expect(notice.linked_w2c_batch_id).to eq(w2c_a.id)

      patch "/api/v1/admin/agency_notices/#{notice.id}", params: {
        linked_form_941x_id: f941x_b.id,
        lock_version: original_lock_version
      }, as: :json
      expect(response).to have_http_status(:unprocessable_content)
      patch_cross_941x_error = response.parsed_body["error"]
      expect(patch_cross_941x_error).to eq(cross_941x_error)
      notice.reload
      expect(notice.lock_version).to eq(original_lock_version)
      expect(notice.linked_form_941x_id).to eq(f941x_a.id)

      patch "/api/v1/admin/agency_notices/#{notice.id}", params: {
        linked_form_941x_id: 999_999_999,
        lock_version: original_lock_version
      }, as: :json
      expect(response).to have_http_status(:unprocessable_content)
      expect(response.parsed_body["error"]).to eq(patch_cross_941x_error)
      notice.reload
      expect(notice.lock_version).to eq(original_lock_version)
      expect(notice.linked_form_941x_id).to eq(f941x_a.id)
    end
  end

  describe "response_sent exclusion from overdue counts and overdue filter" do
    it "excludes response_sent notices with a past due date from live_overdue_count and status=overdue filter while keeping them active" do
      post "/api/v1/admin/agency_notices", params: {
        company_id: company_a.id,
        agency: "irs",
        notice_code: "CP161",
        title: "Past-due notice with response already sent",
        tax_year: 2026,
        quarter: 3,
        notice_date: "2026-12-01",
        received_on: "2026-12-02",
        response_due_on: "2026-12-05"
      }
      expect(response).to have_http_status(:created), response.body
      notice_id = response.parsed_body.dig("data", "id")
      notice_lock_version = response.parsed_body.dig("data", "lock_version")

      get "/api/v1/admin/agency_notices"
      expect(response).to have_http_status(:ok)
      expect(response.parsed_body.dig("summary", "overdue_count")).to eq(1)

      patch "/api/v1/admin/agency_notices/#{notice_id}", params: {
        status: "response_sent",
        receipt_reference: "IRS-EFAX-123",
        lock_version: notice_lock_version
      }, as: :json
      expect(response).to have_http_status(:ok), response.body
      expect(response.parsed_body.dig("data", "overdue")).to be(false)
      expect(response.parsed_body.dig("data", "due_soon")).to be(false)

      get "/api/v1/admin/agency_notices"
      expect(response).to have_http_status(:ok)
      expect(response.parsed_body.dig("summary", "overdue_count")).to eq(0)
      expect(response.parsed_body.dig("summary", "open_count")).to eq(1)

      get "/api/v1/admin/agency_notices", params: { status: "overdue" }
      expect(response).to have_http_status(:ok)
      expect(response.parsed_body["data"].map { |row| row["id"] }).not_to include(notice_id)
    end
  end

  it "offers every file not held by its safety check while scanner enforcement is off, and only clean files when it is on" do
    docs = %w[not_scanned pending clean infected error].index_with do |status|
      create(:client_document, company: company_a, uploaded_by: org_admin, scan_status: status, title: "Notice #{status}")
    end

    get "/api/v1/admin/agency_notices/linkable_documents", params: { company_id: company_a.id }
    expect(response.parsed_body.fetch("data").map { |doc| doc["id"] }).to contain_exactly(docs["not_scanned"].id, docs["clean"].id)

    enforce_upload_scans!
    get "/api/v1/admin/agency_notices/linkable_documents", params: { company_id: company_a.id }
    expect(response.parsed_body.fetch("data").map { |doc| doc["id"] }).to eq([ docs["clean"].id ])
  end

  it "labels partially filed and rejected combined W-2c batches clearly in linkable_amendments" do
    drt_orig = w2c_original_record(company_a, agency: "drt", tax_year: 2025, status: "accepted")
    drt_amendment = w2c_amendment_record(company_a, parent: drt_orig, status: "submitted")
    employee_a = create(:employee, company: company_a, first_name: "Ana", last_name: "Reyes")
    partial_batch = w2c_filed_batch!(
      company_a,
      employee: employee_a,
      before: w2c_values,
      after: w2c_values("social_security_wages" => "51000.00"),
      before_ssn: "123456789",
      agencies: %w[ssa drt],
      filing_records: { "drt" => drt_amendment }
    )
    ssa_orig = w2c_original_record(company_a, agency: "ssa", tax_year: 2024, status: "accepted")
    ssa_rejected = w2c_amendment_record(company_a, parent: ssa_orig, status: "rejected")
    rejected_batch = w2c_filed_batch!(
      company_a,
      employee: employee_a,
      before: w2c_values,
      after: w2c_values("social_security_wages" => "51500.00"),
      before_ssn: "123456789",
      agencies: %w[ssa drt],
      tax_year: 2024,
      filing_records: { "ssa" => ssa_rejected }
    )
    ssa_only_orig = w2c_original_record(company_a, agency: "ssa", tax_year: 2023, status: "accepted")
    ssa_only_rejected = w2c_amendment_record(company_a, parent: ssa_only_orig, status: "rejected")
    single_rejected_batch = w2c_filed_batch!(
      company_a,
      employee: employee_a,
      before: w2c_values,
      after: w2c_values("social_security_wages" => "52000.00"),
      before_ssn: "123456789",
      agencies: %w[ssa],
      tax_year: 2023,
      filing_records: { "ssa" => ssa_only_rejected }
    )
    drt_corr_orig = w2c_original_record(company_a, agency: "drt", tax_year: 2022, status: "accepted")
    drt_needs_corr = w2c_amendment_record(company_a, parent: drt_corr_orig, status: "needs_correction")
    single_corr_batch = w2c_filed_batch!(
      company_a,
      employee: employee_a,
      before: w2c_values,
      after: w2c_values("wages_tips_other_comp" => "52500.00"),
      before_ssn: "123456789",
      agencies: %w[drt],
      tax_year: 2022,
      filing_records: { "drt" => drt_needs_corr }
    )

    get "/api/v1/admin/agency_notices/linkable_amendments", params: { company_id: company_a.id }
    expect(response).to have_http_status(:ok), response.body
    batches = response.parsed_body.dig("data", "w2c_batches")
    partial_row = batches.find { |b| b["id"] == partial_batch.id }
    expect(partial_row["status"]).to eq("filed")
    expect(partial_row["status_label"]).to eq("SSA pending · Guam DRT filed")

    rejected_row = batches.find { |b| b["id"] == rejected_batch.id }
    expect(rejected_row["status"]).to eq("filed")
    expect(rejected_row["status_label"]).to eq("SSA rejected · Guam DRT pending")

    single_rejected_row = batches.find { |b| b["id"] == single_rejected_batch.id }
    expect(single_rejected_row["status_label"]).to eq("SSA rejected")

    single_corr_row = batches.find { |b| b["id"] == single_corr_batch.id }
    expect(single_corr_row["status_label"]).to eq("Guam DRT needs correction")
  end
end
