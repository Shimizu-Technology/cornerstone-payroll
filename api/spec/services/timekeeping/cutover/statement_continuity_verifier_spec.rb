# frozen_string_literal: true

require "rails_helper"
require "rake"

# p4.02 (#893): across the cutover, current and older statements stay
# retrievable, a link issued before the switch keeps working, a kiosk-only
# worker can still ask for a pay stub, and archived pay document evidence keeps
# its checksums. Dark and read-only: the rehearsals roll back and send nothing,
# and a report passes only on positive evidence for every mandatory check.
RSpec.describe Timekeeping::Cutover::StatementContinuityVerifier do
  include ActiveSupport::Testing::TimeHelpers

  let(:guard_class) { Timekeeping::Cutover::LegacyContinuityGuard }
  let(:native_on) { Date.new(2026, 12, 21) }
  let(:now) { Time.find_zone("Pacific/Guam").local(2026, 12, 14, 9, 0, 0) }
  let(:verifier) { described_class.new(company: company, native_effective_on: native_on, now: Time.current) }

  def check(report, key)
    report.fetch("checks").find { |entry| entry.fetch("key") == key }
  end

  def statuses(report)
    report.fetch("checks").to_h { |entry| [ entry["key"], entry["status"] ] }
  end

  # The real thing: a demo company with the phone clock and pay stubs on, a
  # kiosk-only worker assigned to a site, posted pay stubs before the switch
  # and a link issued before it.
  describe "with a demo company that has posted pay stubs" do
    let(:organization) { create(:organization) }
    let!(:company) do
      create(:company, organization: organization, name: "Stub Demo Co", payroll_environment: "live", demo: true,
        subdomain_slug: "cont-demo",
        test_workspace_manifest: { "version" => 1, "purpose" => "demo", "demo_fixture_key" => "cont-demo" })
    end
    let(:admin) { create(:user, role: :org_admin, organization: organization, company: company, name: "Rosa Admin", clerk_id: "user_cont_admin") }
    let!(:worker) do
      create(:employee, company: company, department: nil, first_name: "Kai", last_name: "Reyes", email: "kai.cont@demo-cont.example")
    end
    let(:stored) { {} }
    let(:post_dates) { [ Date.new(2026, 11, 13), Date.new(2026, 11, 27), Date.new(2026, 12, 11) ] }
    let(:kiosk_mode) { :worker_code_and_pin }
    let(:site_for_worker) { true }

    def post_stub!(employee, pay_date, net: BigDecimal("1234.56"))
      period = create(:pay_period, :committed, company: employee.company, start_date: pay_date - 13, end_date: pay_date - 6,
        pay_date: pay_date, committed_at: pay_date.to_time - 2.days)
      item = create(:payroll_item, pay_period: period, employee: employee, gross_pay: net + 400, net_pay: net, hours_worked: 80,
        pay_rate: BigDecimal("23.45"), payment_delivery_method: "direct_deposit")
      bytes = "%PDF-1.4 stub #{item.id}"
      key = "employee_documents/test/#{item.id}-1.pdf"
      stored[key] = bytes.b
      EmployeeDocument.create!(company_id: employee.company_id, payroll_item: item, revision: 1, status: "posted",
        storage_key: key, sha256: Digest::SHA256.hexdigest(bytes), posted_at: Time.current, payment_line: "Direct deposit")
    end

    def issue_link(document, attributes = {})
      created = Time.current - 1.day
      WorkerStatementLink.create!({
        company: company, employee: worker, origin: "staff", sent_by_user: admin, statement_ref: document.id.to_s,
        pay_date: document.payroll_item.pay_period.pay_date, period_start: document.payroll_item.pay_period.start_date,
        period_end: document.payroll_item.pay_period.end_date, recipient_digest: Digest::SHA256.hexdigest("address"),
        token_digest: WorkerStatementLink.digest(WorkerStatementLink.generate_token), expires_at: created + 72.hours, max_uses: 3,
        use_count: 0, email_status: "sent", emailed_at: created, created_at: created, updated_at: created
      }.merge(attributes))
    end

    around do |example|
      travel_to(now)
      example.run
    ensure
      travel_back
    end

    before do
      allow(EmployeeAppSwitch::Enforcement).to receive(:database_state)
        .and_return({ phase: "enforced", enforced: true, kill_switch_bypass: false, enforced_tables: 1, protected_tables: 1 })
      EmployeeAppSwitch::Enforcement.reset_cache!
      company.client_operating_profiles.create!(
        effective_on: PayrollBusinessClock.today, version: 1, offering: "payroll_service", hours_source: "manual",
        employee_portal_enabled: true,
        options: { "subdomain_enabled" => true, "employee_portal" => { "features" => { "stubs" => true } } }
      )
      activate_employee_app!(company)
      TenantSubdomainRegistry.invalidate!

      auth = ->(_locked) { admin }
      TenantScope.with_company(company.id) do
        ModuleSwitch.turn_on_for_demo!(company, Timekeeping::PhoneClock::SWITCH_KEY, actor: admin, expected_id: nil)
        CompanyWorkweek.create!(
          company: company, starts_on_weekday: 0, starts_at_minutes: 0, timezone: "Pacific/Guam",
          effective_on: Date.new(2026, 1, 1), source: "operator_confirmed", confirmation_status: "confirmed",
          confirmed_by: admin, confirmed_at: Time.current, notes: "Confirmed Sunday Guam workweek"
        )
        assignments = Timekeeping::Assignments.new
        site = assignments.create_site!(company: company, params: { name: "Harbor Yard", code: "HY" }, authorize: auth)[:id]
        group = assignments.create_review_group!(company: company, params: { name: "North", code: "N" }, authorize: auth)[:id]
        if site_for_worker
          assignments.assign_worker!(company: company, employee_id: worker.id,
            params: { site_ids: [ site ], primary_site_id: site, review_group_id: group }, authorize: auth)
        end
        KioskSpecHelpers.use_worker_code_and_pin!(company, actor: admin) if kiosk_mode == :worker_code_and_pin
      end
      allow(R2StorageService).to receive(:new).and_return(instance_double(R2StorageService, download: nil))
      @documents = post_dates.map { |date| post_stub!(worker, date) }
      @link = issue_link(@documents.last)
    end

    it "passes every mandatory check on positive evidence, persisting and sending nothing" do
      before = guard_class::Isolation.snapshot(company)
      report = verifier.verify

      expect(statuses(report)).to eq(
        "current_and_historical_statements" => "pass", "issued_link_continuity" => "pass", "archived_evidence_checksums" => "not_applicable",
        "issued_link_resolution" => "pass", "kiosk_only_path" => "pass", "rollback_isolation" => "pass"
      )
      expect(report).to include("passed" => true, "incomplete" => false, "incomplete_checks" => [])
      expect(check(report, "current_and_historical_statements")["detail"]).to include(
        "statements" => 3, "current_statements" => 1, "older_statements" => 2, "statements_before_boundary" => 3, "scope_violations" => 0
      )
      expect(check(report, "kiosk_only_path")["detail"]).to include(
        "request_recorded" => true, "kiosk_response_blind" => true, "second_request_refused" => true, "request_visible_to_staff" => true,
        "staff_views_blind" => true, "statement_available_to_send" => true, "email_on_file" => true, "request_dismissible" => true,
        "legacy_clock_tables_read" => [], "legacy_tables_written" => [], "clock_unchanged" => true, "stored_shapes_are_blind" => true
      )
      expect(check(report, "rollback_isolation")["detail"]).to include("persisted_changes" => [], "clean" => true)
      expect(guard_class::Isolation.snapshot(company)).to eq(before)
      expect(@link.reload.use_count).to eq(0)
    end

    it "carries no names, addresses, tokens or amounts" do
      tokens = []
      allow(WorkerStatementLink).to receive(:generate_token).and_wrap_original { |original| original.call.tap { |token| tokens << token } }
      json = JSON.generate(verifier.verify)
      expect(tokens).not_to be_empty
      tokens.each { |token| expect(json).not_to include(token) }
      [ "Kai", "Reyes", "kai.cont@demo-cont.example", "Stub Demo Co", "Rosa", "1234.56", "Harbor Yard", "CONT-" ].each do |text|
        expect(json).not_to include(text)
      end
    end

    context "when the time clock identifies workers by PIN only" do
      let(:kiosk_mode) { :pin_only }

      it "passes the kiosk path through the system-assigned PIN" do
        expect(check(verifier.verify, "kiosk_only_path")["status"]).to eq("pass")
      end
    end

    it "runs under the real tenant scope sequence: resolving a link outside the company scope, serving it inside" do
      allow(RlsContextGuard).to receive(:enabled?).and_return(true)
      report = verifier.verify
      expect(report["passed"]).to be(true), report["checks"].reject { |entry| entry["status"] == "pass" }.inspect
    end

    it "reads the module switches and profiles inside the company scope, and resolves the link outside it, under RLS" do
      allow(RlsContextGuard).to receive(:enabled?).and_return(true)
      available_in = []
      allow(WorkerStatements).to receive(:available?).and_wrap_original do |original, *args|
        available_in << TenantScope.current&.company_id
        original.call(*args)
      end
      resolved_in = []
      allow(WorkerStatements::LinkAccess).to receive(:resolve).and_wrap_original do |original, *args|
        resolved_in << TenantScope.current
        original.call(*args)
      end

      report = verifier.verify

      expect(available_in).not_to be_empty
      expect(available_in.uniq).to eq([ company.id.to_s ])
      expect(resolved_in.size).to eq(4)
      expect(resolved_in).to all(be_nil)
      expect(report["passed"]).to be(true)
    end

    it "serves the active copy of the real link with its real expiry and allowance" do
      @link.update_columns(use_count: 1)
      entry = check(verifier.verify, "issued_link_resolution")
      expect(entry["status"]).to eq("pass")
      expect(entry["detail"]).to include("source_issued_before_boundary" => true)
      expect(entry["detail"]["variations"]["active"]).to include("allowance_preserved" => true, "state" => "active")
      expect(entry["detail"]["variations"].transform_values { |outcome| outcome["state"] }).to eq(
        "active" => "active", "expired" => "expired", "used_up" => "used_up", "revoked" => "revoked"
      )
    end

    it "leaves the link rows, the audit log and the kiosk tables as found" do
      counts = -> { [ WorkerStatementLink.count, WorkerStatementRequest.count, AuditLog.count, TimekeepingKioskDevice.count, TimekeepingKioskSession.count ] }
      before = counts.call
      verifier.verify
      expect(counts.call).to eq(before)
    end

    describe "completeness" do
      it "is incomplete and not passed when a mandatory check has nothing to check" do
        WorkerStatementLink.where(company_id: company.id).delete_all
        report = verifier.verify
        expect(statuses(report)).to include("issued_link_continuity" => "not_applicable", "issued_link_resolution" => "not_applicable")
        expect(report).to include("passed" => false, "incomplete" => true)
        expect(report["incomplete_checks"]).to eq(%w[issued_link_continuity issued_link_resolution])
        expect(report["summary"]).to include("fail" => 0)
      end

      it "is incomplete when the only link was issued after the boundary" do
        @link.update_columns(created_at: Time.current + 8.days, updated_at: Time.current + 8.days, expires_at: Time.current + 11.days)
        report = verifier.verify
        expect(check(report, "issued_link_continuity")).to include("status" => "not_applicable")
        expect(check(report, "issued_link_continuity")["detail"]["reason"]).to eq("no_valid_pre_cutover_link")
        expect(check(report, "issued_link_resolution")["detail"]["reason"]).to eq("no_pre_cutover_link_to_resolve")
        expect(report["passed"]).to be(false)
      end

      it "is incomplete when the worker has only one statement (no older coverage)" do
        @link.destroy!
        EmployeeDocument.where(id: @documents.first(2).map(&:id)).delete_all
        entry = check(verifier.verify, "current_and_historical_statements")
        expect(entry).to include("status" => "not_applicable")
        expect(entry["detail"]["reason"]).to eq("missing_older_statement_coverage")
      end

      context "when every statement is after the boundary" do
        let(:post_dates) { [ Date.new(2026, 12, 22), Date.new(2026, 12, 29) ] }

        it "is incomplete for lack of history from before the switch" do
          entry = check(verifier.verify, "current_and_historical_statements")
          expect(entry["status"]).to eq("not_applicable")
          expect(entry["detail"]["reason"]).to eq("missing_historical_coverage")
        end
      end

      it "never passes the kiosk path when nothing is sendable" do
        allow(WorkerStatements).to receive(:sendable).and_return([])
        entry = check(verifier.verify, "kiosk_only_path")
        expect(entry).to include("status" => "not_applicable")
        expect(entry["detail"]["reason"]).to eq("no_kiosk_worker_with_sendable_statement")
      end

      it "never passes the kiosk path without an address on file" do
        worker.update_columns(email: nil)
        expect(check(verifier.verify, "kiosk_only_path")["detail"]["reason"]).to eq("no_kiosk_worker_with_email_on_file")
      end

      context "when the worker is not assigned to a site" do
        let(:site_for_worker) { false }

        it "never passes the kiosk path" do
          expect(check(verifier.verify, "kiosk_only_path")["detail"]["reason"]).to eq("no_kiosk_site_assignment")
        end
      end

      it "skips a worker who has an employee app login" do
        EmployeeAccountLink.create!(user: admin, company: company, employee: worker, status: "active")
        expect(check(verifier.verify, "kiosk_only_path")["detail"]["reason"]).to eq("no_kiosk_only_worker_available")
      end

      it "does not count a worker who already has an open request" do
        WorkerStatementRequest.create!(company: company, employee: worker, source: "kiosk", scope: "latest")
        expect(check(verifier.verify, "kiosk_only_path")["detail"]["reason"]).to eq("no_kiosk_only_worker_available")
      end

      it "is not applicable when the statements feature is off, and a stranded valid link fails" do
        allow(WorkerStatements).to receive(:available?).and_return(false)
        report = verifier.verify
        expect(check(report, "kiosk_only_path")["detail"]["reason"]).to eq("statements_feature_off")
        entry = check(report, "issued_link_continuity")
        expect(entry["status"]).to eq("fail")
        expect(entry["detail"]).to include("unreachable_feature_off" => 1, "feature_available" => false)
        expect(report["passed"]).to be(false)
      end
    end

    describe "failures" do
      it "fails a valid link whose statement is gone" do
        allow(WorkerStatements).to receive(:find_sendable).and_return(nil)
        entry = check(verifier.verify, "issued_link_continuity")
        expect(entry).to include("status" => "fail")
        expect(entry["detail"]["statement_unresolved"]).to eq(1)
      end

      it "fails the kiosk rehearsal by class name only when the request path raises" do
        allow_any_instance_of(Timekeeping::KioskStatementRequests).to receive(:request_statement!)
          .and_raise(ActiveRecord::StatementInvalid, "secret detail")
        report = verifier.verify
        expect(check(report, "kiosk_only_path")).to eq("key" => "kiosk_only_path", "status" => "fail",
          "detail" => { "error_class" => "ActiveRecord::StatementInvalid" })
        expect(JSON.generate(report)).not_to include("secret detail")
        expect(check(report, "rollback_isolation")["status"]).to eq("pass")
        expect(WorkerStatementRequest.count).to eq(0)
      end

      it "fails the rehearsal that tries to send anything, before it leaves" do
        allow_any_instance_of(WorkerStatements::Delivery).to receive(:help_payload).and_wrap_original do |original, *args, **kwargs|
          PortalNotifications::Transport.deliver({ to: "x" }, idempotency_key: "k")
          original.call(*args, **kwargs)
        end
        report = verifier.verify
        expect(check(report, "kiosk_only_path")["detail"]).to eq("error_class" => "Timekeeping::Cutover::LegacyContinuityGuard::Isolation::OutboundAttempt")
        expect(check(report, "rollback_isolation")["detail"]["outbound"]).to include("transport" => 1)
        expect(check(report, "rollback_isolation")["status"]).to eq("fail")
        expect(report["passed"]).to be(false)
      end

      it "fails when the statement request path reads the live legacy clock" do
        allow_any_instance_of(WorkerStatements::Delivery).to receive(:help_payload).and_wrap_original do |original, *args, **kwargs|
          TimeTrackingSource.where(company_id: company.id).to_a
          original.call(*args, **kwargs)
        end
        entry = check(verifier.verify, "kiosk_only_path")
        expect(entry["status"]).to eq("fail")
        expect(entry["detail"]["legacy_clock_tables_read"]).to eq([ "time_tracking_sources" ])
      end

      it "fails when the statement request path writes a legacy table" do
        allow_any_instance_of(WorkerStatements::Delivery).to receive(:help_payload).and_wrap_original do |original, *args, **kwargs|
          TimeTrackingSource.where(company_id: company.id).update_all(updated_at: Time.current)
          original.call(*args, **kwargs)
        end
        entry = check(verifier.verify, "kiosk_only_path")
        expect(entry["status"]).to eq("fail")
        expect(entry["detail"]["legacy_tables_written"]).to eq([ "time_tracking_sources" ])
      end

      it "refuses a write attempted by any read-only check" do
        allow(WorkerStatements).to receive(:statements_for).and_wrap_original do |original, *args|
          create(:organization)
          original.call(*args)
        end
        entry = check(verifier.verify, "current_and_historical_statements")
        expect(entry["status"]).to eq("fail")
        expect(entry["detail"]["error_classes"]).to eq("ActiveRecord::ReadOnlyError" => 1)
      end
    end

    describe "containment" do
      it "runs only the reads on a production build that is not an isolated rehearsal, and reports the rest as not run" do
        allow(Rails.env).to receive(:production?).and_return(true)
        stub_const("ENV", ENV.to_h.merge("DEPLOYMENT_ENV" => "production"))
        before = guard_class::Isolation.snapshot(company)

        report = verifier.verify

        expect(statuses(report)).to eq(
          "current_and_historical_statements" => "pass", "issued_link_continuity" => "pass", "archived_evidence_checksums" => "not_applicable",
          "issued_link_resolution" => "not_run", "kiosk_only_path" => "not_run", "rollback_isolation" => "not_run"
        )
        expect(check(report, "kiosk_only_path")["detail"]).to eq("reason" => "isolated_environment_required")
        expect(report).to include("passed" => false, "incomplete" => true)
        expect(report["incomplete_checks"]).to eq(%w[issued_link_resolution kiosk_only_path rollback_isolation])
        expect(guard_class::Isolation.snapshot(company)).to eq(before)
      end
    end

    describe "logging" do
      it "keeps SQL parameters out of the log for the whole run" do
        logger = ActiveRecord::Base.logger
        skip "no silenceable logger" unless logger.respond_to?(:silence)
        levels = []
        allow(WorkerStatements).to receive(:statements_for).and_wrap_original do |original, *args|
          levels << logger.level
          original.call(*args)
        end
        allow(WorkerStatements).to receive(:find_sendable).and_wrap_original do |original, *args|
          levels << logger.level
          original.call(*args)
        end
        verifier.verify
        expect(levels).not_to be_empty
        expect(levels.uniq).to eq([ Logger::FATAL ])
        expect(logger.level).not_to eq(Logger::FATAL)
      end
    end

    describe "archived external evidence" do
      def snapshot_with(records, status: "verified")
        snapshot = ExternalWorkforceSnapshot.create!(
          company: company, source_system: "aire", snapshot_key: "aire-full-2026-12-07", contract_version: 1,
          bundle_sha256: Digest::SHA256.hexdigest("bundle"), manifest_canonical: "{}", manifest_sha256: Digest::SHA256.hexdigest("{}"),
          expected_record_count: records.size, status: "in_progress", started_by_user: admin, last_attempt_at: Time.current
        )
        records.each_with_index do |(type, payload_text), index|
          ExternalWorkforceSnapshotRecord.create!(
            company: company, snapshot: snapshot, source_system: "aire", record_type: type, source_id: (index + 1).to_s,
            canonical_payload: payload_text, payload_sha256: Digest::SHA256.hexdigest(payload_text), payload_bytesize: payload_text.bytesize,
            chunk_index: 0, created_at: Time.current
          )
        end
        snapshot.update!(status: "completed", completed_at: Time.current)
        snapshot.update!(status: "verified", verified_at: Time.current, verified_by_user: admin) if status == "verified"
        snapshot
      end

      def canonical(payload)
        ExternalWorkforceHistory::Contract.canonical_json(payload)
      end

      it "is not applicable without a verified snapshot, and does not make the report incomplete" do
        snapshot_with([ [ "pay_document_item", canonical({ "id" => 1 }) ] ], status: "completed")
        report = verifier.verify
        expect(check(report, "archived_evidence_checksums")).to include("status" => "not_applicable", "detail" => { "reason" => "no_verified_snapshot" })
        expect(report["passed"]).to be(true)
      end

      it "is not applicable when the snapshot holds no pay document records" do
        snapshot_with([ [ "worker", canonical({ "id" => 1 }) ] ])
        expect(check(verifier.verify, "archived_evidence_checksums")["detail"]).to eq("reason" => "no_pay_document_records")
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

    describe "the report" do
      it "has a stable digest over the whole report" do
        report = verifier.verify
        expect(report["digest_sha256"]).to match(/\A\h{64}\z/)
        expect(report["digest_sha256"]).to eq(described_class.digest(report))
        expect(verifier.verify["digest_sha256"]).to eq(report["digest_sha256"])
        expect(described_class.digest(report.merge("passed" => !report["passed"]))).not_to eq(report["digest_sha256"])
      end
    end

    describe "rake timekeeping_cutover:verify_continuity" do
      let(:keys) { %w[COMPANY_ID NATIVE_EFFECTIVE_ON EXPECTED_COMPANY_NAME DEPLOYMENT_ENV] }

      around do |example|
        saved = keys.index_with { |key| ENV[key] }
        keys.each { |key| ENV[key] = nil }
        example.run
      ensure
        saved.each { |key, value| ENV[key] = value }
      end

      before { Rails.application.load_tasks unless Rake::Task.task_defined?("timekeeping_cutover:verify_continuity") }

      def run_task
        out = StringIO.new
        err = StringIO.new
        status = nil
        $stdout = out
        $stderr = err
        begin
          task = Rake::Task["timekeeping_cutover:verify_continuity"]
          task.reenable
          task.invoke
        rescue SystemExit => exit
          status = exit.status
        ensure
          $stdout = STDOUT
          $stderr = STDERR
        end
        [ out.string, err.string, status ]
      end

      it "names the database, prints zero-PII JSON with a digest, and exits clean only when every mandatory check passed" do
        ENV.update("COMPANY_ID" => company.id.to_s, "NATIVE_EFFECTIVE_ON" => "2026-12-21", "EXPECTED_COMPANY_NAME" => company.name)
        stdout, stderr, status = run_task

        expect(status).to be_nil, stderr
        expect(stderr).to match(/\ADB target \(test\): \S+ \S+/)
        expect(stderr).not_to match(/password|postgres:\/\//i)
        report = JSON.parse(stdout)
        expect(report).to include("contract" => "timekeeping_cutover_continuity.v1", "company_id" => company.id, "passed" => true,
          "incomplete" => false, "failed" => false)
        expect(report["late_legacy_work"]["passed"]).to be(true)
        expect(report["digest_sha256"]).to eq(described_class.digest(report))
        expect(stderr).to include(report["digest_sha256"])
        [ company.name, "Kai", "Reyes", "kai.cont@demo-cont.example" ].each { |text| expect(stdout).not_to include(text) }
      end

      it "works under the real tenant scope sequence" do
        allow(RlsContextGuard).to receive(:enabled?).and_return(true)
        ENV.update("COMPANY_ID" => company.id.to_s, "NATIVE_EFFECTIVE_ON" => "2026-12-21")
        _stdout, stderr, status = run_task
        expect(status).to be_nil, stderr
      end

      it "exits non-zero and says INCOMPLETE when a mandatory check had nothing to check" do
        WorkerStatementLink.where(company_id: company.id).delete_all
        ENV.update("COMPANY_ID" => company.id.to_s, "NATIVE_EFFECTIVE_ON" => "2026-12-21")
        stdout, stderr, status = run_task

        expect(status).to eq(1)
        expect(stderr).to include("INCOMPLETE").and include("issued_link_continuity")
        expect(stderr).not_to include("OK:")
        expect(JSON.parse(stdout)).to include("passed" => false, "incomplete" => true, "failed" => false)
      end

      it "exits non-zero and says INCOMPLETE on a production build, running only the reads" do
        allow(Rails.env).to receive(:production?).and_return(true)
        ENV.update("COMPANY_ID" => company.id.to_s, "NATIVE_EFFECTIVE_ON" => "2026-12-21", "DEPLOYMENT_ENV" => "production")
        stdout, stderr, status = run_task

        expect(status).to eq(1)
        expect(stderr).to include("INCOMPLETE")
        report = JSON.parse(stdout)
        expect(report["late_legacy_work"]).to include("not_run" => true, "incomplete" => true, "passed" => false)
        expect(statuses(report["statement_continuity"])).to include("kiosk_only_path" => "not_run")
        expect(AuditLog.where(company_id: company.id, record_type: guard_class::LEDGER_RECORD_TYPE)).to be_empty
      end

      it "exits non-zero and says FAILED when a check fails, still printing the report" do
        allow(WorkerStatements).to receive(:statements_for).and_raise(ActiveRecord::StatementInvalid)
        ENV.update("COMPANY_ID" => company.id.to_s, "NATIVE_EFFECTIVE_ON" => "2026-12-21")
        stdout, stderr, status = run_task

        expect(status).to eq(1)
        expect(JSON.parse(stdout)).to include("passed" => false, "failed" => true)
        expect(stderr).to include("FAILED")
      end

      it "refuses a missing or bad input without repeating it" do
        ENV.update("NATIVE_EFFECTIVE_ON" => "2026-12-21")
        expect(run_task.last).to eq(1)

        ENV.update("COMPANY_ID" => "7; DROP TABLE secrets")
        _stdout, stderr, status = run_task
        expect(status).to eq(1)
        expect(stderr).not_to include("DROP")
        expect(stderr).to include("COMPANY_ID must be a positive whole number")

        ENV.update("COMPANY_ID" => "987654321", "NATIVE_EFFECTIVE_ON" => "tomorrow-ish")
        _stdout, stderr, status = run_task
        expect(status).to eq(1)
        expect(stderr).not_to include("tomorrow")

        ENV.update("NATIVE_EFFECTIVE_ON" => "2026-12-21")
        _stdout, stderr, status = run_task
        expect([ status, stderr ]).to match([ 1, a_string_including("Company not found") ])
        expect(stderr).not_to include("987654321")

        ENV.update("COMPANY_ID" => company.id.to_s, "EXPECTED_COMPANY_NAME" => "Somewhere Else")
        stdout, stderr, status = run_task
        expect(status).to eq(1)
        expect(stdout).to be_empty
        expect([ company.name, "Somewhere Else" ].any? { |text| stderr.include?(text) }).to be(false)
      end
    end
  end

  # Statement reads faked at the EmployeeStatements boundary (as the p3.07
  # sendable spec does), for the cases a real fixture can't easily make.
  describe "with stubbed statement reads" do
    let(:organization) { create(:organization) }
    let(:company) { create(:company, organization: organization) }
    let!(:worker) { create(:employee, company: company, first_name: "Ana", last_name: "Cruz", email: "ana.cont@example.test") }
    let!(:former) { create(:employee, company: company, status: "terminated", termination_date: Date.new(2026, 6, 30)) }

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

    before do
      statements = {
        worker.id => fake_statements([ stub_statement(103, Date.new(2026, 12, 25)), stub_statement(102, Date.new(2026, 12, 11)),
                                       stub_statement(101, Date.new(2026, 11, 27), withdrawn: true) ]),
        former.id => fake_statements([ stub_statement(201, Date.new(2026, 6, 26), employee: former) ])
      }
      allow(WorkerStatements).to receive(:statements_for) { |_company_id, employee_id| statements.fetch(employee_id, fake_statements([])) }
      allow(WorkerStatements).to receive(:available?).and_return(true)
      allow(WorkerStatements).to receive(:sendable).and_return([])
    end

    it "reads current and older statements for current and former workers, each retrievable again" do
      entry = check(verifier.verify, "current_and_historical_statements")
      expect(entry["status"]).to eq("pass")
      expect(entry["detail"]).to include(
        "workers_total" => 2, "workers_checked" => 2, "truncated" => false, "current_workers" => 1, "former_workers" => 1,
        "workers_with_statements" => 2, "statements" => 4, "current_statements" => 2, "older_statements" => 2,
        "statements_before_boundary" => 3, "statements_on_or_after_boundary" => 1, "withdrawn" => 1, "covers_boundary" => true,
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

    it "bounds a former worker with a former login to the access end date" do
      user = create(:user, role: :portal_employee, organization: organization, company: company)
      link = EmployeeAccountLink.create!(user: user, company: company, employee: former, status: "former", former_access_until: Time.zone.local(2026, 6, 30))
      bounded = fake_statements([ stub_statement(201, Date.new(2026, 7, 10), employee: former) ])
      allow(EmployeeStatements).to receive(:new).and_call_original
      allow(EmployeeStatements).to receive(:new).with(link: link).and_return(bounded)
      entry = check(verifier.verify, "current_and_historical_statements")
      expect(entry["detail"]).to include("former_workers_bounded" => 1, "access_bound_violations" => 1)
      expect(entry["status"]).to eq("fail")
    end

    it "marks a mandatory check that is missing from the results as incomplete, never as a pass" do
      report = verifier.send(:build_report, [ { "key" => "rollback_isolation", "status" => "pass" } ])
      expect(report).to include("passed" => false, "incomplete" => true)
      expect(report["incomplete_checks"]).to eq(described_class::MANDATORY_CHECKS - [ "rollback_isolation" ])
      expect(verifier.send(:build_report, [])["incomplete_checks"]).to eq(described_class::MANDATORY_CHECKS)
    end

    it "is not applicable when no worker has a statement" do
      allow(WorkerStatements).to receive(:statements_for).and_return(fake_statements([]))
      entry = check(verifier.verify, "current_and_historical_statements")
      expect(entry).to include("status" => "not_applicable")
      expect(entry["detail"]["reason"]).to eq("no_statements")
    end

    it "can't pass on a report where only some checks passed" do
      report = verifier.verify
      expect(report["checks"].count { |entry| entry["status"] == "pass" }).to be < report["checks"].size
      expect(report).to include("passed" => false, "incomplete" => true)
    end
  end
end
