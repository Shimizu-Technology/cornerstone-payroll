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

  it "lets staff correct a letter in a flagged stage and clears its optional approval" do
    letter = create_return!(stage: stages.fetch("in_review"), return_type: "notice", assigned_to: preparer, reviewed_by: reviewer)
    approve(record: letter)
    expect(response).to have_http_status(:ok), response.body

    patch path(letter), headers: tax_sign_in(preparer), as: :json, params: { tax_return: { form_type: "Corrected notice" } }
    expect(response).to have_http_status(:ok), response.body
    expect(response.parsed_body.fetch("return")).to include("form_type" => "Corrected notice",
      "review" => include("approved_by" => nil))

    patch path(letter), headers: tax_sign_in(preparer), as: :json, params: { tax_return: { return_type: "individual" } }
    expect(response.parsed_body["error"]).to eq("Send it back first, then change it.")

    approve(skip_client_email: true)
    expect(response).to have_http_status(:ok), response.body
    change_return(return_type: "notice")
    expect(response.parsed_body["error"]).to eq("Send it back first, then change it.")
  end

  it "uses the last active stage before review is required when the seeded stage is inactive" do
    as_tax_staff(organization) { stages.fetch("in_review").update!(is_active: false) }
    record = create_return!(stage: stages.fetch("in_preparation"), assigned_to: preparer, reviewed_by: reviewer)
    get path(record), headers: tax_sign_in(reviewer)
    expect(response.parsed_body.dig("return", "review")).to include("in_review" => true, "can_approve" => true)

    approve(record: record, skip_client_email: true)
    expect(response).to have_http_status(:ok), response.body
    expect(response.parsed_body.dig("return", "stage", "id")).to eq(stages.fetch("ready_to_sign").id)

    post "#{path(record)}/send_back", headers: tax_sign_in(reviewer), as: :json,
      params: { expected_updated_at: response.parsed_body.dig("return", "review", "expected_updated_at"), send_back_note: "Check the form" }
    expect(response).to have_http_status(:ok), response.body
    expect(response.parsed_body.dig("return", "stage", "id")).to eq(stages.fetch("documents_pending").id)
  end

  it "saves the approval in place when the next stage requires a signature" do
    ready = stages.fetch("ready_to_sign")
    as_tax_staff(organization) { ready.update!(requires_review_before_entry: false) }
    filing = stages.fetch("filing")

    approve(expected_next_stage_id: filing.id)

    expect(response).to have_http_status(:ok), response.body
    expect(response.parsed_body).to include("message" => "Return approved. It will stay here until it’s signed or the signature is waived.",
      "client_email" => nil, "return" => include("stage" => include("id" => stages.fetch("in_review").id),
        "review" => include("approved_by" => reviewer.name)))
  end

  it "sends a return back to its only preparation stage when the seeded review stage is inactive" do
    stages_to_hide = stages.values_at("intake_received", "documents_pending", "in_review").map(&:id)
    as_tax_staff(organization) { TaxWorkflowStage.for_organization(organization).where(id: stages_to_hide).update_all(is_active: false) }
    preparation = stages.fetch("in_preparation")
    record = create_return!(stage: preparation, assigned_to: preparer, reviewed_by: reviewer)
    approve(record: record, skip_client_email: true)
    expect(response).to have_http_status(:ok), response.body

    post "#{path(record)}/send_back", headers: tax_sign_in(reviewer), as: :json,
      params: { expected_updated_at: response.parsed_body.dig("return", "review", "expected_updated_at"), send_back_note: "Check the form" }
    expect(response).to have_http_status(:ok), response.body
    expect(response.parsed_body.fetch("return")).to include("stage" => include("id" => preparation.id),
      "review" => include("approved_by" => nil))
  end

  it "sends a flagged return back from its own stage when there is no stage before the first flagged stage" do
    as_tax_staff(organization) do
      TaxWorkflowStage.for_organization(organization).where(id: stages.fetch("in_review").id)
        .update_all(is_active: false, platform_default_key: nil)
      stages.fetch("intake_received").update!(requires_review_before_entry: true)
    end
    letter = create_return!(stage: stages.fetch("ready_to_sign"), return_type: "notice", assigned_to: preparer, reviewed_by: reviewer)
    post "#{path(letter)}/send_back", headers: tax_sign_in(reviewer), as: :json,
      params: { expected_updated_at: letter.tax_review_version, send_back_note: "Check the form" }
    expect(response).to have_http_status(:ok), response.body
    expect(response.parsed_body.dig("return", "stage", "id")).to eq(stages.fetch("in_preparation").id)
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

  it "cancels a waiting client email and clears the portal signature request when sent back" do
    allow(TaxReturns::StageNotice).to receive(:gate_reason).with(organization).and_return(nil)
    record = tax_return
    current = as_tax_staff(organization) do
      client.update!(email: "review-client@example.test")
      record.update!(portal_visible: true)
      record.tax_review_version
    end
    approve(version: current)
    expect(response).to have_http_status(:ok), response.body
    expect(response.parsed_body.dig("client_email", "status")).to eq("pending")

    post "#{path}/send_back", headers: tax_sign_in(reviewer), as: :json,
      params: { expected_updated_at: response.parsed_body.dig("return", "review", "expected_updated_at"), send_back_note: "Check the form" }
    expect(response).to have_http_status(:ok), response.body
    as_tax_staff(organization) do
      expect(TaxPracticeNotification.for_organization(organization).where(tax_return_id: record.id).sole)
        .to have_attributes(status: "skipped", skip_reason: "replaced_by_later_move")
      record.reload
      expect(record).to have_attributes(signature_status: "not_needed", signature_requested_at: nil)
      presenter = TaxPortal::ReturnPresenter.new(organization_id: organization.id, returns: [ record ], can_upload: false,
        bills: instance_double(TaxPortal::BillPresenter, bill: nil))
      expect(presenter.summaries.sole.fetch(:action_items).pluck(:kind)).not_to include("signature_needed", "ready_to_sign")
    end
  end

  it "lets the reviewer become the preparer after approval but refuses approval in the other order under nobody" do
    set_policy("nobody")
    approve(move_to_next_stage: false)
    expect(response).to have_http_status(:ok), response.body
    change_return(assigned_to_id: reviewer.id)
    expect(response.parsed_body.dig("return", "review", "approved_by")).to eq(reviewer.name)
    change_return(form_type: "Corrected 1040")
    expect(response.parsed_body.dig("return", "review", "approved_by")).to be_nil
    approve(version: response.parsed_body.dig("return", "review", "expected_updated_at"))
    expect(response.parsed_body["code"]).to eq("tax_review_self_approval_denied")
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
      { outsider => [ 404, nil ], payroll_only => [ 403, "tax_grant_required" ], revoked => [ 403, "tax_grant_required" ],
        client_user => [ 403, "tax_client_route_forbidden" ], nil => [ 401, nil ] }.each do |user, (status, code)|
        headers = user ? tax_sign_in(user) : {}
        post "#{path}/#{action}", headers: headers, as: :json,
          params: { expected_updated_at: tax_return.tax_review_version, send_back_note: "Fix the form" }
        expect(response).to have_http_status(status), response.body
        expect(response.parsed_body["code"]).to eq(code)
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
      denied_code = role == :preparer ? "tax_review_reviewer_required" : "tax_review_self_approval_denied"
      expect(response.parsed_body["code"]).to eq(permitted ? "tax_review_reason_required" : denied_code)
      approve(actor, record: record, review_reason: "Second reviewer away")
      if permitted
        expect(response).to have_http_status(:ok), response.body
        events = as_tax_staff(organization) { record.workflow_events.where(event_type: "approved").to_a }
        expect(events.sole.description).to eq("Approved their own work: Second reviewer away")
      else
        expect(response.parsed_body["code"]).to eq(denied_code)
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
