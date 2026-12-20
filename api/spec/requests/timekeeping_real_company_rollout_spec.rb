# frozen_string_literal: true

require "rails_helper"

# Lane B of AIRE's Jan 1 go-live: a real company gets the Phase 3 worker
# features only once it opts in with timekeeping.cutoff_controls on top of the
# phone clock (Timekeeping::RealCompanyRollout). A real company with only the
# phone clock on (Cornerstone Tax's shape) sees no change, and practice copies
# never get any of it.
RSpec.describe "Timekeeping Phase 3 rollout for real companies", type: :request do
  include EmployeeLinkHelpers
  include ExternalWorkforceHistoryHelpers
  include ActiveSupport::Testing::TimeHelpers

  let(:organization) { create(:organization) }
  # Cornerstone Tax's shape: phone clock only.
  let!(:clock_only) { create(:company, organization: organization, name: "Clock Only Co", payroll_environment: "live") }
  # AIRE's cutover shape: phone clock and cutoff notices.
  let!(:opted_in) { create(:company, organization: organization, name: "Opted In Co", payroll_environment: "live") }
  let(:org_admin) do
    create(:user, role: :org_admin, organization: organization, company: opted_in, name: "Rosa Admin", clerk_id: "user_rollout_admin")
  end
  let(:practice_copy) do
    create(:company, organization: organization, name: "Opted In Sandbox", payroll_environment: "migration_rehearsal",
      test_workspace_purpose: "sandbox", migration_rehearsal_status: "ready", migration_source_company: opted_in)
  end
  let(:bundle_dir) { Dir.mktmpdir("rollout-ewh") }

  around do |example|
    travel_to(Time.find_zone!("Pacific/Guam").local(2026, 12, 15, 9)) { example.run }
  end

  after { FileUtils.remove_entry(bundle_dir) if File.directory?(bundle_dir) }

  def go_live!(company)
    claims = { "sub" => org_admin.clerk_id, "iat" => Time.current.to_i, "fva" => [ 0, 0 ], "two_factor_enabled" => true }
    readiness = ModuleSwitch::CHECKS.fetch(ModuleSwitch::PHONE_CLOCK_KEY).transform_values { "Verified fixture" }
    TenantScope.with_company(company.id) do
      Timekeeping::PolicySettings.record_wording_approval!(company: company, actor: org_admin, note: "Client approved the wording",
        expected_version: Timekeeping::PolicySettings.for(company).version,
        expected_wording_revision: Timekeeping::PolicySettings::KIOSK_WORDING_REVISION)
      CompanyWorkweek.create!(
        company: company, starts_on_weekday: 0, starts_at_minutes: 0, timezone: "Pacific/Guam",
        effective_on: Date.new(2026, 1, 1), source: "operator_confirmed", confirmation_status: "confirmed",
        confirmed_by: org_admin, confirmed_at: Time.current, notes: "Confirmed Sunday Guam workweek"
      )
      ModuleSwitch.turn_on!(company, ModuleSwitch::PHONE_CLOCK_KEY, actor: org_admin, expected_id: nil, checks: readiness,
        session_claims: claims)
    end
  end

  def opt_in!(company)
    TenantScope.with_company(company.id) do
      ModuleSwitch.turn_on!(company, ModuleSwitch::CUTOFF_CONTROLS_KEY, actor: org_admin, expected_id: nil)
    end
  end

  def enable_stubs!(company)
    company.client_operating_profiles.create!(
      effective_on: PayrollBusinessClock.today, version: 1, offering: "payroll_service", hours_source: "manual",
      employee_portal_enabled: true,
      options: { "subdomain_enabled" => true, "employee_portal" => { "features" => { "stubs" => true } } }
    )
    activate_employee_app!(company)
  end

  def headers_for(company, user: org_admin)
    { "X-Company-Id" => company.id.to_s, "X-Organization-Id" => company.organization_id.to_s,
      "CONTENT_TYPE" => "application/json" }.merge(bearer(user.clerk_id))
  end

  def snapshot_bundle!
    write_bundle(bundle_dir, records: [
      bundle_record("worker", aire_worker(11, first_name: "Ana", last_name: "Cruz", email: "ana@opted-in.test")),
      bundle_record("time_entry", aire_time_entry(501, user_id: 11))
    ])
    ExternalWorkforceHistory::BundleReader.new(bundle_dir)
  end

  def import_snapshot!(company)
    reader = snapshot_bundle!
    TenantScope.with_company(company.id) do
      ExternalWorkforceHistory::SnapshotImporter.new.import!(company: company, reader: reader, authorize: ->(_locked) { org_admin })
    end
  end

  before do
    allow(EmployeeAppSwitch::Enforcement).to receive(:database_state)
      .and_return({ phase: "enforced", enforced: true, kill_switch_bypass: false, enforced_tables: 1, protected_tables: 1 })
    EmployeeAppSwitch::Enforcement.reset_cache!
    go_live!(clock_only)
    go_live!(opted_in)
    opt_in!(opted_in)
  end

  describe "a real company with only the phone clock on" do
    it "keeps cutoff, leave, worker statements, workforce history and Payroll time pay dark" do
      enable_stubs!(clock_only)
      expect(Timekeeping::RealCompanyRollout.opted_in?(clock_only)).to be(false)
      expect(Timekeeping::Cutoff.controls_enabled?(clock_only)).to be(false)
      expect(Timekeeping::Cutoff.enabled?(clock_only)).to be(false)
      expect(Timekeeping::LeaveRequests.available?(clock_only)).to be(false)
      expect(WorkerStatements.available?(clock_only)).to be(false)
      expect(ExternalWorkforceHistory::Gate.enabled?(clock_only)).to be(false)
      expect(Timekeeping::NativePayApply.company_eligible?(clock_only)).to be(false)

      get "/api/v1/admin/timekeeping_leave_requests", headers: headers_for(clock_only)
      expect(response).to have_http_status(:not_found)
      expect(response.parsed_body["code"]).to eq("module_switched_off")

      period = create(:pay_period, company: clock_only)
      get "/api/v1/admin/pay_periods/#{period.id}/native_time_pay", headers: headers_for(clock_only)
      expect(response).to have_http_status(:not_found)
      get "/api/v1/admin/external_workforce_history", headers: headers_for(clock_only)
      expect(response).to have_http_status(:not_found)
      expect { import_snapshot!(clock_only) }.to raise_error(ModuleSwitch::Off)
      expect(ExternalWorkforceSnapshot.where(company_id: clock_only.id)).to be_empty

      guide = Timekeeping::RolesAccessGuide.payload(company: clock_only, viewer: org_admin).slice(:self_review, :roles).to_json
      expect(guide).not_to match(/leave|time off/i)

      get "/api/v1/companies", headers: headers_for(clock_only)
      expect(response).to have_http_status(:ok), response.body
      summary = response.parsed_body.fetch("companies").find { |company| company["id"] == clock_only.id }
      expect(summary).to include("phone_clock_on" => true, "cutoff_controls_on" => false)
    end
  end

  describe "a real company with the phone clock and cutoff notices on" do
    it "opens cutoff, leave requests, the roles guide and worker statements" do
      enable_stubs!(opted_in)
      expect(Timekeeping::RealCompanyRollout.opted_in?(opted_in)).to be(true)
      expect(Timekeeping::Cutoff.controls_enabled?(opted_in)).to be(true)
      # Cutoff notices follow the time cutoff mode (W-D), not this switch.
      expect(Timekeeping::Cutoff.enabled?(opted_in)).to be(false)
      expect(Timekeeping::LeaveRequests.available?(opted_in)).to be(true)
      expect(WorkerStatements.available?(opted_in)).to be(true)
      expect(WorkerStatements.company_usable?(opted_in.organization, opted_in)).to be(true)

      get "/api/v1/admin/timekeeping_leave_requests", headers: headers_for(opted_in)
      expect(response).to have_http_status(:ok), response.body

      guide = Timekeeping::RolesAccessGuide.payload(company: opted_in, viewer: org_admin).slice(:self_review, :roles).to_json
      expect(guide).to match(/leave requests/i)

      get "/api/v1/companies", headers: headers_for(opted_in)
      summary = response.parsed_body.fetch("companies").find { |company| company["id"] == opted_in.id }
      expect(summary).to include("phone_clock_on" => true, "cutoff_controls_on" => true)

      # Turning cutoff notices off closes all of it again.
      activation = CompanyModuleSwitch.open.find_by!(company: opted_in, key: ModuleSwitch::CUTOFF_CONTROLS_KEY)
      TenantScope.with_company(opted_in.id) do
        ModuleSwitch.turn_off!(opted_in, ModuleSwitch::CUTOFF_CONTROLS_KEY, actor: org_admin, expected_id: activation.id,
          reason: "Pause the rollout")
      end
      expect(Timekeeping::LeaveRequests.available?(opted_in)).to be(false)
      expect(WorkerStatements.available?(opted_in)).to be(false)
      get "/api/v1/admin/timekeeping_leave_requests", headers: headers_for(opted_in)
      expect(response).to have_http_status(:not_found)
    end

    it "emails a worker's own on-file address that isn't on the demo allow-list" do
      enable_stubs!(opted_in)
      worker = TenantScope.as_system(reason: "Fixture") do
        create(:employee, company: opted_in, department: nil, first_name: "Ria", last_name: "Real", email: "ria.real@worker-mail.example")
      end
      expect(DemoOutbound.allowed?(worker.email)).to be(false)
      period = create(:pay_period, :committed, company: opted_in, start_date: Date.new(2026, 11, 16), end_date: Date.new(2026, 11, 30),
        pay_date: Date.new(2026, 12, 5), committed_at: Time.zone.local(2026, 12, 3))
      item = create(:payroll_item, pay_period: period, employee: worker, gross_pay: 1600, net_pay: 1200, hours_worked: 80, pay_rate: 20,
        payment_delivery_method: "direct_deposit")
      bytes = "%PDF-1.4 stub #{item.id}"
      EmployeeDocument.create!(company_id: opted_in.id, payroll_item: item, revision: 1, status: "posted",
        storage_key: "employee_documents/test/#{item.id}-1.pdf", sha256: Digest::SHA256.hexdigest(bytes), posted_at: Time.current,
        payment_line: "Direct deposit")
      allow(EmployeeLinks::AppUrl).to receive(:origin_for).and_return("https://opted-in.example.test")

      with_portal_email do
        TenantScope.with_company(opted_in.id) do
          WorkerStatements::Delivery.new.send_for_worker!(company: opted_in, employee_id: worker.id.to_s,
            scope: WorkerStatements::STAFF_SCOPE, authorize: ->(_locked) { org_admin })
        end
        expect(captured_portal_emails.flat_map { |mail| Array(mail[:to] || mail["to"]) }).to eq([ worker.email ])
      end
      link = TenantScope.with_company(opted_in.id) { WorkerStatementLink.where(company_id: opted_in.id, employee_id: worker.id).sole }
      expect(link.email_status).to eq("captured")
    end

    it "opens Payroll time pay and allows authorizing an opted-in real company" do
      period = create(:pay_period, company: opted_in, start_date: Date.new(2027, 1, 3), end_date: Date.new(2027, 1, 16), pay_date: Date.new(2027, 1, 22))
      expect(Timekeeping::NativePayApply.company_eligible?(opted_in)).to be(true)
      TenantScope.with_company(opted_in.id) do
        group = TimekeepingReviewGroup.create!(company: opted_in, name: "Managers", code: "MGRS", status: "active", created_by_user: org_admin)
        TimekeepingReviewGroupReviewer.create!(company: opted_in, review_group: group, user: org_admin, assigned_by_user: org_admin,
          assigned_at: Time.current, status: "active")
      end

      get "/api/v1/admin/pay_periods/#{period.id}/native_time_pay", headers: headers_for(opted_in)
      expect(response).to have_http_status(:ok), response.body
      expect(response.parsed_body["native_time_pay"]).to eq("enabled" => false, "reason" => "not_authorized_for_period")

      post "/api/v1/admin/pay_periods/#{period.id}/native_time_pay",
        params: { idempotency_key: "apply-#{SecureRandom.hex(6)}", expected_manifest_digest: "a" * 64 }.to_json,
        headers: headers_for(opted_in)
      expect(response).to have_http_status(:forbidden), response.body
      expect(response.parsed_body["code"]).to eq("not_authorized_for_period")

      authorization = TenantScope.with_company(opted_in.id) do
        Timekeeping::NativePayOwnership.new(actor: org_admin).authorize!(company: opted_in, expected_company_name: opted_in.name,
          starts_on: "2027-01-01", reason: "AIRE cutover")
      end
      expect(authorization).to be_persisted
      expect(authorization.company_id).to eq(opted_in.id)

      get "/api/v1/admin/pay_periods/#{period.id}/native_time_pay", headers: headers_for(opted_in)
      expect(response).to have_http_status(:ok), response.body
      expect(response.parsed_body["native_time_pay"]).to include("enabled" => true,
        "authorization" => include("id" => authorization.id, "starts_on" => "2027-01-01"))
    end

    it "opens workforce history mapping after cutover" do
      expect(ExternalWorkforceHistory::Gate.enabled?(opted_in)).to be(true)
      result = import_snapshot!(opted_in)
      expect(result).to include(status: "completed")
      get "/api/v1/admin/external_workforce_history", headers: headers_for(opted_in)
      expect(response).to have_http_status(:ok), response.body
    end
  end

  describe "a real company still on AIRE before cutover" do
    let!(:on_aire) { create(:company, organization: organization, name: "On AIRE Co", payroll_environment: "live") }

    it "imports and verifies the AIRE snapshot only while its AIRE source is active" do
      expect(ExternalWorkforceHistory::Gate.enabled?(on_aire)).to be(false)
      source = create(:time_tracking_source, company: on_aire, source_type: "aire_services", name: "AIRE")
      expect(ExternalWorkforceHistory::Gate.enabled?(on_aire)).to be(true)
      # AIRE being connected opens none of the worker features.
      expect(Timekeeping::LeaveRequests.available?(on_aire)).to be(false)
      expect(Timekeeping::Cutoff.enabled?(on_aire)).to be(false)

      result = import_snapshot!(on_aire)
      expect(result).to include(status: "completed")
      snapshot = TenantScope.with_company(on_aire.id) { ExternalWorkforceSnapshot.where(company_id: on_aire.id).sole }
      verified = TenantScope.with_company(on_aire.id) do
        ExternalWorkforceHistory::SnapshotVerifier.new.verify!(company: on_aire, snapshot_id: snapshot.id, authorize: ->(_locked) { org_admin })
      end
      expect(verified).to include(verified: true)

      # Another company's request never reads it.
      get "/api/v1/admin/external_workforce_history", headers: headers_for(clock_only)
      expect(response).to have_http_status(:not_found)

      source.update!(active: false)
      expect(ExternalWorkforceHistory::Gate.enabled?(on_aire)).to be(false)
      expect { import_snapshot!(on_aire) }.to raise_error(ModuleSwitch::Off)
    end

    it "keeps each company's history to itself when both have the gate open" do
      create(:time_tracking_source, company: on_aire, source_type: "aire_services", name: "AIRE")
      expect(ExternalWorkforceHistory::Gate.enabled?(on_aire)).to be(true)
      expect(ExternalWorkforceHistory::Gate.enabled?(opted_in)).to be(true)
      import_snapshot!(on_aire)
      snapshot = TenantScope.with_company(on_aire.id) { ExternalWorkforceSnapshot.where(company_id: on_aire.id).sole }

      get "/api/v1/admin/external_workforce_history", headers: headers_for(on_aire)
      expect(response).to have_http_status(:ok), response.body
      expect(response.parsed_body.fetch("snapshots").pluck("id")).to eq([ snapshot.id ])

      # The other open company lists nothing and can't reach the snapshot or its records by id.
      get "/api/v1/admin/external_workforce_history", headers: headers_for(opted_in)
      expect(response).to have_http_status(:ok), response.body
      expect(response.parsed_body.fetch("snapshots")).to be_empty
      get "/api/v1/admin/external_workforce_history/snapshots/#{snapshot.id}", headers: headers_for(opted_in)
      expect(response).to have_http_status(:not_found)
      expect(response.body).not_to include("Cruz")
      # Row-level isolation under the runtime role is external_workforce_history_rls_spec.rb's job.
    end

    it "never opens for a non-AIRE external source" do
      create(:time_tracking_source, company: on_aire, source_type: "custom", name: "Other clock")
      expect(ExternalWorkforceHistory::Gate.enabled?(on_aire)).to be(false)
    end
  end

  describe "practice copies" do
    it "stay closed even with an active AIRE source" do
      create(:time_tracking_source, company: practice_copy, source_type: "aire_services", name: "AIRE")
      expect(practice_copy.practice_copy?).to be(true)
      expect(Timekeeping::RealCompanyRollout.opted_in?(practice_copy)).to be(false)
      expect(Timekeeping::Cutoff.enabled?(practice_copy)).to be(false)
      expect(Timekeeping::LeaveRequests.available?(practice_copy)).to be(false)
      expect(WorkerStatements.available?(practice_copy)).to be(false)
      expect(ExternalWorkforceHistory::Gate.enabled?(practice_copy)).to be(false)
      expect(Timekeeping::NativePayApply.company_eligible?(practice_copy)).to be(false)
      expect { import_snapshot!(practice_copy) }.to raise_error(ModuleSwitch::Off)
      expect { ModuleSwitch.turn_on!(practice_copy, ModuleSwitch::CUTOFF_CONTROLS_KEY, actor: org_admin, expected_id: nil) }
        .to raise_error(ModuleSwitch::Error)
      expect(CompanyModuleSwitch.where(company_id: practice_copy.id)).to be_empty
    end
  end
end
