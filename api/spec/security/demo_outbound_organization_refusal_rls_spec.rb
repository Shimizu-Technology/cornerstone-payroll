# frozen_string_literal: true

require "rails_helper"

# #1372: a demo organization's refusal is audited under the payroll_app
# runtime role from any tenant scope, and never aborts the sender's
# transaction.
RSpec.describe "Demo organization outbound refusal under enforced RLS", :rls do
  include EnforcedRlsHelpers

  let(:connection) { ActiveRecord::Base.connection }
  let(:email) { "real@client.example" }
  let!(:demo_org) { create(:organization, demo: true) }
  let!(:other_org) { create(:organization) }
  let!(:demo) { TenantScope.as_system(reason: "Spec fixture") { create_demo_company(organization: demo_org) } }
  let!(:other_company) { TenantScope.as_system(reason: "Spec fixture") { create(:company, organization: other_org) } }

  around do |example|
    original = ENV.fetch(DemoOutbound::ENV_KEY, nil)
    ENV[DemoOutbound::ENV_KEY] = "allowed@demo.example"
    example.run
  ensure
    original.nil? ? ENV.delete(DemoOutbound::ENV_KEY) : ENV[DemoOutbound::ENV_KEY] = original
  end

  before do
    allow(RlsContextGuard).to receive(:mode).and_return("raise")
    enforce_as_runtime_role!
  end

  # A sender's own (joinable) transaction in the company's scope, like the
  # employee app switch request, so a failed insert would abort it.
  def sender_transaction(company, &)
    TenantScope.with_company(company.id) { ApplicationRecord.transaction(&) }
  end

  def refusals
    TenantScope.as_system(reason: "Read spec audit") { AuditLog.where(action: "outbound#recipient_refused").order(:id).to_a }
  end

  it "audits a refusal inside the demo's company scope under that company and keeps the transaction usable" do
    sender_transaction(demo) do
      expect(DemoOutbound.permit?(company: demo, email: email, channel: "portal_notification")).to be(false)
      expect(AuditLog.where(company_id: demo.id, action: "outbound#recipient_refused").count).to eq(1)
    end

    expect(refusals.sole).to have_attributes(organization_id: demo_org.id, company_id: demo.id, record_type: "Organization",
      record_id: demo_org.id, event_category: "security")
    expect(refusals.sole.metadata).to include("scope" => "organization", "recipient_domain" => "client.example",
      "recipient_digest" => Digest::SHA256.hexdigest(email))
    expect(refusals.sole.metadata.to_json).not_to include(email)
  end

  it "audits a refusal outside any scope at the organization level" do
    expect(DemoOutbound.organization_permit?(organization: demo_org, email: email, channel: "user_invite_email")).to be(false)

    expect(refusals.sole).to have_attributes(organization_id: demo_org.id, company_id: nil, record_type: "Organization")
  end

  it "refuses without a row inside another organization's company scope" do
    sender_transaction(other_company) do
      expect(DemoOutbound.organization_permit?(organization: demo_org, email: email, channel: "user_invite_email")).to be(false)
      expect(Company.where(id: other_company.id).count).to eq(1)
    end

    expect(refusals).to be_empty
  end

  it "still refuses when the audit insert is rejected, without aborting the transaction" do
    allow(AuditLog).to receive(:record!).and_wrap_original { |original, **attributes| original.call(**attributes, company_id: nil) }

    sender_transaction(demo) do
      expect(DemoOutbound.permit?(company: demo, email: email, channel: "portal_notification")).to be(false)
      expect(AuditLog.where(company_id: demo.id).count).to eq(0)
    end

    expect(refusals).to be_empty
  end
end
