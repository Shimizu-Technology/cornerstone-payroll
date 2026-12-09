# frozen_string_literal: true

require "rails_helper"
require Rails.root.join("db/migrate/20261209171000_create_timekeeping_period_locks_and_auto_closures")

RSpec.describe CreateTimekeepingPeriodLocksAndAutoClosures do
  include ActiveSupport::Testing::TimeHelpers

  let(:company) { create(:company, name: "Period Lock Rollback Client") }
  let(:admin) { create(:user, role: :org_admin, organization: company.organization, company: company) }
  let(:migration) { described_class.new }

  def intact?(connection)
    described_class::TABLES.all? { |table| connection.table_exists?(table) } &&
      connection.select_value("SELECT count(*) FROM pg_proc WHERE proname = 'protect_timekeeping_period_lock_lifecycle'").to_i == 1 &&
      connection.select_value("SELECT count(*) FROM pg_trigger WHERE tgname = 'timekeeping_shift_auto_closures_insert_guard'").to_i == 1
  end

  it "rolls back on an empty database and comes back up with its guards and RLS policies" do
    ApplicationRecord.with_connection do |connection|
      ApplicationRecord.transaction(requires_new: true) do
        migration.suppress_messages { migration.down }
        described_class::TABLES.each { |table| expect(connection.table_exists?(table)).to be(false) }
        expect(connection.select_value("SELECT count(*) FROM pg_proc WHERE proname = 'guard_timekeeping_shift_auto_closure_insert'").to_i).to eq(0)

        migration.suppress_messages { migration.up }
        expect(intact?(connection)).to be(true)
        rls_enforced = connection.select_value("SELECT relrowsecurity FROM pg_class WHERE oid = 'non_employee_checks'::regclass")
        forced = connection.select_rows(<<~SQL).to_h
          SELECT relname, relforcerowsecurity FROM pg_class
          WHERE relname IN (#{described_class::TABLES.map { |table| connection.quote(table) }.join(', ')})
            AND relnamespace = current_schema()::regnamespace
        SQL
        expect(forced.values.uniq).to eq([ rls_enforced ])
        described_class::TABLES.each do |table|
          expect(connection.select_value("SELECT count(*) FROM pg_policies WHERE tablename = #{connection.quote(table)}").to_i).to be >= 1
        end
        raise ActiveRecord::Rollback
      end
      expect(intact?(connection)).to be(true)
      expect(DatabaseIntegrity.verify!(connection)).to be(true)
    end
  end

  it "refuses to roll back while a period lock is retained" do
    TenantScope.with_company(company.id) do
      TimekeepingPeriodLock.create!(company: company, starts_on: Date.new(2026, 12, 1), ends_on: Date.new(2026, 12, 5), status: "locked",
        lock_reason: "Reviewed", locked_by_user: admin, locked_at: Time.current, action_key: "lock-1", request_fingerprint: "b" * 64)
    end

    ApplicationRecord.with_connection do |connection|
      expect do
        ApplicationRecord.transaction(requires_new: true) { migration.suppress_messages { migration.down } }
      end.to raise_error(ActiveRecord::IrreversibleMigration, /must be retained/)
      expect(intact?(connection)).to be(true)
    end
  end

  it "refuses to roll back while only an automatic close record is retained" do
    demo = demo_company_for(company.organization, "rollback-demo")
    demo_admin = create(:user, role: :org_admin, organization: demo.organization, company: demo)
    guam = Time.find_zone("Pacific/Guam")
    travel_to(guam.local(2026, 12, 7, 20, 0, 0)) do
      TenantScope.with_company(demo.id) do
        ModuleSwitch.turn_on_for_demo!(demo, Timekeeping::PhoneClock::SWITCH_KEY, actor: demo_admin, expected_id: nil)
        subject = TimekeepingClockSubject.create!(company: demo, employee: create(:employee, company: demo, department: nil), subject_kind: "employee")
        shift = TimekeepingShift.create!(
          company: demo, clock_subject: subject, module_switch: CompanyModuleSwitch.open.find_by!(company_id: demo.id, key: Timekeeping::PhoneClock::SWITCH_KEY),
          status: "working", timezone: "Pacific/Guam", clocked_in_at: guam.local(2026, 12, 7, 6, 0, 0), clock_in_work_date: Date.new(2026, 12, 7),
          workweek_started_on: Date.new(2026, 12, 6)
        )
        expect(Timekeeping::StuckShifts.new.close_overdue!(company: demo, shift_id: shift.id)).to be_present
        expect(TimekeepingShiftAutoClosure.count).to eq(1)
        expect(TimekeepingPeriodLock.count).to eq(0)
      end
    end

    ApplicationRecord.with_connection do |connection|
      expect do
        ApplicationRecord.transaction(requires_new: true) { migration.suppress_messages { migration.down } }
      end.to raise_error(ActiveRecord::IrreversibleMigration, /must be retained/)
      expect(intact?(connection)).to be(true)
    end
  end
end
