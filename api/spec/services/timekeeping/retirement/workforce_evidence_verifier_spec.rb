# frozen_string_literal: true

require "rails_helper"
require "rake"

# p5.01 (#897): with the prior timekeeping service detached in a rolled-back
# rehearsal, retained workforce evidence restores intact, an authorized
# records owner finds and opens it, everyone else is refused, and an active
# hold blocks expiration until it is released. Dark: the inventory reads in a
# read-only transaction, the rehearsal rolls back and reaches no network, and
# a report passes only on positive evidence for every mandatory check.
RSpec.describe Timekeeping::Retirement::WorkforceEvidenceVerifier do
  include WorkforceEvidenceHelpers

  let(:isolation) { Timekeeping::Cutover::LegacyContinuityGuard::Isolation }
  let(:organization) { create(:organization) }
  let(:company) { aire_demo_company(name: "Retired Evidence Demo", organization: organization) }
  let(:owner) { create(:user, role: :org_admin, organization: organization, company: company, clerk_id: "user_p501v_owner") }
  let!(:manager) { create(:user, role: :manager, organization: organization, company: company, clerk_id: "user_p501v_manager") }
  let!(:ana) { create(:employee, company: company, first_name: "Ana", last_name: "Cruz", email: "ana@harborfinch.test") }
  let!(:pay_period) do
    create(:pay_period, company: company, start_date: Date.new(2026, 11, 1), end_date: Date.new(2026, 11, 15),
      pay_date: Date.new(2026, 11, 20), status: "draft")
  end
  let!(:snapshot) { retained_workforce_evidence!(company: company, owner: owner, employee: ana, pay_period: pay_period) }
  let!(:other_company) { create(:company, organization: create(:organization), name: "Elsewhere Co") }
  let(:verifier) { described_class.new(company: company) }

  def check(report, key)
    report.fetch("checks").find { |entry| entry.fetch("key") == key }
  end

  def statuses(report)
    report.fetch("checks").to_h { |entry| [ entry["key"], entry["status"] ] }
  end

  it "passes every mandatory check on positive evidence, with zero network calls and nothing persisted" do
    expect(TimeTracking::Client).not_to receive(:new)
    before = isolation.snapshot(company)
    audits = AuditLog.count

    report = verifier.verify

    expect(statuses(report)).to eq(
      "starting_inventory" => "pass", "evidence_restore_and_checksums" => "pass", "authorized_search_and_retrieval" => "pass",
      "unauthorized_denial" => "pass", "active_hold_blocks_expiration" => "pass", "detached_legacy_isolation_and_rollback" => "pass"
    ), report.inspect
    expect(report).to include("contract" => described_class::CONTRACT, "passed" => true, "incomplete" => false, "rehearsal_ran" => true)
    expect(report["digest_sha256"]).to eq(described_class.digest(report))

    restore = check(report, "evidence_restore_and_checksums")["detail"]
    expect(restore).to include("snapshots_restored" => 1, "snapshots_intact" => 1, "original_records" => 10, "source_revisions_linked" => 2,
      "changed_bytes_caught" => true, "non_canonical_caught" => true)
    search = check(report, "authorized_search_and_retrieval")["detail"]
    expect(search).to include("found_by_type_and_id" => true, "found_by_worker_and_date" => true, "original_bytes_served" => true,
      "checksum_verified" => true, "source_revisions" => 2, "source_revisions_linked" => true, "retrieval_audited" => true,
      "statement_found_from_original" => true)
    expect(check(report, "unauthorized_denial")["detail"]["probes"]).to eq(
      "role_without_records_access" => "refused", "hold_by_role_without_records_access" => "refused", "login_inactive" => "refused",
      "unknown_record" => "refused", "wrong_company" => "refused"
    )
    hold = check(report, "active_hold_blocks_expiration")["detail"]
    expect(hold["scopes_block_alone"]).to eq("company" => true, "snapshot" => true, "worker" => true, "date_range" => true)
    expect(hold.except("snapshot_id", "scopes_block_alone").values).to all(be(true))
    expect(hold).to include("held_record_delete_refused" => true, "hold_delete_refused" => true, "active_hold_touch_refused" => true,
      "released_hold_immutable" => true, "expirable_after_release" => true, "inside_retention_refused" => true)

    isolation_detail = check(report, described_class::ISOLATION_CHECK)["detail"]
    expect(isolation_detail).to include("clean" => true, "persisted_changes" => [],
      "legacy_network_attempts" => { "network" => 0, "legacy_client" => 0, "legacy_source_host" => 0 },
      "legacy_sources" => { "sources" => 0, "active_before" => 0, "deactivated" => 0, "active_after" => 0 })
    expect(isolation_detail["rows_unchanged"].values).to all(be(true))

    expect(isolation.snapshot(company)).to eq(before)
    expect(AuditLog.count).to eq(audits)
    expect(TenantScope.with_company(company.id) { ExternalWorkforceEvidenceHold.count }).to eq(0)
    expect(JSON.generate(report)).not_to include("Ana", "Cruz", "harborfinch", "Front desk")
  end

  it "fails the check that tries an HTTP connection, by name, and the isolation check" do
    allow_any_instance_of(Timekeeping::Retirement::WorkforceEvidenceSearch).to receive(:search).and_wrap_original do |original, **kwargs|
      Net::HTTP.new("time.example.com", 443).start
      original.call(**kwargs)
    end
    report = verifier.verify

    expect(check(report, "authorized_search_and_retrieval")["detail"])
      .to eq("error_class" => "Timekeeping::Retirement::StatementSupportVerifier::NetworkFence::LegacyNetworkAttempt")
    isolation_check = check(report, described_class::ISOLATION_CHECK)
    expect(isolation_check["status"]).to eq("fail")
    expect(isolation_check["detail"]["legacy_network_attempts"]["network"]).to be_positive
    expect(report["passed"]).to be(false)
  end

  it "fails when an original record does not restore intact" do
    allow_any_instance_of(Timekeeping::Retirement::WorkforceEvidenceRestorer).to receive(:restore).and_wrap_original do |original, **kwargs|
      original.call(**kwargs).merge("intact" => false, "failed_sections" => [ "original_records" ])
    end
    entry = check(verifier.verify, "evidence_restore_and_checksums")
    expect(entry["status"]).to eq("fail")
    expect(entry["detail"]["failed_sections"]).to eq("original_records" => 1)
  end

  it "fails when a hold does not stop expiration" do
    allow_any_instance_of(Timekeeping::Retirement::WorkforceEvidenceRetention).to receive(:covering_holds).and_return([])
    entry = check(verifier.verify, "active_hold_blocks_expiration")
    expect(entry["status"]).to eq("fail")
    expect(entry["detail"]).to include("status_not_expirable" => false)
    expect(entry["detail"]["scopes_block_alone"].values).to all(be(false))
  end

  # Each scope is placed alone: a worker hold that covers nothing fails even
  # though a company hold would have refused clearance anyway (P1-5).
  it "fails when one hold scope covers nothing on its own" do
    allow_any_instance_of(Timekeeping::Retirement::WorkforceEvidenceRetention).to receive(:worker_evidence?).and_return(false)
    entry = check(verifier.verify, "active_hold_blocks_expiration")
    expect(entry["status"]).to eq("fail")
    expect(entry["detail"]["scopes_block_alone"]).to eq("company" => true, "snapshot" => true, "worker" => false, "date_range" => true)
  end

  it "is incomplete, never a pass, when a hold scope has no evidence to hold (P1-5)" do
    allow_any_instance_of(described_class).to receive(:hold_scopes).and_wrap_original do |original, *args|
      original.call(*args).except("date_range")
    end
    entry = check(verifier.verify, "active_hold_blocks_expiration")
    expect(entry).to include("status" => "not_applicable")
    expect(entry["detail"]["reason"]).to eq("no_date_range_evidence_to_hold")
  end

  it "is incomplete without representative wage and time or statement evidence, never substituting another record (P1-5)" do
    allow_any_instance_of(described_class).to receive(:representative_statement).and_return(nil)
    report = verifier.verify
    expect(check(report, "authorized_search_and_retrieval")["detail"]["reason"]).to eq("no_statement_evidence")
    expect(report).to include("passed" => false, "incomplete" => true)

    allow_any_instance_of(described_class).to receive(:representative_record).and_return(nil)
    report = verifier.verify
    expect(check(report, "authorized_search_and_retrieval")["detail"]["reason"]).to eq("no_wage_time_evidence")
    expect(check(report, "unauthorized_denial")["detail"]["reason"]).to eq("no_wage_time_evidence")
  end

  it "is incomplete when only batch, receipt, exclusion or correction rows remain, never taking one for a statement (P1-5)" do
    TenantScope.with_company(company.id) do
      ActiveRecord::Base.transaction do
        ActiveRecord::Base.connection.execute("SET LOCAL session_replication_role = replica")
        ExternalWorkforceStatementRecord.where(company_id: company.id, record_kind: "original_statement").update_all(record_kind: "payroll_receipt")
      end
      expect(ExternalWorkforceStatementRecord.where(company_id: company.id).pluck(:record_kind)).not_to include("original_statement")
      expect(ExternalWorkforceStatementRecord.where(company_id: company.id)).to exist
    end
    report = verifier.verify
    expect(check(report, "authorized_search_and_retrieval")).to include("status" => "not_applicable")
    expect(check(report, "authorized_search_and_retrieval")["detail"]["reason"]).to eq("no_statement_evidence")
    expect(report).to include("passed" => false, "incomplete" => true)
  end

  it "finds its time entry within its own snapshot, however many snapshots repeat its source ID" do
    stub_const("Timekeeping::Retirement::WorkforceEvidenceSearch::PER_PAGE", 1)
    later = import_history!(company, owner, [ bundle_record("time_entry", aire_time_entry(501, user_id: 11, work_date: "2026-11-03")) ],
      key: "aire-repeat-501", exported_at: "2026-12-09T09:00:00Z")
    repeated = TenantScope.with_company(company.id) { ExternalWorkforceSnapshotRecord.find_by!(snapshot_id: later.id, record_type: "time_entry") }
    allow_any_instance_of(described_class).to receive(:representative_record).and_return(repeated)

    entry = check(verifier.verify, "authorized_search_and_retrieval")
    expect(entry["status"]).to eq("pass"), entry.inspect
    expect(entry["detail"]).to include("found_by_type_and_id" => true, "found_by_worker_and_date" => true)
  end

  # The worker's batch entry on the same day sorts ahead of the time entry;
  # with one record a page it would fill page 1 without the type filter.
  it "finds its time entry by worker and date ahead of the worker's other records that day" do
    stub_const("Timekeeping::Retirement::WorkforceEvidenceSearch::PER_PAGE", 1)
    entry = check(verifier.verify, "authorized_search_and_retrieval")
    expect(entry["status"]).to eq("pass"), entry.inspect
    expect(entry["detail"]).to include("found_by_worker_and_date" => true)
  end

  it "verifies an entry's revisions by their total when more exist than a retrieval lists" do
    stub_const("Timekeeping::Retirement::WorkforceEvidenceSearch::MAX_LINKED", 1)
    entry = check(verifier.verify, "authorized_search_and_retrieval")
    expect(entry["status"]).to eq("pass"), entry.inspect
    expect(entry["detail"]).to include("source_revisions" => 2, "source_revisions_linked" => true)
  end

  it "fails a write probe refused by anything but its own database guard (P1-7)" do
    allow(ExternalWorkforceEvidenceHold).to receive(:where).and_wrap_original do |original, *args, **kwargs|
      relation = original.call(*args, **kwargs)
      relation.define_singleton_method(:delete_all) { raise ActiveRecord::StatementInvalid, "some other database error" }
      relation
    end
    entry = check(verifier.verify, "active_hold_blocks_expiration")
    expect(entry).to include("status" => "fail", "detail" => { "error_class" => "ActiveRecord::StatementInvalid" })
  end

  # Probes run as the runtime role under enforced RLS, inside the company's
  # tenant scope: a probe outside it would raise MissingContextError (P1-7).
  # Fixtures are built first; only the verification runs strict.
  describe "under enforced row-level security" do
    include EnforcedRlsHelpers

    let(:connection) { ActiveRecord::Base.connection }

    before do
      allow(RlsContextGuard).to receive(:mode).and_return("raise")
      allow(EmployeeAppSwitch::Enforcement).to receive(:database_state)
        .and_return({ phase: "enforced", enforced: true, kill_switch_bypass: false, enforced_tables: 1, protected_tables: 1 })
      EmployeeAppSwitch::Enforcement.reset_cache!
      enforce_as_runtime_role!
    end

    it "passes the hold and write-guard probes by their own guards" do
      report = RlsSpecContext.strict { verifier.verify }
      hold = check(report, "active_hold_blocks_expiration")
      expect(hold["status"]).to eq("pass"), hold.inspect
      expect(hold["detail"]).to include("held_record_delete_refused" => true, "hold_delete_refused" => true,
        "active_hold_touch_refused" => true, "released_hold_immutable" => true)
      expect(report["passed"]).to be(true), report["checks"].reject { |entry| entry["status"] == "pass" }.inspect
    end
  end

  it "fails when someone without records access is let in" do
    allow(Timekeeping::Retirement::WorkforceEvidenceOwner).to receive(:allowed?).and_return(true)
    entry = check(verifier.verify, "unauthorized_denial")
    expect(entry["status"]).to eq("fail")
    expect(entry["detail"]["probes"]).to include("role_without_records_access" => "opened")
  end

  it "is incomplete, never a pass, without a staff login lacking records access to refuse" do
    User.where(id: manager.id).update_all(active: false)
    report = verifier.verify
    expect(check(report, "unauthorized_denial")).to include("status" => "not_applicable")
    expect(check(report, "unauthorized_denial")["detail"]["reason"]).to eq("no_staff_without_records_access")
    expect(report).to include("passed" => false, "incomplete" => true)
  end

  it "runs only the inventory on a production build that is not an isolated rehearsal" do
    allow(Rails.env).to receive(:production?).and_return(true)
    stub_const("ENV", ENV.to_h.merge("DEPLOYMENT_ENV" => "staging"))
    report = verifier.verify
    expect(statuses(report).except("starting_inventory").values).to all(eq("not_run"))
    expect(check(report, described_class::ISOLATION_CHECK)["detail"]).to eq("reason" => "isolated_rehearsal_required")
    expect(report).to include("passed" => false, "incomplete" => true, "rehearsal_ran" => false)
  end

  it "reads the inventory in a transaction the database holds read-only" do
    seen = []
    allow(Timekeeping::Retirement::WorkforceEvidenceGate).to receive(:flag_on?).and_wrap_original do |original, *args|
      seen << ActiveRecord::Base.connection.select_value("SHOW transaction_read_only")
      original.call(*args)
    end
    expect(check(verifier.verify, "starting_inventory")["detail"]).to include("snapshots_finished" => 1, "snapshots_verified" => 1,
      "original_records" => 10, "identity_mappings" => 1, "active_holds" => 0, "legacy_sources" => 0)
    expect(seen.first).to eq("on")
  end

  # A live company whose AIRE source is still on: the rehearsal turns it off
  # inside the savepoint, every check passes with it off, and the rollback
  # turns it back on.
  describe "with a live company that still has its AIRE source" do
    let(:company) { create(:company, organization: organization, name: "Retiring Live Co") }
    let!(:source) do
      create(:time_tracking_source, company: company, source_type: "aire_services", name: "AIRE", base_url: "https://time.example.com").tap do
        allow(DemoOutbound).to receive(:allowed?).and_return(true)
      end
    end
    let!(:snapshot) do
      source
      retained_workforce_evidence!(company: company, owner: owner, employee: ana, pay_period: pay_period)
    end

    it "detaches the source only inside the rehearsal, passes with it off, and counts a call to its host by name" do
      report = verifier.verify
      expect(report).to include("passed" => true), report.inspect
      detail = check(report, described_class::ISOLATION_CHECK)["detail"]
      expect(detail["legacy_sources"]).to eq("sources" => 1, "active_before" => 1, "deactivated" => 1, "active_after" => 0)
      expect(source.reload.active).to be(true)
      expect(JSON.generate(report)).not_to include("time.example")

      allow_any_instance_of(Timekeeping::Retirement::WorkforceEvidenceRestorer).to receive(:restore).and_wrap_original do |original, **kwargs|
        Net::HTTP.new("time.example.com", 443).start
        original.call(**kwargs)
      end
      failed = verifier.verify
      attempts = check(failed, described_class::ISOLATION_CHECK)["detail"]["legacy_network_attempts"]
      expect(attempts).to include("legacy_client" => 0)
      expect(attempts["legacy_source_host"]).to be_positive.and eq(attempts["network"])
      expect(source.reload.active).to be(true)
    end
  end

  describe "rake timekeeping_retirement:verify_workforce_evidence" do
    let(:keys) { %w[COMPANY_ID EXPECTED_COMPANY_NAME DEPLOYMENT_ENV] }

    around do |example|
      saved = keys.index_with { |key| ENV[key] }
      keys.each { |key| ENV[key] = nil }
      example.run
    ensure
      saved.each { |key, value| ENV[key] = value }
    end

    before { Rails.application.load_tasks unless Rake::Task.task_defined?("timekeeping_retirement:verify_workforce_evidence") }

    def run_task
      out = StringIO.new
      err = StringIO.new
      status = nil
      $stdout = out
      $stderr = err
      begin
        task = Rake::Task["timekeeping_retirement:verify_workforce_evidence"]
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

    it "names the database first, prints zero-PII JSON with a digest, and exits clean only when every mandatory check passed" do
      ENV.update("COMPANY_ID" => company.id.to_s, "EXPECTED_COMPANY_NAME" => company.name)
      stdout, stderr, status = run_task

      expect(status).to be_nil, stderr
      expect(stderr).to match(/\ADB target \(test\): \S+ \S+/)
      expect(stderr).not_to match(/password|postgres:\/\//i)
      report = JSON.parse(stdout)
      expect(report).to include("contract" => described_class::CONTRACT, "company_id" => company.id, "passed" => true)
      expect(stderr).to include("OK:").and include(report["digest_sha256"])
      [ company.name, "Ana", "Cruz" ].each { |text| expect(stdout).not_to include(text) }
    end

    it "exits non-zero and says INCOMPLETE on a production build, running only the inventory" do
      allow(Rails.env).to receive(:production?).and_return(true)
      ENV.update("COMPANY_ID" => company.id.to_s, "DEPLOYMENT_ENV" => "production")
      stdout, stderr, status = run_task

      expect(status).to eq(1)
      expect(stderr).to include("INCOMPLETE")
      expect(JSON.parse(stdout)).to include("rehearsal_ran" => false, "passed" => false)
    end

    it "refuses a missing, bad or mismatched company without repeating the input" do
      _out, err, status = run_task
      expect(status).to eq(1)
      expect(err).to include("Set COMPANY_ID")
      ENV["COMPANY_ID"] = "abc<script>"
      _out, err, status = run_task
      expect(status).to eq(1)
      expect(err).to include("positive whole number")
      expect(err).not_to include("<script>")
      ENV.update("COMPANY_ID" => company.id.to_s, "EXPECTED_COMPANY_NAME" => "Somebody Else")
      _out, err, status = run_task
      expect(status).to eq(1)
      expect(err).to include("does not match")
      expect(err).not_to include("Somebody Else")
    end
  end
end
