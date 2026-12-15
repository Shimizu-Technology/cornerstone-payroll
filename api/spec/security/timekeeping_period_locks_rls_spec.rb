# frozen_string_literal: true

require "rails_helper"

RSpec.describe "Timekeeping period lock and automatic close RLS isolation", :rls, type: :model do
  include EnforcedRlsHelpers
  include ActiveSupport::Testing::TimeHelpers

  let(:tables) { %w[timekeeping_period_locks timekeeping_shift_auto_closures] }
  let(:connection) { ActiveRecord::Base.connection }
  let!(:company_a) { demo_company_for(create(:organization), "lock-rls-a") }
  let!(:company_b) { demo_company_for(create(:organization), "lock-rls-b") }
  let!(:admin_a) { create(:user, role: :org_admin, organization: company_a.organization, company: company_a) }
  let!(:employee_a) { TenantScope.as_system(reason: "Fixture") { create(:employee, company: company_a, department: nil) } }

  around do |example|
    travel_to(Time.find_zone("Pacific/Guam").local(2026, 12, 7, 20, 0, 0))
    example.run
  ensure
    travel_back
  end

  before do
    allow(RlsContextGuard).to receive(:mode).and_return("raise")
    enforce_as_runtime_role!
  end

  it "registers both tables as direct-protected in RlsTables" do
    tables.each do |table|
      expect(RlsTables::RLS_PROTECTED_TABLES).to include(table)
      expect(RlsTables::RLS_PARENT_PROTECTED_TABLES).not_to have_key(table)
    end
  end

  it "isolates locks and close records by company and enforces their retention triggers under RLS" do
    ids = TenantScope.with_company(company_a.id) do
      ModuleSwitch.turn_on_for_demo!(company_a, Timekeeping::PhoneClock::SWITCH_KEY, actor: admin_a, expected_id: nil)
      lock = Timekeeping::PeriodLocks.new.lock!(company: company_a, actor: admin_a, starts_on: "2026-11-01", ends_on: "2026-11-15",
        reason: "Reviewed", action_key: "rls-lock").payload.fetch("lock")
      subject = TimekeepingClockSubject.create!(company: company_a, employee: employee_a, subject_kind: "employee")
      shift = TimekeepingShift.create!(
        company: company_a, clock_subject: subject, module_switch: CompanyModuleSwitch.open.find_by!(key: Timekeeping::PhoneClock::SWITCH_KEY),
        status: "working", timezone: "Pacific/Guam", clocked_in_at: 13.hours.ago.floor(6),
        clock_in_work_date: Date.new(2026, 12, 7), workweek_started_on: Date.new(2026, 12, 6)
      )
      closure = Timekeeping::StuckShifts.new.close_overdue!(company: company_a, shift_id: shift.id)

      expect do
        ActiveRecord::Base.transaction(requires_new: true) { connection.execute("DELETE FROM timekeeping_period_locks WHERE id = #{lock['id']}") }
      end.to raise_error(ActiveRecord::StatementInvalid, /cannot be deleted; unlock them instead/)
      expect do
        ActiveRecord::Base.transaction(requires_new: true) do
          connection.execute("UPDATE timekeeping_period_locks SET ends_on = ends_on + 1 WHERE id = #{lock['id']}")
        end
      end.to raise_error(ActiveRecord::StatementInvalid, /facts are immutable/)
      expect do
        ActiveRecord::Base.transaction(requires_new: true) do
          connection.execute("UPDATE timekeeping_shift_auto_closures SET reason = 'x' WHERE id = #{closure.id}")
        end
      end.to raise_error(ActiveRecord::StatementInvalid, /append-only/)
      expect do
        ActiveRecord::Base.transaction(requires_new: true) do
          TimekeepingShiftAutoClosure.create!(company: company_a, clock_subject: subject, shift: shift, prior_status: "working",
            threshold_seconds: 3600, original_clocked_in_at: shift.clocked_in_at, closed_at: shift.clocked_in_at + 1.hour,
            detected_at: Time.current, worked_seconds: 3600, reason: "Second close")
        end
      end.to raise_error(ActiveRecord::StatementInvalid, /must match the completed shift|duplicate key/)

      { lock_id: lock["id"].to_i, closure_id: closure.id }
    end

    TenantScope.with_company(company_a.id) do
      expect(TimekeepingPeriodLock.where(id: ids[:lock_id]).count).to eq(1)
      expect(TimekeepingShiftAutoClosure.where(id: ids[:closure_id]).count).to eq(1)
    end
    TenantScope.with_company(company_b.id) do
      expect(TimekeepingPeriodLock.where(id: ids[:lock_id]).count).to eq(0)
      expect(TimekeepingShiftAutoClosure.where(id: ids[:closure_id]).count).to eq(0)
      expect(Timekeeping::PeriodLocks.covering_lock(company_id: company_a.id, from: Date.new(2026, 11, 1), to: Date.new(2026, 11, 2))).to be_nil
    end

    expect { TimekeepingPeriodLock.limit(1).load }.to raise_error(TenantScope::MissingContextError, /timekeeping_period_locks/)
    expect { TimekeepingShiftAutoClosure.limit(1).load }.to raise_error(TenantScope::MissingContextError, /timekeeping_shift_auto_closures/)
  end
end
