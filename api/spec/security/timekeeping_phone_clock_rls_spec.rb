# frozen_string_literal: true

require "rails_helper"

RSpec.describe "Timekeeping phone clock RLS isolation", :rls, type: :model do
  include EnforcedRlsHelpers

  let(:connection) { ActiveRecord::Base.connection }
  let!(:company_a) { create(:company) }
  let!(:company_b) { create(:company) }
  let!(:admin_a) { create(:user, role: :org_admin, organization: company_a.organization, company: company_a) }
  let!(:employee_a) do
    TenantScope.as_system(reason: "Fixture") { create(:employee, company: company_a) }
  end
  let!(:worker_a) do
    create(:user, role: :portal_employee, organization: company_a.organization, company: company_a)
  end
  let!(:link_a) do
    TenantScope.with_company(company_a.id) do
      EmployeeAccountLink.create!(company: company_a, employee: employee_a, user: worker_a, status: "active")
    end
  end

  before do
    allow(RlsContextGuard).to receive(:mode).and_return("raise")
    enforce_as_runtime_role!
  end

  it "registers all four phone clock tables as direct-protected in RlsTables" do
    %w[
      timekeeping_clock_subjects
      timekeeping_shifts
      timekeeping_punches
      timekeeping_clock_actions
    ].each do |table|
      expect(RlsTables::RLS_PROTECTED_TABLES).to include(table)
      expect(RlsTables::RLS_PARENT_PROTECTED_TABLES).not_to have_key(table)
    end
  end

  it "isolates clock subjects, shifts, punches, and actions by company_id under enforced RLS" do
    records = TenantScope.with_company(company_a.id) do
      company_a.client_operating_profiles.create!(
        effective_on: PayrollBusinessClock.today,
        version: 1,
        offering: "payroll_service",
        hours_source: "manual",
        employee_portal_enabled: true
      )
      activate_employee_app!(company_a, actor: admin_a)
      ModuleSwitch.turn_on!(
        company_a,
        Timekeeping::PhoneClock::SWITCH_KEY,
        actor: admin_a,
        expected_id: nil
      )
      Timekeeping::PhoneClock.new(context: link_a, actor: worker_a, link: link_a)
        .clock_in!(action_key: "ck-rls-a")

      {
        subject_id: TimekeepingClockSubject.sole.id,
        shift_id: TimekeepingShift.sole.id,
        punch_id: TimekeepingPunch.sole.id,
        action_id: TimekeepingClockAction.sole.id
      }
    end

    TenantScope.with_company(company_a.id) do
      expect(TimekeepingClockSubject.where(id: records[:subject_id]).count).to eq(1)
      expect(TimekeepingShift.where(id: records[:shift_id]).count).to eq(1)
      expect(TimekeepingPunch.where(id: records[:punch_id]).count).to eq(1)
      expect(TimekeepingClockAction.where(id: records[:action_id]).count).to eq(1)
    end

    TenantScope.with_company(company_b.id) do
      expect(TimekeepingClockSubject.where(id: records[:subject_id]).count).to eq(0)
      expect(TimekeepingShift.where(id: records[:shift_id]).count).to eq(0)
      expect(TimekeepingPunch.where(id: records[:punch_id]).count).to eq(0)
      expect(TimekeepingClockAction.where(id: records[:action_id]).count).to eq(0)
    end

    expect { TimekeepingShift.limit(1).load }.to raise_error(TenantScope::MissingContextError, /timekeeping_shifts/)
    expect { TimekeepingPunch.limit(1).load }.to raise_error(TenantScope::MissingContextError, /timekeeping_punches/)
    expect { TimekeepingClockAction.limit(1).load }.to raise_error(TenantScope::MissingContextError, /timekeeping_clock_actions/)
    expect { TimekeepingClockSubject.limit(1).load }.to raise_error(TenantScope::MissingContextError, /timekeeping_clock_subjects/)
  end
end
