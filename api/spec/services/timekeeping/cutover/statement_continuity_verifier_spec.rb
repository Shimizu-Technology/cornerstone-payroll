# frozen_string_literal: true

require "rails_helper"
require "rake"

# p4.02 (#893): across the cutover, current and older statements stay
# retrievable, a link issued before the switch keeps working, a kiosk-only
# worker can still ask for a pay stub, and archived pay document evidence keeps
# its checksums. Dark and read-only: the rehearsals roll back and send nothing.
RSpec.describe Timekeeping::Cutover::StatementContinuityVerifier do
  let(:organization) { create(:organization) }
  let(:company) { create(:company, organization: organization) }
  let(:native_on) { Date.new(2026, 12, 21) }
  let(:now) { Time.find_zone("Pacific/Guam").local(2026, 12, 14, 9, 0, 0) }
  let(:verifier) { described_class.new(company: company, native_effective_on: native_on, now: now) }
  let(:sender) { create(:user, organization: organization, company: company) }
  let!(:worker) { create(:employee, company: company, first_name: "Ana", last_name: "Cruz", email: "ana.cont@example.test") }
  let(:feature_on) { true }

  # A statement shaped like EmployeeStatements::Statement for a posted pay stub.
  def stub_statement(id, pay_date, employee: worker, company_id: company.id, withdrawn: false)
    period = double(pay_date: pay_date, voided?: withdrawn)
    item = double(company_id: company_id, employee_id: employee.id, check_date: nil, pay_period: period, payroll_reversed_at: nil)
    document = double(id: id, company_id: company_id, employee_id: employee.id, payroll_item: item)
    EmployeeStatements::Statement.new(kind: :payroll, document: document)
  end

  def fake_statements(rows, find_ok: true)
    statements = instance_double(EmployeeStatements)
    allow(statements).to receive(:page) do |page:|
      slice = rows.each_slice(2).to_a
      EmployeeStatements::Page.new(statements: slice.fetch(page - 1, []), years: [], next_page: (page + 1 if page < slice.size))
    end
    allow(statements).to receive(:find) { |id| find_ok ? rows.find { |row| row.id == id } : nil }
    statements
  end

  def check(report, key)
    report.fetch("checks").find { |entry| entry.fetch("key") == key }
  end

  before do
    allow(WorkerStatements).to receive(:available?).and_return(feature_on)
  end

  describe "current and older statements" do
    let!(:former) { create(:employee, company: company, status: "terminated", termination_date: Date.new(2026, 6, 30)) }

    before do
      statements = {
        worker.id => fake_statements([ stub_statement(103, Date.new(2026, 12, 25)), stub_statement(102, Date.new(2026, 12, 11)),
                                       stub_statement(101, Date.new(2026, 11, 27), withdrawn: true) ]),
        former.id => fake_statements([ stub_statement(201, Date.new(2026, 6, 26), employee: former) ])
      }
      allow(WorkerStatements).to receive(:statements_for) { |_company_id, employee_id| statements.fetch(employee_id, fake_statements([])) }
      allow(WorkerStatements).to receive(:sendable).and_return([])
    end

    it "reads current and older statements for current and former workers, each retrievable again" do
      detail = check(verifier.verify, "current_and_historical_statements")
      expect(detail).to include("status" => "pass")
      expect(detail["detail"]).to include(
        "workers_total" => 2, "workers_checked" => 2, "truncated" => false, "current_workers" => 1, "former_workers" => 1,
        "workers_with_statements" => 2, "statements" => 4, "statements_before_boundary" => 3,
        "statements_on_or_after_boundary" => 1, "withdrawn" => 1, "covers_boundary" => true,
        "scope_violations" => 0, "round_trip_failures" => 0, "access_bound_violations" => 0
      )
    end

    it "fails a statement whose rows belong to another company" do
      allow(WorkerStatements).to receive(:statements_for).with(company.id, worker.id)
        .and_return(fake_statements([ stub_statement(103, Date.new(2026, 12, 11), company_id: company.id + 1) ]))
      entry = check(verifier.verify, "current_and_historical_statements")
      expect(entry["status"]).to eq("fail")
      expect(entry["detail"]["scope_violations"]).to eq(1)
    end

    it "fails a statement that can't be found again by its ID" do
      allow(WorkerStatements).to receive(:statements_for).with(company.id, worker.id)
        .and_return(fake_statements([ stub_statement(103, Date.new(2026, 12, 11)) ], find_ok: false))
      entry = check(verifier.verify, "current_and_historical_statements")
      expect(entry).to include("status" => "fail")
      expect(entry["detail"]["round_trip_failures"]).to eq(1)
    end

    it "reports a read error by class only and fails" do
      broken = instance_double(EmployeeStatements)
      allow(broken).to receive(:page).and_raise(ActiveRecord::StatementInvalid, "secret detail")
      allow(WorkerStatements).to receive(:statements_for).with(company.id, worker.id).and_return(broken)
      report = verifier.verify
      entry = check(report, "current_and_historical_statements")
      expect(entry).to include("status" => "fail")
      expect(entry["detail"]["error_classes"]).to eq("ActiveRecord::StatementInvalid" => 1)
      expect(JSON.generate(report)).not_to include("secret detail")
    end

    it "refuses a write attempted by any read-only check" do
      broken = instance_double(EmployeeStatements)
      allow(broken).to receive(:page) { create(:organization) }
      allow(WorkerStatements).to receive(:statements_for).with(company.id, worker.id).and_return(broken)
      entry = check(verifier.verify, "current_and_historical_statements")
      expect(entry["status"]).to eq("fail")
      expect(entry["detail"]["error_classes"]).to eq("ActiveRecord::ReadOnlyError" => 1)
    end

    it "bounds a former worker with a former login to the access end date" do
      user = create(:user, role: :portal_employee, organization: organization, company: company)
      link = EmployeeAccountLink.create!(user: user, company: company, employee: former, status: "former", former_access_until: Time.zone.local(2026, 6, 30))
      bounded = fake_statements([ stub_statement(201, Date.new(2026, 7, 10), employee: former) ])
      allow(EmployeeStatements).to receive(:new).with(link: link).and_return(bounded)
      entry = check(verifier.verify, "current_and_historical_statements")
      expect(entry["detail"]).to include("former_workers_bounded" => 1, "access_bound_violations" => 1)
      expect(entry["status"]).to eq("fail")
    end

    it "is not applicable when no worker has a statement" do
      allow(WorkerStatements).to receive(:statements_for).and_return(fake_statements([]))
      expect(check(verifier.verify, "current_and_historical_statements")).to include("status" => "not_applicable")
    end
  end

  describe "a link issued before the switch" do
    let(:entry) { WorkerStatements::Entry.new(id: "101", pay_date: Date.new(2026, 12, 4), period_start: Date.new(2026, 11, 16), period_end: Date.new(2026, 11, 29)) }
    let(:statements) { instance_double(EmployeeStatements) }

    def issue_link(attributes = {})
      created = (now - 2.days)
      WorkerStatementLink.create!({
        company: company, employee: worker, origin: "staff", sent_by_user: sender, statement_ref: "101", pay_date: Date.new(2026, 12, 4),
        period_start: Date.new(2026, 11, 16), period_end: Date.new(2026, 11, 29), recipient_digest: Digest::SHA256.hexdigest("addr"),
        token_digest: WorkerStatementLink.digest(WorkerStatementLink.generate_token), expires_at: created + 72.hours, max_uses: 3,
        use_count: 0, email_status: "sent", emailed_at: created, created_at: created, updated_at: created
      }.merge(attributes))
    end

    before do
      allow(WorkerStatements).to receive(:find_sendable).and_return(entry)
      allow(WorkerStatements).to receive(:statements_for).and_return(statements)
      allow(statements).to receive(:pdf_document)
      allow(statements).to receive(:page).and_return(EmployeeStatements::Page.new(statements: [], years: [], next_page: nil))
    end

    it "is not applicable without any link" do
      report = verifier.verify
      expect(check(report, "issued_link_continuity")).to include("status" => "not_applicable")
      expect(check(report, "issued_link_resolution")).to include("status" => "not_applicable", "detail" => { "reason" => "no_valid_link_to_resolve" })
    end

    it "counts each state and finds the still-valid link still resolving to its statement" do
      issue_link
      issue_link(token_digest: WorkerStatementLink.digest(WorkerStatementLink.generate_token), expires_at: now - 1.hour)
      issue_link(token_digest: WorkerStatementLink.digest(WorkerStatementLink.generate_token), revoked_at: now - 1.hour)
      issue_link(token_digest: WorkerStatementLink.digest(WorkerStatementLink.generate_token), use_count: 3)
      entry = check(verifier.verify, "issued_link_continuity")
      expect(entry["status"]).to eq("pass")
      expect(entry["detail"]).to include(
        "links_total" => 4, "valid_links" => 1, "issued_before_boundary" => 1, "resolves_to_statement" => 1, "feature_available" => true,
        "states" => { "active" => 1, "expired" => 1, "revoked" => 1, "used_up" => 1 }
      )
    end

    it "fails a valid link whose statement is gone" do
      issue_link
      allow(WorkerStatements).to receive(:find_sendable).and_return(nil)
      entry = check(verifier.verify, "issued_link_continuity")
      expect(entry).to include("status" => "fail")
      expect(entry["detail"]["statement_unresolved"]).to eq(1)
    end

    context "when the statements feature is off" do
      let(:feature_on) { false }

      it "fails a valid link the switch would strand" do
        issue_link
        entry = check(verifier.verify, "issued_link_continuity")
        expect(entry["status"]).to eq("fail")
        expect(entry["detail"]).to include("unreachable_feature_off" => 1, "feature_available" => false)
        expect(check(verifier.verify, "issued_link_resolution")).to include("status" => "not_applicable")
      end
    end

    it "proves the live link resolves and the expired, used-up and revoked variations are refused, leaving nothing behind" do
      source = issue_link
      before = [ WorkerStatementLink.count, AuditLog.count ]
      entry = check(verifier.verify, "issued_link_resolution")

      expect(entry["status"]).to eq("pass")
      expect(entry["detail"]["variations"].transform_values { |outcome| outcome["state"] }).to eq(
        "active" => "active", "expired" => "expired", "used_up" => "used_up", "revoked" => "revoked"
      )
      expect(entry["detail"]["variations"].values).to all(include("resolved_to_company" => true, "page_is_blind" => true, "uses_unchanged" => true))
      expect([ WorkerStatementLink.count, AuditLog.count ]).to eq(before)
      expect(source.reload.use_count).to eq(0)
    end
  end

  describe "a kiosk-only worker" do
    let(:entry) { WorkerStatements::Entry.new(id: "101", pay_date: Date.new(2026, 12, 4), period_start: nil, period_end: nil) }

    before do
      sender
      allow(WorkerStatements).to receive(:sendable).and_return([ entry ])
    end

    it "records the request, refuses a second open one, can be fulfilled, and touches neither legacy time nor the clock" do
      before = [ WorkerStatementRequest.count, AuditLog.count ]
      result = check(verifier.verify, "kiosk_only_path")
      expect(result["status"]).to eq("pass"), result.inspect
      expect(result["detail"]).to include(
        "request_recorded" => true, "second_open_request_refused" => true, "statement_available_to_send" => true,
        "request_fulfillable" => true, "stored_shapes_are_blind" => true, "legacy_tables_touched" => [], "clock_unchanged" => true
      )
      expect([ WorkerStatementRequest.count, AuditLog.count ]).to eq(before)
    end

    it "skips a worker who has an employee app login" do
      user = create(:user, role: :portal_employee, organization: organization, company: company)
      EmployeeAccountLink.create!(user: user, company: company, employee: worker, status: "active")
      expect(check(verifier.verify, "kiosk_only_path")).to include("status" => "not_applicable", "detail" => { "reason" => "no_kiosk_only_worker_available" })
    end

    it "fails when the request path reads a legacy time table" do
      allow(WorkerStatements).to receive(:sendable) { TimeTrackingSource.where(company_id: company.id).to_a && [ entry ] }
      result = check(verifier.verify, "kiosk_only_path")
      expect(result["status"]).to eq("fail")
      expect(result["detail"]["legacy_tables_touched"]).to eq([ "time_tracking_sources" ])
    end

    it "does not count a worker who already has an open request" do
      WorkerStatementRequest.create!(company: company, employee: worker, source: "kiosk", scope: "latest")
      expect(check(verifier.verify, "kiosk_only_path")).to include("status" => "not_applicable")
    end

    it "fails by class name only when the request path raises" do
      allow(WorkerStatements).to receive(:sendable).and_raise(ActiveRecord::StatementInvalid, "secret detail")
      report = verifier.verify
      expect(check(report, "kiosk_only_path")).to eq("key" => "kiosk_only_path", "status" => "fail", "detail" => { "error_class" => "ActiveRecord::StatementInvalid" })
      expect(JSON.generate(report)).not_to include("secret detail")
      expect(WorkerStatementRequest.count).to eq(0)
      expect(check(report, "rollback_isolation")).to include("status" => "pass")
    end

    it "fails the rehearsal that tries to send anything out" do
      allow(WorkerStatements).to receive(:sendable) { PortalNotifications::Transport.deliver({ to: "x" }, idempotency_key: "k") }
      report = verifier.verify
      expect(check(report, "kiosk_only_path")["detail"]).to eq("error_class" => "Timekeeping::Cutover::LegacyContinuityGuard::Isolation::OutboundAttempt")
      expect(check(report, "rollback_isolation")["detail"]["outbound"]).to include("transport" => 1)
      expect(check(report, "rollback_isolation")).to include("status" => "fail")
    end

    it "is not applicable when the feature is off" do
      allow(WorkerStatements).to receive(:available?).and_return(false)
      expect(check(verifier.verify, "kiosk_only_path")).to include("status" => "not_applicable", "detail" => { "reason" => "statements_feature_off" })
    end
  end

  describe "archived external evidence" do
    def snapshot_with(records, status: "verified")
      snapshot = ExternalWorkforceSnapshot.create!(
        company: company, source_system: "aire", snapshot_key: "aire-full-2026-12-07", contract_version: 1,
        bundle_sha256: Digest::SHA256.hexdigest("bundle"), manifest_canonical: "{}", manifest_sha256: Digest::SHA256.hexdigest("{}"),
        expected_record_count: records.size, status: "in_progress", started_by_user: sender, last_attempt_at: now
      )
      records.each_with_index do |(type, payload_text), index|
        ExternalWorkforceSnapshotRecord.create!(
          company: company, snapshot: snapshot, source_system: "aire", record_type: type, source_id: (index + 1).to_s,
          canonical_payload: payload_text, payload_sha256: Digest::SHA256.hexdigest(payload_text), payload_bytesize: payload_text.bytesize,
          chunk_index: 0, created_at: now
        )
      end
      snapshot.update!(status: "completed", completed_at: now)
      snapshot.update!(status: "verified", verified_at: now, verified_by_user: sender) if status == "verified"
      snapshot
    end

    def canonical(payload)
      ExternalWorkforceHistory::Contract.canonical_json(payload)
    end

    it "is not applicable without a verified snapshot" do
      snapshot_with([ [ "pay_document_item", canonical({ "id" => 1 }) ] ], status: "completed")
      expect(check(verifier.verify, "archived_evidence_checksums")).to include("status" => "not_applicable", "detail" => { "reason" => "no_verified_snapshot" })
    end

    it "is not applicable when the snapshot holds no pay document records" do
      snapshot_with([ [ "worker", canonical({ "id" => 1 }) ] ])
      expect(check(verifier.verify, "archived_evidence_checksums")).to include("status" => "not_applicable", "detail" => { "reason" => "no_pay_document_records" })
    end

    it "passes when every pay document record keeps a valid SHA-256 and canonical bytes" do
      snapshot = snapshot_with([ [ "pay_document_item", canonical({ "id" => 1 }) ], [ "pay_document_download", canonical({ "id" => 2, "n" => 3 }) ],
                                 [ "worker", canonical({ "id" => 3 }) ] ])
      entry = check(verifier.verify, "archived_evidence_checksums")
      expect(entry["status"]).to eq("pass")
      expect(entry["detail"]).to include("snapshot_id" => snapshot.id, "bundle_sha256" => snapshot.bundle_sha256, "records" => 2, "failed" => 0,
        "records_by_type" => { "pay_document_download" => 1, "pay_document_item" => 1 })
    end

    it "fails a record whose stored bytes are not the canonical form" do
      snapshot_with([ [ "pay_document_item", "{\"id\": 1}" ] ])
      entry = check(verifier.verify, "archived_evidence_checksums")
      expect(entry["status"]).to eq("fail")
      expect(entry["detail"]["failed"]).to eq(1)
      expect(entry["detail"]["failures"].first).to include("record_type" => "pay_document_item")
    end
  end

  describe "#verify" do
    it "refuses every write in the read-only checks" do
      expect(ActiveRecord::Base).to receive(:while_preventing_writes).and_call_original
      verifier.verify
    end

    it "persists nothing, sends nothing, and carries a stable digest" do
      stranger = create(:company)
      before = Timekeeping::Cutover::LegacyContinuityGuard::Isolation.snapshot(company)
      report = verifier.verify
      isolation = check(report, "rollback_isolation")

      expect(isolation).to include("status" => "pass")
      expect(isolation["detail"]).to include("rolled_back" => true, "persisted_changes" => [])
      expect(isolation["detail"]["outbound"]).to eq("mail" => 0, "jobs" => 0, "transport" => 0)
      expect(Timekeeping::Cutover::LegacyContinuityGuard::Isolation.snapshot(company)).to eq(before)
      expect(stranger).to be_present

      expect(report["digest_sha256"]).to match(/\A\h{64}\z/)
      expect(report["digest_sha256"]).to eq(described_class.digest(report))
      expect(verifier.verify["digest_sha256"]).to eq(report["digest_sha256"])
      expect(described_class.digest(report.merge("passed" => !report["passed"]))).not_to eq(report["digest_sha256"])
    end

    it "carries no names, addresses, tokens or amounts" do
      json = JSON.generate(verifier.verify)
      [ "Ana", "Cruz", "ana.cont@example.test", company.name ].each { |text| expect(json).not_to include(text) }
    end

    it "passes overall when every check passes or does not apply" do
      report = verifier.verify
      expect(report["checks"].map { |entry| entry["key"] }).to eq(%w[
        current_and_historical_statements issued_link_continuity archived_evidence_checksums issued_link_resolution kiosk_only_path rollback_isolation
      ])
      expect(report["summary"].values.sum).to eq(6)
      expect(report["passed"]).to be(report["summary"]["fail"].zero?)
    end
  end

  describe "rake timekeeping_cutover:verify_continuity" do
    let(:keys) { %w[COMPANY_ID NATIVE_EFFECTIVE_ON EXPECTED_COMPANY_NAME] }

    around do |example|
      saved = keys.index_with { |key| ENV[key] }
      example.run
    ensure
      saved.each { |key, value| ENV[key] = value }
    end

    before { Rails.application.load_tasks unless Rake::Task.task_defined?("timekeeping_cutover:verify_continuity") }

    def invoke
      task = Rake::Task["timekeeping_cutover:verify_continuity"]
      task.reenable
      task.invoke
    end

    def run_task
      out = StringIO.new
      err = StringIO.new
      status = nil
      $stdout = out
      $stderr = err
      begin
        invoke
      rescue SystemExit => exit
        status = exit.status
      ensure
        $stdout = STDOUT
        $stderr = STDERR
      end
      [ out.string, err.string, status ]
    end

    it "names the database, prints zero-PII JSON with a digest, and exits clean when nothing fails" do
      ENV.update("COMPANY_ID" => company.id.to_s, "NATIVE_EFFECTIVE_ON" => "2026-12-21", "EXPECTED_COMPANY_NAME" => company.name)
      stdout, stderr, status = run_task

      expect(status).to be_nil
      expect(stderr).to match(/\ADB target \(test\): \S+ \S+/)
      expect(stderr).not_to match(/password|postgres:\/\//i)
      report = JSON.parse(stdout)
      expect(report).to include("contract" => "timekeeping_cutover_continuity.v1", "company_id" => company.id, "passed" => true)
      expect(report["late_legacy_work"]["passed"]).to be(true)
      expect(report["digest_sha256"]).to eq(described_class.digest(report))
      expect(stderr).to include(report["digest_sha256"])
      expect(stdout).not_to include(company.name)
      expect(stdout).not_to include("ana.cont@example.test")
    end

    it "exits non-zero when any check fails, still printing the report" do
      ENV.update("COMPANY_ID" => company.id.to_s, "NATIVE_EFFECTIVE_ON" => "2026-12-21")
      allow(WorkerStatements).to receive(:statements_for).and_raise(ActiveRecord::StatementInvalid)
      stdout, stderr, status = run_task

      expect(status).to eq(1)
      expect(JSON.parse(stdout)["passed"]).to be(false)
      expect(stderr).to include("FAILED")
    end

    it "refuses a missing company, a wrong expected name and a bad date, before reading anything" do
      ENV.update("COMPANY_ID" => nil, "NATIVE_EFFECTIVE_ON" => "2026-12-21")
      expect(run_task.last).to eq(1)
      ENV.update("COMPANY_ID" => company.id.to_s, "NATIVE_EFFECTIVE_ON" => "tomorrow")
      expect(run_task.last).to eq(1)
      ENV.update("NATIVE_EFFECTIVE_ON" => "2026-12-21", "EXPECTED_COMPANY_NAME" => "Somewhere Else")
      stdout, stderr, status = run_task
      expect(status).to eq(1)
      expect(stdout).to be_empty
      expect(stderr).not_to include(company.name)
    end
  end
end
