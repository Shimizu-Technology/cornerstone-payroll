# frozen_string_literal: true

require "rails_helper"
require Rails.root.join("db/migrate/20261209161000_create_timekeeping_practice_choices")
require Rails.root.join("db/migrate/20261209162000_create_timekeeping_work_lines")

RSpec.describe CreateTimekeepingPracticeChoices do
  let(:migration) { described_class.new }
  let(:tables) { described_class::TABLES }
  let(:organization) { create(:organization) }
  let(:company) do
    create(:company, organization: organization, payroll_environment: "live", demo: true,
      subdomain_slug: "pc-migration-#{SecureRandom.hex(3)}",
      test_workspace_manifest: { "version" => 1, "purpose" => "demo", "demo_fixture_key" => "pc-migration" })
  end
  let(:admin) { create(:user, role: :org_admin, organization: organization, company: company) }

  around do |example|
    saved = ENV[DemoOutbound::ENV_KEY]
    ENV[DemoOutbound::ENV_KEY] = "pc-migration@demo-clock.example"
    example.run
  ensure
    ENV[DemoOutbound::ENV_KEY] = saved
  end

  def schema_intact?(connection)
    tables.all? { |table| connection.table_exists?(table) }
  end

  it "rolls back cleanly while no attribution has been recorded, and can be reapplied" do
    refresh_practice_choices!(company)

    ApplicationRecord.with_connection do |connection|
      ApplicationRecord.transaction(requires_new: true) do
        # Work lines (p2.03) reference the choices, so they roll back first.
        work_lines = CreateTimekeepingWorkLines.new
        work_lines.suppress_messages { work_lines.down }
        migration.suppress_messages { migration.down }
        expect(tables.none? { |table| connection.table_exists?(table) }).to be(true)
        migration.suppress_messages { migration.up }
        work_lines.suppress_messages { work_lines.up }
        expect(schema_intact?(connection)).to be(true)
        raise ActiveRecord::Rollback
      end
      expect(schema_intact?(connection)).to be(true)
    end
  end

  it "refuses to roll back once work has been attributed, keeping every table" do
    worker = create(:user, role: :portal_employee, organization: organization, company: company, email: "pc-migration@demo-clock.example")
    employee = TenantScope.as_system(reason: "Fixture") { create(:employee, company: company) }
    link = TenantScope.with_company(company.id) { EmployeeAccountLink.create!(company: company, employee: employee, user: worker, status: "active") }
    refresh_practice_choices!(company)
    begin
      allow(EmployeeAppSwitch::Enforcement).to receive(:database_state)
        .and_return({ phase: "enforced", enforced: true, kill_switch_bypass: false, enforced_tables: 1, protected_tables: 1 })
      EmployeeAppSwitch::Enforcement.reset_cache!
      allow(EmployeeAppSwitch::Enforcement).to receive(:demo_request_allowed?).and_return(true)
      TenantScope.with_company(company.id) do
        company.client_operating_profiles.create!(effective_on: PayrollBusinessClock.today, version: 1, offering: "payroll_service",
                                                  hours_source: "manual", employee_portal_enabled: true)
        activate_employee_app!(company, actor: admin)
        client = TimekeepingPracticeChoice.find_by!(company_id: company.id, kind: "client", source_id: 2)
        Timekeeping::PhoneClock.new(context: link, actor: worker, link: link)
          .clock_in!(action_key: "migration-1", practice_choice: { "client_id" => client.id })
      end
    end

    ApplicationRecord.with_connection do |connection|
      expect do
        ApplicationRecord.transaction(requires_new: true) { migration.suppress_messages { migration.down } }
      end.to raise_error(ActiveRecord::IrreversibleMigration, /attribution history must be retained/)
      expect(schema_intact?(connection)).to be(true)
    end
  end
end
