# frozen_string_literal: true

require "rails_helper"

RSpec.describe "Timekeeping assignments RLS isolation", :rls, type: :model do
  include EnforcedRlsHelpers

  let(:connection) { ActiveRecord::Base.connection }
  let!(:company_a) do
    create(:company,
      name: "Assignments RLS Demo A",
      payroll_environment: "live",
      demo: true,
      subdomain_slug: "assign-rls-demo-a-#{SecureRandom.hex(3)}",
      test_workspace_manifest: { "version" => 1, "purpose" => "demo", "demo_fixture_key" => "assign-rls-a" })
  end
  let!(:company_b) do
    create(:company,
      name: "Assignments RLS Demo B",
      payroll_environment: "live",
      demo: true,
      subdomain_slug: "assign-rls-demo-b-#{SecureRandom.hex(3)}",
      test_workspace_manifest: { "version" => 1, "purpose" => "demo", "demo_fixture_key" => "assign-rls-b" })
  end
  let!(:admin_a) { create(:user, role: :org_admin, organization: company_a.organization, company: company_a) }
  let!(:employee_a) do
    TenantScope.as_system(reason: "Fixture") { create(:employee, company: company_a) }
  end
  let!(:worker_a) do
    create(:user, role: :portal_employee, organization: company_a.organization, company: company_a, email: "assign-rls-a@demo-clock.example")
  end
  let!(:link_a) do
    TenantScope.with_company(company_a.id) do
      EmployeeAccountLink.create!(company: company_a, employee: employee_a, user: worker_a, status: "active")
    end
  end

  around do |example|
    saved = ENV[DemoOutbound::ENV_KEY]
    ENV[DemoOutbound::ENV_KEY] = "assign-rls-a@demo-clock.example"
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

  it "registers all eight timekeeping assignment tables as direct-protected in RlsTables" do
    %w[
      timekeeping_sites
      timekeeping_review_groups
      timekeeping_work_categories
      timekeeping_schedules
      timekeeping_worker_assignments
      timekeeping_worker_assignment_sites
      timekeeping_worker_assignment_categories
      timekeeping_work_choice_records
    ].each do |table|
      expect(RlsTables::RLS_PROTECTED_TABLES).to include(table)
      expect(RlsTables::RLS_PARENT_PROTECTED_TABLES).not_to have_key(table)
    end
  end

  it "isolates all eight tables by company_id and enforces append-only and retention DB triggers under RLS" do
    service = Timekeeping::Assignments.new
    authorize = ->(_company) { admin_a }

    ids = TenantScope.with_company(company_a.id) do
      company_a.client_operating_profiles.create!(
        effective_on: PayrollBusinessClock.today,
        version: 1,
        offering: "payroll_service",
        hours_source: "manual",
        employee_portal_enabled: true
      )
      activate_employee_app!(company_a, actor: admin_a)
      ModuleSwitch.turn_on_for_demo!(company_a, Timekeeping::Assignments::SWITCH_KEY, actor: admin_a, expected_id: nil)

      site = service.create_site!(company: company_a, params: { name: "Main Yard", code: "MY1" }, authorize: authorize)
      site2 = service.create_site!(company: company_a, params: { name: "South Depot", code: "SD2" }, authorize: authorize)
      group = service.create_review_group!(company: company_a, params: { name: "Field Ops" }, authorize: authorize)
      category = service.create_work_category!(company: company_a, params: { name: "Maintenance" }, authorize: authorize)
      schedule = service.create_schedule!(
        company: company_a,
        params: { name: "Weekday Day", workdays: [ 1, 2, 3, 4, 5 ], start_time_minutes: 480, end_time_minutes: 1020 },
        authorize: authorize
      )

      assignment = service.assign_worker!(
        company: company_a,
        employee_id: employee_a.id,
        params: {
          schedule_id: schedule[:id],
          review_group_id: group[:id],
          site_ids: [ site[:id] ],
          primary_site_id: site[:id],
          work_category_ids: [ category[:id] ]
        },
        authorize: authorize
      )

      allow(EmployeeAppSwitch::Enforcement).to receive(:demo_request_allowed?).and_return(true)
      allow(EmployeeLinks).to receive(:demo_request_allowed?).and_return(true)
      allow(EmployeeLinks).to receive(:demo_origin_allowed?).and_return(true)

      clock = Timekeeping::PhoneClock.new(
        context: link_a,
        actor: worker_a,
        link: link_a
      )
      clock_result = clock.clock_in!(
        action_key: "rls-clock-in-1",
        site_id: site[:id],
        work_category_id: category[:id],
        assignment_version: assignment[:version]
      )
      choice_record_id = clock_result.payload.dig("shift", "work_choice", "id").to_i
      expect(choice_record_id).to be > 0

      clock.clock_out!(action_key: "rls-clock-out-1")
      unclassified = clock.clock_in!(action_key: "rls-clock-in-unclassified")
      punch = TimekeepingPunch.find(unclassified.payload.dig("punch", "id"))
      evidence = TimekeepingWorkChoiceRecord.find(choice_record_id).attributes.except("id").merge(
        "shift_id" => punch.shift_id,
        "punch_id" => punch.id,
        "client_action_key" => punch.client_action_key,
        "recorded_at" => punch.occurred_at,
        "work_date" => punch.work_date
      )

      expect do
        ActiveRecord::Base.transaction(requires_new: true) do
          TimekeepingWorkChoiceRecord.insert_all!([ evidence.merge("site_id" => site2[:id]) ])
        end
      end.to raise_error(ActiveRecord::InvalidForeignKey, /fk_tk_work_choice_records_assigned_site/)

      expect do
        ActiveRecord::Base.transaction(requires_new: true) do
          TimekeepingWorkChoiceRecord.insert_all!([ evidence.merge("recorded_at" => punch.occurred_at + 1.minute) ])
        end
      end.to raise_error(ActiveRecord::StatementInvalid, /must match the recorded punch/)

      # Supersede assignment v1 with v2, then verify DB guard blocks inserting child rows on superseded v1.
      service.assign_worker!(
        company: company_a,
        employee_id: employee_a.id,
        params: {
          schedule_id: schedule[:id],
          review_group_id: group[:id],
          site_ids: [ site2[:id] ],
          primary_site_id: site2[:id],
          work_category_ids: [ category[:id] ]
        },
        authorize: authorize
      )

      expect do
        ActiveRecord::Base.transaction(requires_new: true) do
          TimekeepingWorkerAssignmentSite.create!(
            company: company_a,
            worker_assignment_id: assignment[:id],
            site_id: site2[:id],
            is_primary: false,
            created_at: Time.current
          )
        end
      end.to raise_error(ActiveRecord::StatementInvalid, /superseded worker assignment/)

      # DB triggers block hard delete on catalog and assignment tables, and update/delete on evidence.
      expect do
        ActiveRecord::Base.transaction(requires_new: true) do
          connection.execute("DELETE FROM timekeeping_sites WHERE id = #{site[:id]}")
        end
      end.to raise_error(ActiveRecord::StatementInvalid, /cannot be deleted; archive instead/)

      expect do
        ActiveRecord::Base.transaction(requires_new: true) do
          connection.execute("UPDATE timekeeping_work_choice_records SET note = 'tampered' WHERE id = #{choice_record_id}")
        end
      end.to raise_error(ActiveRecord::StatementInvalid, /append-only/)

      {
        site_id: site[:id],
        group_id: group[:id],
        category_id: category[:id],
        schedule_id: schedule[:id],
        assignment_id: assignment[:id],
        record_id: choice_record_id
      }
    end

    TenantScope.with_company(company_a.id) do
      expect(TimekeepingSite.where(id: ids[:site_id]).count).to eq(1)
      expect(TimekeepingReviewGroup.where(id: ids[:group_id]).count).to eq(1)
      expect(TimekeepingWorkCategory.where(id: ids[:category_id]).count).to eq(1)
      expect(TimekeepingSchedule.where(id: ids[:schedule_id]).count).to eq(1)
      expect(TimekeepingWorkerAssignment.where(id: ids[:assignment_id]).count).to eq(1)
      expect(TimekeepingWorkerAssignmentSite.where(worker_assignment_id: ids[:assignment_id]).count).to eq(1)
      expect(TimekeepingWorkerAssignmentCategory.where(worker_assignment_id: ids[:assignment_id]).count).to eq(1)
      expect(TimekeepingWorkChoiceRecord.where(id: ids[:record_id]).count).to eq(1)
    end

    TenantScope.with_company(company_b.id) do
      expect(TimekeepingSite.where(id: ids[:site_id]).count).to eq(0)
      expect(TimekeepingReviewGroup.where(id: ids[:group_id]).count).to eq(0)
      expect(TimekeepingWorkCategory.where(id: ids[:category_id]).count).to eq(0)
      expect(TimekeepingSchedule.where(id: ids[:schedule_id]).count).to eq(0)
      expect(TimekeepingWorkerAssignment.where(id: ids[:assignment_id]).count).to eq(0)
      expect(TimekeepingWorkerAssignmentSite.where(worker_assignment_id: ids[:assignment_id]).count).to eq(0)
      expect(TimekeepingWorkerAssignmentCategory.where(worker_assignment_id: ids[:assignment_id]).count).to eq(0)
      expect(TimekeepingWorkChoiceRecord.where(id: ids[:record_id]).count).to eq(0)
    end

    expect { TimekeepingSite.limit(1).load }.to raise_error(TenantScope::MissingContextError, /timekeeping_sites/)
    expect { TimekeepingReviewGroup.limit(1).load }.to raise_error(TenantScope::MissingContextError, /timekeeping_review_groups/)
    expect { TimekeepingWorkCategory.limit(1).load }.to raise_error(TenantScope::MissingContextError, /timekeeping_work_categories/)
    expect { TimekeepingSchedule.limit(1).load }.to raise_error(TenantScope::MissingContextError, /timekeeping_schedules/)
    expect { TimekeepingWorkerAssignment.limit(1).load }.to raise_error(TenantScope::MissingContextError, /timekeeping_worker_assignments/)
    expect { TimekeepingWorkerAssignmentSite.limit(1).load }.to raise_error(TenantScope::MissingContextError, /timekeeping_worker_assignment_sites/)
    expect { TimekeepingWorkerAssignmentCategory.limit(1).load }.to raise_error(TenantScope::MissingContextError, /timekeeping_worker_assignment_categories/)
    expect { TimekeepingWorkChoiceRecord.limit(1).load }.to raise_error(TenantScope::MissingContextError, /timekeeping_work_choice_records/)
  end
end
