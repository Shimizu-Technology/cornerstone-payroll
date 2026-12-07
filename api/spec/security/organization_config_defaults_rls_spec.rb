# frozen_string_literal: true

require "rails_helper"

RSpec.describe "Organization config defaults schema and RLS isolation", :rls, type: :model do
  include EnforcedRlsHelpers

  let(:connection) { ActiveRecord::Base.connection }
  let!(:org_a) { create(:organization) }
  let!(:org_b) { create(:organization) }
  let!(:company_a) { create(:company, organization: org_a) }
  let!(:company_a2) { create(:company, organization: org_a) }
  let!(:company_b) { create(:company, organization: org_b) }
  let(:today) { PayrollBusinessClock.today }

  before do
    allow(RlsContextGuard).to receive(:mode).and_return("raise")
  end

  def create_default(organization, version: 1, effective_on: today, ends_on: nil, options: { "tips.default" => "already_paid_out" })
    OrganizationConfigDefault.create!(organization: organization, version: version, effective_on: effective_on, ends_on: ends_on,
      options: options, reason: "Synthetic firm default")
  end

  it "dual-registers organization_config_defaults in RLS_PROTECTED_TABLES and RLS_ORG_PROTECTED_TABLES with a matching org-scoped policy" do
    expect(RlsTables::RLS_PROTECTED_TABLES).to include("organization_config_defaults")
    expect(RlsTables::RLS_ORG_PROTECTED_TABLES).to include("organization_config_defaults")

    TenantScope.as_system(reason: "Verify organization_config_defaults RLS policy") do
      RlsDatabase.install!(connection)
      expect(RlsDatabase.policy_mismatches(connection, %w[organization_config_defaults])).to be_empty
    end

    policy = RlsDatabase.policy_definitions(connection, "public.organization_config_defaults").map { |row| row["qual"].to_s }.join(" ")
    expect(policy).to include("organization_id")
  end

  it "isolates organization_config_defaults across organizations under payroll_app NOBYPASSRLS" do
    enforce_as_runtime_role!

    default_a = TenantScope.with_company(company_a.id) { create_default(org_a) }
    default_b = TenantScope.with_company(company_b.id) { create_default(org_b) }

    [ company_a, company_a2 ].each do |company|
      TenantScope.with_company(company.id) do
        expect(OrganizationConfigDefault.where(id: default_a.id).count).to eq(1)
        expect(OrganizationConfigDefault.where(id: default_b.id).count).to eq(0)
        expect(OrganizationConfigDefault.where(id: default_b.id).update_all(reason: "Cross-tenant tamper")).to eq(0)
        expect(OrganizationConfigDefault.for_date(org_b.id, today)).to be_nil

        expect do
          ActiveRecord::Base.transaction(requires_new: true) { create_default(org_b, version: 2, effective_on: today + 30) }
        end.to raise_error(ActiveRecord::StatementInvalid, /row-level security policy/)
      end
    end

    expect { OrganizationConfigDefault.limit(1).load }
      .to raise_error(TenantScope::MissingContextError, /organization_config_defaults/)

    TenantScope.as_system(reason: "Verify organization config defaults across tenants") do
      expect(OrganizationConfigDefault.where(id: [ default_a.id, default_b.id ]).count).to eq(2)
      expect(default_b.reload.reason).to eq("Synthetic firm default")
    end
  end

  describe "timeline constraints" do
    around { |example| TenantScope.as_system(reason: "Organization config defaults constraints") { example.run } }

    it "excludes overlapping non-superseded ranges while allowing superseded overlaps and adjacent ranges" do
      first = create_default(org_a, effective_on: today, ends_on: today + 9)
      expect do
        OrganizationConfigDefault.transaction(requires_new: true) do
          create_default(org_a, version: 2, effective_on: today + 5)
        end
      end.to raise_error(ActiveRecord::StatementInvalid, /organization_config_defaults_no_overlap/)

      create_default(org_a, version: 2, effective_on: today + 10)
      first.update!(superseded_at: Time.current)
      create_default(org_a, version: 3, effective_on: today, ends_on: today + 9)
      # Another organization's timeline is independent.
      create_default(org_b, effective_on: today)
      expect(OrganizationConfigDefault.current.where(organization_id: org_a.id).count).to eq(2)
    end

    it "enforces the ends_on, version, options and reason checks in the database" do
      row = create_default(org_a)
      {
        "ends_on = effective_on - 1" => /organization_config_defaults_ends_on_check/,
        "version = 0" => /organization_config_defaults_version_check/,
        "options = '[]'::jsonb" => /organization_config_defaults_options_object/,
        "reason = '   '" => /organization_config_defaults_reason_check/
      }.each do |assignment, error|
        expect do
          OrganizationConfigDefault.transaction(requires_new: true) do
            connection.execute("UPDATE organization_config_defaults SET #{assignment} WHERE id = #{row.id}")
          end
        end.to raise_error(ActiveRecord::StatementInvalid, error)
      end
    end

    it "rejects past effective dates unless the internal historical copy bypass is set, and keeps history append-only" do
      past = OrganizationConfigDefault.new(organization: org_a, version: 1, effective_on: today - 30, options: {}, reason: "Copy")
      expect(past).not_to be_valid
      expect(past.errors[:effective_on].join).to include("can't be before today")

      past.allow_historical_effective_on = true
      expect(past).to be_valid
      past.save!

      expect(past.update(options: { "tips.default" => "paid_in_check" })).to be(false)
      past.reload
      expect(past.update(ends_on: today - 1)).to be(true)
      past.update!(superseded_at: Time.current)
      expect(past.update(ends_on: today)).to be(false)
      past.reload
      expect(past.destroy).to be(false)
    end

    it "validates options strictly against the closed allowlist" do
      [
        { "year_end.kind_of_employer" => "F" },
        { "overtime.mode" => "source_reports" },
        { "workweek.alignment" => "warn_if_offset", "overtime.mode" => "weekly_split" },
        { "tips.default" => "sometimes" },
        { "employee_portal.former_access_years" => 11 }
      ].each do |options|
        row = OrganizationConfigDefault.new(organization: org_a, version: 1, effective_on: today, options: options, reason: "x")
        expect(row).not_to be_valid, options.inspect
      end
    end
  end
end
