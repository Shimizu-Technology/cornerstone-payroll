# frozen_string_literal: true

require "rails_helper"

# p4.02 (#994): the legacy Tax ID crosswalk is an isolated Tax table, proven
# under the real non-owner payroll_app role. Only an organization's Tax staff
# scope and the audited Tax system scope see or write it; Payroll's
# with_company and as_system, the kill switch and rls:disable never open it;
# and an entry never changes once recorded.
RSpec.describe "Legacy Tax ID crosswalk database guards", :rls do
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

  def refused(pattern = /row-level security|legacy_tax_id_mapping_guarded|rows never move/)
    expect { connection.transaction(requires_new: true) { yield } }.to raise_error(ActiveRecord::StatementInvalid, pattern)
  end

  def insert_sql(organization_id, legacy_id, native_id = legacy_id + 1000, entity_type: "tax_client")
    "INSERT INTO legacy_tax_id_mappings (organization_id, entity_type, legacy_id, native_id, created_at, updated_at) " \
      "VALUES (#{organization_id}, '#{entity_type}', #{legacy_id}, #{native_id}, now(), now())"
  end

  def legacy_ids
    connection.select_values("SELECT legacy_id FROM legacy_tax_id_mappings ORDER BY legacy_id")
  end

  def seed!
    TenantScope.as_tax_system(reason: "Seed crosswalk entries", actor: "spec") do
      [ [ org_a, 1 ], [ org_a, 2 ], [ org_b, 3 ] ].each do |organization, legacy_id|
        LegacyTaxIdMapping.create!(organization: organization, entity_type: "tax_client", legacy_id: legacy_id, native_id: legacy_id + 100)
      end
    end
  end

  def enable_kill_switch!
    allow(RlsConfiguration).to receive(:runtime_url).and_return("postgres://localhost/test")
    stub_const("RlsDatabase::SWITCH_CACHE", Concurrent::AtomicReference.new)
    connection.execute("RESET ROLE")
    TenantScope.as_tax_system(reason: "Turn the kill switch on", actor: "spec") do
      connection.execute("UPDATE rls_admin.rls_kill_switch SET bypass_enabled = true WHERE singleton")
    end
    connection.execute("SET LOCAL ROLE payroll_app")
    expect(RlsDatabase.bypass_enabled?(connection)).to be(true)
  end

  it "registers the table as an isolated Tax table (Payroll PROTECTED_TABLES=EXPECTED_PAYROLL_RLS_TABLES, Tax=27, Website=7, ISO_FUNCS=11)" do
    expect(RlsTables::RLS_TAX_PROTECTED_TABLES).to include("legacy_tax_id_mappings")
    expect(RlsTables::PROTECTED_TABLES).not_to include("legacy_tax_id_mappings")
    expect(RlsTables::ISOLATED_PROTECTED_TABLES).to include("legacy_tax_id_mappings")
    expect(RlsTables::PROTECTED_TABLES.size).to eq(EXPECTED_PAYROLL_RLS_TABLES)
    expect(RlsTables::RLS_TAX_PROTECTED_TABLES.size).to eq(28)
    expect(RlsTables::RLS_WEBSITE_PROTECTED_TABLES.size).to eq(7)
    expect(RlsDatabase::ISOLATED_SECURITY_DEFINER_FUNCTIONS.size).to eq(11)
    status = RlsDatabase.isolated_table_status(connection).find { |row| row["table"] == "legacy_tax_id_mappings" }
    expect(status).to include("installed" => true, "enabled" => true, "forced" => true, "policy" => true,
      "policies" => %w[tax_isolation:*:restrictive tax_staff:*:permissive tax_system:*:permissive])
    expect(DatabaseIntegrity.verify!(connection)).to be(true)
    expect(DatabaseIntegrity::FUNCTION_ATTRIBUTES).to include(LegacyTaxIdMappingGuards::GUARD_FUNCTION_NAME)
  end

  it "isolates the crosswalk to the organization's Tax staff and the Tax system scope as payroll_app" do
    seed!
    enforce_as_runtime_role!
    expect(RlsDatabase.verify_isolated_runtime!(connection)).to be(true)

    TenantScope.with_tax_staff(org_a.id) do
      expect(legacy_ids).to eq([ 1, 2 ])
      connection.execute(insert_sql(org_a.id, 4))
      refused { connection.execute(insert_sql(org_b.id, 5)) }
      expect(connection.exec_update("UPDATE legacy_tax_id_mappings SET updated_at = now() WHERE organization_id = #{org_b.id}")).to eq(0)
      expect(connection.exec_delete("DELETE FROM legacy_tax_id_mappings WHERE organization_id = #{org_b.id}")).to eq(0)
    end
    TenantScope.with_tax_staff(org_b.id) { expect(legacy_ids).to eq([ 3 ]) }
    TenantScope.with_company(company_a.id) do
      expect(legacy_ids).to be_empty
      refused { connection.execute(insert_sql(org_a.id, 6)) }
      expect(connection.exec_delete("DELETE FROM legacy_tax_id_mappings")).to eq(0)
    end
    TenantScope.as_system(reason: "Prove Payroll system mode can't see the crosswalk") do
      expect(legacy_ids).to be_empty
      refused { connection.execute(insert_sql(org_a.id, 7)) }
    end
    expect { LegacyTaxIdMapping.count }.to raise_error(TenantScope::MissingContextError, /legacy_tax_id_mappings/)
    TenantScope.as_tax_system(reason: "Read every crosswalk entry", actor: "spec") { expect(legacy_ids).to eq([ 1, 2, 3, 4 ]) }

    enable_kill_switch!
    TenantScope.with_company(company_a.id) do
      expect(legacy_ids).to be_empty
      refused { connection.execute(insert_sql(org_a.id, 8)) }
    end
    TenantScope.as_system(reason: "Kill switch never opens the crosswalk") { expect(legacy_ids).to be_empty }
    TenantScope.with_tax_staff(org_a.id) { expect(legacy_ids).to eq([ 1, 2, 4 ]) }
  end

  it "stays enabled and forced after rls:disable turns off every Payroll table" do
    seed!
    enforce_as_runtime_role!
    connection.execute("RESET ROLE")
    enforced = connection.select_values(<<~SQL)
      SELECT c.relname FROM pg_class c JOIN pg_namespace n ON n.oid = c.relnamespace
      WHERE n.nspname = 'public' AND (c.relrowsecurity OR c.relforcerowsecurity)
    SQL
    # rls:disable's own selection: the enforced tables that are Payroll's.
    pending = enforced & RlsTables::PROTECTED_TABLES.to_a
    expect(enforced).to include("legacy_tax_id_mappings")
    expect(pending).not_to include("legacy_tax_id_mappings")
    TenantScope.as_system(reason: "Rehearse rls:disable") do
      pending.each do |table|
        connection.execute("ALTER TABLE public.#{connection.quote_table_name(table)} NO FORCE ROW LEVEL SECURITY")
        connection.execute("ALTER TABLE public.#{connection.quote_table_name(table)} DISABLE ROW LEVEL SECURITY")
      end
    end
    connection.execute("SET LOCAL ROLE payroll_app")

    expect(RlsDatabase.isolated_table_status(connection).find { |row| row["table"] == "legacy_tax_id_mappings" })
      .to include("enabled" => true, "forced" => true, "policy" => true)
    TenantScope.with_company(company_a.id) do
      expect(legacy_ids).to be_empty
      refused { connection.execute(insert_sql(org_a.id, 9)) }
    end
    TenantScope.with_tax_staff(org_a.id) { expect(legacy_ids).to eq([ 1, 2 ]) }
  end

  it "never changes a recorded entry and keeps legacy and native IDs unique per organization and type" do
    seed!
    enforce_as_runtime_role!

    TenantScope.as_tax_system(reason: "Prove the crosswalk guard", actor: "spec") do
      refused { connection.execute("UPDATE legacy_tax_id_mappings SET native_id = 999 WHERE legacy_id = 1") }
      refused { connection.execute("UPDATE legacy_tax_id_mappings SET legacy_id = 999 WHERE legacy_id = 1") }
      refused { connection.execute("UPDATE legacy_tax_id_mappings SET entity_type = 'tax_return' WHERE legacy_id = 1") }
      refused { connection.execute("UPDATE legacy_tax_id_mappings SET organization_id = #{org_b.id} WHERE legacy_id = 1") }
      refused(/legacy_tax_id_mappings_entity_type_check/) { connection.execute(insert_sql(org_a.id, 10, entity_type: "invoice")) }
      refused(/legacy_tax_id_mappings_legacy_id_check/) { connection.execute(insert_sql(org_a.id, 0, 5)) }
      refused(/idx_legacy_tax_id_mappings_legacy/) { connection.execute(insert_sql(org_a.id, 1, 5000)) }
      refused(/idx_legacy_tax_id_mappings_native_unique/) { connection.execute(insert_sql(org_a.id, 11, 101)) }
      # Two legacy logins may map to one Payroll user.
      connection.execute(insert_sql(org_a.id, 12, 77, entity_type: "tax_user"))
      connection.execute(insert_sql(org_a.id, 13, 77, entity_type: "tax_user"))
      # The same legacy ID is a different row in another organization or type.
      connection.execute(insert_sql(org_b.id, 1, 5001))
      connection.execute(insert_sql(org_a.id, 1, 5002, entity_type: "tax_return"))
      expect(connection.exec_delete("DELETE FROM legacy_tax_id_mappings WHERE legacy_id = 2 AND organization_id = #{org_a.id}")).to eq(1)

      mapping = LegacyTaxIdMapping.for_organization(org_a).find_by!(entity_type: "tax_client", legacy_id: 1)
      expect(LegacyTaxIdMapping.native_ids(org_a, "tax_client")).to eq(1 => 101)
      duplicate = LegacyTaxIdMapping.new(organization: org_a, entity_type: "tax_client", legacy_id: 1, native_id: 7)
      expect(duplicate).not_to be_valid
      expect(duplicate.errors.attribute_names).to include(:legacy_id)
      expect(LegacyTaxIdMapping.new(organization: org_a, entity_type: "tax_user", legacy_id: 14, native_id: 77)).to be_valid
      expect(LegacyTaxIdMapping.new(organization: org_a, entity_type: "invoice", legacy_id: 15, native_id: 1)).not_to be_valid
      expect { mapping.update!(native_id: 555) }.to raise_error(ActiveRecord::ActiveRecordError)
    end
  end
end
