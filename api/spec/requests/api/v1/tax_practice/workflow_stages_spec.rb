# frozen_string_literal: true

require "rails_helper"

# p2.05 (#972): per-organization Tax workflow stages behind
# TaxPractice::BaseController. Tax admins configure them; every Tax staff
# role can list them.
RSpec.describe "Api::V1::TaxPractice::WorkflowStages", type: :request do
  let(:organization) { create(:organization) }
  let(:other_org) { create(:organization) }
  let(:company) { create(:company, organization: organization) }
  let(:preparer) { create(:user, organization: organization, company: nil, role: :tax_only, clerk_id: "user_ws_preparer") }
  let(:tax_admin) { create(:user, organization: organization, company: company, role: :org_admin, clerk_id: "user_ws_admin") }
  let(:stages_path) { "/api/v1/tax_practice/workflow_stages" }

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
    tax_grant!(tax_admin, organization, tax_role: "admin")
  end

  after { RlsDatabase.reset_isolated_runtime_cache! }

  def stages(org = organization)
    as_tax_staff(org) { TaxWorkflowStage.for_organization(org).ordered.to_a }
  end

  it "seeds the platform defaults once with their behavior flags, logging the seed and the no-op" do
    post "#{stages_path}/seed_defaults", headers: tax_sign_in(tax_admin)
    expect(response).to have_http_status(:created), response.body
    body = response.parsed_body
    expect(body.fetch("seeded_count")).to eq(8)
    by_key = body.fetch("workflow_stages").index_by { |stage| stage.fetch("platform_default_key") }
    expect(by_key.fetch("ready_to_sign")).to include("requests_signature_on_entry" => true, "portal_action_kind" => "ready_to_sign",
      "notify_client" => true, "requires_signature_before_entry" => false)
    expect(by_key.fetch("filing")).to include("requires_signature_before_entry" => true, "is_terminal" => false)
    expect(by_key.fetch("complete")).to include("requires_signature_before_entry" => true, "is_terminal" => true)
    expect(by_key.fetch("documents_pending")).to include("portal_action_kind" => "documents_needed")
    expect(body.fetch("workflow_stages").pluck("position")).to eq((0..7).map { |index| index * 10 })

    # A renamed default isn't re-added, and nothing changes the second time.
    filing = stages.find { |stage| stage.platform_default_key == "filing" }
    patch "#{stages_path}/#{filing.id}", headers: tax_sign_in(tax_admin), as: :json,
      params: { workflow_stage: { name: "Submitted", slug: "submitted" } }
    expect(response).to have_http_status(:ok), response.body
    post "#{stages_path}/seed_defaults", headers: tax_sign_in(tax_admin)
    expect(response).to have_http_status(:ok)
    expect(response.parsed_body.fetch("seeded_count")).to eq(0)
    expect(stages.size).to eq(8)
    expect(stages(other_org)).to be_empty

    seeds = tax_audit_entries.select { |entry| entry.action.end_with?("#seed_defaults") }
    expect(seeds.map { |entry| [ entry.event_category, entry.outcome ] }).to eq([ %w[mutation success], %w[read success] ])
    expect(seeds.first.metadata.fetch("seeded_default_keys")).to include("filing", "complete")
    expect(payroll_audit_actions.grep(/tax_practice/)).to be_empty
  end

  it "lets every Tax staff role list stages and refuses non-admin changes, logging each refusal" do
    as_tax_staff(organization) { TaxWorkflowStage.seed_defaults!(organization) }
    get stages_path, headers: tax_sign_in(preparer)
    expect(response).to have_http_status(:ok)
    expect(response.parsed_body.fetch("workflow_stages").size).to eq(8)

    stage = stages.first
    [
      -> { post "#{stages_path}/seed_defaults", headers: tax_sign_in(preparer) },
      -> { post stages_path, headers: tax_sign_in(preparer), as: :json, params: { workflow_stage: { name: "Extra" } } },
      -> { patch "#{stages_path}/#{stage.id}", headers: tax_sign_in(preparer), as: :json, params: { workflow_stage: { name: "X" } } },
      -> { post "#{stages_path}/#{stage.id}/deactivate", headers: tax_sign_in(preparer) },
      -> { post "#{stages_path}/reorder", headers: tax_sign_in(preparer), as: :json, params: { stage_ids: [ stage.id ] } }
    ].each do |request|
      request.call
      expect(response).to have_http_status(:forbidden)
      expect(response.parsed_body.fetch("code")).to eq("tax_admin_required")
    end
    expect(tax_audit_entries.count { |entry| entry.outcome == "denied" && entry.reason == "Tax admin role required" }).to eq(5)
  end

  it "says which stage means waiting for review, whatever the firm did with its own" do
    as_tax_staff(organization) { TaxWorkflowStage.seed_defaults!(organization) }
    review_stages = lambda do |**params|
      get stages_path, headers: tax_sign_in(preparer), params: params
      listed = response.parsed_body.fetch("workflow_stages")
      expect(listed).to all(include("is_review_stage" => be_in([ true, false ])))
      listed.select { |stage| stage.fetch("is_review_stage") }.pluck("name")
    end
    in_review = stages.find { |stage| stage.platform_default_key == "in_review" }
    as_tax_staff(organization) { in_review.update!(name: "Second look") }
    expect(review_stages.call).to eq([ "Second look" ])

    # Turned off, returns are approved where they are prepared: being there doesn't mean waiting for review.
    as_tax_staff(organization) { in_review.update!(is_active: false) }
    expect(review_stages.call).to eq([])

    as_tax_staff(organization) do
      TaxWorkflowStage.create!(organization: organization, name: "Partner check", slug: "partner_check", position: in_review.position)
    end
    expect(review_stages.call).to eq([ "Partner check" ])
    expect(review_stages.call(active: "true")).to eq([ "Partner check" ])

    post "#{stages_path}/reorder", headers: tax_sign_in(tax_admin), as: :json, params: { stage_ids: stages.map(&:id) }
    expect(response.parsed_body.fetch("workflow_stages").select { |stage| stage.fetch("is_review_stage") }.pluck("name")).to eq([ "Partner check" ])
  end

  it "creates, edits, reorders, deactivates and reactivates stages with logged field and flag names" do
    post stages_path, headers: tax_sign_in(tax_admin), as: :json, params: { workflow_stage: {
      name: "E-file Queue", color: "#123ABC", requires_signature_before_entry: true, portal_action_kind: "none", position: 5
    } }
    expect(response).to have_http_status(:created), response.body
    created = response.parsed_body.fetch("workflow_stage")
    expect(created).to include("slug" => "e_file_queue", "requires_signature_before_entry" => true, "is_active" => true)

    post stages_path, headers: tax_sign_in(tax_admin), as: :json,
      params: { workflow_stage: { name: "Dup", slug: "e_file_queue", portal_action_kind: "teleport", color: "red" } }
    expect(response).to have_http_status(:unprocessable_content)
    expect(response.parsed_body).to include("code" => "workflow_stage_invalid")
    expect(response.parsed_body.fetch("errors")).to include(a_string_matching(/Slug/), a_string_matching(/Portal action kind/),
      a_string_matching(/Color/))
    refusal = tax_audit_entries.last
    expect(refusal).to have_attributes(event_category: "mutation", outcome: "denied", http_status: 422)
    expect(refusal.metadata.fetch("invalid_fields")).to include("slug", "portal_action_kind", "color")

    patch "#{stages_path}/#{created.fetch('id')}", headers: tax_sign_in(tax_admin), as: :json,
      params: { workflow_stage: { is_terminal: true, requests_signature_on_entry: true, name: "Queue" } }
    expect(response).to have_http_status(:ok), response.body
    entry = tax_audit_entries.last
    expect(entry.metadata.fetch("behavior_flags_changed")).to eq(%w[is_terminal requests_signature_on_entry])
    expect(entry.metadata.fetch("changed_fields")).to include("name", "is_terminal")

    as_tax_staff(organization) { TaxWorkflowStage.seed_defaults!(organization) }
    ids = stages.map(&:id).reverse
    post "#{stages_path}/reorder", headers: tax_sign_in(tax_admin), as: :json, params: { stage_ids: ids }
    expect(response).to have_http_status(:ok), response.body
    expect(stages.map(&:id)).to eq(ids)

    post "#{stages_path}/reorder", headers: tax_sign_in(tax_admin), as: :json, params: { stage_ids: ids.first(3) }
    expect(response).to have_http_status(:unprocessable_content)
    expect(response.parsed_body.fetch("code")).to eq("workflow_stage_order_invalid")

    post "#{stages_path}/#{created.fetch('id')}/deactivate", headers: tax_sign_in(tax_admin)
    expect(response.parsed_body.dig("workflow_stage", "is_active")).to be(false)
    post "#{stages_path}/#{created.fetch('id')}/deactivate", headers: tax_sign_in(tax_admin)
    expect(response).to have_http_status(:ok)
    expect(tax_audit_entries.last).to have_attributes(event_category: "read", outcome: "success")
    get stages_path, headers: tax_sign_in(preparer), params: { active: "true" }
    expect(response.parsed_body.fetch("workflow_stages").pluck("id")).not_to include(created.fetch("id"))
    post "#{stages_path}/#{created.fetch('id')}/activate", headers: tax_sign_in(tax_admin)
    expect(response.parsed_body.dig("workflow_stage", "is_active")).to be(true)
  end

  it "refuses requiring a signature on a stage that holds unsigned returns, and allows it once they are signed" do
    stage = as_tax_staff(organization) { TaxWorkflowStage.create!(organization: organization, name: "Final Check") }
    client = as_tax_staff(organization) { TaxClient.create!(organization: organization, first_name: "Avery", last_name: "Sample") }
    tax_return = as_tax_staff(organization) do
      TaxReturn.create!(organization: organization, tax_client: client, tax_year: 2026, stage: stage, signature_status: "requested")
    end

    patch "#{stages_path}/#{stage.id}", headers: tax_sign_in(tax_admin), as: :json,
      params: { workflow_stage: { requires_signature_before_entry: true, name: "Renamed" } }
    expect(response).to have_http_status(:unprocessable_content)
    expect(response.parsed_body.fetch("code")).to eq("stage_has_unsigned_returns")
    expect(tax_audit_entries.last).to have_attributes(event_category: "mutation", outcome: "denied", http_status: 422,
      resource_type: "TaxWorkflowStage")
    expect(tax_audit_entries.last.metadata).to include("code" => "stage_has_unsigned_returns", "stage_id" => stage.id)
    expect(as_tax_staff(organization) { stage.reload.slice(:requires_signature_before_entry, :name) })
      .to eq("requires_signature_before_entry" => false, "name" => "Final Check")

    as_tax_staff(organization) { tax_return.update!(signature_status: "waived") }
    patch "#{stages_path}/#{stage.id}", headers: tax_sign_in(tax_admin), as: :json,
      params: { workflow_stage: { requires_signature_before_entry: true } }
    expect(response).to have_http_status(:ok), response.body
    expect(response.parsed_body.dig("workflow_stage", "requires_signature_before_entry")).to be(true)
  end

  it "logs a stage edit that changes nothing as a read" do
    stage = as_tax_staff(organization) { TaxWorkflowStage.create!(organization: organization, name: "Steady") }
    patch "#{stages_path}/#{stage.id}", headers: tax_sign_in(tax_admin), as: :json, params: { workflow_stage: { name: "Steady" } }
    expect(response).to have_http_status(:ok)
    expect(tax_audit_entries.last).to have_attributes(event_category: "read", outcome: "success", resource_id: stage.id.to_s)
    expect(tax_audit_entries.last.metadata).to include("unchanged" => true)
  end

  it "refuses seeding defaults that would take the organization past the stage limit" do
    as_tax_staff(organization) do
      95.times { |index| TaxWorkflowStage.create!(organization: organization, name: "Custom #{index}") }
    end
    post "#{stages_path}/seed_defaults", headers: tax_sign_in(tax_admin)
    expect(response).to have_http_status(:unprocessable_content)
    expect(response.parsed_body.fetch("code")).to eq("workflow_stage_limit")
    expect(tax_audit_entries.last).to have_attributes(outcome: "denied", http_status: 422)
    expect(stages.size).to eq(95)
  end

  it "returns a logged 404 for another organization's stage or an out-of-range ID" do
    other = as_tax_staff(other_org) { TaxWorkflowStage.create!(organization: other_org, name: "Hidden") }
    patch "#{stages_path}/#{other.id}", headers: tax_sign_in(tax_admin), as: :json, params: { workflow_stage: { name: "Mine" } }
    expect(response).to have_http_status(:not_found)
    post "#{stages_path}/#{2**63}/activate", headers: tax_sign_in(tax_admin)
    expect(response).to have_http_status(:not_found)
    expect(tax_audit_entries.last(2).map(&:outcome)).to eq(%w[denied denied])
    expect(as_tax_staff(other_org) { other.reload.name }).to eq("Hidden")
  end

  it "withholds the list (503) when its read can't be logged" do
    allow(TaxAuditLog).to receive(:append!).and_call_original
    get stages_path, headers: tax_sign_in(preparer)
    expect(response).to have_http_status(:ok)
    allow(TaxAuditLog).to receive(:append!).and_raise(ActiveRecord::StatementInvalid, "audit sink down")
    get stages_path, headers: tax_sign_in(preparer)
    expect(response).to have_http_status(:service_unavailable)
    expect(response.parsed_body).to eq("error" => TaxAuditable::UNAVAILABLE[:error], "code" => "tax_audit_unavailable")
  end
end
