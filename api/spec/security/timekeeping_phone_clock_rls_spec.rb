# frozen_string_literal: true

require "rails_helper"

RSpec.describe "Timekeeping phone clock RLS isolation", :rls, type: :model do
  include EnforcedRlsHelpers
  include ActiveSupport::Testing::TimeHelpers

  around(:example, :guam_daytime) do |example|
    travel_to(Time.find_zone("Pacific/Guam").local(2026, 12, 5, 14)) { example.run }
  end

  let(:connection) { ActiveRecord::Base.connection }
  let!(:company_a) do
    create(:company,
      name: "Clock RLS Demo A",
      payroll_environment: "live",
      demo: true,
      subdomain_slug: "clock-rls-demo-a-#{SecureRandom.hex(3)}",
      test_workspace_manifest: { "version" => 1, "purpose" => "demo", "demo_fixture_key" => "clock-rls-a" })
  end
  let!(:company_b) do
    create(:company,
      name: "Clock RLS Demo B",
      payroll_environment: "live",
      demo: true,
      subdomain_slug: "clock-rls-demo-b-#{SecureRandom.hex(3)}",
      test_workspace_manifest: { "version" => 1, "purpose" => "demo", "demo_fixture_key" => "clock-rls-b" })
  end
  let!(:admin_a) { create(:user, role: :org_admin, organization: company_a.organization, company: company_a) }
  let!(:employee_a) do
    TenantScope.as_system(reason: "Fixture") { create(:employee, company: company_a) }
  end
  let!(:coworker_a) do
    TenantScope.as_system(reason: "Fixture") { create(:employee, company: company_a) }
  end
  let!(:worker_a) do
    create(:user, role: :portal_employee, organization: company_a.organization, company: company_a, email: "rls-worker-a@demo-clock.example")
  end
  let!(:coworker_user_a) do
    create(:user, role: :portal_employee, organization: company_a.organization, company: company_a, email: "rls-coworker-a@demo-clock.example")
  end
  let!(:link_a) do
    TenantScope.with_company(company_a.id) do
      EmployeeAccountLink.create!(company: company_a, employee: employee_a, user: worker_a, status: "active")
    end
  end
  let!(:coworker_link_a) do
    TenantScope.with_company(company_a.id) do
      EmployeeAccountLink.create!(company: company_a, employee: coworker_a, user: coworker_user_a, status: "active")
    end
  end

  around do |example|
    saved = ENV[DemoOutbound::ENV_KEY]
    ENV[DemoOutbound::ENV_KEY] = "rls-worker-a@demo-clock.example,rls-coworker-a@demo-clock.example"
    example.run
  ensure
    ENV[DemoOutbound::ENV_KEY] = saved
  end

  before do
    allow(RlsContextGuard).to receive(:mode).and_return("raise")
    allow(EmployeeAppSwitch::Enforcement).to receive(:database_state)
      .and_return({ phase: "enforced", enforced: true, kill_switch_bypass: false, enforced_tables: 1, protected_tables: 1 })
    EmployeeAppSwitch::Enforcement.reset_cache!
    enforce_as_runtime_role!
  end

  it "registers all seven timekeeping phone clock, break, exception, and recovery tables as direct-protected in RlsTables" do
    %w[
      timekeeping_clock_subjects
      timekeeping_shifts
      timekeeping_punches
      timekeeping_clock_actions
      timekeeping_breaks
      timekeeping_shift_exceptions
      timekeeping_recovery_events
    ].each do |table|
      expect(RlsTables::RLS_PROTECTED_TABLES).to include(table)
      expect(RlsTables::RLS_PARENT_PROTECTED_TABLES).not_to have_key(table)
    end
  end

  it "isolates clock subjects, shifts, punches, and actions by company_id and rejects same-tenant cross-worker DB links under enforced RLS" do
    records = TenantScope.with_company(company_a.id) do
      company_a.client_operating_profiles.create!(
        effective_on: PayrollBusinessClock.today,
        version: 1,
        offering: "payroll_service",
        hours_source: "manual",
        employee_portal_enabled: true
      )
      activate_employee_app!(company_a, actor: admin_a)
      ModuleSwitch.turn_on_for_demo!(
        company_a,
        Timekeeping::PhoneClock::SWITCH_KEY,
        actor: admin_a,
        expected_id: nil
      )
      Timekeeping::PhoneClock.new(context: link_a, actor: worker_a, link: link_a)
        .clock_in!(action_key: "ck-rls-a")
      # Persist a deterministic rejected conflict outcome under RLS too (no punch/shift manufactured).
      rejected_result = Timekeeping::PhoneClock.new(context: link_a, actor: worker_a, link: link_a)
        .clock_in!(action_key: "ck-rls-a-conflict")
      expect(rejected_result.status_code).to eq(409)
      expect(rejected_result.payload["code"]).to eq("already_clocked_in")

      subject_a = TimekeepingClockSubject.sole
      shift_a = TimekeepingShift.sole
      punch_a = TimekeepingPunch.sole
      action_a = TimekeepingClockAction.find_by!(action_key: "ck-rls-a")
      rejected_action_a = TimekeepingClockAction.find_by!(action_key: "ck-rls-a-conflict")
      expect(rejected_action_a.outcome_kind).to eq("rejected")
      expect(rejected_action_a.shift_id).to be_nil
      expect(rejected_action_a.punch_id).to be_nil

      # Under enforced runtime RLS within company_a, DB FKs still reject cross-worker link and 1-to-1 punch reuse.
      expect do
        ActiveRecord::Base.transaction(requires_new: true) do
          connection.execute(ActiveRecord::Base.sanitize_sql_array([
            <<~SQL.squish,
              INSERT INTO timekeeping_clock_actions
                (company_id, clock_subject_id, employee_id, shift_id, punch_id, actor_user_id,
                 employee_account_link_id, capture_channel, action_type, action_key, request_fingerprint,
                 outcome_kind, response_status, outcome_payload, created_at)
              VALUES (?, ?, ?, NULL, NULL, ?, ?, 'phone', 'clock_in', 'ck-rls-cross-worker', ?, 'rejected', 409, '{}'::jsonb, NOW())
            SQL
            company_a.id, subject_a.id, employee_a.id, worker_a.id,
            coworker_link_a.id, "d" * 64
          ]))
        end
      end.to raise_error(ActiveRecord::InvalidForeignKey, /fk_timekeeping_clock_actions_employee_account_link/)

      expect do
        ActiveRecord::Base.transaction(requires_new: true) do
          connection.execute(ActiveRecord::Base.sanitize_sql_array([
            <<~SQL.squish,
              INSERT INTO timekeeping_clock_actions
                (company_id, clock_subject_id, employee_id, shift_id, punch_id, actor_user_id,
                 employee_account_link_id, capture_channel, action_type, action_key, request_fingerprint,
                 outcome_kind, response_status, outcome_payload, created_at)
              VALUES (?, ?, ?, ?, ?, ?, ?, 'phone', 'clock_in', 'ck-rls-dup-punch', ?, 'succeeded', 201, '{}'::jsonb, NOW())
            SQL
            company_a.id, subject_a.id, employee_a.id, shift_a.id, punch_a.id, worker_a.id,
            link_a.id, "e" * 64
          ]))
        end
      end.to raise_error(ActiveRecord::RecordNotUnique, /idx_timekeeping_clock_actions_unique_punch/)

      {
        subject_id: subject_a.id,
        shift_id: shift_a.id,
        punch_id: punch_a.id,
        action_ids: [ action_a.id, rejected_action_a.id ]
      }
    end

    TenantScope.with_company(company_a.id) do
      expect(TimekeepingClockSubject.where(id: records[:subject_id]).count).to eq(1)
      expect(TimekeepingShift.where(id: records[:shift_id]).count).to eq(1)
      expect(TimekeepingPunch.where(id: records[:punch_id]).count).to eq(1)
      expect(TimekeepingClockAction.where(id: records[:action_ids]).count).to eq(2)
    end

    TenantScope.with_company(company_b.id) do
      expect(TimekeepingClockSubject.where(id: records[:subject_id]).count).to eq(0)
      expect(TimekeepingShift.where(id: records[:shift_id]).count).to eq(0)
      expect(TimekeepingPunch.where(id: records[:punch_id]).count).to eq(0)
      expect(TimekeepingClockAction.where(id: records[:action_ids]).count).to eq(0)
    end

    expect { TimekeepingShift.limit(1).load }.to raise_error(TenantScope::MissingContextError, /timekeeping_shifts/)
    expect { TimekeepingPunch.limit(1).load }.to raise_error(TenantScope::MissingContextError, /timekeeping_punches/)
    expect { TimekeepingClockAction.limit(1).load }.to raise_error(TenantScope::MissingContextError, /timekeeping_clock_actions/)
    expect { TimekeepingClockSubject.limit(1).load }.to raise_error(TenantScope::MissingContextError, /timekeeping_clock_subjects/)
    expect { TimekeepingBreak.limit(1).load }.to raise_error(TenantScope::MissingContextError, /timekeeping_breaks/)
    expect { TimekeepingShiftException.limit(1).load }.to raise_error(TenantScope::MissingContextError, /timekeeping_shift_exceptions/)
    expect { TimekeepingRecoveryEvent.limit(1).load }.to raise_error(TenantScope::MissingContextError, /timekeeping_recovery_events/)
  end

  it "isolates breaks, shift exceptions, and recovery events by company_id under enforced runtime RLS", :guam_daytime do
    records = TenantScope.with_company(company_a.id) do
      company_a.client_operating_profiles.create!(
        effective_on: Date.new(2026, 1, 1),
        version: 1,
        offering: "payroll_service",
        hours_source: "manual",
        employee_portal_enabled: true
      )
      activate_employee_app!(company_a, actor: admin_a)
      ModuleSwitch.turn_on_for_demo!(
        company_a,
        Timekeeping::PhoneClock::SWITCH_KEY,
        actor: admin_a,
        expected_id: nil
      )

      clock = Timekeeping::PhoneClock.new(context: link_a, actor: worker_a, link: link_a)
      rec_in = 4.hours.ago.floor(6)
      rec_out = 1.hour.ago.floor(6)
      result = clock.recover!(
        action_key: "rls-rec-a",
        recovery_kind: "outage_shift",
        recovery_source: "outage",
        reason: "RLS isolation test outage",
        clocked_in_at: rec_in,
        clocked_out_at: rec_out,
        breaks: [
          {
            break_type: "paid_rest",
            started_at: rec_in + 1.hour,
            ended_at: rec_in + 75.minutes
          }
        ],
        exceptions: [
          {
            exception_type: "meal_waiver",
            worker_consented: true,
            employer_consented: true,
            reason: "Short 3h recovered shift",
            evidence_summary: "Signed mutual waiver"
          }
        ]
      )
      expect(result.status_code).to eq(201)

      {
        break_id: TimekeepingBreak.sole.id,
        exception_id: TimekeepingShiftException.sole.id,
        recovery_id: TimekeepingRecoveryEvent.sole.id
      }
    end

    TenantScope.with_company(company_a.id) do
      expect(TimekeepingBreak.where(id: records[:break_id]).count).to eq(1)
      expect(TimekeepingShiftException.where(id: records[:exception_id]).count).to eq(1)
      expect(TimekeepingRecoveryEvent.where(id: records[:recovery_id]).count).to eq(1)
    end

    TenantScope.with_company(company_b.id) do
      expect(TimekeepingBreak.where(id: records[:break_id]).count).to eq(0)
      expect(TimekeepingShiftException.where(id: records[:exception_id]).count).to eq(0)
      expect(TimekeepingRecoveryEvent.where(id: records[:recovery_id]).count).to eq(0)
    end
  end
end
