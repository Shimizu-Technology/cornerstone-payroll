# frozen_string_literal: true

require "rails_helper"

# p2.01 (#968): a test-only Tax table, created inside each example's
# transaction with ENABLE/FORCE and the Tax policies, proves the isolated
# class against Payroll scopes under the real non-owner payroll_app role.
RSpec.describe "Isolated Tax RLS foundation", :rls do
  include EnforcedRlsHelpers

  PROBE = "tax_rls_isolation_probes"
  PROBE_OPTIONS = {
    portal: { client_column: "tax_client_id", visible_column: "portal_visible" },
    intake: { submission_column: "tax_intake_submission_id", commands: %i[select insert] }
  }.freeze

  let(:connection) { ActiveRecord::Base.connection }
  let!(:org_a) { create(:organization) }
  let!(:org_b) { create(:organization) }
  let!(:company_a) { create(:company, organization: org_a) }
  let(:submission_a) { SecureRandom.uuid }
  let(:submission_b) { SecureRandom.uuid }

  before do
    allow(RlsContextGuard).to receive(:mode).and_return("raise")
    stub_const("RlsTables::RLS_TAX_PROTECTED_TABLES", [ PROBE ].freeze)
    stub_const("RlsTables::RLS_TAX_POLICY_OPTIONS", { PROBE => PROBE_OPTIONS }.freeze)
    stub_const("RlsTables::RLS_WEBSITE_PROTECTED_TABLES", [].freeze)
    RlsDatabase.reset_isolated_runtime_cache!
    connection.execute(<<~SQL)
      CREATE TABLE #{PROBE} (
        id bigserial PRIMARY KEY,
        organization_id bigint NOT NULL,
        tax_client_id bigint,
        tax_intake_submission_id uuid,
        portal_visible boolean NOT NULL DEFAULT false,
        note text NOT NULL
      )
    SQL
    RlsDatabase.install_tax_policy!(connection, PROBE)
    # Registered with the guard after the fixture DDL, which runs unscoped.
    stub_const("RlsTables::ISOLATED_PROTECTED_TABLES", Set[PROBE].freeze)
  end

  after { RlsDatabase.reset_isolated_runtime_cache! }

  def insert_probe(organization_id, note, tax_client_id: nil, submission: nil, visible: false)
    connection.select_value(<<~SQL)
      INSERT INTO #{PROBE} (organization_id, tax_client_id, tax_intake_submission_id, portal_visible, note)
      VALUES (#{Integer(organization_id)}, #{tax_client_id ? Integer(tax_client_id) : 'NULL'},
              #{submission ? connection.quote(submission) : 'NULL'}, #{visible}, #{connection.quote(note)})
      RETURNING id
    SQL
  end

  def visible_notes
    connection.select_values("SELECT note FROM #{PROBE} ORDER BY note")
  end

  # Unscoped reads with the guard logging, so PostgreSQL alone decides.
  def visible_notes_unscoped_count
    allow(RlsContextGuard).to receive(:mode).and_return("log")
    connection.select_value("SELECT count(*) FROM #{PROBE}")
  ensure
    allow(RlsContextGuard).to receive(:mode).and_return("raise")
  end

  def refused(pattern = /row-level security|RLS context missing/)
    expect { connection.transaction(requires_new: true) { yield } }.to raise_error(ActiveRecord::StatementInvalid, pattern)
  end

  # A Payroll table with rows of its own fails closed inside a Tax scope. The
  # guard refuses it first; with the guard only logging, PostgreSQL still
  # raises 42501 from app_current_company_id() or shows no row.
  def payroll_hidden(table)
    sql = "SELECT count(*) FROM #{table}"
    expect { connection.select_value(sql) }.to raise_error(TenantScope::MissingContextError, /#{table}/)
    allow(RlsContextGuard).to receive(:mode).and_return("log")
    begin
      expect(connection.transaction(requires_new: true) { connection.select_value(sql) }).to eq(0)
    rescue ActiveRecord::StatementInvalid => error
      expect(error.message).to match(/RLS context missing/)
    end
  ensure
    allow(RlsContextGuard).to receive(:mode).and_return("raise")
  end

  def enable_kill_switch!
    allow(RlsConfiguration).to receive(:runtime_url).and_return("postgres://localhost/test")
    stub_const("RlsDatabase::SWITCH_CACHE", Concurrent::AtomicReference.new)
    as_owner { connection.execute("UPDATE rls_admin.rls_kill_switch SET bypass_enabled = true WHERE singleton") }
    expect(RlsDatabase.bypass_enabled?(connection)).to be(true)
  end

  def runtime_state(organization_id)
    json = connection.select_value("SELECT row_to_json(s)::text FROM organization_module_runtime_state(#{Integer(organization_id)}) s")
    json && JSON.parse(json)
  end

  def seed_payroll!
    TenantScope.with_company(company_a.id) do
      create(:department, company: company_a)
      OrganizationModuleSwitch.create!(organization: org_a, key: OrganizationModuleSwitch::FIRM_OPS_KEY,
        turned_on_at: Time.current, checks: {})
    end
  end

  def settings
    names = RlsConnection::ALL_SETTINGS
    connection.raw_connection.exec(RlsConnection::READ_ALL_SETTINGS, &:values).first.then { |values| names.zip(values).to_h }
  end

  def seed_probes!
    TenantScope.as_tax_system(reason: "Seed isolation probes", actor: "spec") do
      insert_probe(org_a.id, "a-staff")
      insert_probe(org_a.id, "a-client-visible", tax_client_id: 11, visible: true)
      insert_probe(org_a.id, "a-client-hidden", tax_client_id: 11)
      insert_probe(org_a.id, "a-other-client", tax_client_id: 12, visible: true)
      insert_probe(org_a.id, "a-intake", submission: submission_a)
      insert_probe(org_b.id, "b-staff")
      insert_probe(org_b.id, "b-intake", submission: submission_b)
    end
  end

  # Owner fixture changes run inside a Tax system scope so the guard, which
  # now knows the probe table, accepts them.
  def as_owner(&)
    connection.execute("RESET ROLE")
    TenantScope.as_tax_system(reason: "Owner fixture change", actor: "spec", &)
  ensure
    connection.execute("SET LOCAL ROLE payroll_app")
  end

  it "keeps the Tax and Website sets out of every Payroll set and rollback tool" do
    expect(RlsTables::PROTECTED_TABLES).not_to include(PROBE)
    expect(RlsTables::RLS_PROTECTED_TABLES).not_to include(PROBE)
    expect(RlsTables::RLS_ORG_PROTECTED_TABLES).not_to include(PROBE)
    expect(RlsEnforcement.ordered_tables).not_to include(PROBE)
    expect { RlsEnforcement.select_tables(PROBE) }.to raise_error(ArgumentError, /Not RLS-protected tables: #{PROBE}/)
    expect(RlsDatabase.table_status(connection).pluck("table")).not_to include(PROBE)
    expect(RlsDatabase.isolated_table_status(connection))
      .to contain_exactly(include("table" => PROBE, "installed" => true, "enabled" => true, "forced" => true, "policy" => true))
  end

  it "returns zero rows and refuses writes to Payroll with_company and as_system, even with the kill switch on" do
    enforce_as_runtime_role!
    seed_probes!

    TenantScope.with_company(company_a.id) do
      expect(visible_notes).to be_empty
      refused { insert_probe(org_a.id, "payroll-company") }
      expect(connection.exec_update("UPDATE #{PROBE} SET note = 'tampered'")).to eq(0)
    end
    TenantScope.as_system(reason: "Prove Payroll system mode can't read Tax rows") do
      expect(visible_notes).to be_empty
      refused { insert_probe(org_a.id, "payroll-system") }
      expect(connection.exec_delete("DELETE FROM #{PROBE}")).to eq(0)
    end

    enable_kill_switch!
    TenantScope.with_company(company_a.id) do
      expect(settings.values_at("app.current_company_id", "app.rls_mode")).to eq([ "", "system" ])
      expect(visible_notes).to be_empty
      refused { insert_probe(org_a.id, "kill-switch") }
    end
    # The kill switch relaxes the guard for Payroll tables only.
    expect { visible_notes }.to raise_error(TenantScope::MissingContextError, /#{PROBE}/)
    TenantScope.as_tax_system(reason: "Rows survive Payroll scopes", actor: "spec") { expect(visible_notes.size).to eq(7) }
  end

  it "isolates with_tax_staff to its organization without a company and fails Payroll tables closed" do
    seed_payroll!
    enforce_as_runtime_role!
    seed_probes!

    TenantScope.with_tax_staff(org_a.id) do
      expect(TenantScope.current).to have_attributes(company_id: nil, mode: "tax_staff")
      expect(settings).to include("app.current_company_id" => "", "app.rls_mode" => "",
        "app.current_organization_id" => org_a.id.to_s, "app.tax_scope" => "staff")
      expect(visible_notes).to eq(%w[a-client-hidden a-client-visible a-intake a-other-client a-staff])
      expect(insert_probe(org_a.id, "a-staff-new")).to be_present
      refused { insert_probe(org_b.id, "cross-org") }
      expect(connection.exec_update("UPDATE #{PROBE} SET note = 'tampered' WHERE organization_id = #{org_b.id}")).to eq(0)
      payroll_hidden("departments")
      payroll_hidden("organization_module_switches")
    end
    TenantScope.with_tax_staff(org_b.id) { expect(visible_notes).to eq(%w[b-intake b-staff]) }
    expect(settings.values).to all(eq(""))
  end

  it "isolates with_tax_portal and with_public_tax_intake to one client or submission" do
    seed_payroll!
    enforce_as_runtime_role!
    seed_probes!

    TenantScope.with_tax_portal(org_a.id, 11) do
      expect(visible_notes).to eq(%w[a-client-visible])
      refused { insert_probe(org_a.id, "portal-write", tax_client_id: 11, visible: true) }
      payroll_hidden("departments")
    end
    TenantScope.with_tax_portal(org_b.id, 11) { expect(visible_notes).to be_empty }

    TenantScope.with_public_tax_intake(org_a.id, submission_a) do
      expect(settings).to include("app.current_company_id" => "", "app.tax_scope" => "intake_write",
        "app.tax_intake_submission_id" => submission_a)
      expect(visible_notes).to eq(%w[a-intake])
      expect(insert_probe(org_a.id, "a-intake-upload", submission: submission_a)).to be_present
      refused { insert_probe(org_a.id, "other-submission", submission: submission_b) }
      refused { insert_probe(org_b.id, "other-org", submission: submission_a) }
      expect(connection.exec_update("UPDATE #{PROBE} SET note = 'tampered'")).to eq(0)
      payroll_hidden("departments")
    end
    TenantScope.with_public_tax_intake(org_b.id, submission_a) { expect(visible_notes).to be_empty }
  end

  it "requires a reason and actor for as_tax_system, which never sets a company and writes a Tax audit entry" do
    seed_payroll!
    enforce_as_runtime_role!
    seed_probes!
    calls = []
    allow(TaxAuditLog).to receive(:append!).and_wrap_original { |original, **args| calls << args; original.call(**args) }
    allow(Rails.logger).to receive(:info).and_call_original

    expect { TenantScope.as_tax_system(reason: "", actor: "spec") { } }.to raise_error(ArgumentError, /reason/)
    [ nil, "", "   " ].each do |actor|
      expect { TenantScope.as_tax_system(reason: "Valid", actor: actor) { } }.to raise_error(ArgumentError, /actor/)
    end
    TenantScope.as_tax_system(reason: "Backfill", actor: "job:spec") do
      expect(settings).to include("app.current_company_id" => "", "app.rls_mode" => "tax_system", "app.tax_scope" => "system",
        "app.current_organization_id" => "")
      expect(visible_notes.size).to eq(7)
      expect(insert_probe(org_b.id, "b-system")).to be_present
      # 'tax_system' is not Payroll's system mode: Payroll tables fail closed.
      payroll_hidden("departments")
      payroll_hidden("organization_module_switches")
    end
    expect(calls).to contain_exactly(include(reason: "Backfill", actor_type: "system", actor_label: "job:spec",
      event_category: "system_scope", action: "tax_system_scope", organization_id: nil))
    expect(TenantScope.current).to be_nil
    expect(Rails.logger).to have_received(:info).with(/"event":"tax_system_scope".*"reason":"Backfill"/)
    expect(settings.values).to all(eq(""))
  end

  it "refuses to mix Tax and Payroll scopes in either direction" do
    TenantScope.with_company(company_a.id) do
      expect { TenantScope.with_tax_staff(org_a.id) { } }.to raise_error(TenantScope::ConflictingContextError)
    end
    TenantScope.with_tax_staff(org_a.id) do
      TenantScope.with_tax_staff(org_a.id) { expect(TenantScope.current.mode).to eq("tax_staff") }
      expect { TenantScope.with_tax_staff(org_b.id) { } }.to raise_error(TenantScope::ConflictingContextError)
      expect { TenantScope.with_company(company_a.id) { } }.to raise_error(TenantScope::ConflictingContextError)
      expect { TenantScope.as_system(reason: "Nested") { } }.to raise_error(TenantScope::ConflictingContextError)
      allow(RlsContextGuard).to receive(:mode).and_return("off")
      expect { TenantScope.with_company(company_a.id) { } }.to raise_error(TenantScope::ConflictingContextError)
    end
  end

  it "reports unscoped Tax queries and never short-circuits Tax scopes while the guard is off" do
    expect { visible_notes }.to raise_error(TenantScope::MissingContextError, /rls_missing_context: #{PROBE}/)
    allow(RlsContextGuard).to receive(:mode).and_return("log")
    allow(Rails.logger).to receive(:warn).and_call_original
    visible_notes
    expect(Rails.logger).to have_received(:warn).with(/"event":"rls_missing_context".*"tables":\["#{PROBE}"\]/)

    enforce_as_runtime_role!
    seed_probes!
    allow(RlsContextGuard).to receive(:mode).and_return("off")
    expect(RlsDatabase).not_to receive(:bypass_enabled?)
    TenantScope.with_tax_staff(org_a.id) do
      expect(settings).to include("app.current_organization_id" => org_a.id.to_s, "app.tax_scope" => "staff")
      expect(visible_notes.size).to eq(5)
    end
    expect(settings.values).to all(eq(""))
    expect(visible_notes).to be_empty
    connection.send(:reset_tenant_settings)
    expect(settings.values).to all(eq(""))
  end

  it "reads organization runtime state inside with_tax_staff and refuses other organizations inside a scope" do
    TenantScope.with_company(company_a.id) do
      OrganizationEntitlement.create!(organization: org_a, effective_on: Date.new(2026, 12, 6), version: 1,
        enforcement_mode: "enforced", enabled_module_keys: %w[org.tax_practice], limits: { "custom_domain_limit" => 3 },
        reason: "Runtime state fixture")
      OrganizationModuleSwitch.create!(organization: org_a, key: OrganizationModuleSwitch::TAX_STAFF_SHARED_LOGIN_KEY,
        turned_on_at: Time.current, checks: {})
    end
    enforce_as_runtime_role!
    org_a_state = {
      "active_switch_keys" => [ OrganizationModuleSwitch::TAX_STAFF_SHARED_LOGIN_KEY ],
      "entitled_module_keys" => %w[org.tax_practice org.website], "enforcement_mode" => "enforced", "custom_domain_limit" => 3
    }
    org_b_state = { "active_switch_keys" => [], "entitled_module_keys" => [], "enforcement_mode" => "advisory", "custom_domain_limit" => nil }

    TenantScope.with_tax_staff(org_a.id) do
      expect(runtime_state(org_a.id)).to eq(org_a_state)
      expect(runtime_state(org_b.id)).to be_nil
      expect(runtime_state(0)).to be_nil
      expect(settings["app.current_company_id"]).to eq("")
    end
    TenantScope.with_company(company_a.id) do
      expect(runtime_state(org_a.id)).to eq(org_a_state)
      expect(runtime_state(org_b.id)).to be_nil
    end
    # Before any scope (pre-scope bootstrap) and in the system scopes, any organization.
    expect(runtime_state(org_b.id)).to eq(org_b_state)
    TenantScope.as_tax_system(reason: "Read another organization", actor: "spec") { expect(runtime_state(org_b.id)).to eq(org_b_state) }
    TenantScope.as_system(reason: "Read another organization") { expect(runtime_state(org_b.id)).to eq(org_b_state) }
  end

  it "matches PlatformEntitlements' implied organization modules" do
    expect(IsolatedTaxRlsRuntimeFunctions::IMPLIED_MODULES).to eq(
      PlatformModuleCatalog::MODULES.filter_map { |key, definition| [ key, definition[:implies] ] if definition[:implies] }.to_h
    )
    TenantScope.as_system(reason: "Compare SQL and Ruby entitlements") do
      [ nil, [], %w[org.firm_ops], %w[org.tax_practice], %w[org.website], %w[org.firm_ops org.tax_practice] ].each do |keys|
        organization = create(:organization)
        unless keys.nil?
          OrganizationEntitlement.create!(organization: organization, effective_on: Date.new(2026, 12, 6), version: 1,
            enforcement_mode: "advisory", enabled_module_keys: keys, reason: "Parity fixture")
        end
        expected = PlatformEntitlements.for_organization(organization).module_keys.sort
        expect(runtime_state(organization.id)["entitled_module_keys"]).to eq(expected), "keys #{keys.inspect}"
      end
    end
  end

  it "reads malformed or unset settings as NULL without raising" do
    readers = %w[app_try_company_id app_try_organization_id app_try_tax_client_id app_try_website_public_site_id]
    read = ->(name) { connection.select_value("SELECT #{name}()") }
    [ "", "not-a-number", "99999999999999999999", "-1", "0", "1e3" ].each do |value|
      IsolatedTaxRlsRuntimeFunctions::GUC_READERS.each_value do |setting, _type|
        connection.select_value("SELECT set_config(#{connection.quote(setting)}, #{connection.quote(value)}, true)")
      end
      readers.each { |name| expect(read.call(name)).to be_nil, "#{name} #{value.inspect}" }
      expect(read.call("app_try_tax_intake_submission_id")).to be_nil
    end
    connection.execute("RESET app.tax_intake_submission_id")
    connection.execute("RESET app.tax_scope")
    expect(read.call("app_try_tax_intake_submission_id")).to be_nil
    expect(read.call("app_try_tax_scope")).to be_nil
    connection.select_value("SELECT set_config('app.tax_intake_submission_id', 'not-a-uuid', true)")
    expect(read.call("app_try_tax_intake_submission_id")).to be_nil
    connection.select_value("SELECT set_config('app.tax_intake_submission_id', #{connection.quote(submission_a)}, true)")
    connection.select_value("SELECT set_config('app.current_organization_id', '42', true)")
    expect([ read.call("app_try_tax_intake_submission_id"), read.call("app_try_organization_id") ]).to eq([ submission_a, 42 ])
  end

  it "restores Tax settings after an exception or an aborted transaction inside the scope" do
    enforce_as_runtime_role!
    seed_probes!
    expect { TenantScope.with_tax_staff(org_a.id) { raise "boom" } }.to raise_error("boom")
    expect(settings.values).to all(eq(""))
    expect(TenantScope.current).to be_nil

    expect do
      connection.transaction(requires_new: true) do
        TenantScope.with_tax_portal(org_a.id, 11) { connection.execute("SELECT 1 / 0") }
      end
    end.to raise_error(ActiveRecord::StatementInvalid, /division by zero/)
    expect(settings.values).to all(eq(""))
    expect(visible_notes_unscoped_count).to eq(0)
    TenantScope.with_tax_staff(org_a.id) { expect(visible_notes.size).to eq(5) }
  end

  it "reports a Payroll table inside a Tax scope even after rls:disable and with the kill switch on" do
    seed_payroll!
    enforce_as_runtime_role!
    enable_kill_switch!
    # rls:disable's effect on one Payroll table, made by the owner.
    connection.execute("RESET ROLE")
    TenantScope.as_system(reason: "Disable one Payroll table's RLS") do
      connection.execute("ALTER TABLE departments NO FORCE ROW LEVEL SECURITY")
      connection.execute("ALTER TABLE departments DISABLE ROW LEVEL SECURITY")
    end
    connection.execute("SET LOCAL ROLE payroll_app")
    TenantScope.with_tax_staff(org_a.id) do
      expect { connection.select_value("SELECT count(*) FROM departments") }
        .to raise_error(TenantScope::MissingContextError, /rls_missing_context: departments/)
      allow(RlsContextGuard).to receive(:mode).and_return("log")
      allow(Rails.logger).to receive(:warn).and_call_original
      connection.select_value("SELECT count(*) FROM departments")
      expect(Rails.logger).to have_received(:warn).with(/"event":"rls_missing_context".*"tables":\["departments"\]/)
      expect(settings).to include("app.rls_mode" => "", "app.tax_scope" => "staff")
    end
  end

  it "never runs an unscoped Tax query in system mode while the kill switch is on" do
    enforce_as_runtime_role!
    seed_probes!
    enable_kill_switch!
    allow(RlsContextGuard).to receive(:mode).and_return("log")
    allow(Rails.logger).to receive(:warn).and_call_original
    row = connection.select_one("SELECT current_setting('app.rls_mode', true) AS mode, (SELECT count(*) FROM #{PROBE}) AS rows")
    expect(row).to eq("mode" => "", "rows" => 0)
    expect(Rails.logger).to have_received(:warn).with(/"event":"rls_missing_context".*"tables":\["#{PROBE}"\]/)
  end

  describe "verify_isolated_runtime!" do
    it "passes for the non-owner runtime role and caches the result" do
      enforce_as_runtime_role!
      expect(RlsDatabase.isolated_runtime_failures(connection)).to eq([])
      expect(RlsDatabase.verify_isolated_runtime!(connection)).to be(true)
      expect(RlsDatabase::ISOLATED_RUNTIME_CACHE.keys).to eq([ [ "payroll_app", ActiveRecord::Base.connection_pool.db_config.name ] ])

      as_owner { connection.execute("ALTER TABLE #{PROBE} NO FORCE ROW LEVEL SECURITY") }
      expect(RlsDatabase.verify_isolated_runtime!(connection)).to be(true)
      RlsDatabase.reset_isolated_runtime_cache!
      expect { RlsDatabase.verify_isolated_runtime!(connection) }
        .to raise_error(RlsDatabase::IsolatedRuntimeNotReadyError, /#{PROBE} must FORCE row level security/)
    end

    it "fails closed when a policy is dropped, a permissive policy is added or a policy's roles narrow" do
      enforce_as_runtime_role!
      as_owner { connection.execute("DROP POLICY tax_isolation ON #{PROBE}") }
      expect { RlsDatabase.verify_isolated_runtime!(connection) }
        .to raise_error(RlsDatabase::IsolatedRuntimeNotReadyError, /#{PROBE} policies differ/)

      RlsDatabase.reset_isolated_runtime_cache!
      as_owner do
        RlsDatabase.install_tax_policy!(connection, PROBE)
        connection.execute("CREATE POLICY open_reads ON #{PROBE} FOR SELECT USING (true)")
      end
      expect { RlsDatabase.verify_isolated_runtime!(connection) }
        .to raise_error(RlsDatabase::IsolatedRuntimeNotReadyError, /#{PROBE} policies differ/)

      RlsDatabase.reset_isolated_runtime_cache!
      as_owner do
        connection.execute("DROP POLICY open_reads ON #{PROBE}")
        connection.execute("ALTER POLICY tax_isolation ON #{PROBE} TO payroll_app")
      end
      expect(RlsDatabase.isolated_table_status(connection).first).to include("public_roles" => false, "policy" => false)
      expect { RlsDatabase.verify_isolated_runtime!(connection) }
        .to raise_error(RlsDatabase::IsolatedRuntimeNotReadyError, /#{PROBE} policies differ/)
    end

    it "fails closed for an owner or bypass runtime role" do
      expect(RlsDatabase.isolated_runtime_failures(connection)).to eq([])
      expect(RlsDatabase.isolated_runtime_failures(connection, require_runtime_role: true)).to include(
        "runtime role must be the non-superuser, non-bypass payroll_app role", "#{PROBE} is owned by the runtime role"
      )
      allow(Rails.env).to receive(:production?).and_return(true)
      allow(RlsConfiguration).to receive(:runtime_url).and_return(nil)
      expect { RlsDatabase.verify_isolated_runtime!(connection) }
        .to raise_error(RlsDatabase::IsolatedRuntimeNotReadyError, /require RLS_DATABASE_URL.*runtime role must be/)
    end

    it "fails closed when a SECURITY DEFINER function's ACL or configuration drifts" do
      enforce_as_runtime_role!
      signature = IsolatedTaxRlsRuntimeFunctions::RUNTIME_STATE_SIGNATURE
      as_owner { connection.execute("GRANT EXECUTE ON FUNCTION #{signature} TO PUBLIC") }
      expect { RlsDatabase.verify_isolated_runtime!(connection) }
        .to raise_error(RlsDatabase::IsolatedRuntimeNotReadyError, /#{Regexp.escape(signature)} SECURITY DEFINER/)

      as_owner do
        connection.execute("REVOKE EXECUTE ON FUNCTION #{signature} FROM PUBLIC")
        connection.execute("ALTER FUNCTION #{signature} RESET row_security")
      end
      expect(RlsDatabase.isolated_function_status(connection).fetch(signature)).to include("row_security_off" => false)
      expect(RlsDatabase.isolated_runtime_failures(connection)).to eq([ "#{signature} SECURITY DEFINER configuration or EXECUTE grants differ" ])
    end

    it "requires SELECT-only runtime access to a registered tax_audit_logs" do
      stub_const("RlsTables::RLS_TAX_PROTECTED_TABLES", [ PROBE, "tax_audit_logs" ].freeze)
      stub_const("RlsTables::RLS_TAX_POLICY_OPTIONS", { PROBE => PROBE_OPTIONS, "tax_audit_logs" => { staff: :select } }.freeze)
      enforce_as_runtime_role!
      expect(RlsDatabase.isolated_runtime_failures(connection)).to eq([])

      # A runtime role script that re-grants writes without the re-revoke.
      as_owner { connection.execute("GRANT INSERT, UPDATE, DELETE ON tax_audit_logs TO payroll_app") }
      expect(RlsDatabase.isolated_runtime_failures(connection)).to eq([ "payroll_app must hold SELECT only on tax_audit_logs" ])
      as_owner { connection.execute("REVOKE INSERT, UPDATE, DELETE, TRUNCATE ON tax_audit_logs FROM payroll_app") }
      expect(RlsDatabase.isolated_runtime_failures(connection)).to eq([])

      as_owner { connection.execute("GRANT INSERT ON tax_audit_logs TO PUBLIC") }
      expect(RlsDatabase.isolated_runtime_failures(connection)).to eq([ "payroll_app must hold SELECT only on tax_audit_logs" ])
      as_owner do
        connection.execute("REVOKE INSERT ON tax_audit_logs FROM PUBLIC")
        connection.execute("REVOKE SELECT ON tax_audit_logs FROM payroll_app")
      end
      expect(RlsDatabase.isolated_runtime_failures(connection)).to eq([ "payroll_app must hold SELECT only on tax_audit_logs" ])
      # An owner-connected local database only needs payroll_app not to write.
      expect(RlsDatabase.isolated_runtime_failures(connection, require_runtime_role: false)).to eq([])
      expect(RlsDatabase.isolated_table_status(connection).find { |row| row["table"] == "tax_audit_logs" }["policies"])
        .to eq(%w[tax_isolation:*:restrictive tax_staff_select:r:permissive tax_system:*:permissive])
    end
  end
end
