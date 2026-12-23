# frozen_string_literal: true

require "rails_helper"

RSpec.describe "Admin timekeeping exception attestations", type: :request do
  include EmployeeLinkHelpers
  include ActiveSupport::Testing::TimeHelpers

  let(:organization) { create(:organization) }
  let(:other_organization) { create(:organization) }
  let(:home_company) { create(:company, organization: organization, name: "Home Live Co", payroll_environment: "live") }
  let(:company) do
    create(:company,
      organization: organization,
      name: "Harbor Attest Demo Co",
      payroll_environment: "live",
      demo: true,
      subdomain_slug: "harbor-attest-demo",
      test_workspace_manifest: { "version" => 1, "purpose" => "demo", "demo_fixture_key" => "harbor-attest-demo" })
  end
  let(:other_org_company) { create(:company, organization: other_organization, name: "Other Org Co", payroll_environment: "live") }

  let(:org_admin) { create(:user, role: :org_admin, organization: organization, company: company, name: "Rosa Admin", clerk_id: "user_attest_org_admin") }
  let(:assigned_manager) do
    create(:user, role: :manager, organization: organization, company: home_company, explicit_company_assignments: true, name: "Marco Manager", clerk_id: "user_attest_mgr_assigned")
  end
  let(:unassigned_manager) do
    create(:user, role: :manager, organization: organization, company: home_company, explicit_company_assignments: true, name: "Uma Unassigned", clerk_id: "user_attest_mgr_unassigned")
  end
  let(:legacy_home_manager) do
    create(:user, role: :manager, organization: organization, company: company, explicit_company_assignments: false)
  end
  let(:delegated_accountant) do
    create(:user, role: :accountant, organization: organization, company: home_company, explicit_company_assignments: true, name: "Dan Delegated", clerk_id: "user_attest_acct_delegated")
  end
  let(:plain_accountant) do
    create(:user, role: :accountant, organization: organization, company: home_company, explicit_company_assignments: true, name: "Pat Plain", clerk_id: "user_attest_acct_plain")
  end
  let(:cross_org_admin) do
    create(:user, role: :org_admin, organization: other_organization, company: other_org_company, name: "Cross Org", clerk_id: "user_attest_cross_org")
  end
  let(:client_manager) do
    create(:user, role: :client, client_access_level: "manager", organization: organization, company: company, name: "Carla Client", email: "carla.client@demo-clock.example", clerk_id: "user_attest_client_mgr")
  end

  let(:employee) { create(:employee, company: company, department: nil, first_name: "Ana", last_name: "Cruz") }
  let(:worker) do
    create(:user, role: :portal_employee, organization: organization, company: company, name: "Ana Cruz", email: "ana.attest@demo-clock.example", clerk_id: "user_attest_worker")
  end
  let!(:link) { EmployeeAccountLink.create!(user: worker, company: company, employee: employee, status: "active") }

  around do |example|
    saved = ENV[DemoOutbound::ENV_KEY]
    ENV[DemoOutbound::ENV_KEY] = "ana.attest@demo-clock.example,carla.client@demo-clock.example"
    # Make the portal profile effective before the examples' fixed Guam dates.
    travel_to(Time.find_zone("Pacific/Guam").local(2026, 12, 4))
    example.run
  ensure
    travel_back
    ENV[DemoOutbound::ENV_KEY] = saved
  end

  before do
    allow(EmployeeAppSwitch::Enforcement).to receive(:database_state)
      .and_return({ phase: "enforced", enforced: true, kill_switch_bypass: false, enforced_tables: 1, protected_tables: 1 })
    EmployeeAppSwitch::Enforcement.reset_cache!
    enable_employee_app!(company, subdomain: true)
    TenantSubdomainRegistry.invalidate!
    allow(EmployeeAppSwitch::Enforcement).to receive(:demo_request_allowed?).and_return(true)
    allow(EmployeeLinks).to receive(:demo_request_allowed?).and_return(true)
    allow(EmployeeLinks).to receive(:demo_origin_allowed?).and_return(true)

    CompanyAssignment.create!(user: assigned_manager, company: company, granted_by: org_admin)
    CompanyAssignment.create!(user: delegated_accountant, company: company, granted_by: org_admin, client_management: true)
    CompanyAssignment.create!(user: plain_accountant, company: company, granted_by: org_admin, client_management: false)

    TenantScope.with_company(company.id) do
      ModuleSwitch.turn_on_for_demo!(
        company,
        Timekeeping::PhoneClock::SWITCH_KEY,
        actor: org_admin,
        expected_id: nil
      )

      group = TimekeepingReviewGroup.create!(
        company: company,
        name: "Default Attest Group",
        status: "active",
        created_by_user: org_admin
      )
      subject = TimekeepingClockSubject.create!(
        company: company,
        employee: employee,
        subject_kind: "employee"
      )
      TimekeepingWorkerAssignment.create!(
        company: company,
        clock_subject: subject,
        employee: employee,
        review_group: group,
        version: 1,
        status: "active",
        assigned_by_user: org_admin,
        assigned_at: Time.find_zone("Pacific/Guam").local(2026, 12, 1).utc
      )
      [ org_admin, assigned_manager, delegated_accountant ].each do |reviewer_user|
        TimekeepingReviewGroupReviewer.create!(
          company: company,
          review_group: group,
          user: reviewer_user,
          status: "active",
          assigned_by_user: org_admin,
          assigned_at: Time.current
        )
      end
    end
  end

  def worker_headers(extra = {})
    bearer(worker.clerk_id).merge("X-Employee-Link-Id" => link.id.to_s, "CONTENT_TYPE" => "application/json").merge(extra)
  end

  def staff_headers(user, company_id: company.id, extra: {})
    {
      "X-Company-Id" => company_id.to_s,
      "CONTENT_TYPE" => "application/json"
    }.merge(extra).tap do
      allow_any_instance_of(Api::V1::Admin::TimekeepingExceptionAttestationsController).to receive(:authenticate_user!).and_return(true)
      allow_any_instance_of(Api::V1::Admin::TimekeepingExceptionAttestationsController).to receive(:current_user).and_return(user)
      allow_any_instance_of(Api::V1::Admin::TimekeepingReviewsController).to receive(:authenticate_user!).and_return(true)
      allow_any_instance_of(Api::V1::Admin::TimekeepingReviewsController).to receive(:current_user).and_return(user)
    end
  end

  def record_short_shift_with_worker_waiver!(date_str: "2026-12-05")
    post "/api/v1/employee/clock/recoveries",
      params: {
        action_key: "att-shift-#{SecureRandom.hex(4)}",
        recovery_kind: "outage_shift",
        recovery_source: "outage",
        reason: "Short 5.5h shift",
        clocked_in_at: "#{date_str}T08:00:00+10:00",
        clocked_out_at: "#{date_str}T13:30:00+10:00"
      }.to_json,
      headers: worker_headers
    expect(response).to have_http_status(:created)
    shift_id = response.parsed_body.dig("shift", "id")

    post "/api/v1/employee/clock/exceptions",
      params: {
        action_key: "att-waiver-#{SecureRandom.hex(4)}",
        shift_id: shift_id,
        exception_type: "meal_waiver",
        worker_consented: true,
        reason: "Short 5.5h shift waiver",
        evidence_summary: "Worker signed waiver"
      }.to_json,
      headers: worker_headers
    expect(response).to have_http_status(:created)
    shift_id
  end

  def fetch_revision_token(shift_id, actor_user)
    get "/api/v1/admin/timekeeping_reviews/shifts/#{shift_id}", headers: staff_headers(actor_user)
    expect(response).to have_http_status(:ok), "expected 200 fetching revision token, got #{response.status}: #{response.body}"
    response.parsed_body.dig("shift", "source_revision", "revision_token")
  end

  describe "POST /api/v1/admin/timekeeping/shifts/:shift_id/exceptions/attest" do
    it "allows org_admin, actively assigned manager, and client_management-delegated accountant, and journals exact actor and proof" do
      travel_to(Time.find_zone("Pacific/Guam").parse("2026-12-07 16:00:00")) do
        [
          [ org_admin, "org_admin", "2026-12-05" ],
          [ assigned_manager, "manager", "2026-12-06" ],
          [ delegated_accountant, "accountant", "2026-12-07" ]
        ].each do |actor_user, expected_role, shift_date|
          shift_id = record_short_shift_with_worker_waiver!(date_str: shift_date)
          action_key = "op-attest-#{expected_role}-#{SecureRandom.hex(4)}"
          revision_token = fetch_revision_token(shift_id, actor_user)

          post "/api/v1/admin/timekeeping/shifts/#{shift_id}/exceptions/attest",
            params: {
              action_key: action_key,
              exception_type: "meal_waiver",
              reason: "Confirmed mutual meal waiver",
              evidence_summary: "Signed waiver form ##{expected_role}",
              expected_revision_token: revision_token
            }.to_json,
            headers: staff_headers(actor_user)

          expect(response).to have_http_status(:created), "expected 201 for #{expected_role}, got #{response.status}: #{response.body}"
          expect(response.parsed_body.dig("exception", "authority_kind")).to eq("employer_attestation")
          expect(response.parsed_body.dig("exception", "authorization_status")).to eq("effective")
          expect(response.parsed_body.dig("exception", "effective_eligible")).to be(true)
          expect(response.parsed_body.dig("exception", "metadata", "attested_by_role")).to eq(expected_role)
          expect(response.parsed_body.dig("exception", "metadata", "attested_by_user_id")).to eq(actor_user.id.to_s)

          TenantScope.with_company(company.id) do
            action_row = TimekeepingClockAction.find_by!(action_key: action_key)
            expect(action_row.action_type).to eq("attest_exception")
            expect(action_row.capture_channel).to eq("employer_review")
            expect(action_row.actor_user_id).to eq(actor_user.id)
            expect(action_row.employee_account_link_id).to be_nil

            mismatched = action_row.attributes.except("id").merge(
              "action_key" => "different-#{action_key}", "capture_channel" => "manual_recovery"
            )
            expect(TimekeepingClockAction.new(mismatched)).not_to be_valid
            expect do
              TimekeepingClockAction.transaction(requires_new: true) do
                TimekeepingClockAction.insert_all!([ mismatched ])
              end
            end.to raise_error(ActiveRecord::StatementInvalid, /timekeeping_clock_actions_attestation_check/)

            audit = AuditLog.where(action: "timekeeping_phone_clock#attest_exception", record_id: shift_id.to_i).order(:id).last
            expect(audit).to be_present
            expect(audit.user_id).to eq(actor_user.id)
            expect(audit.metadata["actor_role"]).to eq(expected_role)
            expect(audit.metadata["request_fingerprint"]).to eq(action_row.request_fingerprint)
          end
        end
      end
    end

    it "denies unassigned same-org manager, non-delegated accountant, cross-org admin, client manager, worker, and revoked assignment" do
      travel_to(Time.find_zone("Pacific/Guam").parse("2026-12-05 16:00:00")) do
        shift_id = record_short_shift_with_worker_waiver!
        [
          unassigned_manager,
          legacy_home_manager,
          plain_accountant,
          cross_org_admin,
          client_manager,
          worker
        ].each do |denied_actor|
          post "/api/v1/admin/timekeeping/shifts/#{shift_id}/exceptions/attest",
            params: {
              action_key: "denied-#{denied_actor.role}-#{SecureRandom.hex(4)}",
              exception_type: "meal_waiver",
              reason: "Unauthorized attempt",
              evidence_summary: "Ref"
            }.to_json,
            headers: staff_headers(denied_actor)

          expect(response).to have_http_status(:forbidden), "expected 403 for #{denied_actor.name} (#{denied_actor.role}), got #{response.status}"
        end

        # Revoke assigned_manager's assignment -> denied on next request
        CompanyAssignment.where(user_id: assigned_manager.id, company_id: company.id).delete_all
        assigned_manager.reload

        post "/api/v1/admin/timekeeping/shifts/#{shift_id}/exceptions/attest",
          params: {
            action_key: "denied-revoked-mgr-#{SecureRandom.hex(4)}",
            exception_type: "meal_waiver",
            reason: "Revoked manager attempt",
            evidence_summary: "Ref"
          }.to_json,
          headers: staff_headers(assigned_manager)

        expect(response).to have_http_status(:forbidden)
        expect(TimekeepingShiftException.where(shift_id: shift_id, authority_kind: "employer_attestation").count).to eq(0)
      end
    end

    it "denies dual-role worker self-attestation when an authorized staff user is also linked to the shift's worker" do
      dual_employee = create(:employee, company: company, department: nil, first_name: "Rosa", last_name: "Dual")
      EmployeeAccountLink.create!(user: org_admin, company: company, employee: dual_employee, status: "active")

      travel_to(Time.find_zone("Pacific/Guam").parse("2026-12-05 16:00:00")) do
        shift_id = nil
        TenantScope.with_company(company.id) do
          subject = TimekeepingClockSubject.create!(company: company, subject_kind: "employee", employee: dual_employee)
          activation = CompanyModuleSwitch.open.find_by!(company_id: company.id, key: Timekeeping::PhoneClock::SWITCH_KEY)
          shift = TimekeepingShift.create!(
            company: company,
            clock_subject: subject,
            module_switch: activation,
            status: "completed",
            entry_source: "manual_recovery",
            timezone: PayrollBusinessClock::TIME_ZONE,
            clocked_in_at: Time.iso8601("2026-12-05T08:00:00+10:00").utc,
            clocked_out_at: Time.iso8601("2026-12-05T13:30:00+10:00").utc,
            clock_in_work_date: Date.new(2026, 12, 5),
            clock_out_work_date: Date.new(2026, 12, 5),
            workweek_started_on: Date.new(2026, 11, 29),
            worked_seconds: 19_800
          )
          shift_id = shift.id.to_s
        end

        post "/api/v1/admin/timekeeping/shifts/#{shift_id}/exceptions/attest",
          params: {
            action_key: "self-attest-#{SecureRandom.hex(4)}",
            exception_type: "meal_waiver",
            reason: "Self attestation attempt",
            evidence_summary: "Self signed"
          }.to_json,
          headers: staff_headers(org_admin)

        expect(response).to have_http_status(:forbidden)
        expect(response.parsed_body["code"]).to eq("self_attestation_forbidden")
        expect(TimekeepingShiftException.where(shift_id: shift_id, authority_kind: "employer_attestation").count).to eq(0)
      end
    end

    it "returns the identical recorded outcome on idempotent retry even after later shifts make the workday > 6h, while still enforcing fresh access" do
      travel_to(Time.find_zone("Pacific/Guam").parse("2026-12-05 16:00:00")) do
        shift_id = record_short_shift_with_worker_waiver!
        action_key = "idemp-attest-#{SecureRandom.hex(4)}"
        revision_token = fetch_revision_token(shift_id, assigned_manager)
        request_body = {
          action_key: action_key,
          exception_type: "meal_waiver",
          reason: "Confirmed short shift waiver",
          evidence_summary: "Signed form #99",
          expected_revision_token: revision_token
        }.to_json

        post "/api/v1/admin/timekeeping/shifts/#{shift_id}/exceptions/attest",
          params: request_body,
          headers: staff_headers(assigned_manager)
        expect(response).to have_http_status(:created)
        first_body = response.parsed_body

        # Later shift pushes Dec 5 total from 5.5h to 7.5h (> 6h)
        post "/api/v1/employee/clock/recoveries",
          params: {
            action_key: "later-shift-#{SecureRandom.hex(4)}",
            recovery_kind: "outage_shift",
            recovery_source: "outage",
            reason: "Extra 2h shift on same day",
            clocked_in_at: "2026-12-05T14:00:00+10:00",
            clocked_out_at: "2026-12-05T16:00:00+10:00"
          }.to_json,
          headers: worker_headers
        expect(response).to have_http_status(:created)

        # Identical retry returns identical recorded outcome with X-Idempotent-Replay: true
        post "/api/v1/admin/timekeeping/shifts/#{shift_id}/exceptions/attest",
          params: request_body,
          headers: staff_headers(assigned_manager)
        expect(response).to have_http_status(:created)
        expect(response.headers["X-Idempotent-Replay"]).to eq("true")
        expect(response.parsed_body).to eq(first_body)

        # Reusing the same action_key with different reason fails with 409 clock_action_key_reused
        post "/api/v1/admin/timekeeping/shifts/#{shift_id}/exceptions/attest",
          params: {
            action_key: action_key,
            exception_type: "meal_waiver",
            reason: "Different reason",
            evidence_summary: "Signed form #99",
            expected_revision_token: revision_token
          }.to_json,
          headers: staff_headers(assigned_manager)
        expect(response).to have_http_status(:conflict)
        expect(response.parsed_body["code"]).to eq("clock_action_key_reused")

        # Revoking assignment denies even a retry of the saved action_key
        CompanyAssignment.where(user_id: assigned_manager.id, company_id: company.id).delete_all
        assigned_manager.reload
        post "/api/v1/admin/timekeeping/shifts/#{shift_id}/exceptions/attest",
          params: request_body,
          headers: staff_headers(assigned_manager)
        expect(response).to have_http_status(:forbidden)
      end
    end

    def lock_dates!(starts_on, ends_on, key)
      TenantScope.with_company(company.id) do
        TimekeepingPeriodLock.create!(company: company, starts_on: starts_on, ends_on: ends_on, status: "locked", lock_reason: "Reviewed",
          locked_by_user: org_admin, locked_at: Time.current, action_key: key, request_fingerprint: "d" * 64)
      end
    end

    def attest_body(shift_id, actor_user, key, **extra)
      { action_key: key, exception_type: "meal_waiver", reason: "Confirmed short shift waiver", evidence_summary: "Signed form #7",
        expected_revision_token: fetch_revision_token(shift_id, actor_user) }.merge(extra).to_json
    end

    it "replays a recorded attestation after its period is locked, refuses a new one there, and checks the waiver work date" do
      travel_to(Time.find_zone("Pacific/Guam").parse("2026-12-07 16:00:00")) do
        locked_shift = record_short_shift_with_worker_waiver!(date_str: "2026-12-04")
        open_shift = record_short_shift_with_worker_waiver!(date_str: "2026-12-06")
        first_body = attest_body(locked_shift, assigned_manager, "lock-order-1")
        second_body = attest_body(open_shift, assigned_manager, "lock-order-2")

        post "/api/v1/admin/timekeeping/shifts/#{locked_shift}/exceptions/attest", params: first_body, headers: staff_headers(assigned_manager)
        expect(response).to have_http_status(:created), response.body

        lock_dates!(Date.new(2026, 12, 3), Date.new(2026, 12, 5), "lock-order-lock")

        # The recorded outcome still replays: the lock check follows the replay check.
        post "/api/v1/admin/timekeeping/shifts/#{locked_shift}/exceptions/attest", params: first_body, headers: staff_headers(assigned_manager)
        expect(response).to have_http_status(:created)
        expect(response.headers["X-Idempotent-Replay"]).to eq("true")

        # A shift outside the lock is still refused when its waiver work date falls inside it.
        post "/api/v1/admin/timekeeping/shifts/#{open_shift}/exceptions/attest",
          params: attest_body(open_shift, assigned_manager, "lock-order-3", work_date: "2026-12-04"), headers: staff_headers(assigned_manager)
        expect(response).to have_http_status(:conflict)
        expect(response.parsed_body["code"]).to eq("period_locked")

        post "/api/v1/admin/timekeeping/shifts/#{open_shift}/exceptions/attest", params: second_body, headers: staff_headers(assigned_manager)
        expect(response).to have_http_status(:created), response.body
      end
    end

    it "checks the shift's corrected dates, and keeps shift_not_found accurate for a worker report under a lock" do
      travel_to(Time.find_zone("Pacific/Guam").parse("2026-12-07 16:00:00")) do
        shift_id = record_short_shift_with_worker_waiver!(date_str: "2026-12-06")
        get "/api/v1/admin/timekeeping_reviews/shifts/#{shift_id}", headers: staff_headers(org_admin)
        revision = response.parsed_body.dig("shift", "source_revision")
        post "/api/v1/admin/timekeeping_reviews/shifts/#{shift_id}/corrections",
          params: { action_key: "lock-order-correct", corrected_clocked_in_at: "2026-12-04T08:00:00+10:00",
                    corrected_clocked_out_at: "2026-12-04T13:30:00+10:00", reason: "Wrong day on the timesheet",
                    expected_correction_revision: revision["correction_revision"], expected_decision_number: revision["decision_number"],
                    expected_revision_token: revision["revision_token"] }.to_json,
          headers: staff_headers(org_admin)
        expect(response).to have_http_status(:created), response.body

        lock_dates!(Date.new(2026, 12, 4), Date.new(2026, 12, 4), "lock-order-corrected")
        post "/api/v1/admin/timekeeping/shifts/#{shift_id}/exceptions/attest",
          params: attest_body(shift_id, org_admin, "lock-order-attest"), headers: staff_headers(org_admin)
        expect(response).to have_http_status(:conflict)
        expect(response.parsed_body["code"]).to eq("period_locked")

        # A lock over today doesn't turn an unknown shift into period_locked.
        lock_dates!(Date.new(2026, 12, 7), Date.new(2026, 12, 8), "lock-order-today")
        post "/api/v1/employee/clock/exceptions",
          params: { action_key: "ghost-exception", shift_id: 999_999, exception_type: "meal_waiver", worker_consented: true,
                    reason: "Waiver", evidence_summary: "Signed" }.to_json,
          headers: worker_headers
        expect(response.parsed_body["code"]).to eq("shift_not_found")
      end
    end

    it "refuses auto-resolved split-shift emergency exceptions when the paired shift falls in a locked period" do
      travel_to(Time.find_zone("Pacific/Guam").parse("2026-12-07 16:00:00")) do
        post "/api/v1/employee/clock/recoveries",
          params: {
            action_key: "sp-lock-a",
            recovery_kind: "outage_shift",
            recovery_source: "outage",
            reason: "Afternoon shift A",
            clocked_in_at: "2026-12-05T14:00:00+10:00",
            clocked_out_at: "2026-12-05T18:00:00+10:00"
          }.to_json,
          headers: worker_headers
        expect(response).to have_http_status(:created), response.body

        post "/api/v1/employee/clock/recoveries",
          params: {
            action_key: "sp-lock-b",
            recovery_kind: "outage_shift",
            recovery_source: "outage",
            # Starts 7h after A ends (no night's rest), so one workday: 14.5h span.
            reason: "After-midnight shift B",
            clocked_in_at: "2026-12-06T01:00:00+10:00",
            clocked_out_at: "2026-12-06T04:30:00+10:00"
          }.to_json,
          headers: worker_headers
        expect(response).to have_http_status(:created), response.body
        shift_b_id = response.parsed_body.dig("shift", "id")

        lock_dates!(Date.new(2026, 12, 5), Date.new(2026, 12, 5), "lock-paired-split-shift")

        # Worker report on unlocked Shift B omitting related_shift_id must still refuse because auto-resolved Shift A is locked.
        post "/api/v1/employee/clock/exceptions",
          params: {
            action_key: "sp-lock-worker-exc",
            shift_id: shift_b_id,
            exception_type: "split_shift_emergency",
            extraordinary_emergency: true,
            reason: "Emergency coverage",
            evidence_summary: "Called in"
          }.to_json,
          headers: worker_headers
        expect(response).to have_http_status(:conflict)
        expect(response.parsed_body["code"]).to eq("period_locked")

        # Employer attestation on unlocked Shift B omitting related_shift_id must also refuse.
        token_b = fetch_revision_token(shift_b_id, org_admin)
        post "/api/v1/admin/timekeeping/shifts/#{shift_b_id}/exceptions/attest",
          params: {
            action_key: "sp-lock-attest-exc",
            exception_type: "split_shift_emergency",
            extraordinary_emergency: true,
            reason: "Emergency coverage",
            evidence_summary: "Manager attested",
            expected_revision_token: token_b
          }.to_json,
          headers: staff_headers(org_admin)
        expect(response).to have_http_status(:conflict)
        expect(response.parsed_body["code"]).to eq("period_locked")
      end
    end

    it "rejects provisional open-shift split-shift emergency attestation, requires pair selection when ambiguous, and shows evidence on both sides" do
      shift_a_id = nil
      open_shift_id = nil

      travel_to(Time.find_zone("Pacific/Guam").parse("2026-12-05 21:00:00")) do
        # Shift A: 06:00 -> 08:00 (completed)
        post "/api/v1/employee/clock/recoveries",
          params: {
            action_key: "sp-open-a",
            recovery_kind: "outage_shift",
            recovery_source: "outage",
            reason: "Morning shift A",
            clocked_in_at: "2026-12-05T06:00:00+10:00",
            clocked_out_at: "2026-12-05T08:00:00+10:00"
          }.to_json,
          headers: worker_headers
        expect(response).to have_http_status(:created)
        shift_a_id = response.parsed_body.dig("shift", "id")

        # Clock in open shift C at 21:00
        post "/api/v1/employee/clock/in", params: { action_key: "sp-open-c-in" }.to_json, headers: worker_headers
        expect(response).to have_http_status(:created)
        open_shift_id = response.parsed_body.dig("shift", "id")
      end

      travel_to(Time.find_zone("Pacific/Guam").parse("2026-12-05 22:30:00")) do
        open_token = fetch_revision_token(open_shift_id, org_admin)
        # Employer attestation on open shift C (provisional span 06:00 -> 22:30 = 16.5h > 14h) MUST be rejected
        post "/api/v1/admin/timekeeping/shifts/#{open_shift_id}/exceptions/attest",
          params: {
            action_key: "sp-attest-open-rejected",
            exception_type: "split_shift_emergency",
            related_shift_id: shift_a_id,
            reason: "Premature attestation",
            evidence_summary: "Draft ref",
            expected_revision_token: open_token
          }.to_json,
          headers: staff_headers(org_admin)
        expect(response).to have_http_status(:conflict)
        expect(response.parsed_body["code"]).to eq("split_shift_not_completed")

        # Clock out shift C at 22:30 (now completed: 06:00 -> 22:30 = 16.5h with A)
        post "/api/v1/employee/clock/out",
          params: { action_key: "sp-open-c-out", shift_id: open_shift_id }.to_json,
          headers: worker_headers
        expect(response).to have_http_status(:ok)

        # Add a second earlier shift A2: 04:00 -> 05:00 (18.5h span with C) so C has TWO qualifying completed pairs
        post "/api/v1/employee/clock/recoveries",
          params: {
            action_key: "sp-open-a2",
            recovery_kind: "outage_shift",
            recovery_source: "outage",
            reason: "Early shift A2",
            clocked_in_at: "2026-12-05T04:00:00+10:00",
            clocked_out_at: "2026-12-05T05:00:00+10:00"
          }.to_json,
          headers: worker_headers
        expect(response).to have_http_status(:created)
        shift_a2_id = response.parsed_body.dig("shift", "id")

        closed_token = fetch_revision_token(open_shift_id, org_admin)
        # Omitting related_shift_id when multiple completed pairs qualify -> 409 ambiguous_split_shift_pair
        post "/api/v1/admin/timekeeping/shifts/#{open_shift_id}/exceptions/attest",
          params: {
            action_key: "sp-attest-ambiguous",
            exception_type: "split_shift_emergency",
            reason: "Emergency",
            evidence_summary: "Incident #77",
            expected_revision_token: closed_token
          }.to_json,
          headers: staff_headers(org_admin)
        expect(response).to have_http_status(:conflict)
        expect(response.parsed_body["code"]).to eq("ambiguous_split_shift_pair")
        expect(response.parsed_body["qualifying_related_shift_ids"]).to contain_exactly(shift_a_id, shift_a2_id)

        # Specifying related_shift_id = shift_a_id binds exact start + end timestamps of (A, C)
        post "/api/v1/admin/timekeeping/shifts/#{open_shift_id}/exceptions/attest",
          params: {
            action_key: "sp-attest-pair-ac",
            exception_type: "split_shift_emergency",
            related_shift_id: shift_a_id,
            reason: "Emergency for pair A-C",
            evidence_summary: "Incident #77-AC",
            expected_revision_token: closed_token
          }.to_json,
          headers: staff_headers(org_admin)
        expect(response).to have_http_status(:created)
        meta = response.parsed_body.dig("exception", "metadata")
        expect(meta["originating_shift_clocked_out_at"]).to be_present
        expect(meta["paired_shift_clocked_out_at"]).to be_present

        # Both sides of pair (A, C) show the attested evidence on GET /api/v1/employee/clock
        get "/api/v1/employee/clock", headers: worker_headers
        expect(response).to have_http_status(:ok)
        shift_a_view = response.parsed_body["recent_shifts"].find { |s| s["id"] == shift_a_id }
        shift_c_view = response.parsed_body["recent_shifts"].find { |s| s["id"] == open_shift_id }
        expect(shift_a_view["exceptions"].map { |e| e["evidence_summary"] }).to include("Incident #77-AC")
        expect(shift_a_view.dig("policy_summary", "split_shift_emergency_effective")).to be(true)
        expect(shift_c_view["exceptions"].map { |e| e["evidence_summary"] }).to include("Incident #77-AC")
        # C still has unapproved pair (A2, C), so C's overall split_shift_emergency_effective stays false until A2-C is also approved
        expect(shift_c_view.dig("policy_summary", "split_shift_emergency_effective")).to be(false)
      end
    end

    it "requires explicit review-group scope on the #910 route, denies explicit-null work choices, and removes unused can_attest_exceptions?" do
      expect(Timekeeping::PhoneClock.respond_to?(:can_attest_exceptions?)).to be(false)

      travel_to(Time.find_zone("Pacific/Guam").parse("2026-12-07 16:00:00")) do
        shift_id = record_short_shift_with_worker_waiver!(date_str: "2026-12-05")

        # An org_admin with NO review-group assignment is denied on #910 route
        unscoped_org_admin = create(:user, role: :org_admin, organization: organization, company: company, name: "Unscoped Admin", clerk_id: "user_attest_unscoped_admin")
        post "/api/v1/admin/timekeeping/shifts/#{shift_id}/exceptions/attest",
          params: {
            action_key: "unscoped-910-deny",
            exception_type: "meal_waiver",
            work_date: "2026-12-05",
            reason: "No group grant",
            evidence_summary: "Ref"
          }.to_json,
          headers: staff_headers(unscoped_org_admin)
        expect(response).to have_http_status(:forbidden)
        expect(response.parsed_body["code"]).to eq("reviewer_scope_required")

        # A shift with an immutable explicit-null work choice (review_group_id: nil) is denied even for an assigned reviewer
        null_choice_shift_id = nil
        TenantScope.with_company(company.id) do
          activation = CompanyModuleSwitch.open.find_by!(company_id: company.id, key: Timekeeping::PhoneClock::SWITCH_KEY)
          subject = TimekeepingClockSubject.find_by!(company_id: company.id, employee_id: employee.id)
          site = TimekeepingSite.create!(company: company, name: "Null Group Site", status: "active", created_by_user: org_admin)
          cat = TimekeepingWorkCategory.create!(company: company, name: "Null Group Cat", status: "active", created_by_user: org_admin)
          assignment = TimekeepingWorkerAssignment.where(company_id: company.id, clock_subject_id: subject.id).last!
          TimekeepingWorkerAssignmentSite.create!(company: company, worker_assignment: assignment, site: site)
          TimekeepingWorkerAssignmentCategory.create!(company: company, worker_assignment: assignment, work_category: cat)
          s_in = Time.zone.parse("2026-12-06 08:00:00 +10:00").utc
          s_out = Time.zone.parse("2026-12-06 13:30:00 +10:00").utc
          null_shift = TimekeepingShift.create!(
            company: company, clock_subject: subject, module_switch: activation,
            status: "completed", entry_source: "phone",
            clocked_in_at: s_in, clocked_out_at: s_out,
            clock_in_work_date: Date.new(2026, 12, 6), clock_out_work_date: Date.new(2026, 12, 6),
            workweek_started_on: Date.new(2026, 12, 6), timezone: "Pacific/Guam", worked_seconds: 19_800
          )
          opening_punch = TimekeepingPunch.create!(
            company: company, clock_subject: subject, employee: employee, shift: null_shift,
            module_switch: activation, actor_user: worker, employee_account_link: link,
            punch_type: "clock_in", capture_channel: "phone", occurred_at: s_in,
            work_date: Date.new(2026, 12, 6), workweek_started_on: Date.new(2026, 12, 6),
            timezone: "Pacific/Guam", client_action_key: "null-choice-in-#{null_shift.id}"
          )
          TimekeepingWorkChoiceRecord.create!(
            company: company,
            clock_subject: subject,
            employee: employee,
            shift: null_shift,
            punch: opening_punch,
            punch_type: "clock_in",
            module_switch: activation,
            worker_assignment: assignment,
            assignment_version: assignment.version,
            site: site,
            work_category: cat,
            review_group_id: nil,
            capture_channel: "phone",
            actor_user: worker,
            employee_account_link: link,
            site_name_snapshot: site.name,
            work_category_name_snapshot: cat.name,
            recorded_at: s_in,
            work_date: Date.new(2026, 12, 6),
            timezone: "Pacific/Guam",
            client_action_key: opening_punch.client_action_key
          )
          null_choice_shift_id = null_shift.id.to_s
        end

        post "/api/v1/admin/timekeeping/shifts/#{null_choice_shift_id}/exceptions/attest",
          params: {
            action_key: "explicit-null-choice-deny",
            exception_type: "meal_waiver",
            work_date: "2026-12-06",
            reason: "Shift has explicit null work choice",
            evidence_summary: "Ref"
          }.to_json,
          headers: staff_headers(org_admin)
        expect(response).to have_http_status(:forbidden)
        expect(response.parsed_body["code"]).to eq("review_group_unauthorized")
      end
    end

    it "enforces expected_revision_token freshness on fresh attestations (including stale pair corrections that still qualify), while preserving retained pre-token legacy replays" do
      travel_to(Time.find_zone("Pacific/Guam").parse("2026-12-06 16:00:00")) do
        # Create split-shift pair on Dec 5: A (06:00-08:00) and B (21:00-22:00) -> 16h span (>14h)
        post "/api/v1/employee/clock/recoveries",
          params: {
            action_key: "fresh-split-a",
            recovery_kind: "outage_shift",
            recovery_source: "outage",
            reason: "Morning shift A",
            clocked_in_at: "2026-12-05T06:00:00+10:00",
            clocked_out_at: "2026-12-05T08:00:00+10:00"
          }.to_json,
          headers: worker_headers
        expect(response).to have_http_status(:created)
        shift_a_id = response.parsed_body.dig("shift", "id")

        post "/api/v1/employee/clock/recoveries",
          params: {
            action_key: "fresh-split-b",
            recovery_kind: "outage_shift",
            recovery_source: "outage",
            reason: "Evening shift B",
            clocked_in_at: "2026-12-05T21:00:00+10:00",
            clocked_out_at: "2026-12-05T22:00:00+10:00"
          }.to_json,
          headers: worker_headers
        expect(response).to have_http_status(:created)
        shift_b_id = response.parsed_body.dig("shift", "id")

        # 1. Fresh attestation omitting expected_revision_token is rejected (422) with zero mutation
        post "/api/v1/admin/timekeeping/shifts/#{shift_a_id}/exceptions/attest",
          params: {
            action_key: "fresh-missing-token",
            exception_type: "split_shift_emergency",
            related_shift_id: shift_b_id,
            reason: "Missing token attempt",
            evidence_summary: "Ref"
          }.to_json,
          headers: staff_headers(org_admin)
        expect(response).to have_http_status(:unprocessable_entity)
        expect(response.parsed_body["code"]).to eq("invalid_expected_revision")
        expect(TimekeepingShiftException.where(shift_id: shift_a_id, authority_kind: "employer_attestation").count).to eq(0)

        # 2. Fetch authorized revision token BEFORE correcting paired shift B
        stale_token_a = fetch_revision_token(shift_a_id, org_admin)
        token_b = fetch_revision_token(shift_b_id, org_admin)

        # Correct paired shift B from 21:00-22:00 to 21:00-22:30 (16.5h span — STILL qualifies >14h!)
        post "/api/v1/admin/timekeeping_reviews/shifts/#{shift_b_id}/corrections",
          params: {
            action_key: "correct-pair-b-still-qualifies",
            corrected_clocked_in_at: "2026-12-05T21:00:00+10:00",
            corrected_clocked_out_at: "2026-12-05T22:30:00+10:00",
            reason: "Extended evening shift by 30m",
            expected_correction_revision: 0,
            expected_decision_number: 0,
            expected_revision_token: token_b
          }.to_json,
          headers: staff_headers(org_admin)
        expect(response).to have_http_status(:created)

        # Submitting stale_token_a on EITHER route -> 409 stale_review_revision with zero mutation!
        [
          "/api/v1/admin/timekeeping/shifts/#{shift_a_id}/exceptions/attest",
          "/api/v1/admin/timekeeping_reviews/shifts/#{shift_a_id}/exceptions/attest"
        ].each_with_index do |path, idx|
          post path,
            params: {
              action_key: "stale-pair-attest-#{idx}",
              exception_type: "split_shift_emergency",
              related_shift_id: shift_b_id,
              reason: "Stale pair review",
              evidence_summary: "Ref stale",
              expected_revision_token: stale_token_a
            }.to_json,
            headers: staff_headers(org_admin)
          expect(response).to have_http_status(:conflict)
          expect(response.parsed_body["code"]).to eq("stale_review_revision")
          expect(response.parsed_body["current_revision_token"]).to be_present
          expect(response.parsed_body["current_revision_token"]).not_to eq(stale_token_a)
        end
        expect(TimekeepingShiftException.where(shift_id: shift_a_id, authority_kind: "employer_attestation").count).to eq(0)

        # 3. Refreshing token succeeds, and exact replay with original token continues even after another correction
        fresh_token_a = fetch_revision_token(shift_a_id, org_admin)
        attest_payload = {
          action_key: "fresh-pair-attest-ok",
          exception_type: "split_shift_emergency",
          related_shift_id: shift_b_id,
          reason: "Confirmed after refreshing pair",
          evidence_summary: "Incident #FRESH-1",
          expected_revision_token: fresh_token_a
        }.to_json
        post "/api/v1/admin/timekeeping/shifts/#{shift_a_id}/exceptions/attest",
          params: attest_payload,
          headers: staff_headers(org_admin)
        expect(response).to have_http_status(:created)
        first_body = response.parsed_body

        # Subsequent correction changes shift_a's live token, yet exact replay still succeeds!
        post_attest_token_b = fetch_revision_token(shift_b_id, org_admin)
        post "/api/v1/admin/timekeeping_reviews/shifts/#{shift_b_id}/corrections",
          params: {
            action_key: "correct-pair-b-after-attest",
            corrected_clocked_in_at: "2026-12-05T21:00:00+10:00",
            corrected_clocked_out_at: "2026-12-05T22:45:00+10:00",
            reason: "Further adjustment after attestation",
            expected_correction_revision: 1,
            expected_decision_number: 0,
            expected_revision_token: post_attest_token_b
          }.to_json,
          headers: staff_headers(org_admin)
        expect(response).to have_http_status(:created)

        post "/api/v1/admin/timekeeping/shifts/#{shift_a_id}/exceptions/attest",
          params: attest_payload,
          headers: staff_headers(org_admin)
        expect(response).to have_http_status(:created)
        expect(response.headers["X-Idempotent-Replay"]).to eq("true")
        expect(response.parsed_body).to eq(first_body)

        # 4. Retained pre-token legacy TimekeepingClockAction row still replays with matching legacy fingerprint (no token)
        legacy_key = "legacy-pre-token-replay-#{SecureRandom.hex(4)}"
        TenantScope.with_company(company.id) do
          subject = TimekeepingClockSubject.find_by!(company_id: company.id, employee_id: employee.id)
          legacy_fp = Digest::SHA256.hexdigest(JSON.generate(
            version: 2,
            channel: "employer_review",
            action_type: "attest_exception",
            company_id: company.id,
            clock_subject_id: subject.id,
            params: {
              actor_user_id: org_admin.id,
              shift_id: shift_a_id.to_i,
              exception_type: "meal_waiver",
              reason: "Legacy pre-token waiver",
              evidence_summary: "Legacy form #1",
              work_date: "2026-12-05"
            }
          ))
          TimekeepingClockAction.create!(
            company: company, clock_subject: subject, employee: employee, shift_id: shift_a_id.to_i,
            actor_user: org_admin, capture_channel: "employer_review",
            action_type: "attest_exception", action_key: legacy_key,
            request_fingerprint: legacy_fp, outcome_kind: "succeeded", response_status: 201,
            outcome_payload: {
              "action" => "attest_exception",
              "action_key" => legacy_key,
              "saved" => true,
              "exception" => { "id" => "999", "shift_id" => shift_a_id, "metadata" => {} },
              "shift" => { "id" => shift_a_id, "exceptions" => [], "policy_summary" => {} }
            }
          )
        end

        post "/api/v1/admin/timekeeping/shifts/#{shift_a_id}/exceptions/attest",
          params: {
            action_key: legacy_key,
            exception_type: "meal_waiver",
            work_date: "2026-12-05",
            reason: "Legacy pre-token waiver",
            evidence_summary: "Legacy form #1"
          }.to_json,
          headers: staff_headers(org_admin)
        expect(response).to have_http_status(:created)
        expect(response.headers["X-Idempotent-Replay"]).to eq("true")
        expect(response.parsed_body["action_key"]).to eq(legacy_key)
      end
    end
  end
end
