# frozen_string_literal: true

require "rails_helper"

# p4.01: database RLS, CHECK constraints, and immutability trigger specs for
# tax_compliance_templates and the compliance policy columns on
# tax_practice_settings.
RSpec.describe "Tax compliance templates & policy settings database guards", :rls do
  include EnforcedRlsHelpers

  let(:connection) { ActiveRecord::Base.connection }
  let(:org_a) { create(:organization) }
  let(:org_b) { create(:organization) }
  let(:admin_a) { create(:user, organization: org_a, company: nil, role: :tax_only) }

  before { RlsDatabase.reset_isolated_runtime_cache! }
  after { RlsDatabase.reset_isolated_runtime_cache! }

  def refused(pattern)
    expect { connection.transaction(requires_new: true) { yield } }
      .to raise_error(ActiveRecord::StatementInvalid, pattern)
  end

  it "registers tax_compliance_templates in RLS_TAX_PROTECTED_TABLES with forced Tax RLS and registers tax_practice_region_policy_lookup" do
    expect(RlsTables::PROTECTED_TABLES.size).to eq(EXPECTED_PAYROLL_RLS_TABLES)
    expect(RlsTables::RLS_TAX_PROTECTED_TABLES).to include("tax_compliance_templates")
    expect(RlsTables::RLS_TAX_PROTECTED_TABLES.size).to eq(28)
    expect(RlsTables::RLS_WEBSITE_PROTECTED_TABLES.size).to eq(7)
    expect(RlsDatabase::ISOLATED_SECURITY_DEFINER_FUNCTIONS.size).to eq(11)
    expect(RlsDatabase::ISOLATED_SECURITY_DEFINER_FUNCTIONS)
      .to include(TaxComplianceTemplateGuards::REGION_POLICY_LOOKUP_SIGNATURE => "s")

    status = RlsDatabase.isolated_table_status(connection).find { |row| row["table"] == "tax_compliance_templates" }
    expect(status).to include(
      "installed" => true,
      "enabled" => true,
      "forced" => true,
      "policy" => true,
      # A portal session reads its organization's non-draft templates (p3.04, #985).
      "policies" => %w[tax_isolation:*:restrictive tax_portal_select:r:permissive tax_staff:*:permissive tax_system:*:permissive]
    )
    expect(RlsDatabase.isolated_function_status(connection).fetch(TaxComplianceTemplateGuards::REGION_POLICY_LOOKUP_SIGNATURE)).to include(
      "installed" => true, "security_definer" => true, "volatility" => "s", "search_path_pinned" => true,
      "row_security_off" => true, "public_can_execute" => false, "grant_option_granted" => false
    )
    expect(RlsDatabase.isolated_runtime_failures(connection)).to eq([])
    expect(DatabaseIntegrity.verify!(connection)).to be(true)

    fn = connection.select_one(<<~SQL)
      SELECT prosecdef AS security_definer, proconfig AS config
      FROM pg_proc
      WHERE oid = to_regprocedure('#{TaxComplianceTemplateGuards::GUARD_FUNCTION_SIGNATURE}')
    SQL
    expect(fn).to include("security_definer" => false)
    expect(fn["config"]).to include("search_path=pg_catalog, pg_temp")
  end

  it "enforces PostgreSQL immutability on active and superseded rows while allowing draft edits and deletes" do
    default_use = TaxComplianceTemplate::DEFAULTS.fetch("payroll_entity_link")

    draft = TenantScope.with_tax_staff(org_a.id) do
      TaxComplianceTemplate.create!(
        organization: org_a,
        template_key: "payroll_entity_link",
        version: "2026.12.2",
        title: default_use[:title],
        body_text: default_use[:body_text],
        default_expiry_days: 365,
        created_by: admin_a
      )
    end

    # Draft edits, organization pinning, and deletes are permitted/enforced.
    TenantScope.with_tax_staff(org_a.id) do
      draft.update!(title: "Updated Draft Title")
      expect(draft.reload.title).to eq("Updated Draft Title")

      refused(/never move to another organization/) do
        connection.execute("UPDATE tax_compliance_templates SET organization_id = #{org_b.id} WHERE id = #{draft.id}")
      end
    end

    deletable = TenantScope.with_tax_staff(org_a.id) do
      TaxComplianceTemplate.create!(
        organization: org_a,
        template_key: "public_intake_notice",
        version: "2026.12.2",
        title: "Deletable Notice",
        body_text: TaxComplianceTemplate::DEFAULTS.fetch("public_intake_notice")[:body_text],
        created_by: admin_a
      )
    end
    TenantScope.with_tax_staff(org_a.id) { expect { deletable.destroy! }.not_to raise_error }

    # Publish draft -> active.
    TenantScope.with_tax_staff(org_a.id) do
      draft.publish!(actor: admin_a, change_note: "Initial publication")
    end

    # Active row: body_text/title update and DELETE are blocked by DB trigger even via raw SQL.
    TenantScope.with_tax_staff(org_a.id) do
      refused(/tax_compliance_template_guarded/) do
        connection.execute("UPDATE tax_compliance_templates SET title = 'Tampered' WHERE id = #{draft.id}")
      end

      refused(/tax_compliance_template_guarded/) do
        connection.execute("DELETE FROM tax_compliance_templates WHERE id = #{draft.id}")
      end
    end

    # Publish a second version -> first transitions to superseded and becomes completely immutable.
    second = TenantScope.with_tax_staff(org_a.id) do
      TaxComplianceTemplate.create!(
        organization: org_a,
        template_key: "payroll_entity_link",
        version: "2026.12.3",
        title: default_use[:title],
        body_text: default_use[:body_text],
        default_expiry_days: 365,
        created_by: admin_a
      ).publish!(actor: admin_a, change_note: "Second version")
    end

    expect(second.supersedes_id).to eq(draft.id)
    TenantScope.with_tax_staff(org_a.id) do
      expect(draft.reload.status).to eq("superseded")
      refused(/superseded compliance templates are immutable/) do
        connection.execute("UPDATE tax_compliance_templates SET superseded_at = NOW() WHERE id = #{draft.id}")
      end

      refused(/published compliance templates cannot be deleted/) do
        connection.execute("DELETE FROM tax_compliance_templates WHERE id = #{draft.id}")
      end
    end
  end

  it "enforces DB CHECK constraints on tax_practice_settings compliance floors and enums" do
    setting = TenantScope.with_tax_staff(org_a.id) do
      TaxPracticeSetting.create!(organization: org_a)
    end

    TenantScope.with_tax_staff(org_a.id) do
      refused(/tax_practice_settings_return_retention_years_check/) do
        connection.execute("UPDATE tax_practice_settings SET return_retention_years = 2 WHERE id = #{setting.id}")
      end

      refused(/tax_practice_settings_audit_log_retention_years_check/) do
        connection.execute("UPDATE tax_practice_settings SET audit_log_retention_years = 5 WHERE id = #{setting.id}")
      end

      refused(/tax_practice_settings_hosting_region_policy_check/) do
        connection.execute("UPDATE tax_practice_settings SET hosting_region_policy = 'offshore' WHERE id = #{setting.id}")
      end

      refused(/tax_practice_settings_infected_file_policy_check/) do
        connection.execute("UPDATE tax_practice_settings SET infected_file_policy = 'ignore' WHERE id = #{setting.id}")
      end
    end
  end

  context "tax_practice_region_policy_lookup as payroll_app" do
    let!(:company_b) { create(:company, organization: org_b) }

    before do
      TenantScope.with_tax_staff(org_a.id) do
        TaxPracticeSetting.create!(
          organization: org_a,
          hosting_region_policy: "us_preferred_interim_apac",
          expected_storage_region: "us-east-1",
          expected_backup_region: "us-east-2",
          expected_scan_region: "us-west-1",
          expected_database_region: "aws-us-east-1"
        )
      end
      enforce_as_runtime_role!
    end

    it "reads only the five region policy columns from Payroll system scope and own org scope, refusing cross-org scopes" do
      expect(RlsDatabase.verify_isolated_runtime!(connection)).to be(true)

      from_system = TenantScope.as_system(reason: "Verify region lookup in Payroll system scope") do
        TaxPracticeSetting.lookup_region_policy(org_a)
      end
      expect(from_system).to have_attributes(
        hosting_region_policy: "us_preferred_interim_apac",
        expected_storage_region: "us-east-1",
        expected_backup_region: "us-east-2",
        expected_scan_region: "us-west-1",
        expected_database_region: "aws-us-east-1"
      )

      from_own_tax = TenantScope.with_tax_staff(org_a.id) { TaxPracticeSetting.lookup_region_policy(org_a) }
      expect(from_own_tax.hosting_region_policy).to eq("us_preferred_interim_apac")

      from_other_tax = TenantScope.with_tax_staff(org_b.id) { TaxPracticeSetting.lookup_region_policy(org_a) }
      expect(from_other_tax.hosting_region_policy).to eq("us_only")

      from_other_company = TenantScope.with_company(company_b.id) { TaxPracticeSetting.lookup_region_policy(org_a) }
      expect(from_other_company.hosting_region_policy).to eq("us_only")

      unset_org = TenantScope.as_system(reason: "Verify default fallback when org has no row") do
        TaxPracticeSetting.lookup_region_policy(org_b)
      end
      expect(unset_org.hosting_region_policy).to eq("us_only")
    end
  end
end
