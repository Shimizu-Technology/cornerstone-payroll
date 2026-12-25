# frozen_string_literal: true

require "rails_helper"

# p2.10 (#978): Tax transmittals, Tax Practice settings and notifications are
# isolated Tax tables, proven under the real non-owner payroll_app role:
# invisible to every Payroll scope (the kill switch included), pinned to one
# organization and one client, with the transmittal lifecycle and legacy
# provenance enforced in SQL.
RSpec.describe "Tax transmittal, settings and notification database guards", :rls do
  include EnforcedRlsHelpers

  let(:connection) { ActiveRecord::Base.connection }
  let!(:org_a) { create(:organization) }
  let!(:org_b) { create(:organization) }
  let!(:company_a) { create(:company, organization: org_a) }
  let!(:staff_a) { create(:user, organization: org_a, company: nil, role: :tax_only) }
  let(:tables) { TaxTransmittalGuards::TABLES }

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

  def enable_kill_switch!
    allow(RlsConfiguration).to receive(:runtime_url).and_return("postgres://localhost/test")
    stub_const("RlsDatabase::SWITCH_CACHE", Concurrent::AtomicReference.new)
    as_owner { connection.execute("UPDATE rls_admin.rls_kill_switch SET bypass_enabled = true WHERE singleton") }
    expect(RlsDatabase.bypass_enabled?(connection)).to be(true)
  end

  # A client, a return, a sent transmittal for it, settings and a notification.
  def seed!(organization, label)
    TenantScope.with_tax_staff(organization.id) do
      client = TaxClient.create!(organization: organization, first_name: label, last_name: "Sample")
      tax_return = TaxReturn.create!(organization: organization, tax_client: client, tax_year: 2026)
      transmittal = TaxTransmittal.create_numbered!({ tax_client: client, tax_return: tax_return,
        items: [ { kind: "document", title: "#{label} W-2 copy" } ] }, organization: organization)
      notification = TaxPracticeNotification.create!(organization: organization, tax_transmittal: transmittal,
        kind: "general", subject: "#{label} note")
      { client: client, tax_return: tax_return, transmittal: transmittal, notification: notification }
    end
  end

  def counts
    tables.to_h { |table| [ table, connection.select_value("SELECT count(*) FROM #{table}") ] }
  end

  it "registers the three tables and guards as isolated Tax objects, outside every Payroll set" do
    expect(RlsTables::RLS_TAX_PROTECTED_TABLES).to include(*tables)
    expect(RlsTables::RLS_TAX_PROTECTED_TABLES.size).to eq(28)
    expect(RlsTables::PROTECTED_TABLES.size).to eq(EXPECTED_PAYROLL_RLS_TABLES)
    expect(RlsTables::RLS_WEBSITE_PROTECTED_TABLES.size).to eq(7)
    expect(RlsDatabase::ISOLATED_SECURITY_DEFINER_FUNCTIONS.size).to eq(11)
    expect(RlsTables::PROTECTED_TABLES & tables).to be_empty
    expect(RlsTables::RLS_ORG_PROTECTED_TABLES & tables).to be_empty
    expect(RlsDatabase.table_status(connection).pluck("table") & tables).to be_empty
    status = RlsDatabase.isolated_table_status(connection).select { |row| tables.include?(row["table"]) }
    expect(status.size).to eq(3)
    expect(status).to all(include("installed" => true, "enabled" => true, "forced" => true, "policy" => true,
      "policies" => %w[tax_isolation:*:restrictive tax_staff:*:permissive tax_system:*:permissive]))
    expect(DatabaseIntegrity.verify!(connection)).to be(true)
    TaxTransmittalGuards::FUNCTION_NAMES.each do |name|
      expect(DatabaseIntegrity::FUNCTION_ATTRIBUTES.fetch(name)).to eq(TaxTransmittalGuards::TRIGGER_FUNCTION_ATTRIBUTES)
    end
  end

  it "passes every runtime verifier as payroll_app and hides every row from Payroll scopes, kill switch included" do
    enforce_as_runtime_role!
    expect(RlsDatabase.verify_isolated_runtime!(connection)).to be(true)
    expect(RlsDatabase.verify_runtime!(connection)).to be(true)

    seeded = seed!(org_a, "Alpha")
    seed!(org_b, "Bravo")

    TenantScope.with_tax_staff(org_a.id) do
      expect(counts).to eq("tax_practice_settings" => 1, "tax_transmittals" => 1, "tax_practice_notifications" => 1)
    end
    TenantScope.with_tax_portal(org_a.id, seeded[:client].id) { expect(counts.values).to all(eq(0)) }
    TenantScope.with_company(company_a.id) do
      expect(counts.values).to all(eq(0))
      refused(/row-level security/) do
        connection.execute("INSERT INTO tax_practice_settings (organization_id, created_at, updated_at) " \
          "VALUES (#{org_b.id}, now(), now())")
      end
      expect(connection.exec_update("UPDATE tax_transmittals SET notes = 'tampered'")).to eq(0)
      expect(connection.exec_delete("DELETE FROM tax_practice_notifications")).to eq(0)
    end
    TenantScope.as_system(reason: "Prove Payroll system mode can't see Tax transmittals") do
      expect(counts.values).to all(eq(0))
    end
    expect { TaxTransmittal.count }.to raise_error(TenantScope::MissingContextError, /tax_transmittals/)

    enable_kill_switch!
    TenantScope.with_company(company_a.id) { expect(counts.values).to all(eq(0)) }
    TenantScope.as_tax_system(reason: "Rows survive Payroll scopes", actor: "spec") do
      expect(counts).to eq("tax_practice_settings" => 2, "tax_transmittals" => 2, "tax_practice_notifications" => 2)
    end
  end

  it "refuses another client's or organization's return and transmittal, and organization moves, even as the Tax system" do
    enforce_as_runtime_role!
    a = seed!(org_a, "Alpha")
    b = seed!(org_b, "Bravo")
    other_client = TenantScope.with_tax_staff(org_a.id) do
      TaxClient.create!(organization: org_a, first_name: "Other", last_name: "Sample")
    end
    staff_b = create(:user, organization: org_b, company: nil, role: :tax_only)

    TenantScope.as_tax_system(reason: "Prove composite client keys", actor: "spec") do
      insert = ->(client_id, return_id, number) do
        connection.execute("INSERT INTO tax_transmittals (organization_id, tax_client_id, tax_return_id, transmittal_number, " \
          "transmittal_date, created_at, updated_at) VALUES (#{org_a.id}, #{client_id}, #{return_id}, '#{number}', " \
          "current_date, now(), now())")
      end
      refused(/fk_tax_transmittals_tax_client_tenant/) { insert.call(b[:client].id, "NULL", "X-1") }
      # Same organization, another client's return.
      refused(/fk_tax_transmittals_tax_return_client/) { insert.call(other_client.id, a[:tax_return].id, "X-2") }
      refused(/fk_tax_transmittals_tax_return_client/) { insert.call(a[:client].id, b[:tax_return].id, "X-3") }
      refused(/idx_tax_transmittals_org_number/) { insert.call(a[:client].id, "NULL", a[:transmittal].transmittal_number) }
      refused(/tax_transmittals_number_check/) { insert.call(a[:client].id, "NULL", "../etc") }
      refused(/fk_tax_transmittals_created_by_tenant/) do
        connection.execute("UPDATE tax_transmittals SET created_by_id = #{staff_b.id} WHERE id = #{a[:transmittal].id}")
      end
      refused(/fk_tax_practice_notifications_tax_transmittal_client/) do
        connection.execute("INSERT INTO tax_practice_notifications (organization_id, tax_client_id, tax_transmittal_id, kind, " \
          "subject, created_at, updated_at) VALUES (#{org_a.id}, #{other_client.id}, #{a[:transmittal].id}, 'general', 'x', now(), now())")
      end
      refused(/tax_practice_notifications_client_required/) do
        connection.execute("INSERT INTO tax_practice_notifications (organization_id, tax_return_id, kind, subject, created_at, " \
          "updated_at) VALUES (#{org_a.id}, #{a[:tax_return].id}, 'general', 'x', now(), now())")
      end
      refused(/idx_tax_practice_settings_on_organization_id|index_tax_practice_settings_on_organization_id/) do
        connection.execute("INSERT INTO tax_practice_settings (organization_id, created_at, updated_at) VALUES (#{org_a.id}, now(), now())")
      end
      tables.each do |table|
        refused(/never move to another organization/) do
          connection.execute("UPDATE #{table} SET organization_id = #{org_b.id} WHERE organization_id = #{org_a.id}")
        end
      end
    end
  end

  it "keeps a transmittal's client and number, moves its status forward only and freezes it once sent" do
    enforce_as_runtime_role!
    a = seed!(org_a, "Alpha")
    id = a[:transmittal].id

    TenantScope.with_tax_staff(org_a.id) do
      refused(/tax_transmittal_lifecycle: a transmittal keeps its client and number/, error: PG::CheckViolation) do
        connection.execute("UPDATE tax_transmittals SET transmittal_number = 'TR-2026-9999' WHERE id = #{id}")
      end
      connection.execute("UPDATE tax_transmittals SET status = 'sent', sent_at = now() WHERE id = #{id}")
      refused(/status moves forward only/) do
        connection.execute("UPDATE tax_transmittals SET status = 'draft', sent_at = NULL WHERE id = #{id}")
      end
      refused(/contents can't change/) do
        connection.execute("UPDATE tax_transmittals SET items = '[]'::jsonb WHERE id = #{id}")
      end
      refused(/only a draft transmittal can be deleted/) { connection.execute("DELETE FROM tax_transmittals WHERE id = #{id}") }
      refused(/tax_transmittals_status_timestamps/) do
        connection.execute("UPDATE tax_transmittals SET status = 'acknowledged' WHERE id = #{id}")
      end
      connection.execute("UPDATE tax_transmittals SET status = 'acknowledged', acknowledged_at = now() WHERE id = #{id}")
      expect(connection.select_value("SELECT status FROM tax_transmittals WHERE id = #{id}")).to eq("acknowledged")

      [ %([{"title": "x"}]), %([{"kind": "document", "title": 5}]), %([{"kind": "document", "title": "x", "quantity": 0}]),
        %([{"kind": "document", "title": "x", "amount_cents": 1.5}]), %({"kind": "document"}) ].each do |items|
        refused(/tax_transmittals_items_check/) do
          connection.execute("INSERT INTO tax_transmittals (organization_id, tax_client_id, transmittal_number, " \
            "transmittal_date, items, created_at, updated_at) VALUES (#{org_a.id}, #{a[:client].id}, 'X-9', current_date, " \
            "#{connection.quote(items)}::jsonb, now(), now())")
        end
      end
    end
  end

  it "accepts legacy provenance only in the Tax system scope" do
    enforce_as_runtime_role!
    a = seed!(org_a, "Alpha")

    TenantScope.with_tax_staff(org_a.id) do
      refused(/tax_transmittals accepts legacy_created_by_name only in the Tax system scope/, error: PG::InsufficientPrivilege) do
        connection.execute("UPDATE tax_transmittals SET legacy_created_by_name = 'Former Employee' WHERE id = #{a[:transmittal].id}")
      end
      refused(/tax_practice_notifications accepts legacy_source_id only in the Tax system scope/) do
        connection.execute("INSERT INTO tax_practice_notifications (organization_id, kind, subject, legacy_source_id, created_at, " \
          "updated_at) VALUES (#{org_a.id}, 'general', 'x', 'legacy-1', now(), now())")
      end
    end
    TenantScope.as_tax_system(reason: "Import a legacy transmittal", actor: "spec") do
      connection.execute("INSERT INTO tax_transmittals (organization_id, tax_client_id, transmittal_number, transmittal_date, " \
        "legacy_created_by_name, legacy_source_id, created_at, updated_at) VALUES (#{org_a.id}, #{a[:client].id}, " \
        "'TR-2026-0007', '2026-03-01', 'Former Employee', 'legacy-7', now(), now())")
    end
    # The next number skips past the imported one.
    next_number = TenantScope.with_tax_staff(org_a.id) do
      TaxTransmittal.create_numbered!({ tax_client: a[:client] }, organization: org_a, today: Date.new(2026, 12, 8))
        .transmittal_number
    end
    expect(next_number).to eq("TR-2026-0008")
  end
end
