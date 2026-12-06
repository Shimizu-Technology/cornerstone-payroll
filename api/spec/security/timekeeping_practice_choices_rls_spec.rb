# frozen_string_literal: true

require "rails_helper"

RSpec.describe "Timekeeping practice choices RLS isolation", :rls, type: :model do
  include EnforcedRlsHelpers

  let(:connection) { ActiveRecord::Base.connection }
  let!(:company_a) do
    create(:company, name: "Practice RLS Demo A", payroll_environment: "live", demo: true,
      subdomain_slug: "practice-rls-demo-a-#{SecureRandom.hex(3)}",
      test_workspace_manifest: { "version" => 1, "purpose" => "demo", "demo_fixture_key" => "practice-rls-a" })
  end
  let!(:company_b) do
    create(:company, name: "Practice RLS Demo B", payroll_environment: "live", demo: true,
      subdomain_slug: "practice-rls-demo-b-#{SecureRandom.hex(3)}",
      test_workspace_manifest: { "version" => 1, "purpose" => "demo", "demo_fixture_key" => "practice-rls-b" })
  end
  let!(:admin_a) { create(:user, role: :org_admin, organization: company_a.organization, company: company_a) }
  let!(:employee_a) { TenantScope.as_system(reason: "Fixture") { create(:employee, company: company_a) } }
  let!(:worker_a) do
    create(:user, role: :portal_employee, organization: company_a.organization, company: company_a, email: "practice-rls-a@demo-clock.example")
  end
  let!(:link_a) do
    TenantScope.with_company(company_a.id) do
      EmployeeAccountLink.create!(company: company_a, employee: employee_a, user: worker_a, status: "active")
    end
  end

  around do |example|
    saved = ENV[DemoOutbound::ENV_KEY]
    ENV[DemoOutbound::ENV_KEY] = "practice-rls-a@demo-clock.example"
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

  it "registers all three practice choice tables as direct-protected in RlsTables" do
    %w[timekeeping_practice_choices timekeeping_practice_choice_syncs timekeeping_work_attributions].each do |table|
      expect(RlsTables::RLS_PROTECTED_TABLES).to include(table)
      expect(RlsTables::RLS_PARENT_PROTECTED_TABLES).not_to have_key(table)
    end
  end

  it "isolates the mirror, the refresh ledger and the attribution evidence by company, with retention guards under RLS" do
    TenantScope.with_company(company_b.id) do
      Timekeeping::PracticeChoices::Sync.new(company: company_b, client: feed_client(work_choices_feed)).call
    end

    ids = TenantScope.with_company(company_a.id) do
      company_a.client_operating_profiles.create!(effective_on: PayrollBusinessClock.today, version: 1, offering: "payroll_service",
                                                  hours_source: "manual", employee_portal_enabled: true)
      activate_employee_app!(company_a, actor: admin_a)
      ModuleSwitch.turn_on_for_demo!(company_a, Timekeeping::PhoneClock::SWITCH_KEY, actor: admin_a, expected_id: nil)
      allow(EmployeeAppSwitch::Enforcement).to receive(:demo_request_allowed?).and_return(true)
      allow(EmployeeLinks).to receive(:demo_request_allowed?).and_return(true)
      allow(EmployeeLinks).to receive(:demo_origin_allowed?).and_return(true)

      Timekeeping::PracticeChoices::Sync.new(company: company_a, client: feed_client(work_choices_feed)).call
      client_choice = TimekeepingPracticeChoice.find_by!(company_id: company_a.id, kind: "client", source_id: 2)
      category_choice = TimekeepingPracticeChoice.find_by!(company_id: company_a.id, kind: "category", source_id: 10)
      task_choice = TimekeepingPracticeChoice.find_by!(company_id: company_a.id, kind: "task", source_id: 20)

      clock = Timekeeping::PhoneClock.new(context: link_a, actor: worker_a, link: link_a)
      result = clock.clock_in!(action_key: "practice-rls-1",
                               practice_choice: { "client_id" => client_choice.id, "category_id" => category_choice.id, "task_id" => task_choice.id })
      attribution_id = result.payload.dig("shift", "practice_choice", "id").to_i
      expect(attribution_id).to be > 0
      evidence = TimekeepingWorkAttribution.find(attribution_id)

      statements = {
        "UPDATE timekeeping_work_attributions SET client_name_snapshot = 'tampered' WHERE id = #{attribution_id}" => /append-only/,
        "DELETE FROM timekeeping_work_attributions WHERE id = #{attribution_id}" => /append-only/,
        "DELETE FROM timekeeping_practice_choices WHERE id = #{client_choice.id}" => /cannot be deleted/,
        "UPDATE timekeeping_practice_choices SET source_id = 99 WHERE id = #{client_choice.id}" => /identity is immutable/
      }
      statements.each do |sql, message|
        expect { ActiveRecord::Base.transaction(requires_new: true) { connection.execute(sql) } }
          .to raise_error(ActiveRecord::StatementInvalid, message)
      end

      { attribution_id: attribution_id, client_choice_id: client_choice.id }
    end

    TenantScope.with_company(company_a.id) do
      expect(TimekeepingWorkAttribution.where(id: ids[:attribution_id]).count).to eq(1)
      expect(TimekeepingPracticeChoice.where(id: ids[:client_choice_id]).count).to eq(1)
      expect(TimekeepingPracticeChoice.count).to eq(5)
      expect(TimekeepingPracticeChoiceSync.count).to eq(1)
    end

    TenantScope.with_company(company_b.id) do
      expect(TimekeepingWorkAttribution.where(id: ids[:attribution_id]).count).to eq(0)
      expect(TimekeepingPracticeChoice.where(id: ids[:client_choice_id]).count).to eq(0)
      expect(TimekeepingPracticeChoice.count).to eq(5)
      expect(TimekeepingPracticeChoiceSync.where(company_id: company_a.id).count).to eq(0)
      expect(TimekeepingPracticeChoice.where(company_id: company_a.id).update_all(name: "x")).to eq(0)
    end

    expect { TimekeepingPracticeChoice.limit(1).load }.to raise_error(TenantScope::MissingContextError, /timekeeping_practice_choices/)
    expect { TimekeepingPracticeChoiceSync.limit(1).load }.to raise_error(TenantScope::MissingContextError, /timekeeping_practice_choice_syncs/)
    expect { TimekeepingWorkAttribution.limit(1).load }.to raise_error(TenantScope::MissingContextError, /timekeeping_work_attributions/)
  end
end
