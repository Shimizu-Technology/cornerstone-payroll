# frozen_string_literal: true

require "rails_helper"

# p2.08 (#976): an organization without the Tax workspace on and
# org.firm_ops entitled is never Tax-cleared, and stops after one runtime
# state query, before the session fence, isolated runtime, billing or grant
# lookups.
RSpec.describe TaxPracticeInvoiceAccess do
  let(:organization) { create(:organization) }
  let(:company) { create(:company, organization: organization) }
  let(:user) { create(:user, organization: organization, company: company, role: "org_admin") }
  let(:book) { organization.finance_books.find_by!(is_default: true) }
  let(:payload) { { "sub" => "user_spec", "fva" => [ 0, 0 ], "two_factor_enabled" => true } }

  def cleared?
    described_class.payroll_cleared?(user: user, organization_id: organization.id, finance_book: book, clerk_payload: payload,
      view_as: false)
  end

  it "stops at the switch and entitlement check for an organization without Tax Practice" do
    allow(RlsContextGuard).to receive(:mode).and_return("raise")
    expect(SharedIdentity::SessionFence).not_to receive(:fenced?)
    expect(RlsDatabase).not_to receive(:verify_isolated_runtime!)
    expect(TaxStaffAccessGrant).not_to receive(:lookup_active)

    TenantScope.as_system(reason: "Spec clearance") { expect(cleared?).to be(false) }
  end

  it "refuses View-As, impersonation and an unverified second factor before any query" do
    expect(described_class).not_to receive(:workspace_and_firm_ops?)
    expect(described_class.payroll_cleared?(user: user, organization_id: organization.id, finance_book: book, clerk_payload: payload,
      view_as: true)).to be(false)
    expect(described_class.payroll_cleared?(user: user, organization_id: organization.id, finance_book: book,
      clerk_payload: payload.merge("act" => { "sub" => "user_support" }), view_as: false)).to be(false)
    expect(described_class.payroll_cleared?(user: user, organization_id: organization.id, finance_book: book,
      clerk_payload: payload.merge("two_factor_enabled" => false), view_as: false)).to be(false)
  end

  it "refuses a session the assisted W-4 facilitator fence ended, before the isolated runtime or grant" do
    allow(RlsContextGuard).to receive(:mode).and_return("raise")
    allow(MfaPolicy).to receive(:verified_second_factor?).and_return(true)
    allow(described_class).to receive(:workspace_and_firm_ops?).and_return(true)
    allow(SharedIdentity::SessionFence).to receive(:fenced?).and_return(false)
    expect(W4AssistedSigning).to receive(:facilitator_session_fenced?).with(user: user, claims: payload).and_return(true)
    expect(RlsDatabase).not_to receive(:verify_isolated_runtime!)
    expect(TaxStaffAccessGrant).not_to receive(:lookup_active)

    expect(cleared?).to be(false)
  end
end
