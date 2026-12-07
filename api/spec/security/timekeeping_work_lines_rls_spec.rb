# frozen_string_literal: true

require "rails_helper"

RSpec.describe "Timekeeping work lines RLS isolation", :rls, type: :model do
  include EnforcedRlsHelpers

  let(:connection) { ActiveRecord::Base.connection }
  let!(:company_a) do
    create(:company, name: "Lines RLS Demo A", payroll_environment: "live", demo: true,
      subdomain_slug: "lines-rls-demo-a-#{SecureRandom.hex(3)}",
      test_workspace_manifest: { "version" => 1, "purpose" => "demo", "demo_fixture_key" => "lines-rls-a" })
  end
  let!(:company_b) do
    create(:company, name: "Lines RLS Demo B", payroll_environment: "live", demo: true,
      subdomain_slug: "lines-rls-demo-b-#{SecureRandom.hex(3)}",
      test_workspace_manifest: { "version" => 1, "purpose" => "demo", "demo_fixture_key" => "lines-rls-b" })
  end
  let!(:admin_a) { create(:user, role: :org_admin, organization: company_a.organization, company: company_a) }
  let!(:employee_a) { TenantScope.as_system(reason: "Fixture") { create(:employee, company: company_a) } }
  let!(:worker_a) do
    create(:user, role: :portal_employee, organization: company_a.organization, company: company_a, email: "lines-rls-a@demo-clock.example")
  end
  let!(:link_a) do
    TenantScope.with_company(company_a.id) do
      EmployeeAccountLink.create!(company: company_a, employee: employee_a, user: worker_a, status: "active")
    end
  end

  around do |example|
    saved = ENV[DemoOutbound::ENV_KEY]
    ENV[DemoOutbound::ENV_KEY] = "lines-rls-a@demo-clock.example"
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

  it "registers all four work line tables as direct-protected in RlsTables" do
    %w[timekeeping_work_detail_settings timekeeping_work_logs timekeeping_work_log_revisions timekeeping_work_lines].each do |table|
      expect(RlsTables::RLS_PROTECTED_TABLES).to include(table)
      expect(RlsTables::RLS_PARENT_PROTECTED_TABLES).not_to have_key(table)
    end
  end

  it "isolates settings, work logs, revisions and lines by company, with retention guards under RLS" do
    ids = TenantScope.with_company(company_a.id) do
      company_a.client_operating_profiles.create!(effective_on: PayrollBusinessClock.today, version: 1, offering: "payroll_service",
                                                  hours_source: "manual", employee_portal_enabled: true)
      activate_employee_app!(company_a, actor: admin_a)
      allow(EmployeeAppSwitch::Enforcement).to receive(:demo_request_allowed?).and_return(true)
      refresh_practice_choices!(company_a)
      client = TimekeepingPracticeChoice.find_by!(company_id: company_a.id, kind: "client", source_id: 2)
      setting = TimekeepingWorkDetailSetting.create!(company: company_a, required_from: nil, task_required: false, version: 1, updated_by_user: admin_a)
      assign_review_group!(company_a, employee_a, admin_a)

      result = Timekeeping::WorkLines::Worker.new(link: link_a, user: worker_a).submit_day_log!(
        action_key: "lines-rls-1", work_date: PayrollBusinessClock.today.iso8601,
        lines: [ { "minutes" => 30, "client_id" => client.id, "period_type" => "month", "period_start" => PayrollBusinessClock.today.beginning_of_month.iso8601 } ]
      )
      log_id = result.payload.dig("work_log", "id").to_i
      revision = TimekeepingWorkLogRevision.find_by!(work_log_id: log_id)
      line = TimekeepingWorkLine.find_by!(work_log_id: log_id)

      statements = {
        "UPDATE timekeeping_work_lines SET minutes = 45 WHERE id = #{line.id}" => /append-only/,
        "DELETE FROM timekeeping_work_lines WHERE id = #{line.id}" => /append-only/,
        "UPDATE timekeeping_work_log_revisions SET reason = 'x' WHERE id = #{revision.id}" => /append-only/,
        "DELETE FROM timekeeping_work_logs WHERE id = #{log_id}" => /cannot be deleted/,
        "UPDATE timekeeping_work_logs SET work_date = work_date - 1, version = version + 1 WHERE id = #{log_id}" => /identity is immutable/,
        "UPDATE timekeeping_work_logs SET total_minutes = 40 WHERE id = #{log_id}" => /version must advance/,
        "DELETE FROM timekeeping_work_detail_settings WHERE id = #{setting.id}" => /cannot be deleted/,
        "UPDATE timekeeping_work_detail_settings SET task_required = true WHERE id = #{setting.id}" => /version must advance/
      }
      statements.each do |sql, message|
        expect { ActiveRecord::Base.transaction(requires_new: true) { connection.execute(sql) } }
          .to raise_error(ActiveRecord::StatementInvalid, message)
      end

      { log_id: log_id, setting_id: setting.id }
    end

    TenantScope.with_company(company_a.id) do
      expect(TimekeepingWorkLog.where(id: ids[:log_id]).count).to eq(1)
      expect(TimekeepingWorkLogRevision.count).to eq(1)
      expect(TimekeepingWorkLine.count).to eq(1)
      expect(TimekeepingWorkDetailSetting.count).to eq(1)
    end

    TenantScope.with_company(company_b.id) do
      expect(TimekeepingWorkLog.where(id: ids[:log_id]).count).to eq(0)
      expect(TimekeepingWorkLogRevision.count).to eq(0)
      expect(TimekeepingWorkLine.count).to eq(0)
      expect(TimekeepingWorkDetailSetting.where(id: ids[:setting_id]).count).to eq(0)
      expect(TimekeepingWorkDetailSetting.where(company_id: company_a.id).update_all(task_required: true)).to eq(0)
    end

    expect { TimekeepingWorkLog.limit(1).load }.to raise_error(TenantScope::MissingContextError, /timekeeping_work_logs/)
    expect { TimekeepingWorkLogRevision.limit(1).load }.to raise_error(TenantScope::MissingContextError, /timekeeping_work_log_revisions/)
    expect { TimekeepingWorkLine.limit(1).load }.to raise_error(TenantScope::MissingContextError, /timekeeping_work_lines/)
    expect { TimekeepingWorkDetailSetting.limit(1).load }.to raise_error(TenantScope::MissingContextError, /timekeeping_work_detail_settings/)
  end
end
