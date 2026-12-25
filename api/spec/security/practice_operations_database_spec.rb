# frozen_string_literal: true

require "rails_helper"

# p2.09 (#977): the Operations Boards and Daily Task Board tables are isolated
# Tax tables, proven under the real non-owner payroll_app role: invisible to
# every Payroll scope and the Tax portal, pinned to one organization, with
# payroll-category refusal, read-only migrated history and task dependencies
# enforced in SQL.
RSpec.describe "Practice operations database guards", :rls do
  include EnforcedRlsHelpers

  let(:connection) { ActiveRecord::Base.connection }
  let!(:org_a) { create(:organization) }
  let!(:org_b) { create(:organization) }
  let!(:company_a) { create(:company, organization: org_a) }

  before do
    allow(RlsContextGuard).to receive(:mode).and_return("raise")
    RlsDatabase.reset_isolated_runtime_cache!
  end

  after { RlsDatabase.reset_isolated_runtime_cache! }

  def refused(pattern, error: nil)
    expect { connection.transaction(requires_new: true) { yield } }.to raise_error(ActiveRecord::StatementInvalid, pattern) do |raised|
      expect(raised.cause).to be_a(error) if error
    end
  end

  def as_owner(&)
    connection.execute("RESET ROLE")
    TenantScope.as_tax_system(reason: "Owner fixture change", actor: "spec", &)
  ensure
    connection.execute("SET LOCAL ROLE payroll_app")
  end

  # Payroll's kill switch relaxes Payroll tables only; Tax tables ignore it.
  def enable_kill_switch!
    allow(RlsConfiguration).to receive(:runtime_url).and_return("postgres://localhost/test")
    stub_const("RlsDatabase::SWITCH_CACHE", Concurrent::AtomicReference.new)
    as_owner { connection.execute("UPDATE rls_admin.rls_kill_switch SET bypass_enabled = true WHERE singleton") }
    expect(RlsDatabase.bypass_enabled?(connection)).to be(true)
  end

  def counts
    PracticeOperationsGuards::TABLES.to_h { |table| [ table, connection.select_value("SELECT count(*) FROM #{table}") ] }
  end

  # One row in every table for an organization, a cycle with two dependent
  # tasks (the second needs evidence).
  def seed!(organization, label)
    TenantScope.with_tax_staff(organization.id) do
      client = TaxClient.create!(organization: organization, client_type: "business", business_name: "#{label} Books")
      service = PracticeServiceType.create!(organization: organization, name: "#{label} Bookkeeping")
      tax_return = TaxReturn.create!(organization: organization, tax_client: client, tax_year: 2026, return_type: "business")
      template = PracticeOperationTemplate.create!(organization: organization, name: "#{label} Monthly Close",
        category: "bookkeeping")
      reconcile = template.template_tasks.create!(organization: organization, title: "Reconcile", position: 0)
      report = template.template_tasks.create!(organization: organization, title: "Send report", position: 10,
        dependency_template_task_ids: [ reconcile.id ], evidence_required: true)
      assignment = PracticeClientOperationAssignment.create!(organization: organization, tax_client: client, template: template)
      cycle = PracticeOperationCycleGenerator.generate!(assignment: assignment, date: Date.new(2026, 12, 8), mode: "manual").cycle
      daily = PracticeDailyTask.create!(organization: organization, task_date: Date.new(2026, 12, 8), title: "#{label} follow-up",
        tax_client: client, tax_return: tax_return, practice_service_type: service)
      tasks = cycle.tasks.ordered.to_a
      { client: client, service: service, tax_return: tax_return, template: template, template_tasks: [ reconcile, report ],
        assignment: assignment, cycle: cycle, tasks: tasks, daily: daily }
    end
  end

  def legacy_payroll!(organization, client)
    TenantScope.as_tax_system(reason: "Import migrated payroll history", actor: "spec") do
      template = PracticeOperationTemplate.create!(organization: organization, name: "Legacy payroll", category: "payroll",
        legacy_readonly: true, is_active: false, auto_generate: false, legacy_source_id: "tpl-1")
      template_task = template.template_tasks.create!(organization: organization, title: "Run payroll", legacy_readonly: true)
      assignment = PracticeClientOperationAssignment.create!(organization: organization, tax_client: client, template: template,
        legacy_readonly: true, is_active: false, auto_generate: false)
      cycle = PracticeOperationCycle.create!(organization: organization, tax_client: client, template: template,
        assignment: assignment, category: "payroll", cycle_label: "Payroll Nov 2025", period_start: Date.new(2025, 11, 1),
        period_end: Date.new(2025, 11, 15), generation_mode: "legacy_import", legacy_readonly: true, status: "completed")
      task = cycle.tasks.create!(organization: organization, template_task: template_task, title: "Run payroll", status: "done",
        completed_at: Time.zone.parse("2025-11-14 10:00"), linked_time_entry_id: 9_001, legacy_time_entry_id: 4_242,
        legacy_readonly: true)
      { template: template, assignment: assignment, cycle: cycle, task: task }
    end
  end

  it "registers six isolated Tax tables and their guards outside every Payroll set" do
    expect(RlsTables::RLS_TAX_PROTECTED_TABLES).to include(*PracticeOperationsGuards::TABLES)
    expect(RlsTables::RLS_TAX_PROTECTED_TABLES.size).to eq(28)
    expect(RlsTables::PROTECTED_TABLES.size).to eq(EXPECTED_PAYROLL_RLS_TABLES)
    expect(RlsTables::RLS_WEBSITE_PROTECTED_TABLES.size).to eq(7)
    expect(RlsDatabase::ISOLATED_SECURITY_DEFINER_FUNCTIONS.size).to eq(11)
    expect(RlsTables::PROTECTED_TABLES & PracticeOperationsGuards::TABLES).to be_empty
    expect(RlsTables::RLS_ORG_PROTECTED_TABLES & PracticeOperationsGuards::TABLES).to be_empty
    expect(PracticeOperationsGuards::MAX_DEPENDENCIES).to eq(PracticeOperationRecord::MAX_DEPENDENCIES)
    status = RlsDatabase.isolated_table_status(connection).select { |row| PracticeOperationsGuards::TABLES.include?(row["table"]) }
    expect(status.size).to eq(6)
    expect(status).to all(include("installed" => true, "enabled" => true, "forced" => true, "policy" => true,
      "policies" => %w[tax_isolation:*:restrictive tax_staff:*:permissive tax_system:*:permissive]))
    expect(DatabaseIntegrity.verify!(connection)).to be(true)
    definers = connection.select_values(<<~SQL)
      SELECT proname FROM pg_proc WHERE prosecdef AND proname IN (#{PracticeOperationsGuards::FUNCTION_NAMES.map { |name| connection.quote(name) }.join(', ')})
    SQL
    expect(definers).to be_empty
  end

  it "passes every runtime verifier as payroll_app and hides every row from other organizations and Payroll scopes" do
    enforce_as_runtime_role!
    expect(RlsDatabase.verify_isolated_runtime!(connection)).to be(true)
    expect(RlsDatabase.verify_runtime!(connection)).to be(true)

    a = seed!(org_a, "Alpha")
    seed!(org_b, "Bravo")
    per_org = { "practice_operation_templates" => 1, "practice_operation_template_tasks" => 2,
      "practice_client_operation_assignments" => 1, "practice_operation_cycles" => 1, "practice_operation_tasks" => 2,
      "practice_daily_tasks" => 1 }

    TenantScope.with_tax_staff(org_a.id) { expect(counts).to eq(per_org) }
    TenantScope.with_tax_portal(org_a.id, a[:client].id) { expect(counts.values).to all(eq(0)) }
    TenantScope.with_company(company_a.id) do
      expect(counts.values).to all(eq(0))
      refused(/row-level security/) do
        connection.execute("INSERT INTO practice_daily_tasks (organization_id, task_date, title, created_at, updated_at) " \
          "VALUES (#{org_a.id}, '2026-12-08', 'Planted', now(), now())")
      end
      expect(connection.exec_update("UPDATE practice_operation_tasks SET notes = 'tampered'")).to eq(0)
      expect(connection.exec_delete("DELETE FROM practice_daily_tasks")).to eq(0)
    end
    TenantScope.as_system(reason: "Prove Payroll system mode can't see operations") { expect(counts.values).to all(eq(0)) }
    expect { PracticeDailyTask.count }.to raise_error(TenantScope::MissingContextError, /practice_daily_tasks/)
    TenantScope.as_tax_system(reason: "Count every organization's operations", actor: "spec") do
      expect(counts).to eq(per_org.transform_values { |count| count * 2 })
    end

    enable_kill_switch!
    TenantScope.with_company(company_a.id) { expect(counts.values).to all(eq(0)) }
    TenantScope.as_system(reason: "Kill switch on") { expect(counts.values).to all(eq(0)) }
    TenantScope.with_tax_staff(org_a.id) { expect(counts).to eq(per_org) }
  end

  it "refuses cross-organization references and organization moves, even in the Tax system scope" do
    enforce_as_runtime_role!
    a = seed!(org_a, "Alpha")
    b = seed!(org_b, "Bravo")
    staff_b = create(:user, organization: org_b, company: nil, role: :tax_only)

    TenantScope.as_tax_system(reason: "Prove composite tenant keys", actor: "spec") do
      refused(/fk_practice_op_template_tasks_template_tenant|practice_operation_reference_invalid/) do
        connection.execute("INSERT INTO practice_operation_template_tasks (organization_id, practice_operation_template_id, " \
          "title, created_at, updated_at) VALUES (#{org_a.id}, #{b[:template].id}, 'X', now(), now())")
      end
      refused(/fk_practice_client_op_assignments_tax_client_tenant|practice_operation_reference_invalid/) do
        connection.execute("INSERT INTO practice_client_operation_assignments (organization_id, tax_client_id, " \
          "practice_operation_template_id, created_at, updated_at) VALUES (#{org_a.id}, #{b[:client].id}, #{a[:template].id}, now(), now())")
      end
      refused(/fk_practice_op_cycles_template_tenant|practice_operation_reference_invalid/) do
        connection.execute("INSERT INTO practice_operation_cycles (organization_id, tax_client_id, practice_operation_template_id, " \
          "category, cycle_label, period_start, period_end, period_key, created_at, updated_at) VALUES (#{org_a.id}, " \
          "#{a[:client].id}, #{b[:template].id}, 'bookkeeping', 'X', '2027-01-01', '2027-01-31', '2027-01-01..2027-01-31', now(), now())")
      end
      refused(/fk_practice_op_tasks_assigned_to_tenant/) do
        connection.execute("UPDATE practice_operation_tasks SET assigned_to_id = #{staff_b.id} WHERE id = #{a[:tasks].first.id}")
      end
      refused(/fk_practice_op_tasks_cycle_tenant|practice_operation_reference_invalid/) do
        connection.execute("INSERT INTO practice_operation_tasks (organization_id, practice_operation_cycle_id, title, " \
          "created_at, updated_at) VALUES (#{org_a.id}, #{b[:cycle].id}, 'X', now(), now())")
      end
      {
        tax_client_id: b[:client].id, practice_service_type_id: b[:service].id, tax_return_id: b[:tax_return].id,
        assigned_to_id: staff_b.id, copied_from_id: b[:daily].id
      }.each do |column, id|
        refused(/fk_practice_daily_tasks_\w+_tenant|practice_operation_reference_invalid/) do
          connection.execute("UPDATE practice_daily_tasks SET #{column} = #{id} WHERE id = #{a[:daily].id}")
        end
      end
      # Dependency and exclusion arrays name only the same template or cycle.
      refused(/practice_operation_dependency_invalid/) do
        connection.execute("UPDATE practice_operation_template_tasks SET dependency_template_task_ids = " \
          "ARRAY[#{b[:template_tasks].first.id}]::bigint[] WHERE id = #{a[:template_tasks].last.id}")
      end
      refused(/practice_operation_reference_invalid/) do
        connection.execute("UPDATE practice_client_operation_assignments SET excluded_template_task_ids = " \
          "ARRAY[#{b[:template_tasks].first.id}]::bigint[] WHERE id = #{a[:assignment].id}")
      end
      refused(/practice_operation_dependency_invalid/) do
        connection.execute("UPDATE practice_operation_tasks SET dependency_task_ids = ARRAY[#{b[:tasks].first.id}]::bigint[] " \
          "WHERE id = #{a[:tasks].last.id}")
      end
      PracticeOperationsGuards::TABLES.each do |table|
        refused(/never move to another organization/) do
          connection.execute("UPDATE #{table} SET organization_id = #{org_b.id} WHERE organization_id = #{org_a.id}")
        end
      end
      refused(/idx_practice_operation_cycles_unique_period/) do
        connection.execute("INSERT INTO practice_operation_cycles (organization_id, tax_client_id, practice_operation_template_id, " \
          "category, cycle_label, period_start, period_end, period_key, created_at, updated_at) SELECT organization_id, " \
          "tax_client_id, practice_operation_template_id, category, 'Dup', period_start, period_end, period_key, now(), now() " \
          "FROM practice_operation_cycles WHERE id = #{a[:cycle].id}")
      end
    end
  end

  it "refuses active payroll categories in SQL and keeps migrated history read-only but readable" do
    enforce_as_runtime_role!
    a = seed!(org_a, "Alpha")
    legacy = legacy_payroll!(org_a, a[:client])

    TenantScope.with_tax_staff(org_a.id) do
      refused(/practice_operation_templates_payroll_legacy_only/) do
        connection.execute("INSERT INTO practice_operation_templates (organization_id, name, category, created_at, updated_at) " \
          "VALUES (#{org_a.id}, 'Payroll run', 'payroll', now(), now())")
      end
      refused(/practice_operation_legacy_readonly/, error: PG::InsufficientPrivilege) do
        connection.execute("INSERT INTO practice_operation_templates (organization_id, name, category, legacy_readonly, " \
          "is_active, auto_generate, created_at, updated_at) VALUES (#{org_a.id}, 'Payroll run', 'payroll', true, false, false, now(), now())")
      end
      refused(/practice_operation_payroll_category_refused/) do
        connection.execute("INSERT INTO practice_client_operation_assignments (organization_id, tax_client_id, " \
          "practice_operation_template_id, created_at, updated_at) VALUES (#{org_a.id}, #{a[:client].id}, " \
          "#{legacy[:template].id}, now(), now())")
      end
      refused(/practice_operation_cycles_payroll_legacy_only|practice_operation_reference_invalid|practice_operation_legacy_readonly/) do
        connection.execute("INSERT INTO practice_operation_cycles (organization_id, tax_client_id, practice_operation_template_id, " \
          "category, cycle_label, period_start, period_end, period_key, created_at, updated_at) VALUES (#{org_a.id}, " \
          "#{a[:client].id}, #{legacy[:template].id}, 'payroll', 'X', '2026-12-01', '2026-12-15', '2026-12-01..2026-12-15', now(), now())")
      end

      # History stays readable, with its time-entry links.
      row = connection.select_one("SELECT linked_time_entry_id, legacy_time_entry_id, status FROM practice_operation_tasks " \
        "WHERE id = #{legacy[:task].id}")
      expect(row).to eq("linked_time_entry_id" => 9_001, "legacy_time_entry_id" => 4_242, "status" => "done")
      expect(PracticeOperationCycle.find(legacy[:cycle].id)).to be_readonly

      { practice_operation_templates: legacy[:template].id, practice_client_operation_assignments: legacy[:assignment].id,
        practice_operation_cycles: legacy[:cycle].id, practice_operation_tasks: legacy[:task].id }.each do |table, id|
        refused(/practice_operation_legacy_readonly/, error: PG::InsufficientPrivilege) do
          connection.execute("UPDATE #{table} SET updated_at = now() WHERE id = #{id}")
        end
        # Clearing the flag on payroll history is also a payroll refusal.
        refused(/practice_operation_(legacy_readonly|payroll_category_refused)/) do
          connection.execute("UPDATE #{table} SET legacy_readonly = false WHERE id = #{id}")
        end
        refused(/practice_operation_legacy_readonly|violates foreign key/) { connection.execute("DELETE FROM #{table} WHERE id = #{id}") }
      end
      refused(/practice_operation_legacy_readonly/) do
        connection.execute("UPDATE practice_operation_tasks SET legacy_readonly = true WHERE id = #{a[:tasks].first.id}")
      end
      refused(/practice_operation_legacy_readonly/) do
        connection.execute("INSERT INTO practice_operation_template_tasks (organization_id, practice_operation_template_id, title, " \
          "created_at, updated_at) VALUES (#{org_a.id}, #{legacy[:template].id}, 'Sneak in', now(), now())")
      end
      expect { PracticeOperationTask.find(legacy[:task].id).update!(notes: "x") }.to raise_error(ActiveRecord::ReadOnlyRecord)
    end
  end

  it "refuses editable children under migrated templates, assignments and cycles in SQL" do
    enforce_as_runtime_role!
    a = seed!(org_a, "Alpha")
    other_client = TenantScope.with_tax_staff(org_a.id) do
      TaxClient.create!(organization: org_a, client_type: "business", business_name: "Other Books")
    end
    legacy = TenantScope.as_tax_system(reason: "Import migrated bookkeeping history", actor: "spec") do
      template = PracticeOperationTemplate.create!(organization: org_a, name: "Legacy close", category: "bookkeeping",
        legacy_readonly: true, is_active: false, auto_generate: false)
      assignment = PracticeClientOperationAssignment.create!(organization: org_a, tax_client: a[:client], template: template,
        legacy_readonly: true, is_active: false, auto_generate: false)
      cycle = PracticeOperationCycle.create!(organization: org_a, tax_client: a[:client], template: template, assignment: assignment,
        category: "bookkeeping", cycle_label: "Legacy Oct 2025", period_start: Date.new(2025, 10, 1),
        period_end: Date.new(2025, 10, 31), generation_mode: "legacy_import", legacy_readonly: true)
      # A migrated assignment to a live template.
      live_assignment = PracticeClientOperationAssignment.create!(organization: org_a, tax_client: other_client,
        template: a[:template], legacy_readonly: true, is_active: false, auto_generate: false)
      { template: template, assignment: assignment, cycle: cycle, live_assignment: live_assignment }
    end
    cycle_insert = lambda do |template_id, assignment_id, client_id|
      "INSERT INTO practice_operation_cycles (organization_id, tax_client_id, practice_operation_template_id, " \
        "practice_client_operation_assignment_id, category, cycle_label, period_start, period_end, period_key, created_at, " \
        "updated_at) VALUES (#{org_a.id}, #{client_id}, #{template_id}, #{assignment_id}, 'bookkeeping', 'X', '2027-02-01', " \
        "'2027-02-28', '2027-02-01..2027-02-28', now(), now())"
    end

    TenantScope.with_tax_staff(org_a.id) do
      refused(/practice_operation_legacy_readonly: a migrated template takes only migrated assignments/,
        error: PG::InsufficientPrivilege) do
        connection.execute("INSERT INTO practice_client_operation_assignments (organization_id, tax_client_id, " \
          "practice_operation_template_id, created_at, updated_at) VALUES (#{org_a.id}, #{other_client.id}, " \
          "#{legacy[:template].id}, now(), now())")
      end
      refused(/practice_operation_legacy_readonly: a migrated template or assignment takes only migrated cycles/) do
        connection.execute(cycle_insert.call(legacy[:template].id, "NULL", a[:client].id))
      end
      refused(/practice_operation_legacy_readonly: a migrated template or assignment takes only migrated cycles/) do
        connection.execute(cycle_insert.call(a[:template].id, legacy[:live_assignment].id, other_client.id))
      end
      refused(/practice_operation_legacy_readonly: a migrated cycle takes only migrated tasks/, error: PG::InsufficientPrivilege) do
        connection.execute("INSERT INTO practice_operation_tasks (organization_id, practice_operation_cycle_id, title, " \
          "created_at, updated_at) VALUES (#{org_a.id}, #{legacy[:cycle].id}, 'Sneak in', now(), now())")
      end
      # The live template still takes ordinary cycles.
      connection.execute(cycle_insert.call(a[:template].id, a[:assignment].id, a[:client].id))
    end
  end

  it "enforces dependencies, reopen safety, evidence and acyclic graphs in SQL" do
    enforce_as_runtime_role!
    a = seed!(org_a, "Alpha")
    first, second = a[:tasks]
    reconcile, report = a[:template_tasks]
    expect(second.dependency_task_ids).to eq([ first.id ])

    TenantScope.with_tax_staff(org_a.id) do
      refused(/practice_operation_dependencies_incomplete/, error: PG::CheckViolation) do
        connection.execute("UPDATE practice_operation_tasks SET status = 'in_progress' WHERE id = #{second.id}")
      end
      connection.execute("UPDATE practice_operation_tasks SET status = 'done', completed_at = now() WHERE id = #{first.id}")
      refused(/practice_operation_tasks_evidence_required/) do
        connection.execute("UPDATE practice_operation_tasks SET status = 'done', completed_at = now() WHERE id = #{second.id}")
      end
      refused(/practice_operation_tasks_proof_url_check/) do
        connection.execute("UPDATE practice_operation_tasks SET status = 'done', completed_at = now(), " \
          "proof_url = 'javascript:alert(1)' WHERE id = #{second.id}")
      end
      connection.execute("UPDATE practice_operation_tasks SET status = 'done', completed_at = now(), " \
        "evidence_note = 'Report emailed' WHERE id = #{second.id}")
      refused(/practice_operation_dependents_done/) do
        connection.execute("UPDATE practice_operation_tasks SET status = 'not_started', completed_at = NULL WHERE id = #{first.id}")
      end
      refused(/practice_operation_dependency_invalid: dependencies would form a cycle/) do
        connection.execute("UPDATE practice_operation_template_tasks SET dependency_template_task_ids = ARRAY[#{report.id}]::bigint[] " \
          "WHERE id = #{reconcile.id}")
      end
      refused(/practice_operation_dependency_invalid/) do
        connection.execute("UPDATE practice_operation_template_tasks SET dependency_template_task_ids = ARRAY[#{reconcile.id}]::bigint[] " \
          "WHERE id = #{reconcile.id}")
      end
      refused(/practice_operation_dependency_invalid: dependencies would form a cycle/) do
        connection.execute("UPDATE practice_operation_tasks SET dependency_task_ids = ARRAY[#{second.id}]::bigint[] WHERE id = #{first.id}")
      end
      other_client = TaxClient.create!(organization: org_a, first_name: "Casey", last_name: "Sample")
      refused(/practice_operation_reference_invalid: the tax return belongs to another client/) do
        connection.execute("UPDATE practice_daily_tasks SET tax_client_id = #{other_client.id} WHERE id = #{a[:daily].id}")
      end
      refused(/practice_daily_tasks_completed_check/) do
        connection.execute("UPDATE practice_daily_tasks SET status = 'completed' WHERE id = #{a[:daily].id}")
      end
    end
  end
end
