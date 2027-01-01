# frozen_string_literal: true

require "rails_helper"

RSpec.describe "Tax return review", type: :request do
  let(:organization) { create(:organization) }
  let(:preparer) { tax_staff("preparer") }
  let(:reviewer) { tax_staff("reviewer") }
  let(:admin) { tax_staff("admin", tax_role: "admin") }
  let(:other_staff) { tax_staff("other") }
  let(:returns_path) { "/api/v1/tax_practice/returns" }
  let(:settings_path) { "/api/v1/tax_practice/settings" }
  let(:stages) { as_tax_staff(organization) { TaxWorkflowStage.seed_defaults!(organization).index_by(&:platform_default_key) } }
  let(:client) { as_tax_staff(organization) { TaxClient.create!(organization: organization, first_name: "Demo", last_name: "Review") } }
  let(:tax_return) do
    create_return!(stage: stages.fetch("in_review"), assigned_to: preparer, reviewed_by: reviewer)
  end

  before do
    RlsDatabase.reset_isolated_runtime_cache!
    tax_workspace_on!(organization)
  end

  after { RlsDatabase.reset_isolated_runtime_cache! }

  def tax_staff(label, org: organization, tax_role: "employee")
    user = create(:user, organization: org, company: nil, role: :tax_only, clerk_id: "user_approval_#{label}",
      name: "Demo #{label.capitalize}")
    tax_grant!(user, org, tax_role: tax_role)
    user
  end

  def create_return!(**attributes)
    as_tax_staff(organization) do
      TaxReturn.create!({ organization: organization, tax_client: client, tax_year: 2026 }.merge(attributes))
    end
  end

  def path(record = tax_return)
    "#{returns_path}/#{record.id}"
  end

  def approve(actor = reviewer, record: tax_return, version: record.updated_at.iso8601(6), **options)
    post "#{path(record)}/approve", headers: tax_sign_in(actor), as: :json,
      params: { expected_updated_at: version, **options }
  end

  def set_policy(policy)
    patch settings_path, headers: tax_sign_in(admin), as: :json, params: { settings: { self_approval_policy: policy } }
    expect(response).to have_http_status(:ok), response.body
  end

  def change_return(**changes)
    patch path, headers: tax_sign_in(preparer), as: :json, params: { tax_return: changes }
  end

  def history
    as_tax_staff(organization) { tax_return.workflow_events.chronological.to_a }
  end

  it "approves and moves in one save, recording what happened and using the stage's signature behavior" do
    approve(skip_client_email: true)

    expect(response).to have_http_status(:ok), response.body
    expect(response.parsed_body.fetch("return")).to include("signature_status" => "requested",
      "stage" => include("id" => stages.fetch("ready_to_sign").id),
      "review" => include("approved_by" => reviewer.name, "approved_at" => be_present))
    expect(history).to include(have_attributes(event_type: "approved", actor_name: reviewer.name))
    expect(response.parsed_body.fetch("client_email")).to include("status" => "skipped", "skip_reason" => "staff_skipped")
    approve
    expect(response.parsed_body["code"]).to eq("tax_review_already_approved")
  end

  it "lets a Tax admin who did not prepare the work approve without being the assigned reviewer" do
    approve(admin)
    expect(response).to have_http_status(:ok), response.body
    expect(response.parsed_body.dig("return", "review", "approved_by")).to eq(admin.name)
  end

  it "leaves letters exempt, but allows a reviewer to approve one" do
    letter = create_return!(stage: stages.fetch("in_review"), return_type: "notice", assigned_to: preparer, reviewed_by: reviewer)
    approve(record: letter, move_to_next_stage: false)
    expect(response).to have_http_status(:ok), response.body
    expect(response.parsed_body.fetch("return")).to include("stage" => include("id" => stages.fetch("in_review").id))

    post returns_path, headers: tax_sign_in(preparer), as: :json, params: {
      tax_return: { tax_client_id: client.id, return_type: "notice", tax_year: 2025,
        tax_workflow_stage_id: stages.fetch("ready_to_sign").id }
    }
    expect(response).to have_http_status(:created), response.body
  end

  it "refuses a stale page, and doesn't record an approval or move" do
    previous = tax_return.updated_at.iso8601(6)
    as_tax_staff(organization) { TaxReturn.find(tax_return.id).update!(notes: "Changed while the page was open") }
    approve(version: previous)

    expect(response).to have_http_status(:unprocessable_content)
    expect(response.parsed_body["code"]).to eq("tax_review_stale")
    expect(history).to be_empty
  end

  it "refuses stage entry on create and transition, and filing on PATCH even after signing" do
    create_body = { tax_client_id: client.id, tax_year: 2025, tax_workflow_stage_id: stages.fetch("ready_to_sign").id }
    post returns_path, headers: tax_sign_in(preparer), as: :json, params: { tax_return: create_body }
    expect(response.parsed_body).to include("code" => "tax_review_required", "error" => "A reviewer needs to approve this first.")

    post "#{path}/transition", headers: tax_sign_in(preparer), as: :json,
      params: { tax_workflow_stage_id: stages.fetch("ready_to_sign").id }
    expect(response.parsed_body["code"]).to eq("tax_review_required")

    change_return(signature_status: "signed")
    expect(response).to have_http_status(:ok), response.body
    change_return(filing_status: "filed_irs")
    expect(response.parsed_body["code"]).to eq("tax_review_required")
    change_return(filed_at: Time.current.iso8601)
    expect(response.parsed_body["code"]).to eq("tax_review_required")
  end

  it "clears approval on send back, records the note for staff, and refuses a material edit until then" do
    approve
    expect(response).to have_http_status(:ok), response.body
    version = response.parsed_body.dig("return", "review", "expected_updated_at")
    change_return(tax_outcome_status: "refund", tax_outcome_amount_cents: 5_000)
    expect(response.parsed_body).to include("error" => "Send it back first, then change it.")

    post "#{path}/send_back", headers: tax_sign_in(reviewer), as: :json,
      params: { expected_updated_at: version, send_back_note: "Check the year on the form" }
    expect(response).to have_http_status(:ok), response.body
    expect(response.parsed_body.fetch("return")).to include("stage" => include("id" => stages.fetch("in_preparation").id),
      "review" => include("approved_by" => nil))
    expect(history.last).to have_attributes(event_type: "sent_back", description: "Sent back: Check the year on the form")
    change_return(tax_outcome_status: "refund", tax_outcome_amount_cents: 5_000)
    expect(response).to have_http_status(:ok), response.body
  end

  it "lets staff bill a historical return and requires review again after sending it back" do
    historical = TaxReturn.new(organization: organization, tax_client: client, tax_year: 2026,
      form_type: "Form  1040", tax_outcome_status: "refund", tax_outcome_amount_cents: 5_000,
      signature_status: "signed", signed_at: Time.current, filing_status: "filed_irs", filed_at: Time.current,
      received_at: Time.current, stage: stages.fetch("filing"), assigned_to: preparer, reviewed_by: reviewer, legacy_source_id: "701",
      review_rule_exempt: true)
    TenantScope.as_tax_system(reason: "Import a historical Tax return in the spec", actor: "spec") do
      connection = TaxReturn.connection
      connection.execute("SET LOCAL app.tax_return_history_import = 'on'")
      historical.save!(validate: false)
      connection.execute("SET LOCAL app.tax_return_history_import = ''")
    end

    patch path(historical), headers: tax_sign_in(preparer), as: :json, params: { tax_return: { base_fee_cents: 8_000 } }
    expect(response).to have_http_status(:ok), response.body
    updated = response.parsed_body.fetch("return")
    expect(updated).to include("form_type" => "Form  1040", "tax_outcome_amount_cents" => 5_000, "base_fee_cents" => 8_000,
      "review" => include("before_rule" => true))

    post "#{path(historical)}/send_back", headers: tax_sign_in(reviewer), as: :json,
      params: { expected_updated_at: updated.dig("review", "expected_updated_at"), send_back_note: "Check the form" }
    expect(response).to have_http_status(:ok), response.body
    expect(response.parsed_body.fetch("return")).to include("filing_status" => "not_filed", "filed_at" => nil,
      "review" => include("before_rule" => false, "sent_back_note" => "Sent back: Check the form"))
  end

  it "keeps approval for fees, notes, due dates and a preparer change, then clears it when approved facts change" do
    approve(move_to_next_stage: false)
    expect(response).to have_http_status(:ok), response.body
    change_return(base_fee_cents: 8_000, notes: "Call in the morning", due_on: "2027-04-15", assigned_to_id: other_staff.id)
    expect(response.parsed_body.dig("return", "review", "approved_by")).to eq(reviewer.name)

    change_return(jurisdiction: "federal")
    expect(response).to have_http_status(:ok), response.body
    expect(response.parsed_body.dig("return", "review", "approved_by")).to be_nil
  end

  it "refuses review details from PATCH and reports the reason for skipping an unapproved bulk move" do
    change_return(review_rule_exempt: true, review_approval_event_id: 100)
    expect(response.parsed_body.dig("return", "review")).to include("before_rule" => false, "approved_by" => nil)

    post "#{returns_path}/bulk", headers: tax_sign_in(preparer), as: :json,
      params: { ids: [ tax_return.id ], bulk_action: "move_stage", value: stages.fetch("ready_to_sign").id }
    expect(response).to have_http_status(:ok), response.body
    expect(response.parsed_body.fetch("run")).to include("failed" => 1, "changed" => 0,
      "results" => [ include("code" => "tax_review_required", "message" => "A reviewer needs to approve this first.") ])
  end

  it "refuses turning on the review rule while an unapproved return is in the stage" do
    stage_path = "/api/v1/tax_practice/workflow_stages/#{tax_return.tax_workflow_stage_id}"
    patch stage_path, headers: tax_sign_in(admin), as: :json, params: { workflow_stage: { requires_review_before_entry: true } }
    expect(response).to have_http_status(:unprocessable_content)
    expect(response.parsed_body["code"]).to eq("stage_has_unapproved_returns")

    approve(move_to_next_stage: false)
    expect(response).to have_http_status(:ok), response.body
    patch stage_path, headers: tax_sign_in(admin), as: :json, params: { workflow_stage: { requires_review_before_entry: true } }
    expect(response).to have_http_status(:ok), response.body
  end

  it "refuses both actions without access to this return" do
    foreign_org = create(:organization)
    tax_workspace_on!(foreign_org)
    outsider = tax_staff("outsider", org: foreign_org)
    company = create(:company, organization: organization)
    payroll_only = create(:user, organization: organization, company: company, role: :admin, clerk_id: "user_review_payroll_only")
    client_user = create(:user, organization: organization, role: :tax_client, company: nil, clerk_id: "user_review_client")
    revoked = tax_staff("revoked")
    grant_admin = admin
    TenantScope.as_system(reason: "Revoke test reviewer") do
      TaxStaffAccessGrant.find_by!(user: revoked).update!(status: "revoked", revoked_at: Time.current, revoked_by: grant_admin)
    end

    %w[approve send_back].each do |action|
      { outsider => 404, payroll_only => 403, revoked => 403, client_user => 403, nil => 401 }.each do |user, status|
        headers = user ? tax_sign_in(user) : {}
        post "#{path}/#{action}", headers: headers, as: :json,
          params: { expected_updated_at: tax_return.tax_review_version, send_back_note: "Fix the form" }
        expect(response).to have_http_status(status), response.body
      end
    end
    expect(history).to be_empty
  end

  it "logs before and after when the Tax admin changes the firm's setting" do
    set_policy("nobody")
    expect(tax_audit_entries.last.metadata).to include("previous_self_approval_policy" => "admins_with_reason",
      "self_approval_policy" => "nobody")

    patch settings_path, headers: tax_sign_in(reviewer), as: :json, params: { settings: { self_approval_policy: "anyone_with_reason" } }
    expect(response).to have_http_status(:forbidden)
  end

  %w[nobody admins_with_reason anyone_with_reason].product(%i[admin reviewer preparer]).each do |policy, role|
    it "checks #{policy} when #{role} prepared the return" do
      set_policy(policy)
      actor = public_send(role)
      assigned_reviewer = role == :preparer ? reviewer : actor
      record = create_return!(stage: stages.fetch("in_review"), assigned_to: actor, reviewed_by: assigned_reviewer)
      permitted = policy != "nobody" && (role == :admin || (role == :reviewer && policy == "anyone_with_reason"))

      approve(actor, record: record, review_reason: "x")
      expect(response.status).to be_between(400, 499)
      approve(actor, record: record, review_reason: "Second reviewer away")
      if permitted
        expect(response).to have_http_status(:ok), response.body
        events = as_tax_staff(organization) { record.workflow_events.where(event_type: "approved").to_a }
        expect(events.sole.description).to eq("Approved their own work: Second reviewer away")
      else
        expect(response.status).to be_between(400, 499)
      end
    end
  end

  it "counts a former preparer and a return with no past preparer as the reviewer's own work" do
    set_policy("nobody")
    record = create_return!(stage: stages.fetch("in_review"), assigned_to: reviewer, reviewed_by: reviewer)
    new_preparer = other_staff
    as_tax_staff(organization) { record.update!(assigned_to: new_preparer) }
    approve(reviewer, record: record)
    expect(response.parsed_body["code"]).to eq("tax_review_self_approval_denied")

    unassigned = create_return!(stage: stages.fetch("in_review"), tax_year: 2025, reviewed_by: reviewer)
    approve(reviewer, record: unassigned)
    expect(response.parsed_body["code"]).to eq("tax_review_self_approval_denied")
  end
end
