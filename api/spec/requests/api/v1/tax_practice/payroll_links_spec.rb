# frozen_string_literal: true

require "rails_helper"

# p2.07 (#974): a business Tax client links to a Payroll company, and the link
# summary is read across it, only while an active payroll_entity_link Use
# consent exists. Revocation or expiry blocks the next read (audited 403), the
# Tax client endpoints can't set the link around the consent, and a consent's
# signed document is never deleted.
RSpec.describe "Api::V1::TaxPractice::PayrollLinks", type: :request do
  include ActiveSupport::Testing::TimeHelpers

  let(:organization) { create(:organization) }
  let(:other_org) { create(:organization) }
  let!(:company) { create(:company, organization: organization, name: "Sample Kitchen") }
  let!(:other_company) { create(:company, organization: other_org) }
  let(:preparer) { create(:user, organization: organization, company: nil, role: :tax_only, clerk_id: "user_link_preparer") }
  let!(:client) do
    as_tax_staff(organization) { TaxClient.create!(organization: organization, client_type: "business", business_name: "Sample Kitchen LLC") }
  end
  let!(:tax_return) { as_tax_staff(organization) { TaxReturn.create!(organization: organization, tax_client: client, tax_year: 2026) } }
  let!(:evidence) { clean_tax_document!(tax_return) }
  let(:link_path) { "/api/v1/tax_practice/clients/#{client.id}/payroll_link" }

  around do |example|
    original = ENV.fetch("REQUIRE_MFA", nil)
    ENV["REQUIRE_MFA"] = "false"
    example.run
  ensure
    original.nil? ? ENV.delete("REQUIRE_MFA") : ENV["REQUIRE_MFA"] = original
  end

  before do
    RlsDatabase.reset_isolated_runtime_cache!
    tax_workspace_on!(organization)
    tax_grant!(preparer, organization)
  end

  after { RlsDatabase.reset_isolated_runtime_cache! }

  def link!(company_id = company.id)
    put link_path, headers: tax_sign_in(preparer), params: { company_id: company_id }, as: :json
  end

  def read_link!
    get link_path, headers: tax_sign_in(preparer)
  end

  def linked_company_id(target = client)
    as_tax_staff(organization) { target.reload.linked_company_id }
  end

  it "refuses to link or read without an active payroll_entity_link Use consent, audited, never in Payroll audit_logs" do
    payroll_before = payroll_audit_actions
    link!
    expect(response).to have_http_status(:forbidden)
    expect(response.parsed_body).to include("code" => "tax_consent_required")
    expect(tax_audit_entries.last).to have_attributes(event_category: "mutation", outcome: "denied", http_status: 403,
      tax_client_id: client.id)
    expect(tax_audit_entries.last.metadata).to include("purpose_key" => "payroll_entity_link", "target" => "payroll")
    expect(linked_company_id).to be_nil

    # A consent for another purpose doesn't count.
    tax_consent!(client, evidence, purpose: "advisory_cross_service")
    link!
    expect(response).to have_http_status(:forbidden)

    read_link!
    expect(response).to have_http_status(:not_found)
    expect(response.parsed_body).to include("code" => "payroll_link_missing")
    expect(tax_audit_entries.last).to have_attributes(event_category: "read", outcome: "denied", http_status: 404)
    expect(payroll_audit_actions).to eq(payroll_before)
  end

  it "checks consent before it looks up the company, so a client without consent can't probe company IDs" do
    [ company.id, other_company.id, 2**63, "abc", nil ].each do |company_id|
      link!(company_id)
      expect(response).to have_http_status(:forbidden)
      expect(response.parsed_body).to include("code" => "tax_consent_required")
      expect(response.parsed_body.to_json).not_to include("Sample Kitchen")
      expect(tax_audit_entries.last).to have_attributes(event_category: "mutation", outcome: "denied", http_status: 403)
    end
    expect(linked_company_id).to be_nil
  end

  it "re-checks the client type under the row lock: a concurrent change to individual is an audited 422" do
    tax_consent!(client, evidence)
    allow_any_instance_of(TaxClient).to receive(:lock!).and_wrap_original do |original, *args|
      TaxClient.where(id: client.id).update_all(client_type: "individual", first_name: "Avery", last_name: "Sample")
      original.call(*args)
    end
    link!
    expect(response).to have_http_status(:unprocessable_content)
    expect(response.parsed_body).to include("code" => "payroll_link_business_only")
    expect(tax_audit_entries.last).to have_attributes(event_category: "mutation", outcome: "denied", http_status: 422)
    expect(linked_company_id).to be_nil
  end

  it "answers an audited 422, never a 500, when the client's record fails validation on link or unlink" do
    tax_consent!(client, evidence)
    as_tax_staff(organization) { TaxClient.where(id: client.id).update_all(email: "not-an-email") }
    link!
    expect(response).to have_http_status(:unprocessable_content)
    expect(response.parsed_body).to include("code" => "tax_client_invalid")
    expect(tax_audit_entries.last).to have_attributes(event_category: "mutation", outcome: "denied", http_status: 422,
      resource_id: client.id.to_s)
    expect(tax_audit_entries.last.metadata).to include("invalid_fields" => [ "email" ])
    expect(linked_company_id).to be_nil

    as_tax_staff(organization) { TaxClient.where(id: client.id).update_all(email: nil) }
    link!
    expect(response).to have_http_status(:ok)
    as_tax_staff(organization) { TaxClient.where(id: client.id).update_all(email: "not-an-email") }
    delete link_path, headers: tax_sign_in(preparer)
    expect(response).to have_http_status(:unprocessable_content)
    expect(response.parsed_body).to include("code" => "tax_client_invalid")
    expect(tax_audit_entries.last).to have_attributes(event_category: "mutation", outcome: "denied", http_status: 422)
    expect(linked_company_id).to eq(company.id)
  end

  it "links and reads under consent, then blocks the read immediately once the consent is revoked" do
    consent = tax_consent!(client, evidence)
    link!
    expect(response).to have_http_status(:ok), response.body
    expect(response.parsed_body.fetch("payroll_link")).to include("linked" => true,
      "company" => { "id" => company.id, "name" => "Sample Kitchen" }, "consent" => include("id" => consent.id))
    expect(linked_company_id).to eq(company.id)
    expect(tax_audit_entries.last).to have_attributes(event_category: "mutation", outcome: "success")
    expect(tax_audit_entries.last.metadata).to include("consent_id" => consent.id, "linked_company_id" => company.id,
      "changed_fields" => [ "linked_company_id" ])

    read_link!
    expect(response).to have_http_status(:ok)
    summary = response.parsed_body.fetch("payroll_link")
    expect(summary).to include("tax_client_id" => client.id, "client_type" => "business", "display_name" => "Sample Kitchen LLC")
    expect(summary.fetch("returns")).to contain_exactly(include("id" => tax_return.id, "tax_year" => 2026))
    expect(tax_audit_entries.last).to have_attributes(event_category: "read", outcome: "success")
    expect(tax_audit_entries.last.metadata).to include("consent_id" => consent.id, "target" => "payroll", "return_count" => 1)

    post "/api/v1/tax_practice/clients/#{client.id}/consents/#{consent.id}/revoke", headers: tax_sign_in(preparer),
      params: { reason: "Taxpayer request" }, as: :json
    expect(response).to have_http_status(:ok)

    read_link!
    expect(response).to have_http_status(:forbidden)
    expect(response.parsed_body).to include("code" => "tax_consent_required")
    expect(response.parsed_body.to_json).not_to include("Sample Kitchen")
    expect(tax_audit_entries.last).to have_attributes(event_category: "read", outcome: "denied", http_status: 403)
    expect(tax_audit_entries.last.metadata).to include("linked_company_id" => company.id)
    link!
    expect(response).to have_http_status(:forbidden)

    # Unlinking never needs consent.
    delete link_path, headers: tax_sign_in(preparer)
    expect(response).to have_http_status(:ok)
    expect(linked_company_id).to be_nil
    expect(tax_audit_entries.last.metadata).to include("unlinked_company_id" => company.id)
  end

  it "blocks the read once the consent expires" do
    tax_consent!(client, evidence, expires_at: 2.days.from_now)
    link!
    expect(response).to have_http_status(:ok)
    travel 3.days do
      read_link!
      expect(response).to have_http_status(:forbidden)
    end
  end

  it "links only a business client, and only to a Payroll company in the same organization" do
    tax_consent!(client, evidence)
    [ other_company.id, 2**63, "abc", nil ].each do |company_id|
      link!(company_id)
      expect(response).to have_http_status(:unprocessable_content)
      expect(response.parsed_body).to include("code" => "payroll_company_invalid")
    end

    person = as_tax_staff(organization) { TaxClient.create!(organization: organization, first_name: "Avery", last_name: "Sample") }
    put "/api/v1/tax_practice/clients/#{person.id}/payroll_link", headers: tax_sign_in(preparer), params: { company_id: company.id },
      as: :json
    expect(response).to have_http_status(:unprocessable_content)
    expect(response.parsed_body).to include("code" => "payroll_link_business_only")
    expect(tax_audit_entries.last).to have_attributes(outcome: "denied", http_status: 422)
    expect(linked_company_id(person)).to be_nil
  end

  it "keeps POST and PATCH /clients from setting linked_company_id around the consent, while null unlinks" do
    clients_path = "/api/v1/tax_practice/clients"
    post clients_path, headers: tax_sign_in(preparer), as: :json,
      params: { client: { client_type: "business", business_name: "New Co", linked_company_id: company.id } }
    expect(response).to have_http_status(:unprocessable_content)
    expect(response.parsed_body).to include("code" => "payroll_link_requires_consent")
    expect(as_tax_staff(organization) { TaxClient.where(business_name: "New Co").count }).to eq(0)

    patch "#{clients_path}/#{client.id}", headers: tax_sign_in(preparer), as: :json,
      params: { client: { comments: "x", linked_company_id: company.id } }
    expect(response).to have_http_status(:unprocessable_content)
    expect(tax_audit_entries.last).to have_attributes(outcome: "denied", http_status: 422)
    expect(tax_audit_entries.last.metadata).to include("invalid_fields" => [ "linked_company_id" ])
    expect(linked_company_id).to be_nil

    # Even holding a consent, the link goes only through payroll_link.
    tax_consent!(client, evidence)
    patch "#{clients_path}/#{client.id}", headers: tax_sign_in(preparer), as: :json,
      params: { client: { linked_company_id: company.id } }
    expect(response).to have_http_status(:unprocessable_content)
    link!
    expect(linked_company_id).to eq(company.id)

    patch "#{clients_path}/#{client.id}", headers: tax_sign_in(preparer), as: :json, params: { client: { linked_company_id: nil } }
    expect(response).to have_http_status(:ok)
    expect(linked_company_id).to be_nil
    expect(tax_audit_entries.last.metadata).to include("changed_fields" => include("linked_company_id"))

    # A linked client can't become an individual.
    link!
    patch "#{clients_path}/#{client.id}", headers: tax_sign_in(preparer), as: :json,
      params: { client: { client_type: "individual", first_name: "A", last_name: "B" } }
    expect(response).to have_http_status(:unprocessable_content)
    expect(as_tax_staff(organization) { client.reload.client_type }).to eq("business")
  end

  it "answers a logged 403 when the database guard catches a consent revoked mid-request" do
    consent = tax_consent!(client, evidence)
    allow(TaxReturnInformationGuard).to receive(:authorize!).and_wrap_original do |original, **args|
      found = original.call(**args)
      TaxReturnConsent.where(id: consent.id).update_all(revoked_at: Time.current)
      found
    end
    link!
    expect(response).to have_http_status(:forbidden)
    expect(response.parsed_body).to include("code" => "tax_consent_required")
    expect(tax_audit_entries.last.metadata).to include("database_guard" => true)
    expect(linked_company_id).to be_nil
  end

  it "keeps a consent's signed document: deleting it is an audited 409" do
    tax_consent!(client, evidence)
    delete "/api/v1/tax_practice/returns/#{tax_return.id}/documents/#{evidence.id}", headers: tax_sign_in(preparer)
    expect(response).to have_http_status(:conflict)
    expect(response.parsed_body).to include("code" => "tax_document_is_consent_evidence")
    expect(tax_audit_entries.last).to have_attributes(event_category: "mutation", outcome: "denied", http_status: 409)
    expect(as_tax_staff(organization) { evidence.reload.deleted_at }).to be_nil
  end

  it "withholds the link (503) when its audit entry can't be written" do
    tax_consent!(client, evidence)
    allow(TaxAuditLog).to receive(:append!).and_raise(ActiveRecord::StatementInvalid, "audit down")
    link!
    expect(response).to have_http_status(:service_unavailable)
    expect(linked_company_id).to be_nil
  end
end
