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
                                 "manager.ret@demo-ret.example,admin.ret@demo-ret.example,kai.ret@demo-ret.example"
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
    # A real second company, for the wrong-company probe.
    let!(:other_company) { create(:company, organization: create(:organization), name: "Elsewhere Co") }
    let!(:ended_worker) do
      create(:employee, company: company, department: nil, first_name: "Noa", last_name: "Ended", status: "terminated",
        termination_date: Date.new(2026, 10, 31))
    end
    let(:stored) { {} }

    after { stored.each_key { |key| FileUtils.rm_f(R2StorageService::LOCAL_STORAGE_ROOT.join(key)) } }

    # Each posted stub's PDF is written to the local document storage the
    # test and rehearsal builds read, so a real download can serve it.
    def post_stub!(employee, pay_date, net: BigDecimal("1234.56"))
      period = create(:pay_period, :committed, company: employee.company, start_date: pay_date - 13, end_date: pay_date - 6,
        pay_date: pay_date, committed_at: pay_date.to_time - 2.days)
      item = create(:payroll_item, pay_period: period, employee: employee, gross_pay: net + 400, net_pay: net, hours_worked: 80,
        pay_rate: BigDecimal("23.45"), payment_delivery_method: "direct_deposit")
      bytes = "%PDF-1.4 stub #{item.id}"
      key = "employee_documents/test/retirement-#{SecureRandom.hex(6)}-#{item.id}-1.pdf"
      stored[key] = bytes.b
      R2StorageService.new.upload(key, bytes.b)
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
        "live_link_id" => @link.id, "live_link_uses_left" => 2, "open_kiosk_requests" => 0
      )
    end

    it "carries no names, addresses, tokens or amounts" do
      tokens = []
      allow(WorkerStatementLink).to receive(:generate_token).and_wrap_original { |original| original.call.tap { |token| tokens << token } }
      json = JSON.generate(verifier.verify)
      expect(tokens.size).to eq(2 + described_class::LINK_DENIALS.size)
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
          "former_logins" => 2, "eligible_opened" => 1, "eligible_refused" => 0, "ineligible_opened" => 0, "ineligible_refused" => 1,
          "eligible_with_statements" => 1, "statements" => 2, "withdrawn_notices" => 0, "history_capped" => 0,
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

      it "fails when the employee app opens a login whose access has ended" do
        allow_any_instance_of(described_class).to receive(:portal_opens?).and_return(true)
        entry = check(verifier.verify, "former_worker_statement_access")
        expect(entry["status"]).to eq("fail")
        expect(entry["detail"]).to include("ineligible_opened" => 1, "ineligible_refused" => 0)
      end

      it "fails when a rehearsed refusal opens instead" do
        allow_any_instance_of(described_class).to receive(:expected_eligible?).and_return(true)
        allow_any_instance_of(described_class).to receive(:portal_opens?).and_return(true)
        entry = check(verifier.verify, "former_worker_statement_access")
        expect(entry["status"]).to eq("fail")
        expect(entry["detail"]["probes"]).to include("access_ended" => "opened", "login_revoked" => "opened", "wrong_login" => "opened")
      end

      it "fails, rather than counting a refusal, when the app turns away a login that should open" do
        allow_any_instance_of(described_class).to receive(:portal_opens?).and_return(false)
        entry = check(verifier.verify, "former_worker_statement_access")
        expect(entry["status"]).to eq("fail")
        expect(entry["detail"]).to include("eligible_refused" => 1, "ineligible_refused" => 1)
      end

      it "fails by class name, never as a refusal, when opening a login raises" do
        allow_any_instance_of(described_class).to receive(:portal_opens?).and_raise(ActiveRecord::StatementInvalid, "secret detail")
        report = verifier.verify
        entry = check(report, "former_worker_statement_access")
        expect(entry["status"]).to eq("fail")
        expect(entry["detail"]).to include("ineligible_refused" => 0, "error_classes" => { "ActiveRecord::StatementInvalid" => 2 })
        expect(JSON.generate(report)).not_to include("secret detail")
      end

      it "does not count withdrawal notices as statements" do
        PayPeriod.where(id: @former_documents.map { |document| document.payroll_item.pay_period_id }).update_all(correction_status: "voided")
        entry = check(verifier.verify, "former_worker_statement_access")
        expect(entry["status"]).to eq("not_applicable")
        expect(entry["detail"]).to include("reason" => "no_eligible_former_worker_with_statements", "statements" => 0, "withdrawn_notices" => 2)
      end

      it "finds every listed statement again, not only the newest and oldest" do
        post_stub!(former_worker, Date.new(2026, 10, 30))
        middle = @former_documents.first.id.to_s
        allow_any_instance_of(EmployeeStatements).to receive(:find).and_wrap_original do |original, id|
          id.to_s == middle ? nil : original.call(id)
        end
        entry = check(verifier.verify, "former_worker_statement_access")
        expect(entry["status"]).to eq("fail")
        expect(entry["detail"]).to include("statements" => 3, "round_trip_failures" => 1)
      end

      it "is incomplete, never a pass, when a worker's history was cut short" do
        allow(Timekeeping::Cutover::StatementReads).to receive(:list).and_wrap_original do |original, statements|
          [ original.call(statements).first, true ]
        end
        entry = check(verifier.verify, "former_worker_statement_access")
        expect(entry["status"]).to eq("not_applicable")
        expect(entry["detail"]).to include("reason" => "statement_history_truncated", "history_capped" => 1)
      end

      it "asks a real second company, inside its own tenant scope" do
        scopes = []
        allow(WorkerStatements).to receive(:statements_for).and_wrap_original do |original, company_id, employee_id|
          scopes << [ company_id, TenantScope.current&.company_id ] if company_id != company.id
          original.call(company_id, employee_id)
        end
        allow(RlsContextGuard).to receive(:enabled?).and_return(true)
        expect(check(verifier.verify, "former_worker_statement_access")["detail"]["probes"]["wrong_company"]).to eq("refused")
        expect(scopes.size).to eq(1)
        other_id, scope_id = scopes.first
        expect(Company.exists?(other_id)).to be(true)
        expect(scope_id).to eq(other_id.to_s)
      end

      it "fails when another company's lookup finds the worker's statements" do
        allow(WorkerStatements).to receive(:statements_for).and_wrap_original do |original, _company_id, employee_id|
          original.call(company.id, employee_id)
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

      it "acts as a staff login the admin controllers authorize, never just the first user" do
        kiosk = Timekeeping::Cutover::KioskStatementRehearsal.new(company: company, now: Time.current, label: "x")
        TenantScope.with_company(company.id) do
          expect(kiosk.staff_authorized?(kiosk.operator)).to be(true)
          expect(kiosk.staff_authorized?(admin)).to be(true)
          expect(kiosk.staff_authorized?(@manager)).to be(false)
          expect(kiosk.staff_authorized?(@phone_login.user)).to be(false)
        end
        allow(kiosk).to receive(:staff_authorized?).and_wrap_original { |original, user| user.id == admin.id && original.call(user) }
        TenantScope.with_company(company.id) { expect(kiosk.operator).to eq(admin) }
      end

      it "is incomplete when no staff login is authorized for the company" do
        allow_any_instance_of(Timekeeping::Cutover::KioskStatementRehearsal).to receive(:staff_authorized?).and_return(false)
        report = verifier.verify
        expect(check(report, "kiosk_only_statement_support")["detail"]).to eq("reason" => "no_authorized_staff_user")
        expect(check(report, "active_clock_and_client_portal_reachability")["detail"]["kiosk"]).to eq("reason" => "no_authorized_staff_user")
      end

      it "fails when a send could not reach the worker (a demo address not on its allow list)" do
        ENV[DemoOutbound::ENV_KEY] = ENV[DemoOutbound::ENV_KEY].sub(",kai.ret@demo-ret.example", "")
        entry = check(verifier.verify, "kiosk_only_statement_support")
        expect(entry["status"]).to eq("fail")
        expect(entry["detail"]).to include("recipient_eligible" => false, "recipient_refusal" => "recipient_not_allowed")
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
          "uses_unchanged" => true
        )
        expect(entry["detail"]["redemption"]).to eq("file_served" => true, "one_use_spent" => true, "download_audited" => true)
        denials = entry["detail"]["denials"]
        expect(denials.transform_values { |outcome| outcome["denial_code"] }).to eq(described_class::LINK_DENIALS)
        expect(denials.transform_values { |outcome| outcome["state"] }).to eq(
          "unknown_token" => nil, "wrong_worker" => "inactive", "expired" => "expired", "revoked" => "revoked", "used_up" => "used_up",
          "former_worker" => "inactive"
        )
        denials.each_value do |outcome|
          expect(outcome).to include("denied_as_expected" => true, "page_refused" => true, "uses_unchanged" => true, "no_file" => true)
        end
        expect(@link.reload).to have_attributes(use_count: 1, revoked_at: nil)
        expect(worker.reload.termination_date).to be_nil
      end

      it "reads storage once, for the redemption, and never for a refused download" do
        downloads = 0
        allow_any_instance_of(R2StorageService).to receive(:download).and_wrap_original do |original, key|
          downloads += 1
          original.call(key)
        end
        expect(check(verifier.verify, "preexisting_link_allowance_and_denials")["status"]).to eq("pass")
        expect(downloads).to eq(1)
      end

      it "fails when the copy can't be redeemed because its file is gone from storage" do
        FileUtils.rm_f(R2StorageService::LOCAL_STORAGE_ROOT.join(@documents.last.storage_key))
        entry = check(verifier.verify, "preexisting_link_allowance_and_denials")
        expect(entry["status"]).to eq("fail")
        expect(entry["detail"]["redemption"]).to eq("file_served" => false, "refused_with" => "statement_unavailable")
        expect(@link.reload.use_count).to eq(1)
      end

      it "fails when a redemption spends more than one use" do
        allow_any_instance_of(WorkerStatements::LinkAccess).to receive(:download!).and_wrap_original do |original|
          original.call.tap { WorkerStatementLink.where.not(id: @link.id).where(company_id: company.id).update_all("use_count = use_count + 1") }
        end
        entry = check(verifier.verify, "preexisting_link_allowance_and_denials")
        expect(entry["status"]).to eq("fail")
        expect(entry["detail"]["redemption"]).to include("one_use_spent" => false)
      end

      it "redeems the copy from local storage under a validated production rehearsal build" do
        stub_const("R2StorageService::STAGING_STORAGE_ROOT", R2StorageService::LOCAL_STORAGE_ROOT)
        allow(Rails.env).to receive(:production?).and_return(true)
        allow(RehearsalDeployment).to receive(:validate!).and_return(true)
        stub_const("ENV", ENV.to_h.except("R2_ACCOUNT_ID", "R2_ACCESS_KEY_ID", "R2_SECRET_ACCESS_KEY")
          .merge("DEPLOYMENT_ENV" => "rehearsal", "R2_STORAGE_BACKEND" => "local", "ACTIVE_STORAGE_SERVICE" => "local"))

        report = verifier.verify

        expect(report["rehearsal_ran"]).to be(true)
        entry = check(report, "preexisting_link_allowance_and_denials")
        expect(entry["status"]).to eq("pass"), entry.inspect
        expect(entry["detail"]["redemption"]).to eq("file_served" => true, "one_use_spent" => true, "download_audited" => true)
        expect(@link.reload.use_count).to eq(1)
      end

      it "takes the live link's allowance before the source is detached, so a change made while detaching is caught" do
        allow_any_instance_of(described_class).to receive(:detach_legacy_sources).and_wrap_original do |original|
          WorkerStatementLink.where(id: @link.id).update_all(use_count: 2)
          original.call
        end
        report = verifier.verify
        entry = check(report, "preexisting_link_allowance_and_denials")
        expect(entry["status"]).to eq("fail")
        expect(entry["detail"]).to include("uses_left_before" => 2, "uses_left_after" => 1)
        expect(entry["detail"]["own_page"]).to include("allowance_preserved" => false, "uses_unchanged" => false)
        expect(@link.reload.use_count).to eq(1)
      end

      it "keeps the wrong-worker link's page from naming the employer, worker, pay date or allowance" do
        denial = check(verifier.verify, "preexisting_link_allowance_and_denials")["detail"]["denials"]["wrong_worker"]
        expect(denial).to include("resolved" => true, "state" => "inactive", "page_refused" => true,
          "denial_code" => "link_statement_unavailable", "no_file" => true)
      end

      it "fails when a link that should be refused serves a file" do
        allow_any_instance_of(WorkerStatements::LinkAccess).to receive(:download!).and_return({ body: "%PDF", filename: "x.pdf" })
        entry = check(verifier.verify, "preexisting_link_allowance_and_denials")
        expect(entry["status"]).to eq("fail")
        expect(entry["detail"]["denials"]["expired"]).to include("denied_as_expected" => false, "no_file" => false)
        expect(JSON.generate(entry)).not_to include("%PDF")
      end

      it "fails when a refused link's page still names the employer and worker" do
        allow_any_instance_of(WorkerStatements::LinkAccess).to receive(:summary).and_wrap_original do |original|
          original.call.merge(employer: "Retire Demo Co", first_name: "Kai")
        end
        entry = check(verifier.verify, "preexisting_link_allowance_and_denials")
        expect(entry["status"]).to eq("fail")
        expect(entry["detail"]["denials"]["expired"]).to include("page_refused" => false)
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
      let(:no_practice_copies) do
        { "practice_copies_ready" => 0, "practice_copies_without_login" => 0, "practice_portals_opened" => 0, "practice_pay_stubs" => 0,
          "practice_portals_refused" => 0, "practice_portals_all_opened" => true }
      end

      it "serves the phone clock, starts a kiosk session, and serves the client portal's board and pay stubs" do
        entry = check(verifier.verify, "active_clock_and_client_portal_reachability")
        expect(entry["status"]).to eq("pass")
        expect(entry["detail"]).to eq(
          "phone" => { "can_clock" => true, "status_served" => true, "status_can_clock" => true },
          "kiosk" => { "session_started" => true },
          "client_portal" => {
            "exercised" => %w[client_pay_stub_list client_whos_working], "printable_pay_stubs" => 6, "timekeeping_available" => true,
            "whos_working_served" => true
          }.merge(no_practice_copies)
        )
      end

      it "fails when the phone clock says the worker can't clock, instead of assuming it" do
        allow(Timekeeping::PhoneClock).to receive(:can_clock?).and_call_original
        allow(Timekeeping::PhoneClock).to receive(:can_clock?).with(hash_including(link: @phone_login)).and_return(false)
        entry = check(verifier.verify, "active_clock_and_client_portal_reachability")
        expect(entry["status"]).to eq("fail")
        expect(entry["detail"]["phone"]).to include("can_clock" => false, "status_can_clock" => false)
      end

      it "is incomplete without a client manager, and still reports every other part" do
        @manager.update_columns(active: false)
        report = verifier.verify
        entry = check(report, "active_clock_and_client_portal_reachability")
        expect(entry["detail"]).to include("reason" => "no_client_portal_user")
        expect(entry["detail"]["phone"]).to include("can_clock" => true)
        expect(report["passed"]).to be(false)
      end

      it "is incomplete without a worker on the phone clock" do
        @phone_login.update_columns(status: "revoked")
        entry = check(verifier.verify, "active_clock_and_client_portal_reachability")
        expect(entry["status"]).to eq("not_applicable")
        expect(entry["detail"]).to include("reason" => "no_phone_clock_worker", "phone" => { "reason" => "no_phone_clock_worker" })
      end

      it "fails when the client portal's board refuses the manager" do
        allow_any_instance_of(Timekeeping::TeamActivity).to receive(:whos_working_payload)
          .and_raise(Timekeeping::ShiftReview::ForbiddenError.new("review_unauthorized", "no"))
        entry = check(verifier.verify, "active_clock_and_client_portal_reachability")
        expect(entry["status"]).to eq("fail")
        expect(entry["detail"]["client_portal"]).to eq("error_class" => "Timekeeping::ShiftReview::ForbiddenError")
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

      # Whatever wraps Net::HTTP in the suite (WebMock), the fence's own hooks
      # hand every call to the method beneath them outside a rehearsal, and
      # refuse it inside one.
      it "leaves HTTP alone outside a rehearsal" do
        verifier.verify
        fence = described_class::NetworkFence
        expect(Net::HTTP.ancestors).to include(fence::HttpFence)
        expect(fence.active_runs).to eq(0)
        expect(fence.refuse!(:network, "time.example.com")).to be_nil

        transport = Class.new do
          def address = "time.example.com"
          def start(*) = :started
          def request(*) = :requested
        end
        transport.prepend(fence::HttpFence)
        connection = transport.new
        expect([ connection.start, connection.request(:get) ]).to eq(%i[started requested])

        refused, counts = fence.run([ "time.example.com" ]) do
          [ :start, :request ].map do |call|
            connection.public_send(call)
          rescue fence::LegacyNetworkAttempt
            :refused
          end
        end
        expect(refused).to eq(%i[refused refused])
        expect(counts).to eq("network" => 2, "legacy_client" => 0, "legacy_source_host" => 2)
        expect([ connection.start, connection.request(:get) ]).to eq(%i[started requested])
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
          "legacy_sources" => true, "statement_links" => true, "employee_logins" => true, "employees" => true, "users" => true,
          "kiosk_credentials" => true, "kiosk_devices" => true, "kiosk_sessions" => true, "clock" => true
        )
        expect(detail["live_link_uses_left_after_rollback"]).to eq(2)
      end

      it "fails isolation when a kiosk credential is left changed" do
        TenantScope.with_company(company.id) do
          Timekeeping::Kiosk.new.configure_worker_credential!(company: company, employee_id: phone_worker.id, worker_code: "LEFT-1",
            pin: "482916", authorize: ->(_locked) { admin })
        end
        credential = TimekeepingKioskWorkerCredential.find_by!(employee_id: phone_worker.id)
        allow(Timekeeping::Cutover::LegacyContinuityGuard::Isolation).to receive(:run).and_wrap_original do |original, *args, &block|
          original.call(*args, &block).tap { credential.update_columns(failed_attempts: 4) }
        end
        entry = check(verifier.verify, "detached_legacy_isolation_and_rollback")
        expect(entry["status"]).to eq("fail")
        expect(entry["detail"]["rows_unchanged"]).to include("kiosk_credentials" => false, "statement_links" => true)
      end

      it "registers the mail interceptor only while the rehearsal runs" do
        registered = []
        allow_any_instance_of(described_class).to receive(:former_worker_check).and_wrap_original do |original|
          registered << isolation.mail_fence_registered?
          original.call
        end
        expect(isolation.mail_fence_registered?).to be(false)
        verifier.verify
        expect(registered).to eq([ true ])
        expect(isolation.mail_fence_registered?).to be(false)
      end

      it "unregisters the mail interceptor and lifts the network fence when a rehearsal raises inside the fence" do
        seen = nil
        allow_any_instance_of(described_class).to receive(:former_worker_check) do
          seen = [ described_class::NetworkFence.active_runs, isolation.mail_fence_registered? ]
          raise Interrupt
        end
        expect { verifier.verify }.to raise_error(Interrupt)
        expect(seen).to eq([ 1, true ])
        expect(isolation.mail_fence_registered?).to be(false)
        expect(described_class::NetworkFence.active_runs).to eq(0)
        transport = Class.new do
          def address = "legacy.example"
          def start = :started
        end
        expect(transport.prepend(described_class::NetworkFence::HttpFence).new.start).to eq(:started)
      end

      it "blocks HTTP from other threads while the rehearsal runs, and counts it" do
        outcomes = []
        allow_any_instance_of(described_class).to receive(:former_worker_check).and_wrap_original do |original|
          outcomes << Thread.new do
            Net::HTTP.new("legacy.example", 443).start
            :connected
          rescue described_class::NetworkFence::LegacyNetworkAttempt
            :refused
          end.value
          original.call
        end
        entry = check(verifier.verify, "detached_legacy_isolation_and_rollback")
        expect(outcomes).to eq([ :refused ])
        expect(entry["status"]).to eq("fail")
        expect(entry["detail"]["legacy_network_attempts"]).to include("network" => 1)
        expect(described_class::NetworkFence.active_runs).to eq(0)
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

      %w[staging local].each do |deployment|
        it "refuses to rehearse on a production build marked #{deployment}: only a validated rehearsal may" do
          allow(Rails.env).to receive(:production?).and_return(true)
          stub_const("ENV", ENV.to_h.merge("DEPLOYMENT_ENV" => deployment))
          expect(isolation.containment_problem).to be_nil

          report = verifier.verify

          expect(report["rehearsal_ran"]).to be(false)
          expect(check(report, "detached_legacy_isolation_and_rollback")).to eq(
            "key" => "detached_legacy_isolation_and_rollback", "status" => "not_run", "detail" => { "reason" => "isolated_rehearsal_required" }
          )
        end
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
      tried = false
      allow(CompanyFeatures).to receive(:for).and_wrap_original do |original, *args, **kwargs|
        if !tried && described_class::NetworkFence.active_runs.positive?
          tried = true
          Net::HTTP.new("time.example.com", 443).start
        end
        original.call(*args, **kwargs)
      end
      entry = check(verifier.verify, "detached_legacy_isolation_and_rollback")
      expect(entry["status"]).to eq("fail")
      expect(entry["detail"]["legacy_network_attempts"]).to eq("network" => 1, "legacy_client" => 0, "legacy_source_host" => 1)
      expect(source.reload.active).to be(true)
    end

    # A practice copy (a sandbox test workspace of this company) with its own
    # practice client login (docs/PRACTICE_COPIES.md).
    context "with a practice copy and its client portal login" do
      let!(:client_user) do
        create(:user, role: :client, organization: organization, company: company, clerk_id: "user_ret_live_client")
          .tap { |user| CompanyAssignment.create!(user: user, company: company) }
      end
      let!(:copy) do
        create(:company, organization: organization).tap do |workspace|
          workspace.update!(payroll_environment: "migration_rehearsal", test_workspace_purpose: "sandbox",
            migration_source_company: company, migration_rehearsal_status: "ready", test_workspace_expires_at: 1.day.from_now)
        end
      end
      let!(:practice_user) do
        create(:user, role: :client, organization: organization, company: copy, practice_company_id: copy.id,
          clerk_id: "user_ret_practice_client").tap { |user| CompanyAssignment.create!(user: user, company: copy) }
      end

      it "opens the practice copy's client portal and serves its pay stub list, with the source detached" do
        entry = check(verifier.verify, "active_clock_and_client_portal_reachability")
        expect(entry["status"]).to eq("not_applicable")
        expect(entry["detail"]["client_portal"]).to include(
          "exercised" => %w[client_pay_stub_list practice_copy_pay_stub_list], "practice_copies_ready" => 1,
          "practice_copies_without_login" => 0, "practice_portals_opened" => 1, "practice_portals_refused" => 0,
          "practice_portals_all_opened" => true
        )
      end

      it "fails when a ready practice copy's client portal refuses its login" do
        allow_any_instance_of(User).to receive(:practice_portal_open?).and_return(false)
        entry = check(verifier.verify, "active_clock_and_client_portal_reachability")
        expect(entry["status"]).to eq("fail")
        expect(entry["detail"]["client_portal"]).to include("practice_portals_refused" => 1, "practice_portals_all_opened" => false)
      end

      it "finds a ready copy that refuses its login behind ten archived copies, and fails" do
        archived = Array.new(10) do |index|
          create(:company, organization: organization).tap do |workspace|
            workspace.update!(payroll_environment: "migration_rehearsal", test_workspace_purpose: "sandbox",
              migration_source_company: company, migration_rehearsal_status: "ready", test_workspace_expires_at: 1.day.from_now)
            workspace.update_columns(test_workspace_archived_at: Time.current - index.minutes)
          end
        end
        late = create(:company, organization: organization).tap do |workspace|
          workspace.update!(payroll_environment: "migration_rehearsal", test_workspace_purpose: "sandbox",
            migration_source_company: company, migration_rehearsal_status: "ready", test_workspace_expires_at: 1.day.from_now)
        end
        late_login = create(:user, role: :client, organization: organization, company: late, practice_company_id: late.id,
          clerk_id: "user_ret_practice_late").tap { |user| CompanyAssignment.create!(user: user, company: late) }
        expect(archived.map(&:id).max).to be < late.id
        allow_any_instance_of(User).to receive(:practice_portal_open?).and_wrap_original do |original|
          original.receiver.id == late_login.id ? false : original.call
        end

        entry = check(verifier.verify, "active_clock_and_client_portal_reachability")

        expect(entry["status"]).to eq("fail")
        expect(entry["detail"]["client_portal"]).to include(
          "practice_copies_ready" => 2, "practice_portals_opened" => 1, "practice_portals_refused" => 1, "practice_portals_all_opened" => false
        )
      end

      it "counts a ready copy with no practice login without failing" do
        practice_user.update_columns(active: false)
        expect(check(verifier.verify, "active_clock_and_client_portal_reachability")["detail"]["client_portal"])
          .to include("practice_copies_without_login" => 1, "practice_portals_opened" => 0, "practice_portals_all_opened" => true)
      end
    end
  end
end
