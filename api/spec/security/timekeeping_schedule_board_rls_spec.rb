# frozen_string_literal: true

require "rails_helper"

RSpec.describe "Timekeeping schedule board RLS isolation", :rls, type: :model do
  include EnforcedRlsHelpers
  include ActiveSupport::Testing::TimeHelpers

  let(:tables) { %w[timekeeping_schedule_presets timekeeping_scheduled_shifts timekeeping_shift_attendances] }
  let(:connection) { ActiveRecord::Base.connection }
  let!(:company_a) do
    create(:company,
      name: "Board RLS Demo A",
      payroll_environment: "live",
      demo: true,
      subdomain_slug: "board-rls-demo-a-#{SecureRandom.hex(3)}",
      test_workspace_manifest: { "version" => 1, "purpose" => "demo", "demo_fixture_key" => "board-rls-a" })
  end
  let!(:company_b) do
    create(:company,
      name: "Board RLS Demo B",
      payroll_environment: "live",
      demo: true,
      subdomain_slug: "board-rls-demo-b-#{SecureRandom.hex(3)}",
      test_workspace_manifest: { "version" => 1, "purpose" => "demo", "demo_fixture_key" => "board-rls-b" })
  end
  let!(:admin_a) { create(:user, role: :org_admin, organization: company_a.organization, company: company_a) }
  let!(:employee_a) { TenantScope.as_system(reason: "Fixture") { create(:employee, company: company_a) } }

  around do |example|
    travel_to(Time.find_zone("Pacific/Guam").local(2026, 12, 7, 8, 0, 0))
    example.run
  ensure
    travel_back
  end

  before do
    allow(RlsContextGuard).to receive(:mode).and_return("raise")
    enforce_as_runtime_role!
  end

  it "registers the board tables as direct-protected in RlsTables" do
    tables.each do |table|
      expect(RlsTables::RLS_PROTECTED_TABLES).to include(table)
      expect(RlsTables::RLS_PARENT_PROTECTED_TABLES).not_to have_key(table)
    end
  end

  it "isolates presets, scheduled shifts and attendance by company and enforces retention triggers under RLS" do
    board = Timekeeping::ScheduleBoard.new
    authorize = ->(_company) { admin_a }

    ids = TenantScope.with_company(company_a.id) do
      ModuleSwitch.turn_on_for_demo!(company_a, Timekeeping::PhoneClock::SWITCH_KEY, actor: admin_a, expected_id: nil)
      preset = board.create_preset!(company: company_a, params: { name: "Day", start_time_minutes: 540, end_time_minutes: 1020 }, authorize: authorize)
      shifts = board.create_shifts!(company: company_a, params: { preset_id: preset[:id], employee_ids: [ employee_a.id ], work_dates: %w[2026-12-07] },
        authorize: authorize)[:scheduled_shifts]
      scheduled = TimekeepingScheduledShift.find(shifts.first[:id])
      shift = TimekeepingShift.create!(
        company: company_a, clock_subject: scheduled.clock_subject, module_switch: CompanyModuleSwitch.open.find_by!(key: Timekeeping::PhoneClock::SWITCH_KEY),
        status: "working", timezone: "Pacific/Guam", clocked_in_at: Time.current.floor(6),
        clock_in_work_date: Date.new(2026, 12, 7), workweek_started_on: Date.new(2026, 12, 6)
      )
      evaluation = Timekeeping::Attendance.evaluate_clock_in(company: company_a, clock_subject: scheduled.clock_subject, at: Time.current + 56.minutes)
      attendance = Timekeeping::Attendance.record!(company: company_a, clock_subject: scheduled.clock_subject, shift: shift, evaluation: evaluation, capture_channel: "phone")

      expect do
        ActiveRecord::Base.transaction(requires_new: true) { connection.execute("DELETE FROM timekeeping_scheduled_shifts WHERE id = #{scheduled.id}") }
      end.to raise_error(ActiveRecord::StatementInvalid, /cannot be deleted; clear them instead/)
      expect do
        ActiveRecord::Base.transaction(requires_new: true) { connection.execute("UPDATE timekeeping_scheduled_shifts SET starts_at = starts_at + interval '1 hour' WHERE id = #{scheduled.id}") }
      end.to raise_error(ActiveRecord::StatementInvalid, /facts are immutable/)
      expect do
        ActiveRecord::Base.transaction(requires_new: true) { connection.execute("DELETE FROM timekeeping_schedule_presets WHERE id = #{preset[:id]}") }
      end.to raise_error(ActiveRecord::StatementInvalid, /archive instead/)
      expect do
        ActiveRecord::Base.transaction(requires_new: true) { connection.execute("DELETE FROM timekeeping_shift_attendances WHERE id = #{attendance.id}") }
      end.to raise_error(ActiveRecord::StatementInvalid, /append-only/)

      { preset_id: preset[:id], scheduled_id: scheduled.id, attendance_id: attendance.id }
    end

    TenantScope.with_company(company_a.id) do
      expect(TimekeepingSchedulePreset.where(id: ids[:preset_id]).count).to eq(1)
      expect(TimekeepingScheduledShift.where(id: ids[:scheduled_id]).count).to eq(1)
      expect(TimekeepingShiftAttendance.where(id: ids[:attendance_id]).count).to eq(1)
    end

    TenantScope.with_company(company_b.id) do
      expect(TimekeepingSchedulePreset.where(id: ids[:preset_id]).count).to eq(0)
      expect(TimekeepingScheduledShift.where(id: ids[:scheduled_id]).count).to eq(0)
      expect(TimekeepingShiftAttendance.where(id: ids[:attendance_id]).count).to eq(0)
    end

    expect { TimekeepingSchedulePreset.limit(1).load }.to raise_error(TenantScope::MissingContextError, /timekeeping_schedule_presets/)
    expect { TimekeepingScheduledShift.limit(1).load }.to raise_error(TenantScope::MissingContextError, /timekeeping_scheduled_shifts/)
    expect { TimekeepingShiftAttendance.limit(1).load }.to raise_error(TenantScope::MissingContextError, /timekeeping_shift_attendances/)
  end
end
