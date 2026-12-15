# frozen_string_literal: true

require "rails_helper"

# p4.06 (#998): legacy_tax_redirect_lookup is a narrow STABLE SECURITY
# DEFINER function only payroll_app may run. Proven under the enforced,
# non-owner payroll_app role: it answers only for a firm's own live site host
# (tenant_domain_resolve's rules), returns routing fields only, and never
# reads another organization's crosswalk.
RSpec.describe "legacy_tax_redirect_lookup database function", :rls do
  include EnforcedRlsHelpers

  let(:connection) { ActiveRecord::Base.connection }
  let(:base_domain) { "sites-lookup.example.test" }
  let(:signature) { LegacyTaxRedirectGuards::LOOKUP_SIGNATURE }
  let!(:firm) { create(:organization, portal_host_label: "lookup-firm") }
  let!(:other_firm) { create(:organization) }
  let!(:client_company) { create(:company, organization: firm) }

  before do
    allow(RlsContextGuard).to receive(:mode).and_return("raise")
    RlsDatabase.reset_isolated_runtime_cache!
  end

  after { RlsDatabase.reset_isolated_runtime_cache! }

  def seed!
    TenantScope.as_system(reason: "Turn on Website publishing and the client portal") do
      [ OrganizationModuleSwitch::WEBSITE_PUBLISHING_KEY, OrganizationModuleSwitch::TAX_PRACTICE_CLIENT_PORTAL_KEY ].each do |key|
        OrganizationModuleSwitch.create!(organization: firm, key: key, turned_on_at: Time.current, checks: {})
      end
      OrganizationModuleSwitch.create!(organization: other_firm, key: OrganizationModuleSwitch::WEBSITE_PUBLISHING_KEY,
        turned_on_at: Time.current, checks: {})
    end
    TenantScope.with_website_org(firm.id) do
      TenantSite.create!(organization: firm, site_host_label: "lookup-firm", template_key: "accounting_tax_firm",
        status: "published", first_published_at: Time.current)
    end
    TenantScope.with_website_org(other_firm.id) do
      TenantSite.create!(organization: other_firm, site_host_label: "other-firm", template_key: "accounting_tax_firm",
        status: "draft")
    end
    TenantScope.as_tax_system(reason: "Seed crosswalk entries", actor: "spec") do
      LegacyTaxIdMapping.create!(organization: firm, entity_type: "tax_client", legacy_id: 11, native_id: 501)
      LegacyTaxIdMapping.create!(organization: firm, entity_type: "tax_return", legacy_id: 11, native_id: 702)
      LegacyTaxIdMapping.create!(organization: firm, entity_type: "practice_service_type", legacy_id: 11, native_id: 903)
      LegacyTaxIdMapping.create!(organization: other_firm, entity_type: "tax_client", legacy_id: 12, native_id: 604)
    end
  end

  def lookup(hostname, entity_type, legacy_id)
    connection.transaction(requires_new: true) do
      connection.select_value("SELECT set_config('app.tenant_sites_base_domain', #{connection.quote(base_domain)}, true)")
      connection.select_all(
        "SELECT * FROM legacy_tax_redirect_lookup(#{connection.quote(hostname)}, #{connection.quote(entity_type)}, " \
        "#{legacy_id.nil? ? 'NULL' : Integer(legacy_id)})"
      ).to_a
    end
  end

  it "is a registered STABLE SECURITY DEFINER function with a pinned search_path that PUBLIC can't run" do
    expect(RlsDatabase::ISOLATED_SECURITY_DEFINER_FUNCTIONS).to include(signature => "s")
    expect(RlsDatabase::ISOLATED_SECURITY_DEFINER_FUNCTIONS.size).to eq(11)
    expect(DatabaseIntegrity::FUNCTION_ATTRIBUTES).to include(LegacyTaxRedirectGuards::LOOKUP_NAME => LegacyTaxRedirectGuards::LOOKUP_ATTRIBUTES)
    expect(DatabaseIntegrity.verify!(connection)).to be(true)
    row = connection.select_one(<<~SQL)
      SELECT p.prosecdef, p.provolatile, p.proconfig::text AS config,
             has_function_privilege('public', p.oid, 'EXECUTE') AS public_can_execute
      FROM pg_proc p WHERE p.oid = to_regprocedure(#{connection.quote(signature)})
    SQL
    expect(row).to include("prosecdef" => true, "provolatile" => "s", "public_can_execute" => false)
    expect(row["config"]).to include("search_path=pg_catalog, pg_temp", "row_security=off")
    expect(RlsDatabase.isolated_runtime_failures(connection)).to eq([])
    expect(File.read(Rails.root.join("db/rls_runtime_role.sql")))
      .to include("GRANT EXECUTE ON FUNCTION legacy_tax_redirect_lookup(text, text, bigint) TO payroll_app;")
  end

  it "answers payroll_app with routing fields only, for the firm's own live host and crosswalk" do
    seed!
    enforce_as_runtime_role!
    expect(RlsDatabase.verify_isolated_runtime!(connection)).to be(true)
    host = "lookup-firm.sites.#{base_domain}"

    rows = lookup(host, "tax_client", 11)
    expect(rows).to eq([ { "organization_id" => firm.id, "portal_host_label" => "lookup-firm", "native_id" => 501 } ])
    expect(lookup(" LOOKUP-FIRM.sites.#{base_domain}. ", "tax_return", 11).sole["native_id"]).to eq(702)

    # Another firm's ID, a missing ID, an entity type the redirector never
    # asks about, and a non-positive ID all find the firm and nothing else.
    [ [ "tax_client", 12 ], [ "tax_client", 99 ], [ "practice_service_type", 11 ], [ "tax_client", 0 ], [ "tax_client", -11 ],
      [ "tax_client", nil ], [ nil, 11 ] ].each do |entity_type, legacy_id|
      expect(lookup(host, entity_type, legacy_id).sole).to include("organization_id" => firm.id, "native_id" => nil)
    end

    # An unpublished site, an unknown host, and nothing at all are no rows.
    expect(lookup("other-firm.sites.#{base_domain}", "tax_client", 12)).to eq([])
    expect(lookup("lookup-firm.sites.elsewhere.example.test", "tax_client", 11)).to eq([])
    expect(lookup("", "tax_client", 11)).to eq([])
    expect(lookup(nil, "tax_client", 11)).to eq([])
  end

  it "drops the portal label once the client portal is off and answers nothing once publishing is off" do
    seed!
    host = "lookup-firm.sites.#{base_domain}"
    TenantScope.as_system(reason: "Turn the client portal off") do
      OrganizationModuleSwitch.where(organization: firm, key: OrganizationModuleSwitch::TAX_PRACTICE_CLIENT_PORTAL_KEY)
        .update_all(turned_off_at: Time.current, off_reason: "Spec turn off")
    end
    enforce_as_runtime_role!

    expect(lookup(host, "tax_client", 11).sole).to include("portal_host_label" => nil, "native_id" => 501)

    connection.execute("RESET ROLE")
    TenantScope.as_system(reason: "Turn Website publishing off") do
      OrganizationModuleSwitch.where(organization: firm, key: OrganizationModuleSwitch::WEBSITE_PUBLISHING_KEY)
        .update_all(turned_off_at: Time.current, off_reason: "Spec turn off")
    end
    connection.execute("SET LOCAL ROLE payroll_app")
    expect(lookup(host, "tax_client", 11)).to eq([])
  end

  it "never answers for a company's site" do
    seed!
    TenantScope.as_system(reason: "Turn on company Website publishing") do
      CompanyModuleSwitch.create!(company: client_company, key: ModuleSwitch::WEBSITE_PUBLISHING_KEY, turned_on_at: Time.current,
        turned_on_by: create(:user, organization: firm, company: client_company, role: :super_admin), checks: [])
    end
    TenantScope.with_website_company(firm.id, client_company.id) do
      TenantSite.create!(organization: firm, company: client_company, site_host_label: "lookup-client", template_key: "employer_business",
        status: "published", first_published_at: Time.current)
    end
    enforce_as_runtime_role!

    expect(lookup("lookup-client.sites.#{base_domain}", "tax_client", 11)).to eq([])
  end

  it "refuses a role that wasn't granted EXECUTE" do
    role = "redirect_probe_#{SecureRandom.hex(4)}"
    connection.execute("CREATE ROLE #{role} NOLOGIN NOSUPERUSER NOBYPASSRLS")
    connection.execute("SET LOCAL ROLE #{role}")

    expect { lookup("lookup-firm.sites.#{base_domain}", "tax_client", 11) }
      .to raise_error(ActiveRecord::StatementInvalid, /permission denied for function legacy_tax_redirect_lookup/)
  end
end
