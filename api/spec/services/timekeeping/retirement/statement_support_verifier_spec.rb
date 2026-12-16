# frozen_string_literal: true

require "rails_helper"
require "rake"

# p5.03 (#899): with the prior timekeeping service detached in a rolled-back
# rehearsal, former and kiosk-only workers still reach their statements and
# the help around them, a live emailed link keeps its remaining downloads,
# every link or login that should be refused is, and the native clock and
# client portal stay reachable. Dark: the inventory reads in a read-only
# transaction, the rehearsal rolls back and sends nothing, and a report passes
# only on positive evidence for every mandatory check.
RSpec.describe Timekeeping::Retirement::StatementSupportVerifier do
  include ActiveSupport::Testing::TimeHelpers

  let(:isolation) { Timekeeping::Cutover::LegacyContinuityGuard::Isolation }
  let(:now) { Time.find_zone("Pacific/Guam").local(2026, 12, 14, 9, 0, 0) }
  let(:verifier) { described_class.new(company: company, now: Time.current) }
  let(:organization) { create(:organization) }

  def check(report, key)
    report.fetch("checks").find { |entry| entry.fetch("key") == key }
  end

  def statuses(report)
    report.fetch("checks").to_h { |entry| [ entry["key"], entry["status"] ] }
  end

  around do |example|
    saved = ENV[DemoOutbound::ENV_KEY]
    ENV[DemoOutbound::ENV_KEY] = "phone.ret@demo-ret.example,former.ret@demo-ret.example,ended.ret@demo-ret.example," \
                                 "manager.ret@demo-ret.example,admin.ret@demo-ret.example"
    travel_to(now)
    example.run
  ensure
    travel_back
    ENV[DemoOutbound::ENV_KEY] = saved
  end

  # A demo company after the switch: the phone clock and pay stubs on, a
  # kiosk-only worker assigned to a site with posted stubs and a live link, a
  # worker with an active login, a former worker inside their access window
  # and one past it, and a client manager.
  describe "with a demo company after the cutover" do
    let!(:company) do
      create(:company, organization: organization, name: "Retire Demo Co", payroll_environment: "live", demo: true,
        subdomain_slug: "ret-demo",
        test_workspace_manifest: { "version" => 1, "purpose" => "demo", "demo_fixture_key" => "ret-demo" })
    end
    let(:admin) do
      create(:user, role: :org_admin, organization: organization, company: company, name: "Rosa Admin", email: "admin.ret@demo-ret.example",
        clerk_id: "user_ret_admin")
    end
    let!(:worker) do
      create(:employee, company: company, department: nil, first_name: "Kai", last_name: "Reyes", email: "kai.ret@demo-ret.example")
    end
    let!(:phone_worker) { create(:employee, company: company, department: nil, first_name: "Lani", last_name: "Phone") }
    let!(:former_worker) do
      create(:employee, company: company, department: nil, first_name: "Mele", last_name: "Former", status: "terminated",
        termination_date: Date.new(2026, 11, 30))
    end
    let!(:ended_worker) do
      create(:employee, company: company, department: nil, first_name: "Noa", last_name: "Ended", status: "terminated",
        termination_date: Date.new(2026, 10, 31))
    end
    let(:stored) { {} }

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

    def login_for(employee, email, status:, former_access_until: nil)
      user = create(:user, role: :portal_employee, organization: organization, company: company, email: email,
        clerk_id: "user_#{email.split('@').first.tr('.', '_')}")
      EmployeeAccountLink.create!(user: user, company: company, employee: employee, status: status, former_access_until: former_access_until)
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
        assignments.assign_worker!(company: company, employee_id: worker.id,
          params: { site_ids: [ site ], primary_site_id: site, review_group_id: group }, authorize: auth)
        KioskSpecHelpers.use_worker_code_and_pin!(company, actor: admin)
      end
      allow(R2StorageService).to receive(:new).and_return(instance_double(R2StorageService, download: nil))
      @documents = [ Date.new(2026, 11, 13), Date.new(2026, 11, 27), Date.new(2026, 12, 11) ].map { |date| post_stub!(worker, date) }
      @former_documents = [ Date.new(2026, 11, 13), Date.new(2026, 11, 27) ].map { |date| post_stub!(former_worker, date) }
      post_stub!(ended_worker, Date.new(2026, 10, 30))
      @link = issue_link(@documents.last, use_count: 1)
      @phone_login = login_for(phone_worker, "phone.ret@demo-ret.example", status: "active")
      @former_login = login_for(former_worker, "former.ret@demo-ret.example", status: "former",
        former_access_until: Time.zone.local(2027, 3, 1))
      @ended_login = login_for(ended_worker, "ended.ret@demo-ret.example", status: "former",
        former_access_until: Time.zone.local(2026, 12, 1))
      @manager = create(:user, organization: organization, company: company, role: :client, client_access_level: "manager",
        email: "manager.ret@demo-ret.example", clerk_id: "user_ret_manager").tap { |user| CompanyAssignment.create!(user: user, company: company) }
    end

    def counts
      [ WorkerStatementLink.count, WorkerStatementRequest.count, AuditLog.count, TimekeepingKioskDevice.count,
        TimekeepingKioskSession.count, EmployeeAccountLink.count, User.count ]
    end

    it "passes every mandatory check on positive evidence, persisting and sending nothing" do
      before = isolation.snapshot(company)
      before_counts = counts
      report = verifier.verify

      expect(statuses(report)).to eq(
        "starting_inventory" => "pass", "former_worker_statement_access" => "pass", "kiosk_only_statement_support" => "pass",
        "preexisting_link_allowance_and_denials" => "pass", "active_clock_and_client_portal_reachability" => "pass",
        "detached_legacy_isolation_and_rollback" => "pass"
      ), report["checks"].reject { |entry| entry["status"] == "pass" }.inspect
      expect(report).to include("contract" => "timekeeping_retirement_statement_support.v1", "company_id" => company.id,
        "as_of" => "2026-12-14", "rehearsal_ran" => true, "passed" => true, "incomplete" => false, "incomplete_checks" => [])
      expect(isolation.snapshot(company)).to eq(before)
      expect(counts).to eq(before_counts)
      expect(@link.reload.use_count).to eq(1)
    end

    it "takes the starting inventory" do
      expect(check(verifier.verify, "starting_inventory")["detail"]).to include(
        "legacy_sources" => 0, "legacy_sources_active" => 0, "phone_clock_on" => true, "statement_links_available" => true,
        "employee_app_pay_stubs_on" => true, "former_logins" => 2, "former_logins_open" => 1, "revoked_logins" => 0,
        "links_total" => 1, "link_states" => { "active" => 1 }, "links_digest_malformed" => 0, "links_tenant_mismatch" => 0,
        "open_kiosk_requests" => 0
      )
    end

    it "carries no names, addresses, tokens or amounts" do
      tokens = []
      allow(WorkerStatementLink).to receive(:generate_token).and_wrap_original { |original| original.call.tap { |token| tokens << token } }
      json = JSON.generate(verifier.verify)
      expect(tokens.size).to eq(1 + described_class::LINK_DENIALS.size)
      tokens.each { |token| expect(json).not_to include(token) }
      [ "Kai", "Reyes", "Lani", "Mele", "Noa", "kai.ret", "demo-ret.example", "Retire Demo Co", "Rosa", "1234.56", "1634.56",
        "23.45", "Harbor Yard", "CONT-", "%PDF", "ret-demo", "time.example" ].each do |text|
        expect(json).not_to include(text)
      end
    end

    it "has a stable digest over the whole report" do
      report = verifier.verify
      expect(report["digest_sha256"]).to match(/\A\h{64}\z/)
      expect(report["digest_sha256"]).to eq(described_class.digest(report))
      expect(verifier.verify["digest_sha256"]).to eq(report["digest_sha256"])
      expect(described_class.digest(report.merge("passed" => !report["passed"]))).not_to eq(report["digest_sha256"])
    end

    it "runs under the real tenant scope sequence" do
      allow(RlsContextGuard).to receive(:enabled?).and_return(true)
      report = verifier.verify
      expect(report["passed"]).to be(true), report["checks"].reject { |entry| entry["status"] == "pass" }.inspect
    end

    describe "former workers" do
      it "opens the eligible former login's statements and refuses the one whose access ended" do
        entry = check(verifier.verify, "former_worker_statement_access")
        expect(entry["status"]).to eq("pass")
        expect(entry["detail"]).to include(
          "eligible_opened" => 1, "ineligible_refused" => 1, "eligible_with_statements" => 1, "statements" => 2,
          "scope_violations" => 0, "round_trip_failures" => 0, "access_bound_violations" => 0, "probe_login_id" => @former_login.id,
          "probes" => { "access_ended" => "refused", "login_revoked" => "refused", "login_inactive" => "refused",
                        "wrong_login" => "refused", "wrong_company" => "refused" }
        )
        expect(@former_login.reload).to have_attributes(status: "former", former_access_until: Time.zone.local(2027, 3, 1))
        expect(@former_login.user.reload.active).to be(true)
      end

      it "never lists a statement dated after the login's access ends" do
        @former_login.update_columns(former_access_until: Time.zone.local(2026, 12, 20))
        post_stub!(former_worker, Date.new(2026, 12, 26))
        entry = check(verifier.verify, "former_worker_statement_access")
        expect(entry["status"]).to eq("pass")
        expect(entry["detail"]).to include("statements" => 2, "access_bound_violations" => 0)
      end

      it "fails when the employee app would open a login it should refuse" do
        allow_any_instance_of(described_class).to receive(:portal_opens?).and_return(true)
        entry = check(verifier.verify, "former_worker_statement_access")
        expect(entry["status"]).to eq("fail")
        expect(entry["detail"]["probes"]).to include("access_ended" => "opened", "login_revoked" => "opened", "wrong_login" => "opened")
      end

      it "fails when another company's lookup finds the worker's statements" do
        allow(WorkerStatements).to receive(:statements_for).and_wrap_original do |original, company_id, employee_id|
          original.call(company_id == company.id + 1 ? company.id : company_id, employee_id)
        end
        entry = check(verifier.verify, "former_worker_statement_access")
        expect(entry["status"]).to eq("fail")
        expect(entry["detail"]["probes"]).to include("wrong_company" => "opened")
      end

      it "is incomplete without an eligible former worker who has statements" do
        @former_login.update_columns(former_access_until: Time.zone.local(2026, 12, 1))
        report = verifier.verify
        entry = check(report, "former_worker_statement_access")
        expect(entry).to include("status" => "not_applicable")
        expect(entry["detail"]).to include("reason" => "no_eligible_former_worker_with_statements", "ineligible_refused" => 2)
        expect(report).to include("passed" => false, "incomplete" => true)
        expect(report["incomplete_checks"]).to eq([ "former_worker_statement_access" ])
      end

      it "is incomplete without any former login" do
        EmployeeAccountLink.where(status: "former").delete_all
        expect(check(verifier.verify, "former_worker_statement_access")["detail"]).to eq("reason" => "no_former_worker_login")
      end

      it "reports a statement read error by class only and fails" do
        allow(EmployeeStatements).to receive(:new).and_call_original
        allow(EmployeeStatements).to receive(:new).with(link: having_attributes(id: @former_login.id))
          .and_raise(ActiveRecord::StatementInvalid, "secret detail")
        report = verifier.verify
        entry = check(report, "former_worker_statement_access")
        expect(entry).to include("status" => "fail")
        expect(entry["detail"]["error_classes"]).to eq("ActiveRecord::StatementInvalid" => 1)
        expect(JSON.generate(report)).not_to include("secret detail")
      end
    end

    describe "a kiosk-only worker" do
      it "asks at the kiosk and staff see and resolve the request, all blind" do
        entry = check(verifier.verify, "kiosk_only_statement_support")
        expect(entry["status"]).to eq("pass")
        expect(entry["detail"]).to include(
          "request_recorded" => true, "kiosk_response_blind" => true, "second_request_refused" => true, "request_visible_to_staff" => true,
          "staff_views_blind" => true, "statement_available_to_send" => true, "email_on_file" => true, "request_dismissible" => true,
          "legacy_clock_tables_read" => [], "legacy_tables_written" => []
        )
      end

      it "fails when the request path reads the legacy time source" do
        allow_any_instance_of(WorkerStatements::Delivery).to receive(:help_payload).and_wrap_original do |original, *args, **kwargs|
          TimeTrackingSource.where(company_id: company.id).to_a
          original.call(*args, **kwargs)
        end
        entry = check(verifier.verify, "kiosk_only_statement_support")
        expect(entry["status"]).to eq("fail")
        expect(entry["detail"]["legacy_clock_tables_read"]).to eq([ "time_tracking_sources" ])
      end

      it "is incomplete without an address on file" do
        worker.update_columns(email: nil)
        expect(check(verifier.verify, "kiosk_only_statement_support")["detail"]["reason"]).to eq("no_kiosk_worker_with_email_on_file")
      end
    end

    describe "a live emailed link" do
      it "keeps its remaining downloads and refuses every link it should" do
        entry = check(verifier.verify, "preexisting_link_allowance_and_denials")
        expect(entry["status"]).to eq("pass")
        expect(entry["detail"]).to include("link_id" => @link.id, "uses_left_before" => 2, "uses_left_after" => 2)
        expect(entry["detail"]["own_page"]).to eq(
          "state_active" => true, "allowance_preserved" => true, "page_is_blind" => true, "uses_unchanged" => true
        )
        expect(entry["detail"]["active_copy"]).to eq(
          "resolved_to_company" => true, "state_active" => true, "allowance_preserved" => true, "page_is_blind" => true,
          "file_still_found" => true, "uses_unchanged" => true
        )
        denials = entry["detail"]["denials"]
        expect(denials.transform_values { |outcome| outcome["denial_code"] }).to eq(described_class::LINK_DENIALS)
        expect(denials.transform_values { |outcome| outcome["state"] }).to eq(
          "unknown_token" => nil, "wrong_worker" => "active", "expired" => "expired", "revoked" => "revoked", "used_up" => "used_up",
          "former_worker" => "inactive"
        )
        denials.each_value do |outcome|
          expect(outcome).to include("denied_as_expected" => true, "uses_unchanged" => true, "page_is_blind" => true, "no_file" => true)
        end
        expect(@link.reload).to have_attributes(use_count: 1, revoked_at: nil)
        expect(worker.reload.termination_date).to be_nil
      end

      it "never reads storage for a refused download" do
        storage = instance_double(R2StorageService)
        allow(R2StorageService).to receive(:new).and_return(storage)
        expect(storage).not_to receive(:download)
        expect(check(verifier.verify, "preexisting_link_allowance_and_denials")["status"]).to eq("pass")
      end

      it "fails when a link that should be refused serves a file" do
        allow_any_instance_of(WorkerStatements::LinkAccess).to receive(:download!).and_return({ body: "%PDF", filename: "x.pdf" })
        entry = check(verifier.verify, "preexisting_link_allowance_and_denials")
        expect(entry["status"]).to eq("fail")
        expect(entry["detail"]["denials"]["expired"]).to include("denied_as_expected" => false, "no_file" => false)
        expect(JSON.generate(entry)).not_to include("%PDF")
      end

      it "fails when the live link's page shows a different allowance" do
        allow_any_instance_of(WorkerStatements::LinkAccess).to receive(:summary).and_wrap_original do |original|
          original.call.merge(uses_left: 3)
        end
        entry = check(verifier.verify, "preexisting_link_allowance_and_denials")
        expect(entry["status"]).to eq("fail")
        expect(entry["detail"]["own_page"]["allowance_preserved"]).to be(false)
      end

      it "is incomplete without a live link" do
        @link.update_columns(revoked_at: Time.current)
        report = verifier.verify
        expect(check(report, "preexisting_link_allowance_and_denials")["detail"]).to eq("reason" => "no_preexisting_active_link")
        expect(report["incomplete_checks"]).to eq([ "preexisting_link_allowance_and_denials" ])
      end

      it "is incomplete when the live link is used up" do
        @link.update_columns(use_count: 3)
        expect(check(verifier.verify, "preexisting_link_allowance_and_denials")["status"]).to eq("not_applicable")
      end
    end

    describe "the native clock and the client portal" do
      it "serves the phone clock, starts a kiosk session, and serves the client portal's board and pay stubs" do
        entry = check(verifier.verify, "active_clock_and_client_portal_reachability")
        expect(entry["status"]).to eq("pass")
        expect(entry["detail"]).to eq(
          "phone" => { "can_clock" => true, "status_served" => true },
          "kiosk" => { "session_started" => true },
          "client_portal" => { "timekeeping_available" => true, "whos_working_served" => true, "printable_pay_stubs" => 6 }
        )
      end

      it "is incomplete without a client manager" do
        @manager.update_columns(active: false)
        report = verifier.verify
        expect(check(report, "active_clock_and_client_portal_reachability")["detail"]).to include("reason" => "no_client_manager")
        expect(report["passed"]).to be(false)
      end

      it "is incomplete without a worker on the phone clock" do
        @phone_login.update_columns(status: "revoked")
        expect(check(verifier.verify, "active_clock_and_client_portal_reachability")["detail"]).to eq("reason" => "no_phone_clock_worker")
      end

      it "fails when the client portal's board refuses the manager" do
        allow_any_instance_of(Timekeeping::TeamActivity).to receive(:whos_working_payload)
          .and_raise(Timekeeping::ShiftReview::ForbiddenError.new("review_unauthorized", "no"))
        entry = check(verifier.verify, "active_clock_and_client_portal_reachability")
        expect(entry).to eq("key" => "active_clock_and_client_portal_reachability", "status" => "fail",
          "detail" => { "error_class" => "Timekeeping::ShiftReview::ForbiddenError" })
      end
    end

    describe "detached legacy isolation" do
      it "fails the check that tries any HTTP connection, by name, and the isolation check" do
        allow_any_instance_of(WorkerStatements::Delivery).to receive(:help_payload).and_wrap_original do |original, *args, **kwargs|
          Net::HTTP.new("legacy.example", 443).start
          original.call(*args, **kwargs)
        end
        report = verifier.verify
        expect(check(report, "kiosk_only_statement_support")["detail"]).to eq(
          "error_class" => "Timekeeping::Retirement::StatementSupportVerifier::NetworkFence::LegacyNetworkAttempt"
        )
        isolation_check = check(report, "detached_legacy_isolation_and_rollback")
        expect(isolation_check["status"]).to eq("fail")
        expect(isolation_check["detail"]["legacy_network_attempts"]).to eq("network" => 1, "legacy_client" => 0, "legacy_source_host" => 0)
        expect(report["passed"]).to be(false)
      end

      it "refuses a legacy time tracking client before it is built" do
        allow(WorkerStatements::LinkAccess).to receive(:resolve).and_wrap_original do |original, *args|
          TimeTracking::Client.new(instance_double(TimeTrackingSource))
          original.call(*args)
        end
        report = verifier.verify
        expect(check(report, "preexisting_link_allowance_and_denials")["detail"]["error_class"])
          .to eq("Timekeeping::Retirement::StatementSupportVerifier::NetworkFence::LegacyNetworkAttempt")
        expect(check(report, "detached_legacy_isolation_and_rollback")["detail"]["legacy_network_attempts"]).to include("legacy_client" => 1)
      end

      it "leaves HTTP alone outside a rehearsal" do
        verifier.verify
        fence = described_class::NetworkFence
        expect(Net::HTTP.ancestors).to include(fence::HttpFence)
        expect(fence.refuse!(:network, "time.example.com")).to be_nil
        expect { Net::HTTP.new("127.0.0.1", 1).start }.to raise_error(SystemCallError)
      end

      it "fails isolation when a rehearsal writes a legacy table" do
        allow_any_instance_of(WorkerStatements::Delivery).to receive(:help_payload).and_wrap_original do |original, *args, **kwargs|
          TimeTrackingSource.where(company_id: company.id).update_all(updated_at: Time.current)
          original.call(*args, **kwargs)
        end
        entry = check(verifier.verify, "detached_legacy_isolation_and_rollback")
        expect(entry["status"]).to eq("fail")
        expect(entry["detail"]["legacy_tables_written"]).to eq([ "time_tracking_sources" ])
      end

      it "fails a rehearsal that tries to send anything, before it leaves" do
        allow_any_instance_of(WorkerStatements::Delivery).to receive(:help_payload).and_wrap_original do |original, *args, **kwargs|
          PortalNotifications::Transport.deliver({ to: "x" }, idempotency_key: "k")
          original.call(*args, **kwargs)
        end
        report = verifier.verify
        expect(check(report, "kiosk_only_statement_support")["detail"])
          .to eq("error_class" => "Timekeeping::Cutover::LegacyContinuityGuard::Isolation::OutboundAttempt")
        expect(check(report, "detached_legacy_isolation_and_rollback")["detail"]["outbound"]).to include("transport" => 1)
        expect(check(report, "detached_legacy_isolation_and_rollback")["status"]).to eq("fail")
      end

      it "proves the rows it changed inside the rehearsal are back as they were" do
        detail = check(verifier.verify, "detached_legacy_isolation_and_rollback")["detail"]
        expect(detail).to include("rolled_back" => true, "persisted_changes" => [], "clean" => true,
          "outbound" => { "mail" => 0, "jobs" => 0, "transport" => 0 },
          "legacy_sources" => { "sources" => 0, "active_before" => 0, "deactivated" => 0, "active_after" => 0 },
          "legacy_network_attempts" => { "network" => 0, "legacy_client" => 0, "legacy_source_host" => 0 },
          "legacy_tables_written" => [])
        expect(detail["rows_unchanged"]).to eq(
          "legacy_sources" => true, "statement_links" => true, "employee_logins" => true, "employees" => true, "users" => true, "clock" => true
        )
      end
    end

    describe "the read-only inventory" do
      it "reads in a transaction the database holds read-only, and leaves the connection writable" do
        seen = []
        allow(WorkerStatements).to receive(:available?).and_wrap_original do |original, *args|
          seen << ActiveRecord::Base.connection.select_value("SHOW transaction_read_only")
          original.call(*args)
        end
        verifier.verify
        expect(seen.first).to eq("on")
        expect(ActiveRecord::Base.connection.select_value("SHOW transaction_read_only")).to eq("off")
        expect { create(:organization) }.not_to raise_error
      end

      it "fails by class name when an inventory read tries to write" do
        allow(WorkerStatements).to receive(:available?).and_wrap_original do |original, *args|
          create(:organization)
          original.call(*args)
        end
        expect(check(verifier.verify, "starting_inventory")).to include("status" => "fail", "detail" => { "error_class" => "ActiveRecord::ReadOnlyError" })
      end

      # The database refuses a malformed digest, so the read is faked.
      it "fails a link whose stored digest is malformed" do
        allow_any_instance_of(WorkerStatementLink).to receive(:token_digest).and_return("not-a-digest")
        entry = check(verifier.verify, "starting_inventory")
        expect(entry["status"]).to eq("fail")
        expect(entry["detail"]["links_digest_malformed"]).to eq(1)
      end
    end

    describe "containment" do
      it "runs only the inventory on a production build that is not an isolated rehearsal, and reports the rest as not run" do
        allow(Rails.env).to receive(:production?).and_return(true)
        stub_const("ENV", ENV.to_h.merge("DEPLOYMENT_ENV" => "production"))
        before = isolation.snapshot(company)

        report = verifier.verify

        expect(statuses(report)).to eq(
          "starting_inventory" => "pass", "former_worker_statement_access" => "not_run", "kiosk_only_statement_support" => "not_run",
          "preexisting_link_allowance_and_denials" => "not_run", "active_clock_and_client_portal_reachability" => "not_run",
          "detached_legacy_isolation_and_rollback" => "not_run"
        )
        expect(check(report, "former_worker_statement_access")["detail"]).to eq("reason" => "isolated_environment_required")
        expect(report).to include("passed" => false, "incomplete" => true, "rehearsal_ran" => false)
        expect(report["incomplete_checks"]).to eq(described_class::MANDATORY_CHECKS)
        expect(isolation.snapshot(company)).to eq(before)
      end
    end

    describe "completeness" do
      it "marks a mandatory check that is missing from the results as incomplete, never as a pass" do
        report = verifier.send(:build_report, [ { "key" => "starting_inventory", "status" => "pass" } ], rehearsed: true)
        expect(report).to include("passed" => false, "incomplete" => true)
        expect(report["incomplete_checks"]).to eq(described_class::MANDATORY_CHECKS)
      end
    end

    describe "rake timekeeping_retirement:verify_statement_support" do
      let(:keys) { %w[COMPANY_ID EXPECTED_COMPANY_NAME DEPLOYMENT_ENV] }

      around do |example|
        saved = keys.index_with { |key| ENV[key] }
        keys.each { |key| ENV[key] = nil }
        example.run
      ensure
        saved.each { |key, value| ENV[key] = value }
      end

      before { Rails.application.load_tasks unless Rake::Task.task_defined?("timekeeping_retirement:verify_statement_support") }

      def run_task
        out = StringIO.new
        err = StringIO.new
        status = nil
        $stdout = out
        $stderr = err
        begin
          task = Rake::Task["timekeeping_retirement:verify_statement_support"]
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
        expect(report).to include("contract" => "timekeeping_retirement_statement_support.v1", "company_id" => company.id, "passed" => true)
        expect(report["digest_sha256"]).to eq(described_class.digest(report))
        expect(stderr).to include("OK:").and include(report["digest_sha256"])
        [ company.name, "Kai", "Reyes", "kai.ret@demo-ret.example" ].each { |text| expect(stdout).not_to include(text) }
      end

      it "exits non-zero and says INCOMPLETE when a mandatory check had nothing to check" do
        WorkerStatementLink.where(company_id: company.id).delete_all
        ENV.update("COMPANY_ID" => company.id.to_s)
        stdout, stderr, status = run_task

        expect(status).to eq(1)
        expect(stderr).to include("INCOMPLETE").and include("preexisting_link_allowance_and_denials")
        expect(stderr).not_to include("OK:")
        expect(JSON.parse(stdout)).to include("passed" => false, "incomplete" => true)
      end

      it "exits non-zero and says INCOMPLETE on a production build, running only the inventory" do
        allow(Rails.env).to receive(:production?).and_return(true)
        ENV.update("COMPANY_ID" => company.id.to_s, "DEPLOYMENT_ENV" => "production")
        stdout, stderr, status = run_task

        expect(status).to eq(1)
        expect(stderr).to include("INCOMPLETE")
        expect(JSON.parse(stdout)).to include("rehearsal_ran" => false, "passed" => false)
      end

      it "exits non-zero and says FAILED when a check fails, still printing the report" do
        allow_any_instance_of(WorkerStatements::LinkAccess).to receive(:download!).and_return({ body: "%PDF", filename: "x.pdf" })
        ENV.update("COMPANY_ID" => company.id.to_s)
        stdout, stderr, status = run_task

        expect(status).to eq(1)
        expect(JSON.parse(stdout)).to include("passed" => false)
        expect(stderr).to include("FAILED")
      end

      it "refuses a missing or bad input without repeating it" do
        expect(run_task.last).to eq(1)

        ENV.update("COMPANY_ID" => "7; DROP TABLE secrets")
        _stdout, stderr, status = run_task
        expect(status).to eq(1)
        expect(stderr).not_to include("DROP")
        expect(stderr).to include("COMPANY_ID must be a positive whole number")

        ENV.update("COMPANY_ID" => "987654321")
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

  # A live company that still has its legacy time source: the rehearsal turns
  # the source off inside the savepoint and the rollback turns it back on.
  describe "with a live company that still has a legacy time source" do
    let!(:company) { create(:company, organization: organization) }
    let!(:source) { create(:time_tracking_source, company: company, base_url: "https://time.example.com") }

    it "detaches the source only inside the rehearsal and restores it" do
      active_seen = []
      allow(CompanyFeatures).to receive(:for).and_wrap_original do |original, *args, **kwargs|
        active_seen << TimeTrackingSource.where(company_id: company.id, active: true).count
        original.call(*args, **kwargs)
      end
      report = verifier.verify

      entry = check(report, "detached_legacy_isolation_and_rollback")
      expect(entry["status"]).to eq("pass"), entry.inspect
      expect(entry["detail"]["legacy_sources"]).to eq("sources" => 1, "active_before" => 1, "deactivated" => 1, "active_after" => 0)
      expect(entry["detail"]["rows_unchanged"].values).to all(be(true))
      expect(active_seen.first).to eq(1)
      expect(active_seen.last).to eq(0)
      expect(source.reload.active).to be(true)
      expect(check(report, "starting_inventory")["detail"]).to include("legacy_sources" => 1, "legacy_sources_active" => 1)
      expect(report).to include("passed" => false, "incomplete" => true)
      expect(JSON.generate(report)).not_to include("time.example")
    end

    it "counts a connection to the legacy source's host by name" do
      allow(CompanyFeatures).to receive(:for).and_wrap_original do |original, *args, **kwargs|
        Net::HTTP.new("time.example.com", 443).start if NetworkFenceProbe.armed?
        original.call(*args, **kwargs)
      end
      stub_const("NetworkFenceProbe", Module.new do
        def self.armed?
          Thread.current[Timekeeping::Retirement::StatementSupportVerifier::NetworkFence::THREAD_KEY].present?
        end
      end)
      entry = check(verifier.verify, "detached_legacy_isolation_and_rollback")
      expect(entry["status"]).to eq("fail")
      expect(entry["detail"]["legacy_network_attempts"]).to include("legacy_source_host" => 1)
      expect(source.reload.active).to be(true)
    end
  end
end
