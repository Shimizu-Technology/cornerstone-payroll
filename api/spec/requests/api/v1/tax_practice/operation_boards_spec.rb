# frozen_string_literal: true

require "rails_helper"

# p2.09 (#977): non-payroll Operations Boards behind
# TaxPractice::BaseController. Tax admins configure templates, template
# tasks and client assignments; every Tax staff role generates cycles and
# completes and reopens tasks. Payroll runs stay on the Payroll Run Board.
RSpec.describe "Api::V1::TaxPractice operations boards", type: :request do
  include ActiveSupport::Testing::TimeHelpers

  let(:organization) { create(:organization) }
  let(:other_org) { create(:organization) }
  let(:company) { create(:company, organization: organization) }
  let(:preparer) { create(:user, organization: organization, company: nil, role: :tax_only, clerk_id: "user_ops_preparer") }
  let(:tax_admin) { create(:user, organization: organization, company: company, role: :org_admin, clerk_id: "user_ops_admin") }
  let(:outsider) { create(:user, organization: other_org, company: nil, role: :tax_only, clerk_id: "user_ops_outsider") }
  let(:base) { "/api/v1/tax_practice" }
  let(:client) do
    as_tax_staff(organization) { TaxClient.create!(organization: organization, client_type: "business", business_name: "Harbor Books") }
  end

  around do |example|
    original = ENV.fetch("REQUIRE_MFA", nil)
    ENV["REQUIRE_MFA"] = "false"
    travel_to(Time.utc(2026, 12, 8, 2, 0, 0)) { example.run }
  ensure
    original.nil? ? ENV.delete("REQUIRE_MFA") : ENV["REQUIRE_MFA"] = original
  end

  before do
    RlsDatabase.reset_isolated_runtime_cache!
    tax_workspace_on!(organization)
    tax_grant!(preparer, organization)
    tax_grant!(tax_admin, organization, tax_role: "admin")
  end

  after { RlsDatabase.reset_isolated_runtime_cache! }

  def json_post(path, user, params = {})
    post path, headers: tax_sign_in(user), params: params, as: :json
  end

  def json_patch(path, user, params = {})
    patch path, headers: tax_sign_in(user), params: params, as: :json
  end

  # A monthly bookkeeping template: Reconcile, then Send report (needs
  # evidence), due 5 Guam business days after the period ends.
  def create_template!
    json_post("#{base}/operation_templates", tax_admin, operation_template: { name: "Monthly GRT close", category: "bookkeeping",
      recurrence_type: "monthly" })
    expect(response).to have_http_status(:created), response.body
    template_id = response.parsed_body.dig("operation_template", "id")
    json_post("#{base}/operation_templates/#{template_id}/tasks", tax_admin, template_task: { title: "Reconcile accounts",
      due_offset_value: 2, due_offset_unit: "business_days", due_offset_from: "period_end", default_assignee_id: preparer.id })
    expect(response).to have_http_status(:created), response.body
    reconcile_id = response.parsed_body.dig("template_task", "id")
    json_post("#{base}/operation_templates/#{template_id}/tasks", tax_admin, template_task: { title: "File GRT return",
      dependency_template_task_ids: [ reconcile_id ], evidence_required: true, due_offset_value: 5,
      due_offset_unit: "business_days", due_offset_from: "period_end" })
    expect(response).to have_http_status(:created), response.body
    [ template_id, reconcile_id, response.parsed_body.dig("template_task", "id") ]
  end

  def assign!(template_id, **attributes)
    json_post("#{base}/operation_assignments", tax_admin, operation_assignment: { tax_client_id: client.id,
      practice_operation_template_id: template_id, **attributes })
    expect(response).to have_http_status(:created), response.body
    response.parsed_body.dig("operation_assignment", "id")
  end

  it "configures a template with dependent tasks, assigns it and generates one cycle per period with ChST due dates" do
    template_id, reconcile_id, file_id = create_template!
    assignment_id = assign!(template_id)

    json_post("#{base}/operation_cycles", preparer, practice_client_operation_assignment_id: assignment_id)
    expect(response).to have_http_status(:created), response.body
    cycle = response.parsed_body.fetch("operation_cycle")
    expect(cycle).to include("category" => "bookkeeping", "period_start" => "2026-12-01", "period_end" => "2026-12-31",
      "period_key" => "2026-12-01..2026-12-31", "generation_mode" => "manual", "generated_by_id" => preparer.id,
      "tax_client_name" => "Harbor Books")
    tasks = cycle.fetch("tasks")
    expect(tasks.pluck("title")).to eq([ "Reconcile accounts", "File GRT return" ])
    expect(tasks.pluck("practice_operation_template_task_id")).to eq([ reconcile_id, file_id ])
    # Dec 31 is a Thursday and Jan 1 a Guam holiday, so 2 business days
    # after the period ends is Jan 5 and 5 business days is Jan 8.
    expect(tasks.pluck("due_on")).to eq(%w[2027-01-05 2027-01-08])
    expect(tasks.first.fetch("assigned_to_id")).to eq(preparer.id)
    expect(tasks.second.fetch("dependency_task_ids")).to eq([ tasks.first.fetch("id") ])
    expect(tasks.second.fetch("evidence_required")).to be(true)

    # The same period again (or another date in it) returns the same cycle.
    json_post("#{base}/operation_cycles", tax_admin, practice_client_operation_assignment_id: assignment_id, date: "2026-12-20")
    expect(response).to have_http_status(:ok)
    expect(response.parsed_body).to include("created" => false)
    expect(response.parsed_body.dig("operation_cycle", "id")).to eq(cycle.fetch("id"))
    expect(as_tax_staff(organization) { PracticeOperationCycle.count }).to eq(1)
    json_patch("#{base}/operation_templates/#{template_id}", tax_admin, operation_template: { category: "compliance" })
    expect(response.parsed_body.fetch("errors")).to include(a_string_matching(/can't change once cycles/))

    generated = tax_audit_entries.select { |entry| entry.action.end_with?("operation_cycles#create") }
    expect(generated.map { |entry| [ entry.event_category, entry.outcome ] }).to eq([ %w[mutation success], %w[read success] ])
    expect(generated.first.tax_client_id).to eq(client.id)
    expect(payroll_audit_actions.grep(/operation|tax_practice/)).to be_empty
  end

  it "refuses payroll templates, assignments and cycles, keeping migrated payroll history readable and immutable" do
    json_post("#{base}/operation_templates", tax_admin, operation_template: { name: "Payroll run", category: "payroll" })
    expect(response).to have_http_status(:unprocessable_content)
    expect(response.parsed_body.fetch("code")).to eq("payroll_category_refused")
    expect(tax_audit_entries.last).to have_attributes(event_category: "mutation", outcome: "denied", http_status: 422)
    expect(tax_audit_entries.last.metadata).to include("code" => "payroll_category_refused", "invalid_fields" => [ "category" ])

    client # created in the staff scope, before the import's system scope
    legacy = TenantScope.as_tax_system(reason: "Import migrated payroll history", actor: "spec") do
      template = PracticeOperationTemplate.create!(organization: organization, name: "Legacy payroll", category: "payroll",
        legacy_readonly: true, is_active: false, auto_generate: false)
      assignment = PracticeClientOperationAssignment.create!(organization: organization, tax_client: client, template: template,
        legacy_readonly: true, is_active: false, auto_generate: false)
      cycle = PracticeOperationCycle.create!(organization: organization, tax_client: client, template: template, assignment: assignment,
        category: "payroll", cycle_label: "Payroll Nov 1-15, 2025", period_start: Date.new(2025, 11, 1),
        period_end: Date.new(2025, 11, 15), generation_mode: "legacy_import", legacy_readonly: true, status: "completed")
      task = cycle.tasks.create!(organization: organization, title: "Run payroll", status: "done", completed_at: 1.year.ago,
        linked_time_entry_id: 9_001, legacy_time_entry_id: 4_242, legacy_readonly: true)
      { template: template, assignment: assignment, cycle: cycle, task: task }
    end

    json_post("#{base}/operation_assignments", tax_admin, operation_assignment: { tax_client_id: client.id,
      practice_operation_template_id: legacy[:template].id })
    expect(response).to have_http_status(:unprocessable_content)
    expect(response.parsed_body.fetch("code")).to eq("payroll_category_refused")

    json_post("#{base}/operation_cycles", preparer, practice_client_operation_assignment_id: legacy[:assignment].id)
    expect(response).to have_http_status(:unprocessable_content)
    expect(response.parsed_body.fetch("code")).to eq("payroll_category_refused")
    expect(tax_audit_entries.last).to have_attributes(outcome: "denied", http_status: 422)

    get "#{base}/operation_cycles/#{legacy[:cycle].id}", headers: tax_sign_in(preparer)
    expect(response).to have_http_status(:ok)
    task = response.parsed_body.dig("operation_cycle", "tasks").first
    expect(task).to include("linked_time_entry_id" => 9_001, "legacy_time_entry_id" => 4_242, "legacy_readonly" => true,
      "status" => "done")

    [
      -> { post "#{base}/operation_tasks/#{legacy[:task].id}/reopen", headers: tax_sign_in(preparer) },
      -> { json_patch("#{base}/operation_tasks/#{legacy[:task].id}", preparer, operation_task: { notes: "edit" }) },
      -> { json_patch("#{base}/operation_templates/#{legacy[:template].id}", tax_admin, operation_template: { name: "X" }) },
      -> { json_patch("#{base}/operation_assignments/#{legacy[:assignment].id}", tax_admin, operation_assignment: { is_active: true }) },
      -> { delete "#{base}/operation_assignments/#{legacy[:assignment].id}", headers: tax_sign_in(tax_admin) },
      -> { json_post("#{base}/operation_templates/#{legacy[:template].id}/tasks", tax_admin, template_task: { title: "Sneak" }) }
    ].each do |request|
      request.call
      expect(response).to have_http_status(:unprocessable_content), response.body
      expect(response.parsed_body.fetch("code")).to eq("legacy_readonly")
    end
    expect(tax_audit_entries.last(6).map(&:outcome)).to all(eq("denied"))
    expect(as_tax_staff(organization) { PracticeOperationTask.find(legacy[:task].id).status }).to eq("done")
  end

  it "completes tasks in dependency order with evidence and reopens them safely" do
    template_id, = create_template!
    assignment_id = assign!(template_id)
    json_post("#{base}/operation_cycles", preparer, practice_client_operation_assignment_id: assignment_id)
    cycle_id = response.parsed_body.dig("operation_cycle", "id")
    first_id, second_id = response.parsed_body.dig("operation_cycle", "tasks").pluck("id")

    post "#{base}/operation_tasks/#{second_id}/complete", headers: tax_sign_in(preparer), as: :json,
      params: { operation_task: { evidence_note: "Filed" } }
    expect(response).to have_http_status(:unprocessable_content)
    expect(response.parsed_body.fetch("code")).to eq("dependencies_incomplete")

    json_patch("#{base}/operation_tasks/#{second_id}", preparer, operation_task: { status: "in_progress" })
    expect(response.parsed_body.fetch("code")).to eq("dependencies_incomplete")
    json_patch("#{base}/operation_tasks/#{first_id}", preparer, operation_task: { status: "done" })
    expect(response.parsed_body.fetch("code")).to eq("use_complete_or_reopen")

    post "#{base}/operation_tasks/#{first_id}/complete", headers: tax_sign_in(preparer)
    expect(response).to have_http_status(:ok), response.body
    expect(response.parsed_body.dig("operation_task", "completed_by_id")).to eq(preparer.id)

    post "#{base}/operation_tasks/#{second_id}/complete", headers: tax_sign_in(preparer)
    expect(response).to have_http_status(:unprocessable_content)
    expect(response.parsed_body.fetch("code")).to eq("evidence_required")
    post "#{base}/operation_tasks/#{second_id}/complete", headers: tax_sign_in(preparer), as: :json,
      params: { operation_task: { proof_url: "http://insecure.example" } }
    expect(response.parsed_body.fetch("code")).to eq("operation_task_invalid")
    post "#{base}/operation_tasks/#{second_id}/complete", headers: tax_sign_in(preparer), as: :json,
      params: { operation_task: { evidence_note: "GRT return filed; confirmation saved" } }
    expect(response).to have_http_status(:ok), response.body
    expect(response.parsed_body.fetch("cycle_status")).to eq("completed")

    post "#{base}/operation_tasks/#{first_id}/reopen", headers: tax_sign_in(tax_admin)
    expect(response).to have_http_status(:unprocessable_content)
    expect(response.parsed_body.fetch("code")).to eq("dependents_done")

    post "#{base}/operation_tasks/#{second_id}/reopen", headers: tax_sign_in(tax_admin)
    expect(response).to have_http_status(:ok)
    expect(response.parsed_body.fetch("cycle_status")).to eq("active")
    expect(response.parsed_body.dig("operation_task", "completed_at")).to be_nil
    post "#{base}/operation_tasks/#{first_id}/reopen", headers: tax_sign_in(tax_admin)
    expect(response).to have_http_status(:ok)

    get "#{base}/operation_tasks", headers: tax_sign_in(preparer), params: { assignee: "me", status: "open" }
    expect(response.parsed_body.fetch("operation_tasks").pluck("id")).to eq([ first_id ])
    get "#{base}/operation_tasks", headers: tax_sign_in(preparer), params: { practice_operation_cycle_id: cycle_id }
    expect(response.parsed_body.dig("meta", "total")).to eq(2)
    get "#{base}/operation_tasks", headers: tax_sign_in(preparer), params: { status: "finished" }
    expect(response).to have_http_status(:unprocessable_content)

    denials = tax_audit_entries.select { |entry| entry.outcome == "denied" }.map { |entry| entry.metadata["code"] }
    expect(denials).to include("dependencies_incomplete", "use_complete_or_reopen", "evidence_required", "dependents_done")
    completions = tax_audit_entries.select { |entry| entry.action.end_with?("#complete") && entry.outcome == "success" }
    expect(completions.last.metadata).to include("status" => "done", "evidence_given" => true)
  end

  it "validates template task dependencies, offsets, assignees, exclusions and reorder" do
    template_id, reconcile_id, file_id = create_template!
    tasks_path = "#{base}/operation_templates/#{template_id}/tasks"

    json_patch("#{tasks_path}/#{reconcile_id}", tax_admin, template_task: { dependency_template_task_ids: [ file_id ] })
    expect(response).to have_http_status(:unprocessable_content)
    expect(response.parsed_body.fetch("errors")).to include(a_string_matching(/would form a cycle/))

    json_post(tasks_path, tax_admin, template_task: { title: "Odd", due_offset_value: 3 })
    expect(response.parsed_body.fetch("errors")).to include(a_string_matching(/go together/))
    json_post(tasks_path, tax_admin, template_task: { title: "Outsider", default_assignee_id: outsider.id })
    expect(response.parsed_body.fetch("errors")).to include(a_string_matching(/Tax staff grant/))

    other_template = as_tax_staff(organization) do
      PracticeOperationTemplate.create!(organization: organization, name: "Quarterly compliance", category: "compliance",
        recurrence_type: "quarterly").tap { |t| t.template_tasks.create!(organization: organization, title: "Review") }
    end
    foreign_task_id = as_tax_staff(organization) { other_template.template_tasks.first.id }
    json_patch("#{tasks_path}/#{reconcile_id}", tax_admin, template_task: { dependency_template_task_ids: [ foreign_task_id ] })
    expect(response.parsed_body.fetch("errors")).to include(a_string_matching(/same template/))

    json_post("#{base}/operation_assignments", tax_admin, operation_assignment: { tax_client_id: client.id,
      practice_operation_template_id: template_id, excluded_template_task_ids: [ foreign_task_id ] })
    expect(response.parsed_body.fetch("code")).to eq("operation_assignment_invalid")
    assignment_id = assign!(template_id, excluded_template_task_ids: [ file_id ], cadence_type: "quarterly")
    json_post("#{base}/operation_cycles", preparer, practice_client_operation_assignment_id: assignment_id, date: "2027-02-10")
    cycle = response.parsed_body.fetch("operation_cycle")
    expect(cycle).to include("period_start" => "2027-01-01", "period_end" => "2027-03-31")
    expect(cycle.fetch("tasks").pluck("title")).to eq([ "Reconcile accounts" ])
    expect(cycle.fetch("tasks").first.fetch("dependency_task_ids")).to eq([])

    delete "#{tasks_path}/#{reconcile_id}", headers: tax_sign_in(tax_admin)
    expect(response.parsed_body.fetch("code")).to eq("template_task_in_use")
    delete "#{tasks_path}/#{file_id}", headers: tax_sign_in(tax_admin)
    expect(response).to have_http_status(:no_content)
    expect(as_tax_staff(organization) { PracticeClientOperationAssignment.find(assignment_id).excluded_template_task_ids }).to eq([])

    json_post("#{tasks_path}/reorder", tax_admin, task_ids: [ 999 ])
    expect(response.parsed_body.fetch("code")).to eq("template_task_order_invalid")
    json_post("#{tasks_path}/reorder", tax_admin, task_ids: [ reconcile_id ])
    expect(response).to have_http_status(:ok)
  end

  it "refuses to delete a template task a migrated read-only assignment excludes, instead of failing with a 500" do
    template_id, reconcile_id, file_id = create_template!
    client # created in the staff scope, before the import's system scope
    legacy_id = TenantScope.as_tax_system(reason: "Import migrated assignment", actor: "spec") do
      PracticeClientOperationAssignment.create!(organization: organization, tax_client: client,
        template: PracticeOperationTemplate.find(template_id), legacy_readonly: true, is_active: false, auto_generate: false,
        excluded_template_task_ids: [ file_id ]).id
    end
    tasks_path = "#{base}/operation_templates/#{template_id}/tasks"

    delete "#{tasks_path}/#{file_id}", headers: tax_sign_in(tax_admin)
    expect(response).to have_http_status(:unprocessable_content), response.body
    expect(response.parsed_body.fetch("code")).to eq("template_task_in_legacy_assignment")
    expect(tax_audit_entries.last).to have_attributes(event_category: "mutation", outcome: "denied", http_status: 422)
    expect(as_tax_staff(organization) { PracticeOperationTemplateTask.exists?(file_id) }).to be(true)
    expect(as_tax_staff(organization) { PracticeClientOperationAssignment.find(legacy_id).excluded_template_task_ids }).to eq([ file_id ])

    delete "#{tasks_path}/#{reconcile_id}", headers: tax_sign_in(tax_admin)
    expect(response).to have_http_status(:unprocessable_content)
    expect(response.parsed_body.fetch("code")).to eq("template_task_has_dependents")
  end

  it "locks the template before the assignment when editing an assignment" do
    template_id, = create_template!
    assignment_id = assign!(template_id)
    locks = []
    subscriber = ActiveSupport::Notifications.subscribe("sql.active_record") do |*, payload|
      sql = payload[:sql]
      locks << :template if sql.include?('FROM "practice_operation_templates"') && sql.include?("FOR SHARE")
      locks << :assignment if sql.include?('FROM "practice_client_operation_assignments"') && sql.include?("FOR UPDATE")
    end

    json_patch("#{base}/operation_assignments/#{assignment_id}", tax_admin, operation_assignment: { cadence_type: "quarterly" })
    expect(response).to have_http_status(:ok), response.body
    expect(locks.first(2)).to eq(%i[template assignment])
  ensure
    ActiveSupport::Notifications.unsubscribe(subscriber) if subscriber
  end

  it "decides done-or-open under the cycle lock and answers an unchanged complete or reopen with the cycle's status" do
    template_id, = create_template!
    json_post("#{base}/operation_cycles", preparer, practice_client_operation_assignment_id: assign!(template_id))
    first_id = response.parsed_body.dig("operation_cycle", "tasks", 0, "id")

    post "#{base}/operation_tasks/#{first_id}/reopen", headers: tax_sign_in(preparer)
    expect(response).to have_http_status(:ok), response.body
    expect(response.parsed_body).to include("cycle_status" => "active")
    post "#{base}/operation_tasks/#{first_id}/complete", headers: tax_sign_in(preparer)
    expect(response).to have_http_status(:ok), response.body
    completed_by = response.parsed_body.dig("operation_task", "completed_by_id")
    post "#{base}/operation_tasks/#{first_id}/complete", headers: tax_sign_in(tax_admin), as: :json,
      params: { operation_task: { evidence_note: "Overwrite attempt" } }
    expect(response).to have_http_status(:ok), response.body
    expect(response.parsed_body).to include("cycle_status" => "active")
    expect(response.parsed_body.fetch("operation_task")).to include("completed_by_id" => completed_by, "evidence_note" => nil)
    json_patch("#{base}/operation_tasks/#{first_id}", preparer, operation_task: { status: "blocked" })
    expect(response).to have_http_status(:unprocessable_content)
    expect(response.parsed_body.fetch("code")).to eq("use_complete_or_reopen")
    metadata = tax_audit_entries.select { |entry| entry.outcome == "success" }.map(&:metadata)
    expect(metadata).to include(a_hash_including("already_open" => true), a_hash_including("already_done" => true))
  end

  it "refuses an out-of-range assignee ID with a validation error instead of a database error" do
    template_id, reconcile_id = create_template!
    json_patch("#{base}/operation_templates/#{template_id}/tasks/#{reconcile_id}", tax_admin,
      template_task: { default_assignee_id: 2**63 })
    expect(response).to have_http_status(:unprocessable_content), response.body
    expect(response.parsed_body.fetch("code")).to eq("template_task_invalid")
    expect(response.parsed_body.fetch("errors")).to include(a_string_matching(/default assignee.*valid user ID/i))
  end

  it "refuses manual generation for an archived client and logs the refusal" do
    template_id, = create_template!
    assignment_id = assign!(template_id)
    as_tax_staff(organization) { TaxClient.find(client.id).archive!(tax_admin) }

    json_post("#{base}/operation_cycles", preparer, practice_client_operation_assignment_id: assignment_id)
    expect(response).to have_http_status(:unprocessable_content)
    expect(response.parsed_body.fetch("code")).to eq("tax_client_archived")
    expect(tax_audit_entries.last).to have_attributes(event_category: "mutation", outcome: "denied", http_status: 422,
      tax_client_id: client.id)
    expect(as_tax_staff(organization) { PracticeOperationCycle.count }).to eq(0)
  end

  it "keeps configuration admin-only, every endpoint inside its organization, and refuses View-As and a dark workspace" do
    template_id, = create_template!
    [
      -> { json_post("#{base}/operation_templates", preparer, operation_template: { name: "X", category: "general" }) },
      -> { json_patch("#{base}/operation_templates/#{template_id}", preparer, operation_template: { name: "X" }) },
      -> { json_post("#{base}/operation_templates/#{template_id}/tasks", preparer, template_task: { title: "X" }) },
      -> { json_post("#{base}/operation_assignments", preparer, operation_assignment: { tax_client_id: client.id }) }
    ].each do |request|
      request.call
      expect(response).to have_http_status(:forbidden)
      expect(response.parsed_body.fetch("code")).to eq("tax_admin_required")
    end
    get "#{base}/operation_templates", headers: tax_sign_in(preparer)
    expect(response).to have_http_status(:ok)
    expect(response.parsed_body.fetch("active_categories")).to eq(%w[bookkeeping compliance general custom])

    # Merge-dark: with org.tax_practice.workspace off, nothing is reachable.
    tax_grant!(outsider, other_org, tax_role: "admin")
    [ "operation_templates", "operation_tasks", "daily_tasks" ].each do |path|
      get "#{base}/#{path}", headers: tax_sign_in(outsider)
      expect(response).to have_http_status(:forbidden)
      expect(response.parsed_body.fetch("code")).to eq("tax_workspace_off")
    end

    tax_workspace_on!(other_org)
    get "#{base}/operation_templates/#{template_id}", headers: tax_sign_in(outsider)
    expect(response).to have_http_status(:not_found)
    json_post("#{base}/operation_assignments", outsider, operation_assignment: { tax_client_id: client.id,
      practice_operation_template_id: template_id })
    expect(response).to have_http_status(:not_found)
    get "#{base}/operation_templates", headers: tax_sign_in(outsider)
    expect(response.parsed_body.fetch("operation_templates")).to be_empty

    get "#{base}/operation_cycles", headers: tax_sign_in(preparer).merge(ViewAsGrant::HEADER => "1")
    expect(response.parsed_body.fetch("code")).to eq("tax_view_as_prohibited")

    expect(payroll_audit_actions.grep(/tax_practice|operation/)).to be_empty
  end
end
