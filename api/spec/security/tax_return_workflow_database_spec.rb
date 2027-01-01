# frozen_string_literal: true

require "rails_helper"

# p2.05 (#972): workflow stages, returns, income sources and workflow events
# are isolated Tax tables, proven under the real non-owner payroll_app role:
# invisible to every Payroll scope, pinned to one organization, with the
# signature-before-filing guard and append-only history enforced in SQL.
RSpec.describe "Tax return workflow database guards", :rls do
  include EnforcedRlsHelpers
  include TaxPracticeRequestHelpers

  let(:connection) { ActiveRecord::Base.connection }
  let!(:org_a) { create(:organization) }
  let!(:org_b) { create(:organization) }
  let!(:company_a) { create(:company, organization: org_a) }
  let!(:staff_a) { create(:user, organization: org_a, company: nil, role: :tax_only) }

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

  # One row in every table for an organization.
  def seed!(organization, label)
    TenantScope.with_tax_staff(organization.id) do
      client = TaxClient.create!(organization: organization, first_name: label, last_name: "Sample")
      stages = TaxWorkflowStage.seed_defaults!(organization).index_by(&:platform_default_key)
      tax_return = TaxReturn.create!(organization: organization, tax_client: client, tax_year: 2026,
        stage: stages.fetch("in_preparation"))
      tax_return.income_sources.create!(organization: organization, payer_name: "#{label} Payer", source_type: "w2")
      TaxReturnWorkflowEvent.record!(tax_return, nil, "return_created", "Return created")
      { client: client, stages: stages, tax_return: tax_return }
    end
  end

  def counts
    TaxReturnWorkflowGuards::TABLES.to_h { |table| [ table, connection.select_value("SELECT count(*) FROM #{table}") ] }
  end

  it "registers every table and guard as isolated Tax objects, outside every Payroll set" do
    expect(RlsTables::RLS_TAX_PROTECTED_TABLES).to include(*TaxReturnWorkflowGuards::TABLES)
    expect(RlsTables::RLS_TAX_PROTECTED_TABLES.size).to eq(31)
    expect(RlsTables::PROTECTED_TABLES.size).to eq(EXPECTED_PAYROLL_RLS_TABLES)
    expect(RlsTables::RLS_WEBSITE_PROTECTED_TABLES.size).to eq(7)
    expect(RlsTables::PROTECTED_TABLES & TaxReturnWorkflowGuards::TABLES).to be_empty
    expect(RlsTables::RLS_ORG_PROTECTED_TABLES & TaxReturnWorkflowGuards::TABLES).to be_empty
    expect(RlsDatabase.table_status(connection).pluck("table") & TaxReturnWorkflowGuards::TABLES).to be_empty
    status = RlsDatabase.isolated_table_status(connection).select { |row| TaxReturnWorkflowGuards::TABLES.include?(row["table"]) }
    expect(status.size).to eq(TaxReturnWorkflowGuards::TABLES.size)
    expect(status).to all(include("installed" => true, "enabled" => true, "forced" => true, "policy" => true))
    # p3.03 (#984): the portal reads published returns and active stages only.
    portal_readable = %w[tax_returns tax_workflow_stages]
    expect(status.to_h { |row| [ row["table"], row["policies"] ] }).to eq(TaxReturnWorkflowGuards::TABLES.to_h do |table|
      portal = portal_readable.include?(table) ? %w[tax_portal_select:r:permissive] : []
      [ table, (%w[tax_isolation:*:restrictive tax_staff:*:permissive tax_system:*:permissive] + portal).sort ]
    end)
    expect(RlsDatabase::ISOLATED_APPEND_ONLY_TRIGGERS).to include("tax_return_workflow_events")
    expect(RlsDatabase::ISOLATED_INSERT_ONLY_TABLES).to eq(%w[tax_return_workflow_events])
    expect(DatabaseIntegrity.verify!(connection)).to be(true)
    # The signature trigger locks the stage it reads, so a concurrent flag
    # change can't slip past it.
    expect(connection.select_value("SELECT prosrc FROM pg_proc WHERE oid = to_regprocedure(" \
      "#{connection.quote(TaxReturnWorkflowGuards::SIGNATURE_FUNCTION_SIGNATURE)})")).to include("FOR SHARE")
    expect(File.read(Rails.root.join("db/rls_runtime_role.sql")))
      .to include("REVOKE UPDATE, DELETE, TRUNCATE ON TABLE public.tax_return_workflow_events FROM payroll_app;")
  end

  it "refuses unapproved stage entry, filing, enabling a review flag and a forged historical exemption in SQL" do
    another_preparer = create(:user, organization: org_a, company: nil, role: :tax_only)
    tax_grant!(staff_a, org_a)
    tax_grant!(another_preparer, org_a)
    enforce_as_runtime_role!
    row = seed!(org_a, "Approval")
    id = row.fetch(:tax_return).id
    stages = row.fetch(:stages)
    TenantScope.with_tax_staff(org_a.id) do
      TaxPracticeSetting.create!(organization: org_a, self_approval_policy: "nobody")
      refused(/tax_return_review_required/) do
        connection.execute("UPDATE tax_returns SET tax_workflow_stage_id = #{stages.fetch('ready_to_sign').id} WHERE id = #{id}")
      end
      refused(/tax_returns_review_before_filing/) do
        connection.execute("UPDATE tax_returns SET signature_status = 'signed', filing_status = 'filed_irs' WHERE id = #{id}")
      end
      refused(/tax_stage_has_unapproved_returns/) do
        connection.execute("UPDATE tax_workflow_stages SET requires_review_before_entry = true WHERE id = #{stages.fetch('in_preparation').id}")
      end
      refused(/tax_return_review_exemption/) do
        connection.execute("UPDATE tax_returns SET review_rule_exempt = true WHERE id = #{id}")
      end
      refused(/tax_return_invalid_approval/) do
        connection.execute("UPDATE tax_returns SET review_approval_event_id = 1 WHERE id = #{id}")
      end
      return_record = row.fetch(:tax_return)
      # A real preparer in the row isolates the reviewer check from the self-approval check.
      connection.execute("UPDATE tax_returns SET assigned_to_id = #{another_preparer.id} WHERE id = #{id}")
      forged = TaxReturnWorkflowEvent.record!(return_record, staff_a, "approved", "Fabricated approval",
        metadata: { return_version: return_record.tax_review_version })
      refused(/tax_return_invalid_approval/) do
        connection.execute("UPDATE tax_returns SET review_approval_event_id = #{forged.id} WHERE id = #{id}")
      end
    end
  end

  it "separates each guard drop statement" do
    expect(TaxReturnReviewGuards.drop_sql("public").lines.grep(/^DROP /).length).to eq(4)
  end

  it "leaves a failed review backfill's error intact" do
    require Rails.root.join("db/migrate/20270101120000_require_tax_return_review")
    migration = RequireTaxReturnReview.new
    allow(migration).to receive(:execute)
    allow(migration).to receive(:execute).with(/UPDATE tax_workflow_stages/).and_raise(ActiveRecord::StatementInvalid, "backfill failed")
    allow(migration).to receive(:execute).with(/set_config\('app.rls_mode', ''/).and_raise(ActiveRecord::StatementInvalid, "transaction already failed")
    expect { migration.send(:backfill) }.to raise_error(ActiveRecord::StatementInvalid, "backfill failed")
  end

  it "refuses assigning the approver as preparer in the same SQL update but accepts it after approval" do
    preparer = create(:user, organization: org_a, company: nil, role: :tax_only)
    tax_grant!(staff_a, org_a)
    tax_grant!(preparer, org_a)
    enforce_as_runtime_role!
    record = seed!(org_a, "Self approval").fetch(:tax_return)
    TenantScope.with_tax_staff(org_a.id) do
      TaxPracticeSetting.create!(organization: org_a, self_approval_policy: "nobody")
      record.update!(assigned_to: preparer, reviewed_by: staff_a)
      event = TaxReturnWorkflowEvent.record!(record, staff_a, "approved", "Approved by a reviewer",
        metadata: { return_version: record.reload.tax_review_version })
      refused(/tax_return_invalid_approval/) do
        connection.execute("UPDATE tax_returns SET assigned_to_id = #{staff_a.id}, review_approval_event_id = #{event.id} WHERE id = #{record.id}")
      end

      connection.execute("UPDATE tax_returns SET review_approval_event_id = #{event.id} WHERE id = #{record.id}")
      record.reload.update!(assigned_to: staff_a)
      expect(record.reload).to have_attributes(assigned_to_id: staff_a.id, review_approval_event_id: event.id)
    end
  end

  it "passes every runtime verifier as payroll_app and hides every row from Payroll scopes" do
    enforce_as_runtime_role!
    expect(RlsDatabase.verify_isolated_runtime!(connection)).to be(true)
    expect(RlsDatabase.verify_runtime!(connection)).to be(true)
    expect(RlsDatabase.audit_logs_append_only_ready?(connection)).to be(true)

    seeded = seed!(org_a, "Alpha")
    seed!(org_b, "Bravo")

    TenantScope.with_tax_staff(org_a.id) do
      expect(counts).to eq("tax_workflow_stages" => 8, "tax_returns" => 1, "tax_return_income_sources" => 1,
        "tax_return_workflow_events" => 1)
    end
    # The portal sees its organization's active stages, and a return only
    # once staff publish it (p3.03, #984); never income sources or events.
    TenantScope.with_tax_portal(org_a.id, seeded[:client].id) do
      expect(counts).to eq("tax_workflow_stages" => 8, "tax_returns" => 0, "tax_return_income_sources" => 0,
        "tax_return_workflow_events" => 0)
    end
    TenantScope.with_tax_staff(org_a.id) do
      seeded[:tax_return].update!(portal_visible: true)
      seeded[:stages].fetch("in_review").update!(is_active: false)
    end
    TenantScope.with_tax_portal(org_a.id, seeded[:client].id) do
      expect(counts).to eq("tax_workflow_stages" => 7, "tax_returns" => 1, "tax_return_income_sources" => 0,
        "tax_return_workflow_events" => 0)
      expect(connection.exec_update("UPDATE tax_returns SET notes = 'tampered'")).to eq(0)
      expect(connection.exec_update("UPDATE tax_workflow_stages SET name = 'tampered'")).to eq(0)
    end
    other_client = TenantScope.with_tax_staff(org_a.id) do
      TaxClient.create!(organization: org_a, first_name: "Other", last_name: "Sample")
    end
    TenantScope.with_tax_portal(org_a.id, other_client.id) { expect(counts["tax_returns"]).to eq(0) }
    # Another organization's portal scope sees only that organization's stages.
    TenantScope.with_tax_portal(org_b.id, seeded[:client].id) do
      expect(counts).to eq("tax_workflow_stages" => 8, "tax_returns" => 0, "tax_return_income_sources" => 0,
        "tax_return_workflow_events" => 0)
      expect(TaxWorkflowStage.distinct.pluck(:organization_id)).to eq([ org_b.id ])
    end
    TenantScope.with_company(company_a.id) do
      expect(counts.values).to all(eq(0))
      refused(/row-level security/) do
        connection.execute("INSERT INTO tax_workflow_stages (organization_id, name, slug, created_at, updated_at) " \
          "VALUES (#{org_a.id}, 'Planted', 'planted', now(), now())")
      end
      expect(connection.exec_update("UPDATE tax_returns SET notes = 'tampered'")).to eq(0)
      expect(connection.exec_delete("DELETE FROM tax_return_income_sources")).to eq(0)
    end
    TenantScope.as_system(reason: "Prove Payroll system mode can't see Tax returns") do
      expect(counts.values).to all(eq(0))
    end
    expect { TaxReturn.count }.to raise_error(TenantScope::MissingContextError, /tax_returns/)
    TenantScope.as_tax_system(reason: "Count every organization's Tax returns", actor: "spec") do
      expect(counts).to eq("tax_workflow_stages" => 16, "tax_returns" => 2, "tax_return_income_sources" => 2,
        "tax_return_workflow_events" => 2)
    end
  end

  it "refuses cross-organization references and organization moves, even in the Tax system scope" do
    enforce_as_runtime_role!
    a = seed!(org_a, "Alpha")
    b = seed!(org_b, "Bravo")
    staff_b = create(:user, organization: org_b, company: nil, role: :tax_only)

    TenantScope.as_tax_system(reason: "Prove composite tenant keys", actor: "spec") do
      insert = ->(client_id, stage_id = "NULL") do
        # Signed, so the signature trigger passes and the foreign keys decide.
        connection.execute("INSERT INTO tax_returns (organization_id, tax_client_id, tax_year, tax_workflow_stage_id, " \
          "signature_status, created_at, updated_at) VALUES (#{org_a.id}, #{client_id}, 2025, #{stage_id}, 'signed', now(), now())")
      end
      refused(/fk_tax_returns_tax_client_tenant/) { insert.call(b[:client].id) }
      refused(/fk_tax_returns_tax_workflow_stage_tenant/) { insert.call(a[:client].id, b[:stages].fetch("intake_received").id) }
      refused(/fk_tax_returns_assigned_to_tenant/) do
        connection.execute("UPDATE tax_returns SET assigned_to_id = #{staff_b.id} WHERE id = #{a[:tax_return].id}")
      end
      refused(/fk_tax_returns_related_tax_return_tenant/) do
        connection.execute("UPDATE tax_returns SET return_type = 'notice', related_tax_return_id = #{b[:tax_return].id} " \
          "WHERE id = #{a[:tax_return].id}")
      end
      refused(/fk_tax_return_income_sources_tax_return_tenant/) do
        connection.execute("INSERT INTO tax_return_income_sources (organization_id, tax_return_id, payer_name, created_at, " \
          "updated_at) VALUES (#{org_a.id}, #{b[:tax_return].id}, 'X', now(), now())")
      end
      refused(/fk_tax_return_workflow_events_tax_return_tenant/) do
        connection.execute("INSERT INTO tax_return_workflow_events (organization_id, tax_return_id, event_type, description, " \
          "actor_type) VALUES (#{org_a.id}, #{b[:tax_return].id}, 'return_created', 'X', 'system')")
      end
      (TaxReturnWorkflowGuards::TABLES - %w[tax_return_workflow_events]).each do |table|
        refused(/never move to another organization/) do
          connection.execute("UPDATE #{table} SET organization_id = #{org_b.id} WHERE organization_id = #{org_a.id}")
        end
      end
      refused(/idx_tax_returns_unique_work_item/) do
        connection.execute("INSERT INTO tax_returns (organization_id, tax_client_id, tax_year, created_at, updated_at) " \
          "VALUES (#{org_a.id}, #{a[:client].id}, 2026, now(), now())")
      end
    end
  end

  it "refuses entering a signature-required stage without a signature by its flag, whatever its slug" do
    enforce_as_runtime_role!
    a = seed!(org_a, "Alpha")
    filing = a[:stages].fetch("filing")
    id = a[:tax_return].id

    TenantScope.with_tax_staff(org_a.id) do
      connection.execute("UPDATE tax_returns SET return_type = 'notice' WHERE id = #{id}")
      connection.execute("UPDATE tax_workflow_stages SET slug = 'renamed_step', name = 'Anything', position = 0 " \
        "WHERE id = #{filing.id}")
      refused(/tax_return_signature_required/, error: PG::CheckViolation) do
        connection.execute("UPDATE tax_returns SET tax_workflow_stage_id = #{filing.id} WHERE id = #{id}")
      end
      refused(/tax_return_signature_required/) do
        connection.execute("INSERT INTO tax_returns (organization_id, tax_client_id, tax_year, tax_workflow_stage_id, " \
          "created_at, updated_at) VALUES (#{org_a.id}, #{a[:client].id}, 2024, #{filing.id}, now(), now())")
      end
      refused(/tax_returns_signature_before_filing/) do
        connection.execute("UPDATE tax_returns SET filing_status = 'filed_drt' WHERE id = #{id}")
      end
      refused(/tax_returns_signature_before_filing/) { connection.execute("UPDATE tax_returns SET filed_at = now() WHERE id = #{id}") }

      connection.execute("UPDATE tax_returns SET signature_status = 'signed' WHERE id = #{id}")
      connection.execute("UPDATE tax_returns SET tax_workflow_stage_id = #{filing.id}, filing_status = 'filed_irs', " \
        "filed_at = now() WHERE id = #{id}")
      refused(/tax_return_signature_required|tax_returns_signature_before_filing/) do
        connection.execute("UPDATE tax_returns SET signature_status = 'requested' WHERE id = #{id}")
      end
      # Clearing the flag is an admin's configuration choice; the filed check
      # still holds in the row.
      connection.execute("UPDATE tax_workflow_stages SET requires_signature_before_entry = false WHERE id = #{filing.id}")
      refused(/tax_returns_signature_before_filing/) do
        connection.execute("UPDATE tax_returns SET signature_status = 'not_needed' WHERE id = #{id}")
      end
    end
  end

  it "keeps money exact and checks fee lines, discounts and notice fields in SQL" do
    enforce_as_runtime_role!
    a = seed!(org_a, "Alpha")
    id = a[:tax_return].id
    TenantScope.with_tax_staff(org_a.id) do
      expect(connection.select_value("SELECT data_type FROM information_schema.columns WHERE table_name = 'tax_returns' " \
        "AND column_name = 'base_fee_cents'")).to eq("bigint")
      refused(/tax_returns_discount_reason_required/) do
        connection.execute("UPDATE tax_returns SET base_fee_cents = 1000, discount_amount_cents = 100 WHERE id = #{id}")
      end
      [ %([{"label": "Schedule C", "amount_cents": 12.5}]), %([{"label": "Schedule C", "amount_cents": -1}]),
        %([{"label": "Schedule C", "amount_cents": "100"}]), %([{"amount_cents": 100}]), %([5]), %({"label": "x"}) ].each do |lines|
        refused(/tax_returns_fee_line_items_check/) do
          connection.execute("UPDATE tax_returns SET fee_line_items = #{connection.quote(lines)}::jsonb WHERE id = #{id}")
        end
      end
      expect(connection.exec_update("UPDATE tax_returns SET fee_line_items = '[{\"label\": \"Schedule C\", \"amount_cents\": 7500}]' " \
        "WHERE id = #{id}")).to eq(1)
      refused(/tax_returns_notice_fields_only_on_notices/) do
        connection.execute("UPDATE tax_returns SET notice_number = 'CP2000' WHERE id = #{id}")
      end
      refused(/tax_returns_tax_outcome_amount_status/) do
        connection.execute("UPDATE tax_returns SET tax_outcome_status = 'no_balance', tax_outcome_amount_cents = 5 WHERE id = #{id}")
      end
    end
  end

  it "keeps workflow events append-only, with database timestamps and Tax-system-only legacy actors" do
    enforce_as_runtime_role!
    a = seed!(org_a, "Alpha")
    id = a[:tax_return].id
    event = ->(extra_columns = "", extra_values = "") do
      "INSERT INTO tax_return_workflow_events (organization_id, tax_return_id, event_type, description, actor_type#{extra_columns}) " \
        "VALUES (#{org_a.id}, #{id}, 'note_updated', 'Notes updated', 'system'#{extra_values})"
    end

    TenantScope.with_tax_staff(org_a.id) do
      connection.execute(event.call(", occurred_at", ", '2001-01-01'"))
      expect(connection.select_value("SELECT min(occurred_at) > now() - interval '1 hour' FROM tax_return_workflow_events")).to be(true)
      refused(/legacy actor fields only in the Tax system scope/) do
        connection.execute(event.call(", legacy_actor_name", ", 'Former Employee'"))
      end
      refused(/permission denied/, error: PG::InsufficientPrivilege) do
        connection.execute("UPDATE tax_return_workflow_events SET description = 'tampered'")
      end
      refused(/permission denied/) { connection.execute("DELETE FROM tax_return_workflow_events") }
      refused(/permission denied/) { connection.execute("TRUNCATE tax_return_workflow_events") }
      expect { TaxReturnWorkflowEvent.for_organization(org_a).first.update!(description: "x") }.to raise_error(ActiveRecord::ReadOnlyRecord)
    end
    TenantScope.as_tax_system(reason: "Import a legacy event", actor: "spec") do
      connection.execute("INSERT INTO tax_return_workflow_events (organization_id, tax_return_id, event_type, description, " \
        "actor_type, legacy_actor_name, occurred_at) VALUES (#{org_a.id}, #{id}, 'status_changed', 'Legacy stage change', " \
        "'legacy', 'Former Employee', '2024-02-03')")
      expect(connection.select_value("SELECT occurred_at::date FROM tax_return_workflow_events WHERE legacy_actor_name IS NOT NULL"))
        .to eq(Date.new(2024, 2, 3))
    end

    as_owner { connection.execute("GRANT UPDATE, DELETE, TRUNCATE ON tax_return_workflow_events TO payroll_app") }
    expect(RlsDatabase.isolated_runtime_failures(connection))
      .to include("payroll_app must hold SELECT and INSERT only on tax_return_workflow_events")
    TenantScope.as_tax_system(reason: "Prove the triggers hold without grants", actor: "spec") do
      connection.execute("SET LOCAL #{TaxReturnWorkflowGuards::OWNER_ESCAPE_HATCH_GUC} = " \
        "'#{TaxReturnWorkflowGuards::OWNER_ESCAPE_HATCH_VALUE}'")
      refused(/append-only/, error: PG::CheckViolation) { connection.execute("UPDATE tax_return_workflow_events SET description = 'x'") }
      refused(/append-only/, error: PG::CheckViolation) { connection.execute("DELETE FROM tax_return_workflow_events") }
      refused(/append-only/, error: PG::CheckViolation) { connection.execute("TRUNCATE tax_return_workflow_events") }
      connection.execute("SET LOCAL #{TaxReturnWorkflowGuards::OWNER_ESCAPE_HATCH_GUC} = ''")
    end
  end
end
