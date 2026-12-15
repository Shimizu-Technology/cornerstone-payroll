# frozen_string_literal: true

require "rails_helper"

RSpec.describe "Admin external workforce statements & obligations (p3.14 / #887)", type: :request do
  include EmployeeLinkHelpers
  include ExternalWorkforceHistoryHelpers

  let(:organization) { create(:organization) }
  let(:company) { aire_demo_company(name: "Harbor Finch Demo", organization: organization) }
  let(:other_company) { aire_demo_company(name: "Other Demo Co", organization: organization) }
  let(:real_company) { create(:company, organization: organization, name: "Live Client Co") }
  let(:org_admin) { create(:user, role: :org_admin, organization: organization, company: company, clerk_id: "user_p314_org_admin") }
  let(:firm_admin) { create(:user, role: :admin, organization: organization, company: company, clerk_id: "user_p314_admin") }
  let(:manager) { create(:user, role: :manager, organization: organization, company: company, clerk_id: "user_p314_manager") }
  let(:accountant) { create(:user, role: :accountant, organization: organization, company: company, clerk_id: "user_p314_accountant") }
  let(:time_supervisor) do
    create(:user, role: :time_supervisor, organization: organization, company: company,
      email: "sup.p314@demo-p314.example", clerk_id: "user_p314_supervisor")
  end
  let!(:ana) { create(:employee, company: company, first_name: "Ana", last_name: "Cruz", email: "ana@harborfinch.test") }
  let!(:pay_period) do
    create(:pay_period, company: company, start_date: Date.new(2026, 11, 1), end_date: Date.new(2026, 11, 15),
      pay_date: Date.new(2026, 11, 20), status: "draft")
  end
  let(:ana_uuid) { SecureRandom.uuid }
  let(:bundle_dir) { Dir.mktmpdir("ewh-p314-req") }
  let(:base) { "/api/v1/admin/external_workforce_history" }

  around do |example|
    saved = ENV[DemoOutbound::ENV_KEY]
    ENV[DemoOutbound::ENV_KEY] = "sup.p314@demo-p314.example"
    example.run
  ensure
    ENV[DemoOutbound::ENV_KEY] = saved
  end

  before do
    enable_phone_clock_for!(company, org_admin)
    CompanyAssignment.create!(company: company, user: time_supervisor)
    batch_payload = aire_payroll_batch(101, public_id: "batch_hf_nov1", start_date: "2026-11-01", end_date: "2026-11-15")
    write_bundle(bundle_dir, records: [
      bundle_record("worker", aire_worker(11, first_name: "Ana", last_name: "Cruz", email: "ana@harborfinch.test", uuid: ana_uuid)),
      bundle_record("payroll_calendar_period", aire_calendar_period(1, external_pay_period_id: pay_period.id, payroll_batch_id: 101)),
      bundle_record("payroll_batch", batch_payload),
      bundle_record("payroll_batch_entry", aire_payroll_batch_entry(201, payroll_batch_id: 101, source_user_id: 11, source_user_uuid: ana_uuid)),
      bundle_record("payroll_entry_processing_event", aire_entry_processing_event(302, payroll_batch_id: 101, source_time_entry_id: 501, source_user_uuid: ana_uuid, external_pay_period_id: pay_period.id)),
      bundle_record("payroll_batch_exclusion", aire_payroll_batch_exclusion(401, payroll_batch_id: 101, source_user_id: 11)),
      bundle_record("payroll_obligation_correction", aire_obligation_correction(501, payroll_batch_entry_id: 201, successor_pay_period_id: pay_period.id, batch_checksum: batch_payload["checksum"])),
      bundle_record("payroll_settlement_case", aire_settlement_case(601, origin_payroll_batch_id: 101, source_user_id: 11, origin_payroll_batch_exclusion_id: 401)),
      bundle_record("pay_document_delivery", aire_pay_document_delivery(801, user_id: 11)),
      bundle_record("pay_document_item", aire_pay_document_item(802, pay_document_delivery_id: 801, reference: "stmt-hf-001", period_start: "2026-11-01", period_end: "2026-11-15"))
    ], chunk_size: 10)
    TenantScope.with_company(company.id) do
      ExternalWorkforceHistory::SnapshotImporter.new.import!(
        company: company,
        reader: ExternalWorkforceHistory::BundleReader.new(bundle_dir),
        authorize: ->(_locked) { org_admin }
      )
      mapping = ExternalWorkforceIdentityMapping.find_by!(company_id: company.id, source_worker_id: "11")
      ExternalWorkforceHistory::IdentityMapper.new.record_disposition!(
        company: company,
        mapping_id: mapping.id,
        disposition: "matched",
        employee_id: ana.id,
        reason: "Verified worker for API request test",
        lock_version: mapping.lock_version,
        authorize: ->(_locked) { org_admin }
      )
    end
  end

  after { FileUtils.remove_entry(bundle_dir) }

  def headers_for(user, target = company)
    bearer(user.clerk_id).merge("X-Company-Id" => target.id.to_s, "CONTENT_TYPE" => "application/json")
  end

  def snapshot
    TenantScope.with_company(company.id) { ExternalWorkforceSnapshot.where(company_id: company.id).sole }
  end

  it "previews, converts idempotently, and retrieves mapped employee-period statements, batches, receipts, exclusions, late corrections, and open obligations" do
    post "#{base}/snapshots/#{snapshot.id}/convert_statements_obligations/preview", headers: headers_for(firm_admin)
    expect(response).to have_http_status(:ok)
    expect(response.headers["Cache-Control"]).to include("no-store")
    expect(response.parsed_body).to include("apply" => false, "payment_authority" => false)
    expect(response.parsed_body.dig("checksum_summary", "mismatch")).to eq(0)

    post "#{base}/snapshots/#{snapshot.id}/convert_statements_obligations", headers: headers_for(firm_admin)
    expect(response).to have_http_status(:ok)
    expect(response.parsed_body).to include("apply" => true, "status" => "completed", "payment_authority" => false)
    expect(response.parsed_body.dig("outcomes", "created")).to eq(7)

    # Idempotent retry over HTTP
    post "#{base}/snapshots/#{snapshot.id}/convert_statements_obligations", headers: headers_for(firm_admin)
    expect(response).to have_http_status(:ok)
    expect(response.parsed_body.fetch("outcomes")).to eq("created" => 0, "preserved" => 7, "updated" => 0)
    expect(TenantScope.with_company(company.id) { PayrollItem.count }).to eq(0)

    # Company-wide retrieval with filtering
    get "#{base}/statements_obligations", params: { open_only: "true" }, headers: headers_for(firm_admin)
    expect(response).to have_http_status(:ok)
    expect(response.parsed_body).to include("payment_authority" => false)
    expect(response.parsed_body.fetch("obligations").size).to eq(1)
    expect(response.parsed_body.fetch("imports").size).to eq(2)

    # Mapped employee-period evidence retrieval
    get "#{base}/employees/#{ana.id}/period_evidence", params: { pay_period_id: pay_period.id }, headers: headers_for(firm_admin)
    expect(response).to have_http_status(:ok)
    expect(response.headers["Cache-Control"]).to include("no-store")
    body = response.parsed_body
    expect(body).to include("payment_authority" => false, "read_only_evidence" => true)
    expect(body.fetch("original_statements").sole).to include("artifact_reference" => "stmt-hf-001", "checksum_status" => "verified", "disposition" => "converted")
    expect(body.fetch("batches").size).to eq(2)
    expect(body.fetch("receipts").size).to eq(1)
    expect(body.fetch("exclusions").sole).to include("disposition" => "excluded", "checksum_status" => "verified")
    expect(body.fetch("late_corrections").size).to eq(1)
    expect(body.fetch("open_obligations").sole).to include("obligation_kind" => "open_settlement_case", "payment_authority" => false)
    expect(body.fetch("pending_review_obligations")).to eq([])
    expect(body.fetch("closed_obligations")).to eq([])
    expect(AuditLog.where(company_id: company.id, action: "external_workforce_history#employee_period_evidence_retrieved").count).to eq(1)
  end

  it "never attributes unmapped coworkers' batch or receipt lines to another employee's period evidence over HTTP" do
    coworker_uuid = SecureRandom.uuid
    batch_payload = aire_payroll_batch(102, public_id: "batch_hf_coworker", start_date: "2026-11-01", end_date: "2026-11-15")
    Dir.mktmpdir("ewh-p314-coworker") do |dir|
      write_bundle(dir, records: [
        bundle_record("worker", aire_worker(11, first_name: "Ana", last_name: "Cruz", email: "ana@harborfinch.test", uuid: ana_uuid)),
        bundle_record("worker", aire_worker(22, first_name: "Ben", last_name: "Unmapped", email: "ben@harborfinch.test", uuid: coworker_uuid)),
        bundle_record("payroll_calendar_period", aire_calendar_period(2, external_pay_period_id: pay_period.id, payroll_batch_id: 102)),
        bundle_record("payroll_batch", batch_payload),
        bundle_record("payroll_batch_entry", aire_payroll_batch_entry(211, payroll_batch_id: 102, source_user_id: 11, source_time_entry_id: 611, source_user_uuid: ana_uuid)),
        bundle_record("payroll_batch_entry", aire_payroll_batch_entry(212, payroll_batch_id: 102, source_user_id: 22, source_time_entry_id: 612, source_user_uuid: coworker_uuid)),
        bundle_record("payroll_entry_processing_event", aire_entry_processing_event(312, payroll_batch_id: 102, source_time_entry_id: 612, source_user_uuid: coworker_uuid, external_pay_period_id: pay_period.id))
      ], snapshot_key: "aire-coworker-isolation", chunk_size: 10, overrides: { "exported_at" => "2026-12-08T10:00:00Z" })

      coworker_snap_id = TenantScope.with_company(company.id) do
        ExternalWorkforceHistory::SnapshotImporter.new.import!(
          company: company,
          reader: ExternalWorkforceHistory::BundleReader.new(dir),
          authorize: ->(_locked) { org_admin }
        ).fetch(:snapshot_id)
      end

      post "#{base}/snapshots/#{coworker_snap_id}/convert_statements_obligations", headers: headers_for(firm_admin)
      expect(response).to have_http_status(:ok)

      get "#{base}/employees/#{ana.id}/period_evidence", params: { pay_period_id: pay_period.id }, headers: headers_for(firm_admin)
      expect(response).to have_http_status(:ok)
      body = response.parsed_body
      all_ids = (body.fetch("batches") + body.fetch("receipts") + body.fetch("late_corrections")).map { |r| r.fetch("source_record_id") }
      expect(all_ids).to include("payroll_batch:102", "payroll_batch_entry:211")
      expect(all_ids).not_to include("payroll_batch_entry:212", "payroll_entry_processing_event:312")
    end
  end

  it "separates pending_review obligations from closed_obligations and open_obligations in employee period evidence" do
    batch_payload = aire_payroll_batch(103, public_id: "batch_hf_grouping", start_date: "2026-11-01", end_date: "2026-11-15")
    Dir.mktmpdir("ewh-p314-grouping") do |dir|
      write_bundle(dir, records: [
        bundle_record("worker", aire_worker(11, first_name: "Ana", last_name: "Cruz", email: "ana@harborfinch.test", uuid: ana_uuid)),
        bundle_record("payroll_calendar_period", aire_calendar_period(3, external_pay_period_id: pay_period.id, payroll_batch_id: 103)),
        bundle_record("payroll_batch", batch_payload),
        # Open obligation
        bundle_record("payroll_settlement_case", aire_settlement_case(610, origin_payroll_batch_id: 103, source_user_id: 11, source_time_entry_id: 710, status: "open")),
        # Closed obligation (settled)
        bundle_record("payroll_settlement_case", aire_settlement_case(611, origin_payroll_batch_id: 103, source_user_id: 11, source_time_entry_id: 711, status: "settled")),
        # Pending review obligation (uncovered held-hours exclusion)
        bundle_record("payroll_batch_exclusion", aire_payroll_batch_exclusion(415, payroll_batch_id: 103, source_user_id: 11, source_time_entry_id: 715, held_total_hours: "3.00"))
      ], snapshot_key: "aire-obligation-grouping", chunk_size: 10, overrides: { "exported_at" => "2026-12-08T11:00:00Z" })

      grouping_snap_id = TenantScope.with_company(company.id) do
        ExternalWorkforceHistory::SnapshotImporter.new.import!(
          company: company,
          reader: ExternalWorkforceHistory::BundleReader.new(dir),
          authorize: ->(_locked) { org_admin }
        ).fetch(:snapshot_id)
      end

      post "#{base}/snapshots/#{grouping_snap_id}/convert_statements_obligations", headers: headers_for(firm_admin)
      expect(response).to have_http_status(:ok)

      get "#{base}/statements_obligations", params: { snapshot_id: grouping_snap_id }, headers: headers_for(firm_admin)
      expect(response).to have_http_status(:ok)
      expect(response.parsed_body.fetch("summary")).to include(
        "obligations_total" => 3,
        "open_obligations_total" => 1,
        "pending_review_obligations_total" => 1
      )

      get "#{base}/employees/#{ana.id}/period_evidence", params: { pay_period_id: pay_period.id }, headers: headers_for(firm_admin)
      expect(response).to have_http_status(:ok)
      body = response.parsed_body
      expect(body.fetch("open_obligations").map { |o| o.fetch("source_record_id") }).to eq([ "payroll_settlement_case:610" ])
      expect(body.fetch("pending_review_obligations").map { |o| o.fetch("source_record_id") }).to eq([ "payroll_batch_exclusion:415" ])
      expect(body.fetch("closed_obligations").map { |o| o.fetch("source_record_id") }).to eq([ "payroll_settlement_case:611" ])
      expect(body.fetch("reconciliation_summary")).to include(
        "open_obligation_count" => 1,
        "pending_review_obligation_count" => 1,
        "closed_obligation_count" => 1
      )
    end
  end

  it "returns overlapping pay_period_id-less pending payment attestations and open statement requests when querying period_evidence by pay_period_id" do
    other_period = create(:pay_period, company: company, start_date: Date.new(2026, 11, 16), end_date: Date.new(2026, 11, 30),
      pay_date: Date.new(2026, 12, 5), status: "draft")

    Dir.mktmpdir("ewh-p314-period-overlap-req") do |dir|
      write_bundle(dir, records: [
        bundle_record("worker", aire_worker(11, first_name: "Ana", last_name: "Cruz", email: "ana@harborfinch.test", uuid: ana_uuid)),
        bundle_record("payroll_payment_attestation", aire_payment_attestation(721, user_id: 11, time_entry_id: 821, status: "pending_evidence", work_date: "2026-11-06", hours: "3.50")),
        bundle_record("pay_document_request", aire_pay_document_request(821, user_id: 11, status: "open", document_date: "2026-11-10")),
        bundle_record("payroll_manual_allocation", aire_manual_allocation(921, user_id: 11, time_entry_id: 823, status: "issued", work_date: "2026-11-07", pay_date: "2026-11-20", issued_at: "2026-11-20T12:00:00Z", payment_reference: "CHK-921")),
        bundle_record("payroll_payment_attestation", aire_payment_attestation(722, user_id: 11, time_entry_id: 822, status: "pending_evidence", work_date: "2026-11-22", hours: "2.00")),
        bundle_record("pay_document_request", aire_pay_document_request(822, user_id: 11, status: "open", document_date: "2026-11-25")),
        bundle_record("payroll_manual_allocation", aire_manual_allocation(922, user_id: 11, time_entry_id: 824, status: "issued", work_date: "2026-11-22", pay_date: "2026-12-05", issued_at: "2026-12-05T12:00:00Z", payment_reference: "CHK-922"))
      ], snapshot_key: "aire-req-period-overlap", chunk_size: 10, overrides: { "exported_at" => "2026-12-08T12:00:00Z" })

      overlap_snap_id = TenantScope.with_company(company.id) do
        ExternalWorkforceHistory::SnapshotImporter.new.import!(
          company: company,
          reader: ExternalWorkforceHistory::BundleReader.new(dir),
          authorize: ->(_locked) { org_admin }
        ).fetch(:snapshot_id)
      end

      post "#{base}/snapshots/#{overlap_snap_id}/convert_statements_obligations", headers: headers_for(firm_admin)
      expect(response).to have_http_status(:ok)

      get "#{base}/employees/#{ana.id}/period_evidence", params: { pay_period_id: pay_period.id }, headers: headers_for(firm_admin)
      expect(response).to have_http_status(:ok)
      nov1_ids = response.parsed_body.fetch("open_obligations").map { |o| o.fetch("source_record_id") }
      expect(nov1_ids).to contain_exactly("payroll_payment_attestation:721", "pay_document_request:821")
      nov1_receipt_ids = response.parsed_body.fetch("receipts").map { |r| r.fetch("source_record_id") }
      expect(nov1_receipt_ids).to contain_exactly("payroll_manual_allocation:921")

      get "#{base}/employees/#{ana.id}/period_evidence", params: { pay_period_id: other_period.id }, headers: headers_for(firm_admin)
      expect(response).to have_http_status(:ok)
      nov2_ids = response.parsed_body.fetch("open_obligations").map { |o| o.fetch("source_record_id") }
      expect(nov2_ids).to contain_exactly("payroll_payment_attestation:722", "pay_document_request:822")
      nov2_receipt_ids = response.parsed_body.fetch("receipts").map { |r| r.fetch("source_record_id") }
      expect(nov2_receipt_ids).to contain_exactly("payroll_manual_allocation:922")
    end
  end

  it "rejects incomplete one-sided date ranges on employee period_evidence with 422" do
    get "#{base}/employees/#{ana.id}/period_evidence", params: { period_start: "2026-11-01" }, headers: headers_for(firm_admin)
    expect(response).to have_http_status(:unprocessable_content)
    expect(response.parsed_body.fetch("code")).to eq("period_invalid")

    get "#{base}/employees/#{ana.id}/period_evidence", params: { period_end: "2026-11-15" }, headers: headers_for(firm_admin)
    expect(response).to have_http_status(:unprocessable_content)
    expect(response.parsed_body.fetch("code")).to eq("period_invalid")
  end

  it "forbids time_supervisor, manager, and accountant from reading or converting pay statements and obligations (fail-closed 403)" do
    TenantScope.with_company(company.id) do
      ExternalWorkforceHistory::StatementObligationConverter.new.convert!(
        company: company, snapshot_id: snapshot.id, authorize: ->(_locked) { org_admin }
      )
    end

    [ time_supervisor, manager, accountant ].each do |user|
      [
        [ :post, "#{base}/snapshots/#{snapshot.id}/convert_statements_obligations/preview" ],
        [ :post, "#{base}/snapshots/#{snapshot.id}/convert_statements_obligations" ],
        [ :get, "#{base}/statements_obligations" ],
        [ :get, "#{base}/employees/#{ana.id}/period_evidence?pay_period_id=#{pay_period.id}" ]
      ].each do |verb, path|
        public_send(verb, path, headers: headers_for(user))
        expect(response).to have_http_status(:forbidden), "Expected 403 for #{user.role} on #{verb.upcase} #{path}, got #{response.status}"
        expect(response.headers["Cache-Control"]).to include("no-store")
      end
    end
  end

  it "forbids View As / act sessions on both reads and writes" do
    allow(Current).to receive(:view_as_grant).and_return(instance_double(ViewAsGrant, company_id: company.id, company: company))

    [
      [ :post, "#{base}/snapshots/#{snapshot.id}/convert_statements_obligations/preview" ],
      [ :post, "#{base}/snapshots/#{snapshot.id}/convert_statements_obligations" ],
      [ :get, "#{base}/statements_obligations" ],
      [ :get, "#{base}/employees/#{ana.id}/period_evidence?pay_period_id=#{pay_period.id}" ]
    ].each do |verb, path|
      public_send(verb, path, headers: headers_for(org_admin))
      expect(response).to have_http_status(:forbidden)
      expect(response.parsed_body.fetch("code")).to eq("view_as_forbidden")
    end
  end

  it "returns 404 when phone clock is off, for live companies, and for cross-company IDs" do
    platform = create(:user, role: :super_admin, organization: organization, company: company, clerk_id: "user_p314_super")
    enable_phone_clock_for!(other_company, platform)

    # Cross-company isolation
    post "#{base}/snapshots/#{snapshot.id}/convert_statements_obligations", headers: headers_for(platform, other_company)
    expect(response).to have_http_status(:not_found)
    get "#{base}/employees/#{ana.id}/period_evidence", headers: headers_for(platform, other_company)
    expect(response).to have_http_status(:not_found)

    # Live company dark gate
    get "#{base}/statements_obligations", headers: headers_for(org_admin, real_company)
    expect(response).to have_http_status(:not_found)

    # Phone clock switched off
    latest = TenantScope.with_company(company.id) { CompanyModuleSwitch.open.find_by!(company: company, key: Timekeeping::PhoneClock::SWITCH_KEY) }
    TenantScope.with_company(company.id) do
      ModuleSwitch.turn_off!(company, Timekeeping::PhoneClock::SWITCH_KEY, actor: org_admin, expected_id: latest.id, reason: "Pause")
    end
    post "#{base}/snapshots/#{snapshot.id}/convert_statements_obligations", headers: headers_for(org_admin)
    expect(response).to have_http_status(:not_found)
    expect(response.parsed_body.fetch("code")).to eq("module_switched_off")
  end
end
