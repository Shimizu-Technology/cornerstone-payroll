# frozen_string_literal: true

require "rails_helper"

RSpec.describe "AddTaxClientRoleAndOrganizationPortalHostLabel database constraints" do
  let(:connection) { ApplicationRecord.connection }
  let(:org_a) { create(:organization, name: "Org Alpha") }
  let(:org_b) { create(:organization, name: "Org Beta") }

  it "keeps Payroll and Tax RLS counts intact alongside Website isolation (EXPECT_RLS=267, Tax=27, Website=7, ISO_FUNCS=11)" do
    expect(RlsTables::PROTECTED_TABLES.size).to eq(EXPECTED_PAYROLL_RLS_TABLES)
    expect(RlsTables::RLS_TAX_PROTECTED_TABLES.size).to eq(28)
    expect(RlsTables::RLS_WEBSITE_PROTECTED_TABLES.size).to eq(7)
    expect(RlsDatabase::ISOLATED_SECURITY_DEFINER_FUNCTIONS.size).to eq(11)
  end

  it "enforces organizations.portal_host_label DNS check constraint and case-insensitive partial unique index" do
    org_a.update_columns(portal_host_label: "valid-label-1")
    expect(org_a.reload.portal_host_label).to eq("valid-label-1")

    # Multiple NULLs are allowed.
    org_c = create(:organization, name: "Org Gamma", portal_host_label: nil)
    expect([ org_b.portal_host_label, org_c.portal_host_label ]).to eq([ nil, nil ])

    # Duplicate label refused by unique partial index.
    expect {
      connection.transaction(requires_new: true) do
        Organization.where(id: org_b.id).update_all(portal_host_label: "valid-label-1")
      end
    }.to raise_error(ActiveRecord::RecordNotUnique)

    # Uppercase, punycode, >63 chars, leading/trailing hyphen, and invalid characters refused by check constraint.
    [ "UpperCase", "xn--homograph", "-bad", "bad-", "a" * 64, "bad.dot", "" ].each do |bad|
      expect {
        connection.transaction(requires_new: true) do
          Organization.where(id: org_b.id).update_all(portal_host_label: bad)
        end
      }.to raise_error(ActiveRecord::StatementInvalid, /organizations_portal_host_label_check/),
        "expected DB check constraint to reject #{bad.inspect}"
    end
  end

  it "allows role 8 (tax_only) and role 10 (tax_client) without company_id and refuses other roles" do
    expect(User.roles.fetch("tax_only")).to eq(8)
    expect(User.roles.fetch("tax_client")).to eq(10)

    tax_client = create(:user, organization: org_a, company: nil, role: :tax_client)
    expect(tax_client.reload.company_id).to be_nil

    expect {
      connection.transaction(requires_new: true) do
        User.where(id: tax_client.id).update_all(role: User.roles.fetch("client"))
      end
    }.to raise_error(ActiveRecord::StatementInvalid, /users_company_required_unless_tax_only/)
  end
end
