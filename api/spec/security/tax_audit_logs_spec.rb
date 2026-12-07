# frozen_string_literal: true

require "rails_helper"

# p2.02 (#969): the isolated, append-only Tax audit log, proven under the real
# non-owner payroll_app role wherever privileges matter.
RSpec.describe "Tax audit log sink", :rls do
  include EnforcedRlsHelpers

  let(:connection) { ActiveRecord::Base.connection }
  let!(:org_a) { create(:organization) }
  let!(:org_b) { create(:organization) }
  let!(:company_a) { create(:company, organization: org_a) }
  let(:intake_submission) { SecureRandom.uuid }

  before do
    allow(RlsContextGuard).to receive(:mode).and_return("raise")
    RlsDatabase.reset_isolated_runtime_cache!
  end

  after { RlsDatabase.reset_isolated_runtime_cache! }

  def append(organization_id, action, **attributes)
    TaxAuditLog.append!(organization_id: organization_id, actor_type: "staff", event_category: "read",
      action: action, outcome: "success", **attributes)
  end

  def visible_actions
    TaxAuditLog.order(:id).pluck(:action)
  end

  def system_actions(&)
    TenantScope.as_tax_system(reason: "Read Tax audit rows", actor: "spec") { visible_actions }
  end

  def refused(pattern, error: PG::InsufficientPrivilege)
    expect { connection.transaction(requires_new: true) { yield } }.to raise_error(ActiveRecord::StatementInvalid, pattern) do |raised|
      expect(raised.cause).to be_a(error)
    end
  end

  def seed!
    TenantScope.with_tax_staff(org_a.id) { append(org_a.id, "a-read") }
    TenantScope.with_tax_staff(org_b.id) { append(org_b.id, "b-read") }
    # Denials before any Tax scope, one for a known organization, one not.
    append(org_a.id, "a-pre-scope-denial", outcome: "denied", http_status: 403)
    append(nil, "unknown-org-denial", outcome: "denied", http_status: 404, actor_type: "anonymous")
  end

  # Owner fixture changes run inside a Tax system scope so the guard, which
  # knows tax_audit_logs, accepts them.
  def as_owner(&)
    connection.execute("RESET ROLE")
    TenantScope.as_tax_system(reason: "Owner fixture change", actor: "spec", &)
  ensure
    connection.execute("SET LOCAL ROLE payroll_app")
  end

  # Function DDL names no table, so the guard needs no scope, and entering
  # as_tax_system would itself call a function a step may have broken.
  def as_function_owner
    connection.execute("RESET ROLE")
    yield
  ensure
    connection.execute("SET LOCAL ROLE payroll_app")
  end

  it "is registered as an isolated Tax table outside every Payroll set" do
    expect(RlsTables::RLS_TAX_PROTECTED_TABLES).to include("tax_audit_logs")
    expect(RlsTables::ISOLATED_PROTECTED_TABLES).to include("tax_audit_logs")
    expect(RlsTables::PROTECTED_TABLES).not_to include("tax_audit_logs")
    expect(RlsDatabase.table_status(connection).pluck("table")).not_to include("tax_audit_logs")
    expect(RlsDatabase::ISOLATED_SECURITY_DEFINER_FUNCTIONS).to include(TaxAuditLogGuards::APPEND_SIGNATURE => "v")
    expect(RlsDatabase.isolated_table_status(connection)).to include(include(
      "table" => "tax_audit_logs", "installed" => true, "enabled" => true, "forced" => true, "policy" => true,
      "policies" => %w[tax_isolation:*:restrictive tax_staff_select:r:permissive tax_system:*:permissive]
    ))
    expect(RlsDatabase.isolated_runtime_failures(connection)).to eq([])
    # Payroll's own append-only readiness is untouched.
    expect(RlsDatabase.audit_logs_append_only_ready?(connection)).to be(true)
  end

  it "shows staff only their organization's rows, never null-organization or other organizations' rows" do
    enforce_as_runtime_role!
    seed!

    TenantScope.with_tax_staff(org_a.id) { expect(visible_actions).to eq(%w[a-read a-pre-scope-denial]) }
    TenantScope.with_tax_staff(org_b.id) { expect(visible_actions).to eq(%w[b-read]) }
    TenantScope.with_tax_portal(org_a.id, 1) { expect(visible_actions).to be_empty }
    TenantScope.with_public_tax_intake(org_a.id, intake_submission) { expect(visible_actions).to be_empty }
    TenantScope.with_company(company_a.id) { expect(visible_actions).to be_empty }
    TenantScope.as_system(reason: "Prove Payroll system mode can't read Tax audit rows") { expect(visible_actions).to be_empty }
    # Unscoped reads are refused by the guard and match nothing in PostgreSQL.
    expect { visible_actions }.to raise_error(TenantScope::MissingContextError, /tax_audit_logs/)
    allow(RlsContextGuard).to receive(:mode).and_return("log")
    expect(visible_actions).to be_empty
    allow(RlsContextGuard).to receive(:mode).and_return("raise")

    all = system_actions
    expect(all).to include("a-read", "b-read", "a-pre-scope-denial", "unknown-org-denial")
    TenantScope.as_tax_system(reason: "Inspect null-organization rows", actor: "spec") do
      expect(TaxAuditLog.where(organization_id: nil).pluck(:action)).to include("unknown-org-denial", "tax_system_scope")
    end
  end

  it "refuses direct INSERT, UPDATE, DELETE and TRUNCATE for payroll_app in every scope" do
    enforce_as_runtime_role!
    seed!
    insert = "INSERT INTO tax_audit_logs (organization_id, actor_type, event_category, action, outcome) " \
             "VALUES (#{org_a.id}, 'staff', 'read', 'forged', 'success')"

    TenantScope.with_tax_staff(org_a.id) do
      refused(/permission denied/) { connection.execute(insert) }
      refused(/permission denied/) { connection.execute("UPDATE tax_audit_logs SET action = 'tampered'") }
    end
    TenantScope.as_tax_system(reason: "Prove the system scope can't write directly", actor: "spec") do
      refused(/permission denied/) { connection.execute(insert) }
      refused(/permission denied/) { connection.execute("UPDATE tax_audit_logs SET action = 'tampered'") }
      refused(/permission denied/) { connection.execute("DELETE FROM tax_audit_logs") }
      refused(/permission denied/) { connection.execute("TRUNCATE tax_audit_logs") }
    end
    expect(system_actions).to include("a-read", "b-read")
    expect(system_actions).not_to include("forged", "tampered")
  end

  it "keeps rows immutable through the triggers even after privileges drift" do
    enforce_as_runtime_role!
    seed!
    as_owner { connection.execute("GRANT UPDATE, DELETE, TRUNCATE ON tax_audit_logs TO payroll_app") }

    TenantScope.as_tax_system(reason: "Prove the triggers hold without grants", actor: "spec") do
      connection.execute("SET LOCAL #{TaxAuditLogGuards::OWNER_ESCAPE_HATCH_GUC} = '#{TaxAuditLogGuards::OWNER_ESCAPE_HATCH_VALUE}'")
      refused(/append-only/, error: PG::CheckViolation) { connection.execute("UPDATE tax_audit_logs SET action = 'tampered'") }
      refused(/append-only/, error: PG::CheckViolation) { connection.execute("DELETE FROM tax_audit_logs") }
      refused(/append-only/, error: PG::CheckViolation) { connection.execute("TRUNCATE tax_audit_logs") }
      connection.execute("SET LOCAL #{TaxAuditLogGuards::OWNER_ESCAPE_HATCH_GUC} = ''")
    end
    # The verifier notices the drift before the triggers are ever needed.
    expect(RlsDatabase.isolated_runtime_failures(connection)).to include("payroll_app must hold SELECT only on tax_audit_logs")

    # The table owner is refused too, unless it sets the escape hatch itself.
    as_owner do
      refused(/append-only/, error: PG::CheckViolation) { connection.execute("DELETE FROM tax_audit_logs") }
      connection.transaction(requires_new: true) do
        connection.execute("SET LOCAL #{TaxAuditLogGuards::OWNER_ESCAPE_HATCH_GUC} = '#{TaxAuditLogGuards::OWNER_ESCAPE_HATCH_VALUE}'")
        expect(connection.exec_update("UPDATE tax_audit_logs SET reason = 'owner maintenance' WHERE action = 'a-read'")).to eq(1)
        raise ActiveRecord::Rollback
      end
    end
    expect(system_actions).to include("a-read", "b-read")
  end

  it "rejects occurred_at and legacy fields outside the Tax system scope and imports them idempotently inside it" do
    enforce_as_runtime_role!
    forged = [
      { occurred_at: 2.years.ago }, { legacy_source_id: "legacy-1" }, { legacy_actor_name: "Someone" },
      { legacy_actor_email: "someone@example.com" }
    ]

    forged.each do |fields|
      TenantScope.with_tax_staff(org_a.id) { refused(/only in the Tax system scope/) { append(org_a.id, "forged", **fields) } }
      refused(/only in the Tax system scope/) { append(org_a.id, "forged", **fields) }
    end

    occurred_at = Time.utc(2024, 3, 15, 12, 30)
    TenantScope.as_tax_system(reason: "Phase 4 import rehearsal", actor: "import:spec") do
      first = append(org_a.id, "imported", occurred_at: occurred_at, legacy_source_id: "legacy-1",
        legacy_actor_name: "Former Preparer", legacy_actor_email: "preparer@example.com")
      again = append(org_a.id, "imported-again", occurred_at: occurred_at, legacy_source_id: "legacy-1")
      expect(again).to eq(first)
      expect(append(org_b.id, "imported", legacy_source_id: "legacy-1")).not_to eq(first)
      expect(TaxAuditLog.where(legacy_source_id: "legacy-1").count).to eq(2)
      expect(TaxAuditLog.find(first)).to have_attributes(action: "imported", occurred_at: occurred_at,
        legacy_actor_name: "Former Preparer", legacy_actor_email: "preparer@example.com")
      # A legacy id always needs an organization, so the unique index applies.
      refused(/legacy_source_organization_check/, error: PG::CheckViolation) { append(nil, "imported", legacy_source_id: "legacy-2") }
    end
    expect(system_actions).not_to include("forged", "imported-again")
  end

  it "refuses another organization inside a Tax scope and any write from a Payroll scope" do
    enforce_as_runtime_role!

    TenantScope.with_tax_staff(org_a.id) do
      refused(/active Tax scope's organization/) { append(org_b.id, "spoofed") }
      refused(/active Tax scope's organization/) { append(nil, "spoofed") }
    end
    TenantScope.with_tax_portal(org_a.id, 7) do
      refused(/active Tax scope's organization/) { append(org_b.id, "spoofed", actor_type: "tax_client") }
      expect(append(org_a.id, "portal-read", actor_type: "tax_client", tax_client_id: 7)).to be_positive
    end
    TenantScope.with_public_tax_intake(org_a.id, intake_submission) do
      refused(/active Tax scope's organization/) { append(org_b.id, "spoofed", actor_type: "public_intake") }
    end
    TenantScope.with_company(company_a.id) { refused(/only in a Tax scope or before any scope/) { append(org_a.id, "payroll") } }
    TenantScope.as_system(reason: "Prove Payroll system mode can't write Tax audit rows") do
      refused(/only in a Tax scope or before any scope/) { append(org_a.id, "payroll") }
    end
    expect(system_actions).to eq(%w[portal-read tax_system_scope])
  end

  it "fails verify_isolated_runtime! when a revoke, trigger or the append function's privileges drift" do
    enforce_as_runtime_role!
    expect(RlsDatabase.verify_isolated_runtime!(connection)).to be(true)
    signature = TaxAuditLogGuards::APPEND_SIGNATURE
    failures = -> { RlsDatabase.reset_isolated_runtime_cache!; RlsDatabase.isolated_runtime_failures(connection) }

    as_owner { connection.execute("GRANT INSERT ON tax_audit_logs TO payroll_app") }
    expect(failures.call).to eq([ "payroll_app must hold SELECT only on tax_audit_logs" ])
    as_owner { connection.execute("REVOKE INSERT ON tax_audit_logs FROM payroll_app") }

    as_owner { connection.execute("ALTER TABLE tax_audit_logs DISABLE TRIGGER tax_audit_logs_no_truncate") }
    expect(failures.call).to eq([ "tax_audit_logs append-only triggers are missing, disabled or changed" ])
    as_owner do
      connection.execute("ALTER TABLE tax_audit_logs ENABLE TRIGGER tax_audit_logs_no_truncate")
      connection.execute("DROP TRIGGER tax_audit_logs_append_only ON tax_audit_logs")
      connection.execute("CREATE TRIGGER tax_audit_logs_append_only BEFORE DELETE ON tax_audit_logs " \
                         "FOR EACH ROW EXECUTE FUNCTION #{TaxAuditLogGuards::TRIGGER_FUNCTION_SIGNATURE}")
    end
    expect(failures.call).to eq([ "tax_audit_logs append-only triggers are missing, disabled or changed" ])
    as_owner do
      connection.execute("DROP TRIGGER tax_audit_logs_append_only ON tax_audit_logs")
      connection.execute(TaxAuditLogGuards.trigger_and_table_grants_sql("public"))
    end
    expect(failures.call).to eq([])

    as_function_owner { connection.execute("GRANT EXECUTE ON FUNCTION #{signature} TO PUBLIC") }
    expect(failures.call).to eq([ "#{signature} SECURITY DEFINER configuration or EXECUTE grants differ" ])
    as_function_owner do
      connection.execute("REVOKE EXECUTE ON FUNCTION #{signature} FROM PUBLIC")
      connection.execute("ALTER FUNCTION #{signature} STABLE")
    end
    expect(failures.call).to eq([ "#{signature} SECURITY DEFINER configuration or EXECUTE grants differ" ])
    as_function_owner { connection.execute("ALTER FUNCTION #{signature} VOLATILE SECURITY INVOKER") }
    expect(failures.call).to eq([ "#{signature} SECURITY DEFINER configuration or EXECUTE grants differ" ])
    expect { RlsDatabase.verify_isolated_runtime!(connection) }
      .to raise_error(RlsDatabase::IsolatedRuntimeNotReadyError, /#{Regexp.escape(signature)}/)
  end

  describe "TenantScope.as_tax_system" do
    it "appends an entry with the actor, reason, organization and redacted metadata before the block runs" do
      user = TenantScope.as_system(reason: "Create a Tax system actor") { create(:user, company: company_a) }
      enforce_as_runtime_role!
      order = []
      allow(TaxAuditLog).to receive(:append!).and_wrap_original { |original, **args| order << :audit; original.call(**args) }

      TenantScope.as_tax_system(reason: "Rebuild client index", actor: "job:rebuild", organization_id: org_a.id,
        action: "tax_clients#reindex", metadata: { batch: 3, api_token: "secret-value" }) { order << :block }
      TenantScope.as_tax_system(reason: "Support repair", actor: user) { order << :block }
      expect(order).to eq(%i[audit block audit block])

      TenantScope.as_tax_system(reason: "Read scope entries", actor: "spec") do
        job, staff = TaxAuditLog.where(event_category: "system_scope").order(:id).first(2)
        expect(job).to have_attributes(actor_type: "system", actor_label: "job:rebuild", actor_user_id: nil,
          organization_id: org_a.id, action: "tax_clients#reindex", outcome: "success", reason: "Rebuild client index",
          metadata: { "batch" => 3, "api_token" => TaxAuditLog::REDACTED })
        expect(staff).to have_attributes(actor_type: "staff", actor_user_id: user.id, organization_id: nil,
          action: "tax_system_scope", reason: "Support repair")
      end
    end

    it "never runs the block when the audit write fails" do
      enforce_as_runtime_role!
      as_function_owner { connection.execute("REVOKE EXECUTE ON FUNCTION #{TaxAuditLogGuards::APPEND_SIGNATURE} FROM payroll_app") }
      ran = false

      expect do
        connection.transaction(requires_new: true) { TenantScope.as_tax_system(reason: "Must be audited", actor: "spec") { ran = true } }
      end.to raise_error(ActiveRecord::StatementInvalid, /permission denied for function tax_audit_log_append/)
      expect(ran).to be(false)
      expect(TenantScope.current).to be_nil

      allow(TaxAuditLog).to receive(:append!).and_raise(ArgumentError, "bad audit entry")
      expect { TenantScope.as_tax_system(reason: "Must be audited", actor: "spec") { ran = true } }.to raise_error(ArgumentError)
      expect(ran).to be(false)
    end

    it "validates the recorded organization" do
      expect { TenantScope.as_tax_system(reason: "Valid", actor: "spec", organization_id: "1 OR true") { } }
        .to raise_error(ArgumentError, /organization ID/)
      expect { TenantScope.as_tax_system(reason: "Valid", actor: "spec", action: " ") { } }.to raise_error(ArgumentError, /action/)
    end
  end

  describe TaxAuditLog do
    it "refuses ActiveRecord writes and never touches Payroll's audit log" do
      seed!
      TenantScope.as_tax_system(reason: "Try ActiveRecord writes", actor: "spec") do
        entry = TaxAuditLog.find_by!(action: "a-read")
        expect { entry.update!(action: "tampered") }.to raise_error(ActiveRecord::ReadOnlyRecord)
        expect { entry.destroy! }.to raise_error(ActiveRecord::ReadOnlyRecord)
        expect do
          TaxAuditLog.create!(organization: org_a, actor_type: "staff", event_category: "read", action: "x", outcome: "success")
        end.to raise_error(ActiveRecord::ReadOnlyRecord)
      end
      TenantScope.as_system(reason: "Prove Tax entries stay out of Payroll's audit log") do
        expect(AuditLog.where("action LIKE ?", "%pre-scope%").or(AuditLog.where(action: %w[a-read b-read]))).to be_empty
      end
    end

    it "validates categories, outcomes, actor types, ids and status before writing" do
      expect { append(org_a.id, "x", event_category: "browse") }.to raise_error(ArgumentError, /event category/)
      expect { append(org_a.id, "x", outcome: "maybe") }.to raise_error(ArgumentError, /outcome/)
      expect { append(org_a.id, "x", actor_type: "robot") }.to raise_error(ArgumentError, /actor type/)
      expect { append(org_a.id, " ") }.to raise_error(ArgumentError, /action/)
      expect { append(org_a.id, "x", http_status: 999) }.to raise_error(ArgumentError, /HTTP status/)
      expect { append("1; DROP TABLE users", "x") }.to raise_error(ArgumentError, /organization ID/)
    end

    it "redacts sensitive metadata keys and bounds depth and length" do
      metadata = TaxAuditLog.sanitize_metadata(
        password: "p", accessToken: "t", "api_key" => "k", bank_account: "1", ssn: "123-45-6789",
        nested: { refresh_token: "r", list: [ { otp: "1" } ], deep: { a: { b: { c: { d: "too deep" } } } } },
        shipping: "ground", module_key: "org.tax_practice", account_status: "open", count: 2, at: Date.new(2026, 1, 2),
        note: "x" * 5_000
      )
      expect(metadata).to include("password" => "[REDACTED]", "accessToken" => "[REDACTED]", "api_key" => "[REDACTED]",
        "bank_account" => "[REDACTED]", "ssn" => "[REDACTED]", "shipping" => "ground", "module_key" => "org.tax_practice",
        "account_status" => "open", "count" => 2, "at" => "2026-01-02")
      expect(metadata["nested"]).to include("refresh_token" => "[REDACTED]", "list" => [ { "otp" => "[REDACTED]" } ])
      expect(metadata.dig("nested", "deep", "a", "b", "c")).to eq(TaxAuditLog::TRUNCATED)
      expect(metadata["note"].length).to eq(TaxAuditLog::METADATA_STRING_LIMIT)
    end
  end

  it "keeps audit history from silently orphaning: a user or organization with entries can't be deleted" do
    user = TenantScope.as_system(reason: "Create a Tax audit actor") { create(:user, company: company_a) }
    lonely = create(:organization)
    TenantScope.with_tax_staff(org_a.id) { append(org_a.id, "a-read", actor_user_id: user.id) }
    append(lonely.id, "pre-scope-denial", outcome: "denied")

    TenantScope.as_system(reason: "Try deleting audited records") do
      expect { connection.transaction(requires_new: true) { user.destroy! } }.to raise_error(ActiveRecord::InvalidForeignKey)
      expect { connection.transaction(requires_new: true) { Organization.where(id: lonely.id).delete_all } }
        .to raise_error(ActiveRecord::InvalidForeignKey)
    end
  end

  it "re-revokes writes and grants the append function in rls_runtime_role.sql after the blanket grant" do
    sql = File.read(Rails.root.join("db/rls_runtime_role.sql"))
    blanket = sql.index("GRANT SELECT, INSERT, UPDATE, DELETE ON ALL TABLES IN SCHEMA public TO payroll_app;")
    revoke = sql.index("REVOKE INSERT, UPDATE, DELETE, TRUNCATE ON TABLE public.tax_audit_logs FROM payroll_app;")
    expect(blanket).to be_present
    expect(revoke).to be > blanket
    expect(sql).to include("GRANT EXECUTE ON FUNCTION #{TaxAuditLogGuards::APPEND_SIGNATURE} TO payroll_app;")
    expect(sql).to include("REVOKE UPDATE, DELETE, TRUNCATE ON TABLE public.audit_logs FROM payroll_app;")
  end
end
