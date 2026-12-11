# frozen_string_literal: true

require "rails_helper"
require "pdf/reader"

# p2.10 (#978): numbered Tax transmittals behind TaxPractice::BaseController,
# in a Tax-only organization with no company and no Firm Operations.
RSpec.describe "Api::V1::TaxPractice::TaxTransmittals", type: :request do
  let(:organization) { create(:organization) }
  let(:other_org) { create(:organization) }
  let(:preparer) do
    create(:user, organization: organization, company: nil, role: :tax_only, clerk_id: "user_tt_preparer", name: "Pat Preparer")
  end
  let(:payroll_company) { create(:company, organization: organization) }
  let(:payroll_only) { create(:user, organization: organization, company: payroll_company, role: :admin, clerk_id: "user_tt_payroll") }
  let(:path) { "/api/v1/tax_practice/transmittals" }
  let(:year) { PayrollBusinessClock.today.year }
  let!(:client) { create_client!(first_name: "Avery", last_name: "Sample") }
  let!(:tax_return) { as_tax_staff(organization) { TaxReturn.create!(organization: organization, tax_client: client, tax_year: 2026) } }
  let(:items) do
    [ { kind: "tax_form", title: "Form 1040 copy", quantity: 2 }, { kind: "check", title: "Refund check", amount_cents: 12_550 },
      { kind: "document", title: "Engagement letter", description: "Signed copy" } ]
  end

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

  def create_client!(org = organization, **attributes)
    as_tax_staff(org) { TaxClient.create!({ organization: org, client_type: "individual" }.merge(attributes)) }
  end

  def create_transmittal!(**attributes)
    post path, headers: tax_sign_in(preparer), as: :json,
      params: { transmittal: { tax_client_id: client.id, items: items }.merge(attributes) }
    expect(response).to have_http_status(:created), response.body
    response.parsed_body.fetch("transmittal")
  end

  def save_settings!(**attributes)
    as_tax_staff(organization) { TaxPracticeSetting.current_for(organization).tap { |setting| setting.update!(attributes) } }
  end

  def transition(id, status)
    post "#{path}/#{id}/transition", headers: tax_sign_in(preparer), as: :json, params: { status: status }
  end

  it "numbers transmittals TR-YYYY-NNNN per organization in a Tax-only organization without Firm Operations" do
    expect(TenantScope.as_system(reason: "Spec: no companies") { Company.where(organization_id: organization.id).count }).to eq(0)

    first = create_transmittal!(tax_return_id: tax_return.id, recipient_name: "Avery Sample", notes: "Pick up by Friday")
    second = create_transmittal!
    expect(first).to include("transmittal_number" => "TR-#{year}-0001", "status" => "draft", "tax_client_id" => client.id,
      "tax_return_id" => tax_return.id, "client_display_name" => "Sample, Avery", "item_count" => 3,
      "items_total_cents" => 12_550, "editable" => true)
    expect(first.fetch("items").first).to eq("kind" => "tax_form", "title" => "Form 1040 copy", "quantity" => 2)
    expect(first.fetch("created_by")).to eq("id" => preparer.id, "name" => "Pat Preparer")
    expect(second.fetch("transmittal_number")).to eq("TR-#{year}-0002")

    # Another organization starts its own count.
    other_preparer = create(:user, organization: other_org, company: nil, role: :tax_only, clerk_id: "user_tt_other")
    tax_workspace_on!(other_org)
    tax_grant!(other_preparer, other_org)
    other_client = create_client!(other_org, first_name: "Other", last_name: "Person")
    post path, headers: tax_sign_in(other_preparer), as: :json, params: { transmittal: { tax_client_id: other_client.id } }
    expect(response.parsed_body.dig("transmittal", "transmittal_number")).to eq("TR-#{year}-0001")

    entry = tax_audit_entries.find { |row| row.event_category == "mutation" && row.resource_id == first.fetch("id").to_s }
    expect(entry).to have_attributes(outcome: "success", resource_type: "TaxTransmittal", tax_client_id: client.id,
      organization_id: organization.id, actor_user_id: preparer.id)
    expect(entry.metadata).to include("created" => true, "transmittal_number" => "TR-#{year}-0001")
    expect(entry.metadata.to_json).not_to include("Avery", "Friday")
    expect(payroll_audit_actions.grep(/tax_practice/)).to be_empty
  end

  it "uses the organization's prefix and never reuses a deleted draft's number" do
    save_settings!(transmittal_prefix: "CTS")
    first = create_transmittal!
    expect(first.fetch("transmittal_number")).to eq("CTS-#{year}-0001")

    delete "#{path}/#{first.fetch('id')}", headers: tax_sign_in(preparer)
    expect(response).to have_http_status(:no_content)
    expect(tax_audit_entries.last.metadata).to include("deleted" => true)
    expect(create_transmittal!.fetch("transmittal_number")).to eq("CTS-#{year}-0002")
  end

  it "refuses another client's return and another organization's client with logged refusals" do
    other_client = create_client!(first_name: "Second", last_name: "Client")
    post path, headers: tax_sign_in(preparer), as: :json,
      params: { transmittal: { tax_client_id: other_client.id, tax_return_id: tax_return.id } }
    expect(response).to have_http_status(:unprocessable_content)
    expect(response.parsed_body.fetch("code")).to eq("tax_transmittal_invalid")
    expect(tax_audit_entries.last).to have_attributes(event_category: "mutation", outcome: "denied", http_status: 422)
    expect(tax_audit_entries.last.metadata.fetch("invalid_fields")).to include("tax_return_id")

    foreign_client = create_client!(other_org, first_name: "Hidden", last_name: "Person")
    post path, headers: tax_sign_in(preparer), as: :json, params: { transmittal: { tax_client_id: foreign_client.id } }
    expect(response).to have_http_status(:not_found)
    expect(tax_audit_entries.last).to have_attributes(outcome: "denied", http_status: 404)

    post path, headers: tax_sign_in(preparer), as: :json,
      params: { transmittal: { tax_client_id: client.id, items: [ { kind: "document", title: "x", secret_blob: "x" } ] } }
    expect(response.parsed_body.fetch("code")).to eq("transmittal_items_invalid")
    post path, headers: tax_sign_in(preparer), as: :json,
      params: { transmittal: { tax_client_id: client.id, items: [ { kind: "receipt", title: "x" } ] } }
    expect(response.parsed_body.fetch("errors")).to include(a_string_matching(/known kind/))
    post path, headers: tax_sign_in(preparer), as: :json, params: { transmittal: { tax_client_id: client.id, items: "blob" } }
    expect(response.parsed_body.fetch("code")).to eq("transmittal_items_invalid")
    post path, headers: tax_sign_in(preparer), as: :json, params: { transmittal: { tax_client_id: "../1" } }
    expect(response.parsed_body.fetch("code")).to eq("invalid_reference_id")
    expect(as_tax_staff(organization) { TaxTransmittal.count }).to eq(0)
  end

  it "edits drafts only and moves status forward through transition, logging each step" do
    transmittal = create_transmittal!
    id = transmittal.fetch("id")
    patch "#{path}/#{id}", headers: tax_sign_in(preparer), as: :json,
      params: { transmittal: { notes: "Updated", recipient_email: "Client@Example.test" } }
    expect(response).to have_http_status(:ok), response.body
    expect(response.parsed_body.dig("transmittal", "recipient_email")).to eq("client@example.test")
    expect(tax_audit_entries.last.metadata.fetch("changed_fields")).to eq(%w[notes recipient_email])

    patch "#{path}/#{id}", headers: tax_sign_in(preparer), as: :json, params: { transmittal: { notes: "Updated" } }
    expect(tax_audit_entries.last).to have_attributes(event_category: "read", outcome: "success")

    patch "#{path}/#{id}", headers: tax_sign_in(preparer), as: :json, params: { transmittal: { status: "sent" } }
    expect(response.parsed_body.fetch("code")).to eq("use_transition")

    transition(id, "acknowledged")
    expect(response).to have_http_status(:unprocessable_content)
    expect(response.parsed_body.fetch("code")).to eq("invalid_status_transition")

    transition(id, "sent")
    expect(response).to have_http_status(:ok), response.body
    expect(response.parsed_body).to include("previous_status" => "draft")
    expect(response.parsed_body.dig("transmittal", "sent_at")).to be_present
    expect(tax_audit_entries.last.metadata).to include("from_status" => "draft", "to_status" => "sent")

    transition(id, "sent")
    expect(tax_audit_entries.last).to have_attributes(event_category: "read")
    expect(tax_audit_entries.last.metadata).to include("already_in_status" => true)

    patch "#{path}/#{id}", headers: tax_sign_in(preparer), as: :json, params: { transmittal: { notes: "Too late" } }
    expect(response.parsed_body.fetch("code")).to eq("transmittal_not_editable")
    delete "#{path}/#{id}", headers: tax_sign_in(preparer)
    expect(response.parsed_body.fetch("code")).to eq("transmittal_not_editable")
    transition(id, "draft")
    expect(response.parsed_body.fetch("code")).to eq("invalid_status_transition")
    expect(tax_audit_entries.last).to have_attributes(outcome: "denied", http_status: 422)

    transition(id, "acknowledged")
    expect(response.parsed_body.dig("transmittal", "status")).to eq("acknowledged")
    expect(response.parsed_body.dig("transmittal", "acknowledged_at")).to be_present

    empty = create_transmittal!(items: [])
    transition(empty.fetch("id"), "sent")
    expect(response.parsed_body.fetch("errors")).to include(a_string_matching(/at least one item/))
  end

  it "adds a notification on transition only when the organization's settings ask for one" do
    first = create_transmittal!(tax_return_id: tax_return.id)
    transition(first.fetch("id"), "sent")
    expect(as_tax_staff(organization) { TaxPracticeNotification.count }).to eq(0)

    save_settings!(notify_on_transmittal_acknowledged: true)
    transition(first.fetch("id"), "acknowledged")
    notification = as_tax_staff(organization) { TaxPracticeNotification.sole }
    expect(notification).to have_attributes(kind: "transmittal_acknowledged", channel: "in_app", status: "pending",
      tax_client_id: client.id, tax_return_id: tax_return.id, tax_transmittal_id: first.fetch("id"),
      subject: "Transmittal TR-#{year}-0001 acknowledged")
    expect(notification.subject).not_to include("Avery")
    expect(tax_audit_entries.last.metadata.fetch("notification_id")).to eq(notification.id)
  end

  it "lists, filters and searches the organization's transmittals without logging the search text" do
    create_transmittal!
    sent = create_transmittal!
    transition(sent.fetch("id"), "sent")
    other = create_client!(first_name: "Blake", last_name: "Other")
    post path, headers: tax_sign_in(preparer), as: :json, params: { transmittal: { tax_client_id: other.id } }

    get path, headers: tax_sign_in(preparer), params: { status: "sent" }
    expect(response.parsed_body.fetch("transmittals").pluck("id")).to eq([ sent.fetch("id") ])
    get path, headers: tax_sign_in(preparer), params: { q: "Blake" }
    expect(response.parsed_body.fetch("transmittals").pluck("tax_client_id")).to eq([ other.id ])
    expect(tax_audit_entries.last.metadata).to include("searched" => true)
    expect(tax_audit_entries.last.metadata.to_json).not_to include("Blake")
    get path, headers: tax_sign_in(preparer), params: { status: "bogus" }
    expect(response.parsed_body.fetch("code")).to eq("invalid_filter")

    get path, headers: tax_sign_in(preparer)
    expect(response.parsed_body.dig("meta", "total")).to eq(3)
  end

  it "lists only drafts and sent transmittals for status=open, leaving acknowledged ones out" do
    draft = create_transmittal!
    sent = create_transmittal!
    transition(sent.fetch("id"), "sent")
    acknowledged = create_transmittal!
    transition(acknowledged.fetch("id"), "sent")
    transition(acknowledged.fetch("id"), "acknowledged")

    get path, headers: tax_sign_in(preparer), params: { status: "open" }
    expect(response).to have_http_status(:ok), response.body
    expect(response.parsed_body.fetch("transmittals").pluck("id")).to contain_exactly(draft.fetch("id"), sent.fetch("id"))
    expect(tax_audit_entries.last.metadata.fetch("filters")).to eq(%w[status])

    get path, headers: tax_sign_in(preparer), params: { status: "acknowledged" }
    expect(response.parsed_body.fetch("transmittals").pluck("id")).to eq([ acknowledged.fetch("id") ])
  end

  it "downloads a private, non-sniffable PDF with a safe file name and logs the download" do
    transmittal = create_transmittal!(tax_return_id: tax_return.id, recipient_name: "Avery Sample")
    save_settings!(firm_name: "Sample Tax Office", firm_phone: "671-555-0100",
      transmittal_instructions: "Keep these copies with your records.")
    get "#{path}/#{transmittal.fetch('id')}/pdf", headers: tax_sign_in(preparer)

    expect(response).to have_http_status(:ok)
    expect(response.media_type).to eq("application/pdf")
    expect(response.headers["Cache-Control"]).to include("private").and include("no-store")
    expect(response.headers["X-Content-Type-Options"]).to eq("nosniff")
    disposition = response.headers["Content-Disposition"]
    expect(disposition).to start_with("attachment").and include(%(filename="transmittal-TR-#{year}-0001.pdf"))
    expect(disposition).not_to match(%r{[/\\\r\n]})
    text = PDF::Reader.new(StringIO.new(response.body)).pages.map(&:text).join("\n")
    expect(text).to include("TR-#{year}-0001", "Sample, Avery", "Sample Tax Office", "Form 1040 copy", "Refund check",
      "$125.50", "Keep these copies", "2026")
    expect(text).not_to include("Demo organization")

    entry = tax_audit_entries.last
    expect(entry).to have_attributes(event_category: "download", outcome: "success", resource_type: "TaxTransmittal",
      tax_client_id: client.id, http_status: 200)
    expect(entry.metadata).to include("transmittal_number" => "TR-#{year}-0001", "demo" => false)
  end

  it "withholds the PDF (503) when its download can't be logged, and rolls back a change whose audit fails" do
    transmittal = create_transmittal!
    allow(TaxAuditLog).to receive(:append!).and_raise(ActiveRecord::StatementInvalid, "audit sink down")
    get "#{path}/#{transmittal.fetch('id')}/pdf", headers: tax_sign_in(preparer)
    expect(response).to have_http_status(:service_unavailable)
    expect(response.headers["Content-Disposition"]).to be_nil
    expect(response.body).not_to include("%PDF")

    get "#{path}/#{transmittal.fetch('id')}", headers: tax_sign_in(preparer)
    expect(response).to have_http_status(:service_unavailable)
    expect(response.body).not_to include("Avery")

    post path, headers: tax_sign_in(preparer), as: :json, params: { transmittal: { tax_client_id: client.id } }
    expect(response).to have_http_status(:service_unavailable)
    transition(transmittal.fetch("id"), "sent")
    expect(response).to have_http_status(:service_unavailable)
    allow(TaxAuditLog).to receive(:append!).and_call_original
    expect(as_tax_staff(organization) { TaxTransmittal.pluck(:status) }).to eq(%w[draft])
  end

  it "refuses multibyte items over the stored size limit with a logged 422, never a 500" do
    # 50 items of 1,000 CJK characters: well under the item and length caps,
    # about 150 KB once stored as UTF-8.
    big = Array.new(50) { |index| { kind: "document", title: "Item #{index}", description: "税" * 1_000 } }
    post path, headers: tax_sign_in(preparer), as: :json, params: { transmittal: { tax_client_id: client.id, items: big } }
    expect(response).to have_http_status(:unprocessable_content)
    expect(response.parsed_body.fetch("code")).to eq("tax_transmittal_invalid")
    expect(response.parsed_body.fetch("errors")).to include(a_string_matching(/too large/))
    expect(tax_audit_entries.last).to have_attributes(event_category: "mutation", outcome: "denied", http_status: 422)

    # Past the model (as a racing or future path might be), the database
    # check still refuses it, and that is a logged 422 too.
    allow_any_instance_of(TaxTransmittal).to receive(:valid?).and_return(true)
    post path, headers: tax_sign_in(preparer), as: :json, params: { transmittal: { tax_client_id: client.id, items: big } }
    expect(response).to have_http_status(:unprocessable_content)
    expect(response.parsed_body).to include("code" => "tax_transmittal_invalid", "error" => a_string_matching(/database check/))
    expect(tax_audit_entries.last).to have_attributes(event_category: "mutation", outcome: "denied", http_status: 422)

    draft = as_tax_staff(organization) { TaxTransmittal.create_numbered!({ tax_client: client }, organization: organization) }
    patch "#{path}/#{draft.id}", headers: tax_sign_in(preparer), as: :json, params: { transmittal: { items: big } }
    expect(response).to have_http_status(:unprocessable_content)
    expect(tax_audit_entries.last.metadata).to include("code" => "tax_transmittal_invalid", "tax_transmittal_id" => draft.id)
    expect(as_tax_staff(organization) { TaxTransmittal.pluck(:items) }).to eq([ [] ])
  end

  it "refuses a create once the year's numbers are used up, and logs a PDF that can't be laid out as a failed download" do
    save_settings!(transmittal_sequence_year: year, transmittal_sequence_last: TaxPracticeSetting::MAX_SEQUENCE)
    post path, headers: tax_sign_in(preparer), as: :json, params: { transmittal: { tax_client_id: client.id } }
    expect(response).to have_http_status(:unprocessable_content)
    expect(response.parsed_body.fetch("code")).to eq("transmittal_numbering_exhausted")
    expect(tax_audit_entries.last.metadata).to include("code" => "transmittal_numbering_exhausted")

    draft = as_tax_staff(organization) do
      TaxTransmittal.create!(organization: organization, tax_client: client, transmittal_number: "X-1", transmittal_date: Date.current)
    end
    allow_any_instance_of(TaxTransmittalPdfGenerator).to receive(:generate).and_raise(Prawn::Errors::CannotFit)
    get "#{path}/#{draft.id}/pdf", headers: tax_sign_in(preparer)
    expect(response).to have_http_status(:unprocessable_content)
    expect(response.parsed_body.fetch("code")).to eq("transmittal_pdf_unrenderable")
    expect(tax_audit_entries.last).to have_attributes(event_category: "download", outcome: "error", http_status: 422,
      resource_id: draft.id.to_s)
  end

  it "refuses Payroll-only staff, another organization's transmittal, and everything while the workspace is off" do
    transmittal = create_transmittal!
    get path, headers: tax_sign_in(payroll_only)
    expect(response).to have_http_status(:forbidden)
    expect(response.parsed_body.fetch("code")).to eq("tax_grant_required")
    get "#{path}/#{transmittal.fetch('id')}/pdf", headers: tax_sign_in(payroll_only)
    expect(response).to have_http_status(:forbidden)
    expect(response.body).not_to include("%PDF")
    expect(tax_audit_entries.last).to have_attributes(outcome: "denied", http_status: 403, actor_user_id: payroll_only.id)

    other_preparer = create(:user, organization: other_org, company: nil, role: :tax_only, clerk_id: "user_tt_other_org")
    tax_workspace_on!(other_org)
    tax_grant!(other_preparer, other_org)
    get "#{path}/#{transmittal.fetch('id')}", headers: tax_sign_in(other_preparer)
    expect(response).to have_http_status(:not_found)
    expect(response.body).not_to include("TR-")

    TenantScope.as_system(reason: "Spec workspace off") { OrganizationModuleSwitch.where(organization: organization).delete_all }
    get path, headers: tax_sign_in(preparer)
    expect(response).to have_http_status(:forbidden)
    expect(response.parsed_body.fetch("code")).to eq("tax_workspace_off")
    expect(payroll_audit_actions.grep(/tax_practice|transmittal/)).to be_empty
  end
end
