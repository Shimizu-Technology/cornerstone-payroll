# frozen_string_literal: true

require "rails_helper"

# p2.04 (#971): the Tax Client Master and service catalog tables are isolated
# Tax tables, proven under the real non-owner payroll_app role: invisible to
# every Payroll scope, pinned to one organization by composite foreign keys
# and triggers, with at most one primary contact per client and one protected
# internal client per organization.
RSpec.describe "Tax Client Master database guards", :rls do
  include EnforcedRlsHelpers

  let(:tables) { TaxClientMasterGuards::TABLES }

  let(:connection) { ActiveRecord::Base.connection }
  let!(:org_a) { create(:organization) }
  let!(:org_b) { create(:organization) }
  let!(:company_a) { create(:company, organization: org_a) }
  let!(:company_b) { create(:company, organization: org_b) }
  let!(:archiver) { create(:user, organization: org_a, company: nil, role: :tax_only) }

  before do
    allow(RlsContextGuard).to receive(:mode).and_return("raise")
    RlsDatabase.reset_isolated_runtime_cache!
  end

  after { RlsDatabase.reset_isolated_runtime_cache! }

  def refused(pattern)
    expect { connection.transaction(requires_new: true) { yield } }.to raise_error(ActiveRecord::StatementInvalid, pattern)
  end

  # One row in every table for an organization.
  def seed!(organization, label)
    TenantScope.with_tax_staff(organization.id) do
      client = TaxClient.create!(organization: organization, first_name: label, last_name: "Sample",
        email: "#{label.downcase}@example.test", date_of_birth: "1975-03-04")
      client.contacts.create!(organization: organization, first_name: label, last_name: "Contact", is_primary: true)
      client.dependents.create!(organization: organization, name: "#{label} Child", date_of_birth: "2014-05-06")
      type = PracticeServiceType.create!(organization: organization, name: "#{label} service")
      type.tasks.create!(organization: organization, name: "#{label} task")
      client.client_service_types.create!(organization: organization, practice_service_type: type)
      { client: client, type: type }
    end
  end

  def counts
    tables.to_h { |table| [ table, connection.select_value("SELECT count(*) FROM #{table}") ] }
  end

  it "registers every table and both functions as isolated Tax objects, outside every Payroll set" do
    expect(RlsTables::RLS_TAX_PROTECTED_TABLES).to include(*tables)
    expect(RlsTables::ISOLATED_PROTECTED_TABLES).to include(*tables)
    expect(RlsTables::PROTECTED_TABLES & tables).to be_empty
    expect(RlsTables::RLS_ORG_PROTECTED_TABLES & tables).to be_empty
    expect(RlsDatabase.table_status(connection).pluck("table") & tables).to be_empty
    status = RlsDatabase.isolated_table_status(connection).select { |row| tables.include?(row["table"]) }
    expect(status.size).to eq(tables.size)
    expect(status).to all(include("installed" => true, "enabled" => true, "forced" => true, "policy" => true))
    # p3.03 (#984): the portal reads only its own client row.
    expect(status.to_h { |row| [ row["table"], row["policies"] ] }).to eq(tables.to_h do |table|
      portal = table == "tax_clients" ? %w[tax_portal_select:r:permissive] : []
      [ table, (%w[tax_isolation:*:restrictive tax_staff:*:permissive tax_system:*:permissive] + portal).sort ]
    end)
    [ TaxClientMasterGuards::EMAIL_MATCH_SIGNATURE, TaxClientMasterGuards::COMPANY_LINKS_SIGNATURE ].each do |signature|
      expect(RlsDatabase::ISOLATED_SECURITY_DEFINER_FUNCTIONS).to include(signature => "s")
      expect(RlsDatabase.isolated_function_status(connection).fetch(signature)).to include(
        "installed" => true, "security_definer" => true, "search_path_pinned" => true, "row_security_off" => true,
        "public_can_execute" => false, "grant_option_granted" => false
      )
    end
    expect(DatabaseIntegrity.verify!(connection)).to be(true)
    expect(File.read(Rails.root.join("db/rls_runtime_role.sql")))
      .to include("GRANT EXECUTE ON FUNCTION #{TaxClientMasterGuards::EMAIL_MATCH_SIGNATURE} TO payroll_app")
      .and include("GRANT EXECUTE ON FUNCTION #{TaxClientMasterGuards::COMPANY_LINKS_SIGNATURE} TO payroll_app")
  end

  it "passes every runtime verifier as payroll_app and hides every row from Payroll scopes" do
    enforce_as_runtime_role!
    expect(RlsDatabase.verify_isolated_runtime!(connection)).to be(true)
    expect(RlsDatabase.verify_runtime!(connection)).to be(true)
    expect(RlsDatabase.audit_logs_append_only_ready?(connection)).to be(true)

    seeded = seed!(org_a, "Alpha")
    seed!(org_b, "Bravo")

    TenantScope.with_tax_staff(org_a.id) do
      expect(counts.values).to all(eq(1))
      expect(TaxClient.pluck(:first_name)).to eq([ "Alpha" ])
    end
    # The portal sees only its own client row (p3.03, #984), read-only.
    TenantScope.with_tax_portal(org_a.id, seeded[:client].id) do
      expect(counts).to eq(tables.to_h { |table| [ table, table == "tax_clients" ? 1 : 0 ] })
      expect(TaxClient.pluck(:first_name)).to eq([ "Alpha" ])
      expect(connection.exec_update("UPDATE tax_clients SET comments = 'tampered'")).to eq(0)
    end
    TenantScope.with_tax_staff(org_a.id) do
      TaxClient.where(id: seeded[:client].id).update_all(archived_at: Time.current, archived_by_id: archiver.id)
    end
    TenantScope.with_tax_portal(org_a.id, seeded[:client].id) { expect(counts.values).to all(eq(0)) }
    TenantScope.with_company(company_a.id) do
      expect(counts.values).to all(eq(0))
      refused(/row-level security/) do
        connection.execute("INSERT INTO practice_service_types (organization_id, name, created_at, updated_at) " \
          "VALUES (#{org_a.id}, 'Planted', now(), now())")
      end
      expect(connection.exec_update("UPDATE tax_clients SET comments = 'tampered'")).to eq(0)
      expect(connection.exec_delete("DELETE FROM tax_client_contacts")).to eq(0)
    end
    TenantScope.as_system(reason: "Prove Payroll system mode can't see Tax clients") do
      expect(counts.values).to all(eq(0))
    end
    expect { TaxClient.count }.to raise_error(TenantScope::MissingContextError, /tax_clients/)
    TenantScope.as_tax_system(reason: "Count every organization's Tax clients", actor: "spec") do
      expect(counts.values).to all(eq(2))
    end
  end

  it "refuses cross-organization references and organization moves, even in the Tax system scope" do
    enforce_as_runtime_role!
    a = seed!(org_a, "Alpha")
    b = seed!(org_b, "Bravo")

    TenantScope.as_tax_system(reason: "Prove composite tenant keys", actor: "spec") do
      refused(/fk_tax_client_contacts_tax_client_tenant/) do
        connection.execute("INSERT INTO tax_client_contacts (organization_id, tax_client_id, first_name, last_name, " \
          "created_at, updated_at) VALUES (#{org_a.id}, #{b[:client].id}, 'X', 'Y', now(), now())")
      end
      refused(/fk_tax_dependents_tax_client_tenant/) do
        connection.execute("INSERT INTO tax_dependents (organization_id, tax_client_id, name, created_at, updated_at) " \
          "VALUES (#{org_a.id}, #{b[:client].id}, 'X', now(), now())")
      end
      refused(/fk_practice_service_tasks_practice_service_type_tenant/) do
        connection.execute("INSERT INTO practice_service_tasks (organization_id, practice_service_type_id, name, " \
          "created_at, updated_at) VALUES (#{org_a.id}, #{b[:type].id}, 'X', now(), now())")
      end
      refused(/fk_tax_client_service_types_practice_service_type_tenant/) do
        connection.execute("INSERT INTO tax_client_service_types (organization_id, tax_client_id, practice_service_type_id, " \
          "created_at, updated_at) VALUES (#{org_a.id}, #{a[:client].id}, #{b[:type].id}, now(), now())")
      end
      # Only a business client links, in every scope (#974).
      refused(/fk_tax_clients_linked_company_tenant/) do
        connection.execute("UPDATE tax_clients SET client_type = 'business', business_name = 'Alpha Holdings', " \
          "linked_company_id = #{company_b.id} WHERE id = #{a[:client].id}")
      end
      tables.each do |table|
        refused(/never move to another organization/) do
          connection.execute("UPDATE #{table} SET organization_id = #{org_b.id} WHERE organization_id = #{org_a.id}")
        end
      end
    end
  end

  it "keeps at most one primary contact per client and one protected internal client per organization" do
    archiver = create(:user, organization: org_a, company: company_a, role: :org_admin)
    enforce_as_runtime_role!
    a = seed!(org_a, "Alpha")

    TenantScope.with_tax_staff(org_a.id) do
      refused(/idx_tax_client_contacts_one_primary/) do
        TaxClientContact.create!(organization: org_a, tax_client: a[:client], first_name: "Second", last_name: "Primary",
          is_primary: true)
      end
      internal = TaxClient.ensure_internal!(org_a)
      expect(TaxClient.ensure_internal!(org_a)).to eq(internal)
      refused(/idx_tax_clients_one_internal_per_organization/) do
        connection.execute("INSERT INTO tax_clients (organization_id, client_type, business_name, system_kind, created_at, " \
          "updated_at) VALUES (#{org_a.id}, 'business', 'Second internal', 'internal', now(), now())")
      end
      refused(/tax_clients_internal_not_archived/) do
        connection.execute("UPDATE tax_clients SET archived_at = now(), archived_by_id = #{archiver.id} WHERE id = #{internal.id}")
      end
      refused(/system_kind is set at creation/) do
        connection.execute("UPDATE tax_clients SET system_kind = NULL WHERE id = #{internal.id}")
      end
      refused(/system_kind is set at creation/) do
        connection.execute("UPDATE tax_clients SET system_kind = 'internal' WHERE id = #{a[:client].id}")
      end
      refused(/name and type cannot be changed/) do
        connection.execute("UPDATE tax_clients SET business_name = 'Renamed' WHERE id = #{internal.id}")
      end
      refused(/name and type cannot be changed/) do
        connection.execute("UPDATE tax_clients SET client_type = 'individual', first_name = 'A', last_name = 'B' " \
          "WHERE id = #{internal.id}")
      end
      expect(connection.exec_update("UPDATE tax_clients SET comments = 'Office work' WHERE id = #{internal.id}")).to eq(1)
      refused(/internal firm client cannot be deleted/) do
        connection.execute("DELETE FROM tax_clients WHERE id = #{internal.id}")
      end
      expect(internal.reload).to have_attributes(system_kind: "internal", archived_at: nil)
    end
  end

  it "stores dates of birth and bank numbers only as ciphertext" do
    a = seed!(org_a, "Alpha")
    TenantScope.with_tax_staff(org_a.id) do
      a[:client].update!(bank_routing_number: "011000015", bank_account_number: "987654321")
      raw = connection.select_one("SELECT date_of_birth, bank_routing_number, bank_account_number FROM tax_clients")
      expect(raw.values).to all(be_present)
      expect(raw.values.join).not_to include("1975-03-04", "011000015", "987654321")
      expect(connection.select_value("SELECT date_of_birth FROM tax_dependents")).not_to include("2014-05-06")
      expect(a[:client].reload.bank_account_number).to eq("987654321")
    end
  end

  it "matches an intake email to only the client id, and answers company links only in a matching scope" do
    enforce_as_runtime_role!
    a = seed!(org_a, "Alpha")
    seed!(org_b, "Bravo")
    match = ->(org, email) { connection.select_value("SELECT tax_intake_match_email_digest(#{org.id}, #{connection.quote(email)})") }
    links = ->(company) { connection.select_value("SELECT company_has_tax_or_website_links(#{company.id})") }

    expect(match.call(org_a, " ALPHA@example.test ")).to eq(a[:client].id)
    expect(match.call(org_a, "bravo@example.test")).to be_nil
    expect(match.call(org_a, "")).to be_nil
    TenantScope.with_tax_staff(org_b.id) { expect(match.call(org_a, "alpha@example.test")).to be_nil }
    TenantScope.with_public_tax_intake(org_a.id, SecureRandom.uuid) do
      expect(match.call(org_a, "alpha@example.test")).to eq(a[:client].id)
    end
    TenantScope.with_tax_staff(org_a.id) { expect(match.call(org_a, "alpha@example.test")).to eq(a[:client].id) }
    TenantScope.as_tax_system(reason: "Match an intake email", actor: "spec") do
      expect(match.call(org_a, "alpha@example.test")).to eq(a[:client].id)
    end
    # Only Tax callers get an answer: never a Payroll scope, a Website system
    # scope or a Tax portal scope.
    TenantScope.with_company(company_a.id) { expect(match.call(org_a, "alpha@example.test")).to be_nil }
    TenantScope.as_system(reason: "Prove Payroll system mode gets no taxpayer match") do
      expect(match.call(org_a, "alpha@example.test")).to be_nil
    end
    TenantScope.with_tax_portal(org_a.id, a[:client].id) { expect(match.call(org_a, "alpha@example.test")).to be_nil }
    connection.transaction(requires_new: true) do
      connection.execute("SET LOCAL app.rls_mode = 'website_system'")
      expect(match.call(org_a, "alpha@example.test")).to be_nil
      raise ActiveRecord::Rollback
    end
    # The lookup repeats the partial index's predicate and expression, so
    # idx_tax_clients_org_email can serve it.
    body = connection.select_value("SELECT prosrc FROM pg_proc WHERE oid = to_regprocedure(" \
      "#{connection.quote(TaxClientMasterGuards::EMAIL_MATCH_SIGNATURE)})")
    expect(body).to include("c.email IS NOT NULL", "lower(btrim(c.email))")
    expect(connection.select_value("SELECT pg_get_indexdef('idx_tax_clients_org_email'::regclass)"))
      .to include("lower(btrim((email)::text))", "WHERE (email IS NOT NULL)")

    expect(links.call(company_a)).to be(false)
    TenantScope.as_tax_system(reason: "Link a spec client to its company", actor: "spec") do
      connection.execute("UPDATE tax_clients SET client_type = 'business', business_name = 'Alpha Holdings', " \
        "linked_company_id = #{company_a.id} WHERE id = #{a[:client].id}")
    end
    expect(links.call(company_a)).to be(true)
    expect(links.call(company_b)).to be(false)
    TenantScope.as_system(reason: "Transfer blocker check") { expect(links.call(company_a)).to be(true) }
    TenantScope.with_company(company_b.id) { expect(links.call(company_a)).to be(false) }
    TenantScope.with_company(company_a.id) { expect(links.call(company_a)).to be(true) }
  end
end
