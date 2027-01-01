# frozen_string_literal: true

require "rails_helper"

# p2.05 (#972): Tax returns, Notice Responses, income sources, fees and the
# append-only workflow history behind TaxPractice::BaseController.
RSpec.describe "Api::V1::TaxPractice::TaxReturns", type: :request do
  let(:organization) { create(:organization) }
  let(:other_org) { create(:organization) }
  let(:company) { create(:company, organization: organization) }
  let(:preparer) do
    create(:user, organization: organization, company: nil, role: :tax_only, clerk_id: "user_tr_preparer",
      name: "Pat Preparer", email: "pat.preparer@example.test")
  end
  let(:reviewer) { create(:user, organization: organization, company: nil, role: :tax_only, clerk_id: "user_tr_reviewer") }
  let(:payroll_only) { create(:user, organization: organization, company: company, role: :admin, clerk_id: "user_tr_payroll") }
  let(:returns_path) { "/api/v1/tax_practice/returns" }
  let!(:client) { create_client!(first_name: "Avery", last_name: "Sample") }
  let!(:stages) { as_tax_staff(organization) { TaxWorkflowStage.seed_defaults!(organization).index_by(&:platform_default_key) } }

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
    tax_grant!(reviewer, organization)
  end

  after { RlsDatabase.reset_isolated_runtime_cache! }

  def create_client!(org = organization, **attributes)
    as_tax_staff(org) { TaxClient.create!({ organization: org, client_type: "individual" }.merge(attributes)) }
  end

  def create_return!(**attributes)
    post returns_path, headers: tax_sign_in(preparer), as: :json,
      params: { tax_return: { tax_client_id: client.id, tax_year: 2026 }.merge(attributes) }
    expect(response).to have_http_status(:created), response.body
    response.parsed_body.fetch("return")
  end

  def transition(tax_return_id, stage)
    post "#{returns_path}/#{tax_return_id}/transition", headers: tax_sign_in(preparer), as: :json,
      params: { tax_workflow_stage_id: stage.id }
  end

  def events_for(tax_return_id)
    as_tax_staff(organization) { TaxReturnWorkflowEvent.where(tax_return_id: tax_return_id).chronological.to_a }
  end

  it "creates an individual return, appends its creation event with the actor's name and logs field names only" do
    body = create_return!(form_type: "1040", jurisdiction: "guam", tax_workflow_stage_id: stages.fetch("intake_received").id,
      assigned_to_id: preparer.id, notes: "Client prefers mornings", due_on: "2027-04-15")
    expect(body).to include("tax_year" => 2026, "return_type" => "individual", "jurisdiction" => "guam", "form_type" => "1040",
      "client_display_name" => "Sample, Avery", "signature_status" => "not_needed", "payment_status" => "unpaid",
      "portal_visible" => false, "documents_enabled" => true, "due_on" => "2027-04-15")
    expect(body.dig("stage", "slug")).to eq("intake_received")
    expect(body.fetch("assigned_to")).to eq("id" => preparer.id, "name" => "Pat Preparer")
    expect(body).not_to have_key("notice_routing")
    expect(body.fetch("events").size).to eq(1)

    event = events_for(body.fetch("id")).sole
    expect(event).to have_attributes(event_type: "return_created", actor_type: "staff", actor_user_id: preparer.id,
      actor_name: "Pat Preparer", actor_email: "pat.preparer@example.test", organization_id: organization.id)
    entry = tax_audit_entries.last
    expect(entry).to have_attributes(event_category: "mutation", outcome: "success", resource_type: "TaxReturn",
      tax_client_id: client.id, actor_user_id: preparer.id)
    expect(entry.metadata.fetch("changed_fields")).to include("notes", "form_type")
    expect(entry.metadata.to_json).not_to include("mornings")
    expect(payroll_audit_actions.grep(/tax_practice/)).to be_empty
  end

  it "supports every return type and jurisdiction and refuses a duplicate work item with a logged 422" do
    TaxReturn::RETURN_TYPES.each_with_index do |type, index|
      create_return!(return_type: type, jurisdiction: TaxReturn::JURISDICTIONS[index % 4], tax_year: 2020 + index)
    end
    create_return!(return_type: "business", form_type: "1120", tax_year: 2026)

    post returns_path, headers: tax_sign_in(preparer), as: :json,
      params: { tax_return: { tax_client_id: client.id, tax_year: 2026, return_type: "business", form_type: " 1120 " } }
    expect(response).to have_http_status(:unprocessable_content)
    expect(response.parsed_body.fetch("code")).to eq("tax_return_duplicate")
    expect(tax_audit_entries.last).to have_attributes(outcome: "denied", http_status: 422)

    # A concurrent create that passes validation still gets a clean 422, never a 500.
    allow_any_instance_of(TaxReturn).to receive(:valid?).and_return(true)
    post returns_path, headers: tax_sign_in(preparer), as: :json,
      params: { tax_return: { tax_client_id: client.id, tax_year: 2026, return_type: "business", form_type: "1120" } }
    expect(response).to have_http_status(:unprocessable_content)
    expect(response.parsed_body.fetch("code")).to eq("tax_return_duplicate")
    expect(tax_audit_entries.last.metadata.fetch("code")).to eq("tax_return_duplicate")
  end

  it "refuses moving into a signature-required stage by its flag, even after the slug is renamed, until signed or waived" do
    tax_return = create_return!(tax_workflow_stage_id: stages.fetch("in_review").id, assigned_to_id: preparer.id, reviewed_by_id: reviewer.id)
    post "#{returns_path}/#{tax_return.fetch('id')}/approve", headers: tax_sign_in(reviewer), as: :json,
      params: { expected_updated_at: tax_return.dig("review", "expected_updated_at"), move_to_next_stage: false }
    expect(response).to have_http_status(:ok), response.body
    filing = stages.fetch("filing")
    as_tax_staff(organization) { filing.update!(slug: "step_six", name: "Paperwork", position: 0) }

    transition(tax_return.fetch("id"), filing)
    expect(response).to have_http_status(:unprocessable_content)
    expect(response.parsed_body.fetch("code")).to eq("signature_required_before_filing")
    refusal = tax_audit_entries.last
    expect(refusal).to have_attributes(event_category: "mutation", outcome: "denied", http_status: 422, tax_client_id: client.id)
    expect(refusal.metadata).to include("code" => "signature_required_before_filing", "stage_id" => filing.id)
    expect(as_tax_staff(organization) { TaxReturn.find(tax_return.fetch("id")).tax_workflow_stage_id }).to eq(stages.fetch("in_review").id)

    # Entering a stage that requests a signature asks for one.
    transition(tax_return.fetch("id"), stages.fetch("ready_to_sign"))
    expect(response).to have_http_status(:ok), response.body
    expect(response.parsed_body.dig("return", "signature_status")).to eq("requested")
    expect(response.parsed_body.dig("return", "signature_requested_at")).to be_present

    patch "#{returns_path}/#{tax_return.fetch('id')}", headers: tax_sign_in(preparer), as: :json,
      params: { tax_return: { tax_workflow_stage_id: filing.id } }
    expect(response.parsed_body.fetch("code")).to eq("use_transition")
    expect(tax_audit_entries.last.metadata).to include("code" => "use_transition", "tax_return_id" => tax_return.fetch("id"))

    patch "#{returns_path}/#{tax_return.fetch('id')}", headers: tax_sign_in(preparer), as: :json,
      params: { tax_return: { signature_status: "signed" } }
    expect(response).to have_http_status(:ok), response.body
    expect(response.parsed_body.dig("return", "signed_at")).to be_present
    transition(tax_return.fetch("id"), filing)
    expect(response).to have_http_status(:ok), response.body
    expect(response.parsed_body.dig("return", "stage", "id")).to eq(filing.id)

    # Staff can say which day the taxpayer signed, never one after today.
    patch "#{returns_path}/#{tax_return.fetch('id')}", headers: tax_sign_in(preparer), as: :json,
      params: { tax_return: { signed_at: 3.days.from_now.iso8601 } }
    expect(response).to have_http_status(:unprocessable_entity)
    expect(response.parsed_body.fetch("errors")).to eq([ "Signed at can't be in the future" ])
    patch "#{returns_path}/#{tax_return.fetch('id')}", headers: tax_sign_in(preparer), as: :json,
      params: { tax_return: { filing_status: "filed_drt", filed_at: 3.days.from_now.iso8601 } }
    expect(response).to have_http_status(:unprocessable_entity)
    expect(response.parsed_body.fetch("errors")).to eq([ "Filed at can't be in the future" ])
    signed_on = 2.days.ago.in_time_zone("Pacific/Guam").beginning_of_day
    patch "#{returns_path}/#{tax_return.fetch('id')}", headers: tax_sign_in(preparer), as: :json,
      params: { tax_return: { signature_status: "signed", signed_at: signed_on.iso8601 } }
    expect(Time.zone.parse(response.parsed_body.dig("return", "signed_at"))).to eq(signed_on)

    # Losing the signature while in the stage is refused too.
    patch "#{returns_path}/#{tax_return.fetch('id')}", headers: tax_sign_in(preparer), as: :json,
      params: { tax_return: { signature_status: "requested" } }
    expect(response.parsed_body.fetch("code")).to eq("signature_required_before_filing")

    transition(tax_return.fetch("id"), stages.fetch("complete"))
    expect(response.parsed_body.dig("return", "completed_at")).to be_present
    transition(tax_return.fetch("id"), stages.fetch("complete"))
    expect(response).to have_http_status(:ok)
    expect(tax_audit_entries.last.metadata).to include("already_in_stage" => true)

    types = events_for(tax_return.fetch("id")).map(&:event_type)
    expect(types).to eq(%w[return_created approved status_changed signature_updated signature_updated status_changed status_changed])
    stage_event = events_for(tax_return.fetch("id")).find { |event| event.new_value == "Paperwork" }
    expect(stage_event).to have_attributes(event_type: "status_changed", old_value: "Ready to Sign")
  end

  it "refuses a filed status or filed_at without a signature and accepts it once waived" do
    # A letter is exempt from the review rule but still needs a signature or waiver to file.
    tax_return = create_return!(return_type: "notice")
    [ { filing_status: "filed_drt" }, { filed_at: Time.current.iso8601 } ].each do |change|
      patch "#{returns_path}/#{tax_return.fetch('id')}", headers: tax_sign_in(preparer), as: :json, params: { tax_return: change }
      expect(response).to have_http_status(:unprocessable_content)
      expect(response.parsed_body.fetch("code")).to eq("signature_required_before_filing")
    end
    post returns_path, headers: tax_sign_in(preparer), as: :json, params: { tax_return: {
      tax_client_id: client.id, tax_year: 2025, tax_workflow_stage_id: stages.fetch("complete").id
    } }
    expect(response.parsed_body.fetch("code")).to eq("signature_required_before_filing")

    patch "#{returns_path}/#{tax_return.fetch('id')}", headers: tax_sign_in(preparer), as: :json, params: { tax_return: {
      signature_status: "waived", filing_status: "filed_irs", irs_confirmation: "IRS-SAMPLE-0001", drt_confirmation: "DRT-SAMPLE-1"
    } }
    expect(response).to have_http_status(:ok), response.body
    expect(response.parsed_body.fetch("return")).to include("filing_status" => "filed_irs", "irs_confirmation" => "IRS-SAMPLE-0001",
      "drt_confirmation" => "DRT-SAMPLE-1")
    expect(response.parsed_body.dig("return", "filed_at")).to be_present
    filing = events_for(tax_return.fetch("id")).find { |event| event.event_type == "filing_updated" }
    expect(filing).to have_attributes(old_value: "not_filed", new_value: "filed_irs")
    expect(filing.metadata.to_json).not_to include("IRS-SAMPLE-0001")
  end

  it "refuses inactive and other organizations' stages" do
    tax_return = create_return!
    as_tax_staff(organization) { stages.fetch("in_review").update!(is_active: false) }
    transition(tax_return.fetch("id"), stages.fetch("in_review"))
    expect(response).to have_http_status(:unprocessable_content)
    expect(response.parsed_body.fetch("errors")).to include(a_string_matching(/active stage/))

    foreign = as_tax_staff(other_org) { TaxWorkflowStage.create!(organization: other_org, name: "Foreign") }
    transition(tax_return.fetch("id"), foreign)
    expect(response).to have_http_status(:not_found)
    post returns_path, headers: tax_sign_in(preparer), as: :json,
      params: { tax_return: { tax_client_id: client.id, tax_year: 2024, tax_workflow_stage_id: foreign.id } }
    expect(response).to have_http_status(:unprocessable_content)
    expect(response.parsed_body.fetch("errors")).to include(a_string_matching(/Stage must belong to the same organization|stage in this organization/))
  end

  it "shows the Payroll routing cue on Notice Responses and keeps cross-references in the organization" do
    base = create_return!(form_type: "1040")
    notice = create_return!(return_type: "notice", form_type: "CP2000", jurisdiction: "federal", notice_category: "income_tax",
      notice_number: "CP2000-SAMPLE", notice_received_on: "2026-11-02", payroll_notice_reference: "Payroll notice 941 Q3",
      related_tax_return_id: base.fetch("id"))
    routing = notice.fetch("notice_routing")
    expect(routing.fetch("payroll_agency_notice_forms")).to eq(%w[941 W-1 SSA W-2])
    expect(routing.fetch("handled_in_tax_practice")).to eq(%w[income_tax guam_grt])
    expect(routing.fetch("message")).to include("Payroll Agency Notices", "Guam GRT")
    expect(notice).to include("notice_category" => "income_tax", "related_tax_return_id" => base.fetch("id"),
      "payroll_notice_reference" => "Payroll notice 941 Q3")

    get "#{returns_path}/options", headers: tax_sign_in(preparer)
    expect(response.parsed_body.fetch("notice_routing").fetch("payroll_destination")).to eq("Payroll Agency Notices")

    patch "#{returns_path}/#{base.fetch('id')}", headers: tax_sign_in(preparer), as: :json,
      params: { tax_return: { notice_number: "X1" } }
    expect(response.parsed_body.fetch("errors")).to include(a_string_matching(/Notice Responses/))

    foreign_client = create_client!(other_org, first_name: "Hidden", last_name: "Person")
    foreign = as_tax_staff(other_org) { TaxReturn.create!(organization: other_org, tax_client: foreign_client, tax_year: 2026) }
    patch "#{returns_path}/#{notice.fetch('id')}", headers: tax_sign_in(preparer), as: :json,
      params: { tax_return: { related_tax_return_id: foreign.id } }
    expect(response).to have_http_status(:unprocessable_content)
    expect(response.parsed_body.fetch("errors")).to include(a_string_matching(/same organization|return in this organization/))
  end

  it "computes fees, discounts, payments and outcomes in whole cents and records payment history" do
    tax_return = create_return!(base_fee_cents: 20_000, fee_line_items: [
      { label: "Schedule C", amount_cents: 7_500 }, { label: "State copy", amount_cents: "2500", notes: "Rush" }
    ])
    expect(tax_return).to include("gross_fee_cents" => 30_000, "final_fee_cents" => 30_000, "balance_due_cents" => 30_000,
      "fee_line_items_total_cents" => 10_000)

    patch "#{returns_path}/#{tax_return.fetch('id')}", headers: tax_sign_in(preparer), as: :json,
      params: { tax_return: { discount_amount_cents: 5_000 } }
    expect(response.parsed_body.fetch("errors")).to include(a_string_matching(/Discount reason is required/))

    patch "#{returns_path}/#{tax_return.fetch('id')}", headers: tax_sign_in(preparer), as: :json, params: { tax_return: {
      discount_amount_cents: 5_000, discount_reason: "Returning client", amount_paid_cents: 10_000,
      tax_outcome_status: "refund", tax_outcome_amount_cents: 123_456
    } }
    expect(response).to have_http_status(:ok), response.body
    body = response.parsed_body.fetch("return")
    expect(body).to include("final_fee_cents" => 25_000, "amount_paid_cents" => 10_000, "balance_due_cents" => 15_000,
      "payment_status" => "partially_paid", "tax_outcome_status" => "refund", "tax_outcome_amount_cents" => 123_456)

    patch "#{returns_path}/#{tax_return.fetch('id')}", headers: tax_sign_in(preparer), as: :json,
      params: { tax_return: { amount_paid_cents: 25_000 } }
    expect(response.parsed_body.fetch("return")).to include("payment_status" => "paid", "balance_due_cents" => 0)
    expect(response.parsed_body.dig("return", "paid_at")).to be_present

    [ { discount_amount_cents: 999_999, discount_reason: "Too much" }, { fee_line_items: [ { label: "", amount_cents: 1.5 } ] },
      { base_fee_cents: -1 } ].each do |change|
      patch "#{returns_path}/#{tax_return.fetch('id')}", headers: tax_sign_in(preparer), as: :json, params: { tax_return: change }
      expect(response).to have_http_status(:unprocessable_content), change.inspect
    end

    payment_events = events_for(tax_return.fetch("id")).select { |event| event.event_type == "payment_updated" }
    expect(payment_events.map(&:new_value)).to eq(%w[partially_paid paid])
    expect(payment_events.first.metadata.dig("cents", "amount_paid_cents")).to eq([ 0, 10_000 ])
    outcome = events_for(tax_return.fetch("id")).find { |event| event.event_type == "tax_outcome_updated" }
    expect(outcome.new_value).to eq("refund")
  end

  it "manages income sources with workflow events and refuses another return's source" do
    tax_return = create_return!
    path = "#{returns_path}/#{tax_return.fetch('id')}/income_sources"
    post path, headers: tax_sign_in(preparer), as: :json, params: { income_source: { source_type: "W2", payer_name: "Harbor Sample Co" } }
    expect(response).to have_http_status(:created), response.body
    source = response.parsed_body.fetch("income_source")
    expect(source).to include("source_type" => "w2", "payer_name" => "Harbor Sample Co")

    patch "#{path}/#{source.fetch('id')}", headers: tax_sign_in(preparer), as: :json,
      params: { income_source: { source_type: "1099_nec" } }
    expect(response).to have_http_status(:ok)
    post path, headers: tax_sign_in(preparer), as: :json, params: { income_source: { source_type: "lottery", payer_name: "" } }
    expect(response).to have_http_status(:unprocessable_content)

    other = create_return!(tax_year: 2025)
    delete "#{returns_path}/#{other.fetch('id')}/income_sources/#{source.fetch('id')}", headers: tax_sign_in(preparer)
    expect(response).to have_http_status(:not_found)
    delete "#{path}/#{source.fetch('id')}", headers: tax_sign_in(preparer)
    expect(response).to have_http_status(:no_content)

    get path, headers: tax_sign_in(preparer)
    expect(response.parsed_body.fetch("income_sources")).to be_empty
    expect(events_for(tax_return.fetch("id")).map(&:event_type))
      .to eq(%w[return_created income_source_added income_source_updated income_source_removed])
  end

  it "assigns only Tax staff of the organization and keeps the history after a grant is revoked" do
    tax_return = create_return!
    patch "#{returns_path}/#{tax_return.fetch('id')}", headers: tax_sign_in(preparer), as: :json,
      params: { tax_return: { assigned_to_id: payroll_only.id } }
    expect(response).to have_http_status(:unprocessable_content)
    expect(response.parsed_body.fetch("errors")).to include(a_string_matching(/active Tax staff grant/))
    patch "#{returns_path}/#{tax_return.fetch('id')}", headers: tax_sign_in(preparer), as: :json,
      params: { tax_return: { assigned_to_id: "99999999999999999999" } }
    expect(response.parsed_body.fetch("code")).to eq("invalid_reference_id")
    expect(tax_audit_entries.last.metadata.fetch("invalid_fields")).to eq(%w[assigned_to_id])

    patch "#{returns_path}/#{tax_return.fetch('id')}", headers: tax_sign_in(preparer), as: :json,
      params: { tax_return: { assigned_to_id: reviewer.id, reviewed_by_id: preparer.id } }
    expect(response).to have_http_status(:ok), response.body

    TenantScope.as_system(reason: "Revoke a spec grant") do
      TaxStaffAccessGrant.find_by!(user: preparer).update!(status: "revoked", revoked_at: Time.current, revoked_by: reviewer,
        revocation_reason: "Left the firm")
    end
    get "#{returns_path}/#{tax_return.fetch('id')}/events", headers: tax_sign_in(reviewer)
    expect(response).to have_http_status(:ok)
    events = response.parsed_body.fetch("events")
    expect(events.pluck("event_type")).to include("assigned", "reviewed")
    expect(events.first).to include("actor_user_id" => preparer.id, "actor_name" => "Pat Preparer")
  end

  it "filters and searches the organization's returns only, without logging the search text" do
    create_return!(form_type: "1040", tax_workflow_stage_id: stages.fetch("in_review").id)
    second = create_client!(client_type: "business", business_name: "Beta Sample Co")
    post returns_path, headers: tax_sign_in(preparer), as: :json,
      params: { tax_return: { tax_client_id: second.id, tax_year: 2025, return_type: "business", priority: "urgent" } }
    foreign_client = create_client!(other_org, first_name: "Avery", last_name: "Hidden")
    as_tax_staff(other_org) { TaxReturn.create!(organization: other_org, tax_client: foreign_client, tax_year: 2026) }

    get returns_path, headers: tax_sign_in(preparer), params: { q: "Avery" }
    expect(response.parsed_body.fetch("returns").pluck("client_display_name")).to eq([ "Sample, Avery" ])
    get returns_path, headers: tax_sign_in(preparer), params: { return_type: "business", priority: "urgent" }
    expect(response.parsed_body.dig("meta", "total")).to eq(1)
    get returns_path, headers: tax_sign_in(preparer), params: { tax_workflow_stage_id: stages.fetch("in_review").id, tax_year: 2026 }
    expect(response.parsed_body.dig("meta", "total")).to eq(1)
    get returns_path, headers: tax_sign_in(preparer)
    expect(response.parsed_body.dig("meta", "total")).to eq(2)
    get returns_path, headers: tax_sign_in(preparer), params: { return_type: "payroll_941" }
    expect(response).to have_http_status(:unprocessable_content)

    reads = tax_audit_entries.select { |entry| entry.action.end_with?("tax_returns#index") }
    expect(reads.first.metadata).to include("searched" => true)
    expect(reads.map(&:metadata).to_json).not_to include("Avery")
  end

  it "finds returns by the client's name or formatted phone and letters by number" do
    as_tax_staff(organization) { client.update!(phone: "671-555-0100") }
    tax_return = create_return!(form_type: "1040")
    letter = create_return!(return_type: "notice", form_type: "CP2000", notice_category: "income_tax",
      notice_number: "DRT-EXAMPLE-143")
    headers = tax_sign_in(preparer)

    [ "Avery Sample", "Sample Avery", "6715550100", "(671) 555-0100" ].each do |query|
      get returns_path, headers: headers, params: { q: query }
      expect(response).to have_http_status(:ok)
      expect(response.parsed_body.fetch("returns").pluck("id")).to match_array([ tax_return.fetch("id"), letter.fetch("id") ])
    end

    get returns_path, headers: headers, params: { q: "DRT-EXAMPLE-143" }
    expect(response).to have_http_status(:ok)
    match = response.parsed_body.fetch("returns").sole
    expect(match).to include("id" => letter.fetch("id"), "notice_number" => "DRT-EXAMPLE-143")
    expect(tax_audit_entries.last.metadata.to_json).not_to include("DRT-EXAMPLE-143")
  end

  it "keeps both searches behind the Tax grant and inside the Tax staff member's firm" do
    create_return!(form_type: "1040")
    outsider = create(:user, organization: other_org, company: nil, role: :tax_only, clerk_id: "user_tr_outsider")
    portal_client = create(:user, organization: organization, company: company, role: :client, clerk_id: "user_tr_client")
    employee = create(:user, organization: organization, company: company, role: :employee, clerk_id: "user_tr_employee")
    tax_workspace_on!(other_org)
    tax_grant!(outsider, other_org)

    paths = [ [ "/api/v1/tax_practice/clients", "clients" ], [ returns_path, "returns" ] ]
    query = { q: "Sample Avery" }
    paths.each do |path, key|
      get path, headers: tax_sign_in(outsider).merge("X-Organization-Id" => organization.id.to_s), params: query
      expect(response).to have_http_status(:forbidden)
      get path, headers: tax_sign_in(outsider), params: query
      expect(response).to have_http_status(:ok)
      expect(response.parsed_body.fetch(key)).to be_empty

      [ payroll_only, portal_client, employee ].each do |user|
        get path, headers: tax_sign_in(user), params: query
        expect(response).to have_http_status(:forbidden)
        expect(response.parsed_body).not_to have_key(key)
      end

      get path, params: query
      expect(response).to have_http_status(:unauthorized)
    end

    TenantScope.as_system(reason: "Spec revoke") do
      TaxStaffAccessGrant.find_by!(user: preparer).update!(status: "revoked", revoked_at: Time.current, revoked_by: reviewer)
    end
    headers = tax_sign_in(preparer)
    paths.each do |path, key|
      get path, headers: headers, params: query
      expect(response).to have_http_status(:forbidden)
      expect(response.parsed_body).to include("code" => "tax_grant_required")
      expect(response.parsed_body).not_to have_key(key)
    end
  end

  it "returns a logged 404 for another organization's return and refuses Payroll-only staff" do
    foreign_client = create_client!(other_org, first_name: "Hidden", last_name: "Person")
    foreign = as_tax_staff(other_org) { TaxReturn.create!(organization: other_org, tax_client: foreign_client, tax_year: 2026) }
    get "#{returns_path}/#{foreign.id}", headers: tax_sign_in(preparer)
    expect(response).to have_http_status(:not_found)
    expect(response.body).not_to include("Hidden")
    post returns_path, headers: tax_sign_in(preparer), as: :json,
      params: { tax_return: { tax_client_id: foreign_client.id, tax_year: 2026 } }
    expect(response).to have_http_status(:not_found)
    expect(tax_audit_entries.last(2).map(&:outcome)).to eq(%w[denied denied])

    get returns_path, headers: tax_sign_in(payroll_only)
    expect(response).to have_http_status(:forbidden)
    expect(response.parsed_body.fetch("code")).to eq("tax_grant_required")
  end

  it "logs an edit that changes nothing as a read, and withholds it (503) when that read can't be logged" do
    tax_return = create_return!(priority: "high")
    patch "#{returns_path}/#{tax_return.fetch('id')}", headers: tax_sign_in(preparer), as: :json,
      params: { tax_return: { priority: "high" } }
    expect(response).to have_http_status(:ok), response.body
    entry = tax_audit_entries.last
    expect(entry).to have_attributes(event_category: "read", outcome: "success", resource_type: "TaxReturn",
      resource_id: tax_return.fetch("id").to_s, tax_client_id: client.id)
    expect(entry.metadata).to include("unchanged" => true)
    expect(events_for(tax_return.fetch("id")).size).to eq(1)

    allow(TaxAuditLog).to receive(:append!).and_raise(ActiveRecord::StatementInvalid, "audit sink down")
    patch "#{returns_path}/#{tax_return.fetch('id')}", headers: tax_sign_in(preparer), as: :json,
      params: { tax_return: { priority: "high" } }
    expect(response).to have_http_status(:service_unavailable)
    expect(response.parsed_body).to eq("error" => TaxAuditable::UNAVAILABLE[:error], "code" => "tax_audit_unavailable")
    expect(response.body).not_to include("Avery", "Sample")
  end

  it "refuses an unknown payment status without un-waiving the fee" do
    tax_return = create_return!(base_fee_cents: 10_000, payment_status: "waived")
    expect(tax_return).to include("payment_status" => "waived", "balance_due_cents" => 0)

    patch "#{returns_path}/#{tax_return.fetch('id')}", headers: tax_sign_in(preparer), as: :json,
      params: { tax_return: { payment_status: "bogus" } }
    expect(response).to have_http_status(:unprocessable_content)
    expect(response.parsed_body.fetch("errors")).to include(a_string_matching(/Payment status/))
    expect(tax_audit_entries.last).to have_attributes(event_category: "mutation", outcome: "denied", http_status: 422)
    expect(as_tax_staff(organization) { TaxReturn.find(tax_return.fetch("id")).payment_status }).to eq("waived")
  end

  it "refuses malformed fee lines instead of ignoring or emptying them" do
    tax_return = create_return!(base_fee_cents: 5_000, fee_line_items: [ { label: "Schedule C", amount_cents: 7_500 } ])
    [ "bad", [ 5 ], [ { label: "Ok", amount_cents: 1 }, "x" ], { label: "Not a list", amount_cents: 1 } ].each do |lines|
      patch "#{returns_path}/#{tax_return.fetch('id')}", headers: tax_sign_in(preparer), as: :json,
        params: { tax_return: { fee_line_items: lines } }
      expect(response).to have_http_status(:unprocessable_content), lines.inspect
      expect(response.parsed_body.fetch("code")).to eq("fee_line_items_invalid")
      expect(tax_audit_entries.last.metadata).to include("code" => "fee_line_items_invalid", "invalid_fields" => %w[fee_line_items],
        "tax_return_id" => tax_return.fetch("id"))
    end
    post returns_path, headers: tax_sign_in(preparer), as: :json,
      params: { tax_return: { tax_client_id: client.id, tax_year: 2024, fee_line_items: [ 5 ] } }
    expect(response.parsed_body.fetch("code")).to eq("fee_line_items_invalid")
    stored = as_tax_staff(organization) { TaxReturn.find(tax_return.fetch("id")) }
    expect(stored.fee_line_items).to eq([ { "label" => "Schedule C", "amount_cents" => 7_500 } ])

    patch "#{returns_path}/#{tax_return.fetch('id')}", headers: tax_sign_in(preparer), as: :json,
      params: { tax_return: { fee_line_items: [] } }
    expect(response.parsed_body.dig("return", "fee_line_items")).to eq([])

    model = TaxReturn.new(fee_line_items: [ { "label" => "Odd", "amount_cents" => "12.5" } ], base_fee_cents: 0)
    expect(model.fee_line_items_total_cents).to eq(0)
  end

  it "withholds a return (503) when its read can't be logged, and rolls back a change whose audit fails" do
    tax_return = create_return!
    allow(TaxAuditLog).to receive(:append!).and_raise(ActiveRecord::StatementInvalid, "audit sink down")
    get "#{returns_path}/#{tax_return.fetch('id')}", headers: tax_sign_in(preparer)
    expect(response).to have_http_status(:service_unavailable)
    expect(response.body).not_to include("Avery")

    patch "#{returns_path}/#{tax_return.fetch('id')}", headers: tax_sign_in(preparer), as: :json,
      params: { tax_return: { priority: "urgent" } }
    expect(response).to have_http_status(:service_unavailable)
    transition(tax_return.fetch("id"), stages.fetch("filing"))
    expect(response).to have_http_status(:service_unavailable)
    allow(TaxAuditLog).to receive(:append!).and_call_original
    expect(as_tax_staff(organization) { TaxReturn.find(tax_return.fetch("id")).priority }).to eq("normal")
    expect(events_for(tax_return.fetch("id")).size).to eq(1)
  end
end
