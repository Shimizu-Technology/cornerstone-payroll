# frozen_string_literal: true

require "rails_helper"

RSpec.describe "Timekeeping shift change request RLS isolation (AP-6)", :rls, type: :model do
  include EnforcedRlsHelpers
  include ActiveSupport::Testing::TimeHelpers

  let(:connection) { ActiveRecord::Base.connection }
  let(:guam) { Time.find_zone("Pacific/Guam") }
  let!(:company_a) do
    create(:company,
      name: "Change RLS Demo A",
      payroll_environment: "live",
      demo: true,
      subdomain_slug: "change-rls-demo-a-#{SecureRandom.hex(3)}",
      test_workspace_manifest: { "version" => 1, "purpose" => "demo", "demo_fixture_key" => "change-rls-a" })
  end
  let!(:company_b) do
    create(:company,
      name: "Change RLS Demo B",
      payroll_environment: "live",
      demo: true,
      subdomain_slug: "change-rls-demo-b-#{SecureRandom.hex(3)}",
      test_workspace_manifest: { "version" => 1, "purpose" => "demo", "demo_fixture_key" => "change-rls-b" })
  end
  let!(:admin_a) { create(:user, role: :org_admin, organization: company_a.organization, company: company_a) }
  let!(:worker_a) do
    create(:user, role: :portal_employee, organization: company_a.organization, company: company_a, email: "rls-change-a@demo-clock.example")
  end
  let!(:employee_a) { TenantScope.as_system(reason: "Fixture") { create(:employee, company: company_a) } }
  let!(:link_a) do
    TenantScope.with_company(company_a.id) do
      EmployeeAccountLink.create!(company: company_a, employee: employee_a, user: worker_a, status: "active")
    end
  end

  around do |example|
    saved = ENV[DemoOutbound::ENV_KEY]
    ENV[DemoOutbound::ENV_KEY] = "rls-change-a@demo-clock.example"
    travel_to(guam.local(2026, 12, 8, 14)) { example.run }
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

  def savepoint(&block)
    ActiveRecord::Base.transaction(requires_new: true, &block)
  end

  it "registers the change request table as direct-protected in RlsTables" do
    expect(RlsTables::RLS_PROTECTED_TABLES).to include("timekeeping_shift_change_requests")
    expect(RlsTables::RLS_PARENT_PROTECTED_TABLES).not_to have_key("timekeeping_shift_change_requests")
  end

  it "isolates change requests by company and keeps them append-only under RLS" do
    request_id = TenantScope.with_company(company_a.id) do
      switch = ModuleSwitch.turn_on_for_demo!(company_a, Timekeeping::PhoneClock::SWITCH_KEY, actor: admin_a, expected_id: nil)
      subject = TimekeepingClockSubject.create!(company: company_a, employee: employee_a, subject_kind: "employee")
      shift = TimekeepingShift.create!(company: company_a, clock_subject: subject, module_switch: switch, status: "completed",
        entry_source: "manual_recovery", timezone: "Pacific/Guam", clocked_in_at: guam.local(2026, 12, 7, 8).utc,
        clocked_out_at: guam.local(2026, 12, 7, 12).utc, clock_in_work_date: Date.new(2026, 12, 7),
        clock_out_work_date: Date.new(2026, 12, 7), workweek_started_on: Date.new(2026, 12, 6), worked_seconds: 14_400)
      request = TimekeepingShiftChangeRequest.create!(company: company_a, clock_subject: subject, employee: employee_a, shift: shift,
        module_switch: switch, requested_by_user: worker_a, employee_account_link: link_a, kind: "change", status: "pending",
        reason: "I left at noon", original_snapshot: { "clocked_in_at" => shift.clocked_in_at.iso8601 },
        requested_clocked_in_at: shift.clocked_in_at, requested_clocked_out_at: guam.local(2026, 12, 7, 11, 30).utc,
        requested_unpaid_break_seconds: 0, action_key: "rls-change-1", request_fingerprint: "b" * 64, requested_at: Time.current)

      expect { savepoint { connection.execute("DELETE FROM timekeeping_shift_change_requests WHERE id = #{request.id}") } }
        .to raise_error(ActiveRecord::StatementInvalid, /cannot be deleted/)
      expect { savepoint { connection.execute("UPDATE timekeeping_shift_change_requests SET reason = 'rewritten' WHERE id = #{request.id}") } }
        .to raise_error(ActiveRecord::StatementInvalid, /can only be/)
      # A second open request on the same shift is refused by the partial unique index.
      expect do
        savepoint do
          request.dup.tap { |copy| copy.assign_attributes(action_key: "rls-change-2") }.save!
        end
      end.to raise_error(ActiveRecord::RecordNotUnique)
      # A withdrawal row needs the shift to be withdrawn first.
      expect do
        savepoint do
          TimekeepingShiftChangeRequest.create!(request.attributes.except("id", "created_at", "updated_at")
            .merge("kind" => "withdrawal", "status" => "withdrawn", "action_key" => "rls-withdraw-1",
              "requested_clocked_in_at" => nil, "requested_clocked_out_at" => nil, "requested_unpaid_break_seconds" => nil))
        end
      end.to raise_error(ActiveRecord::StatementInvalid)

      request.id
    end

    TenantScope.with_company(company_a.id) do
      expect(TimekeepingShiftChangeRequest.where(id: request_id).count).to eq(1)
    end
    TenantScope.with_company(company_b.id) do
      expect(TimekeepingShiftChangeRequest.where(id: request_id).count).to eq(0)
    end
    expect { TimekeepingShiftChangeRequest.limit(1).load }
      .to raise_error(TenantScope::MissingContextError, /timekeeping_shift_change_requests/)
  end
end
