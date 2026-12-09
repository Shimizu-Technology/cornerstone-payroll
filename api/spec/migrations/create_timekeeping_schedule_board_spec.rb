# frozen_string_literal: true

require "rails_helper"
require Rails.root.join("db/migrate/20261209170000_create_timekeeping_schedule_board")

RSpec.describe CreateTimekeepingScheduleBoard do
  let(:organization) { create(:organization) }
  let(:company) do
    create(:company,
      organization: organization,
      name: "Board Rollback Demo",
      payroll_environment: "live",
      demo: true,
      subdomain_slug: "board-rollback-#{SecureRandom.hex(3)}",
      test_workspace_manifest: { "version" => 1, "purpose" => "demo", "demo_fixture_key" => "board-rollback" })
  end
  let(:admin) { create(:user, role: :super_admin, organization: organization, company: company) }
  let(:employee) { create(:employee, company: company, department: nil) }

  def board_schema_intact?(connection)
    connection.table_exists?(:timekeeping_scheduled_shifts) &&
      connection.table_exists?(:timekeeping_shift_attendances) &&
      connection.column_exists?(:timekeeping_worker_assignments, :flexible_hours) &&
      connection.select_value("SELECT count(*) FROM pg_proc WHERE proname = 'protect_timekeeping_scheduled_shift_lifecycle'").to_i == 1
  end

  it "rolls back cleanly on an empty database and restores on re-apply" do
    ApplicationRecord.with_connection do |connection|
      ApplicationRecord.transaction(requires_new: true) do
        migration = described_class.new
        migration.suppress_messages { migration.down }
        expect(connection.table_exists?(:timekeeping_scheduled_shifts)).to be(false)
        expect(connection.table_exists?(:timekeeping_schedule_presets)).to be(false)
        expect(connection.column_exists?(:timekeeping_worker_assignments, :flexible_hours)).to be(false)
        expect(connection.select_value("SELECT count(*) FROM pg_trigger WHERE tgname = 'timekeeping_worker_assignments_flexible_hours'").to_i).to eq(0)

        migration.suppress_messages { migration.up }
        expect(board_schema_intact?(connection)).to be(true)
        raise ActiveRecord::Rollback
      end
      expect(board_schema_intact?(connection)).to be(true)
    end
  end

  it "refuses to roll back while schedule history is retained" do
    TenantScope.with_company(company.id) do
      ModuleSwitch.turn_on_for_demo!(company, Timekeeping::PhoneClock::SWITCH_KEY, actor: admin, expected_id: nil)
      Timekeeping::ScheduleBoard.new.create_preset!(
        company: company, params: { name: "Day", start_time_minutes: 540, end_time_minutes: 1020 }, authorize: ->(_locked) { admin }
      )
    end

    ApplicationRecord.with_connection do |connection|
      expect do
        ApplicationRecord.transaction(requires_new: true) do
          migration = described_class.new
          migration.suppress_messages { migration.down }
        end
      end.to raise_error(ActiveRecord::IrreversibleMigration, /must be retained/)
      expect(board_schema_intact?(connection)).to be(true)
    end
  end
end
