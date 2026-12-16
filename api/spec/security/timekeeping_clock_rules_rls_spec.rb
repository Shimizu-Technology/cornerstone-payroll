# frozen_string_literal: true

require "rails_helper"

RSpec.describe "Timekeeping clock rules and category switch RLS isolation", :rls, type: :model do
  include EnforcedRlsHelpers
  include ActiveSupport::Testing::TimeHelpers

  let(:tables) { %w[timekeeping_clock_rules timekeeping_work_category_switches] }
  let(:connection) { ActiveRecord::Base.connection }
  let!(:company_a) { demo_company_for(create(:organization), "clock-rules-rls-a") }
  let!(:company_b) { demo_company_for(create(:organization), "clock-rules-rls-b") }
  let!(:admin_a) { create(:user, role: :org_admin, organization: company_a.organization, company: company_a) }
  let!(:employee_a) { TenantScope.as_system(reason: "Fixture") { create(:employee, company: company_a, department: nil) } }

  around do |example|
    travel_to(Time.find_zone("Pacific/Guam").local(2026, 12, 7, 10, 0, 0))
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

  it "isolates rules and switches by company and keeps switches append-only under RLS" do
    ids = TenantScope.with_company(company_a.id) do
      ModuleSwitch.turn_on_for_demo!(company_a, Timekeeping::PhoneClock::SWITCH_KEY, actor: admin_a, expected_id: nil)
      Timekeeping::ClockRules.update!(company: company_a, actor: admin_a, params: {
        "early_clock_in_minutes" => 10, "schedule_required" => true, "daily_alert_minutes" => 480, "weekly_alert_minutes" => 2400,
        "expected_lock_version" => 0
      })
      subject = TimekeepingClockSubject.create!(company: company_a, employee: employee_a, subject_kind: "employee")
      shift = TimekeepingShift.create!(
        company: company_a, clock_subject: subject, module_switch: CompanyModuleSwitch.open.find_by!(key: Timekeeping::PhoneClock::SWITCH_KEY),
        status: "working", timezone: "Pacific/Guam", clocked_in_at: 2.hours.ago.floor(6),
        clock_in_work_date: Date.new(2026, 12, 7), workweek_started_on: Date.new(2026, 12, 6)
      )
      category = TimekeepingWorkCategory.create!(company: company_a, name: "Prep", status: "active", created_by_user: admin_a)
      switch = TimekeepingWorkCategorySwitch.create!(
        company: company_a, clock_subject: subject, shift: shift, employee: employee_a, sequence_number: 1, to_work_category: category,
        to_work_category_name: "Prep", switched_at: 1.hour.ago.floor(6), work_date: Date.new(2026, 12, 7), timezone: "Pacific/Guam",
        capture_channel: "manual_recovery", actor_user: admin_a, client_action_key: "rls-switch", request_fingerprint: "a" * 64,
        reason: "Moved to prep", created_at: Time.current
      )

      expect do
        ActiveRecord::Base.transaction(requires_new: true) do
          connection.execute("UPDATE timekeeping_work_category_switches SET reason = 'x' WHERE id = #{switch.id}")
        end
      end.to raise_error(ActiveRecord::StatementInvalid, /append-only/)
      expect do
        ActiveRecord::Base.transaction(requires_new: true) { connection.execute("DELETE FROM timekeeping_clock_rules WHERE company_id = #{company_a.id}") }
      end.to raise_error(ActiveRecord::StatementInvalid, /retained/)
      # Out of order: a switch must come after the shift's previous one.
      kitchen = TimekeepingWorkCategory.create!(company: company_a, name: "Kitchen", status: "active", created_by_user: admin_a)
      expect do
        ActiveRecord::Base.transaction(requires_new: true) do
          TimekeepingWorkCategorySwitch.create!(
            company: company_a, clock_subject: subject, shift: shift, employee: employee_a, sequence_number: 2, from_work_category: category,
            to_work_category: kitchen, to_work_category_name: "Kitchen", switched_at: 90.minutes.ago.floor(6), work_date: Date.new(2026, 12, 7),
            timezone: "Pacific/Guam", capture_channel: "manual_recovery", actor_user: admin_a, client_action_key: "rls-out-of-order",
            request_fingerprint: "b" * 64, reason: "Back to the kitchen", created_at: Time.current
          )
        end
      end.to raise_error(ActiveRecord::StatementInvalid, /after the shift's previous switch/)

      { switch_id: switch.id }
    end

    TenantScope.with_company(company_a.id) do
      expect(TimekeepingWorkCategorySwitch.where(id: ids[:switch_id]).count).to eq(1)
      expect(Timekeeping::ClockRules.for(company_a)).to have_attributes(schedule_required: true, early_clock_in_minutes: 10, persisted: true)
    end
    TenantScope.with_company(company_b.id) do
      expect(TimekeepingWorkCategorySwitch.where(id: ids[:switch_id]).count).to eq(0)
      expect(TimekeepingClockRule.where(company_id: company_a.id).count).to eq(0)
      expect(Timekeeping::ClockRules.for(company_a)).to have_attributes(schedule_required: false, persisted: false)
    end
  end
end
