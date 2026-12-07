# frozen_string_literal: true

require "rails_helper"

RSpec.describe "Admin pay run fulfillment step workflow", type: :request do
  include ActiveSupport::Testing::TimeHelpers
  include UploadScanHelpers

  let(:organization) { create(:organization, name: "Harbor Finch Firm") }
  let(:company) { create(:company, organization: organization, name: "Lagoon Kite Supply") }
  let(:admin) { create(:user, company: company, organization: organization, role: "admin", name: "Avery Admin") }
  let(:accountant) { create(:user, company: company, organization: organization, role: "accountant", name: "Casey Preparer") }
  let(:client_user) { create(:user, :with_client_assignment, company: company, organization: organization, role: "client") }
  let(:headers) { { "X-Company-Id" => company.id.to_s } }
  let(:period) do
    create(:pay_period, :committed, company: company, start_date: Date.new(2026, 11, 15), end_date: Date.new(2026, 11, 28),
      pay_date: Date.new(2026, 12, 4))
  end
  let(:employee) { create(:employee, company: company) }
  let!(:paycheck) { create(:payroll_item, :with_check, company: company, pay_period: period, employee: employee) }
  let(:base) { "/api/v1/admin/pay_periods/#{period.id}/fulfillment_steps" }

  around { |example| travel_to(Time.find_zone!("Pacific/Guam").local(2026, 12, 7, 9)) { example.run } }

  before do
    firm_ops_on!
    FulfillmentSteps::Initializer.call(pay_period: period, actor: admin)
    sign_in(accountant)
  end

  def sign_in(user)
    allow_any_instance_of(ApplicationController).to receive(:auth_disabled?).and_return(true)
    allow_any_instance_of(ApplicationController).to receive(:current_user) { User.find(user.id) }
    allow_any_instance_of(ApplicationController).to receive(:current_user_id).and_return(user.id)
  end

  def firm_ops_on!
    CompanyModuleSwitch.create!(company: company, key: ModuleSwitch::FIRM_OPS_KEY, turned_on_at: Time.current, turned_on_by: admin)
  end

  def firm_ops_off!
    CompanyModuleSwitch.where(company: company, key: ModuleSwitch::FIRM_OPS_KEY).open
      .update_all(turned_off_at: Time.current, turned_off_by_id: admin.id, off_reason: "Pause firm operations")
  end

  def step(key)
    PayPeriodFulfillmentStep.find_by!(pay_period_id: period.id, step_key: key)
  end

  def patch_step(key, version: step(key).lock_version, **changes)
    patch "#{base}/#{step(key).id}", params: { expected_lock_version: version, **changes }, headers: headers, as: :json
  end

  def upload_file(name = "receipt.txt")
    Rack::Test::UploadedFile.new(Rails.root.join("spec/fixtures/files/client_portal_upload.txt"), "text/plain", original_filename: name)
  end

  def upload_proof(key, file: upload_file)
    post "#{base}/#{step(key).id}/proof", params: { expected_lock_version: step(key).lock_version, file: file }, headers: headers
  end

  def staff_document(target = company, **attributes)
    create(:client_document, company: target, uploaded_by: admin, visible_to_client: false, shared_by_staff: true,
      title: "Treasurer receipt", category: "filing_evidence", **attributes)
  end

  def event_types(key)
    step(key).events.order(:occurred_at, :id).pluck(:event_type)
  end

  it "enforces forward prerequisites and refuses reopening a prerequisite while its dependent step has started" do
    patch_step("drop_tax_checks", status: "in_progress")
    expect(response).to have_http_status(:unprocessable_content)
    expect(response.parsed_body["error"]).to eq("Finish “Prepare FIT/GRT checks” before starting “Drop FIT/GRT checks (Treasurer of Guam)”.")

    patch_step("prep_tax_checks", status: "in_progress")
    expect(response).to have_http_status(:ok), response.body
    patch_step("drop_tax_checks", status: "done", proof_note: "Receipt 1001")
    expect(response).to have_http_status(:unprocessable_content)

    patch_step("prep_tax_checks", status: "done")
    expect(response).to have_http_status(:ok), response.body
    expect(step("prep_tax_checks")).to have_attributes(status: "done", completed_by_id: accountant.id)
    expect(step("prep_tax_checks").started_at).to be_present
    patch_step("drop_tax_checks", status: "in_progress")
    expect(response).to have_http_status(:ok), response.body
    drop = response.parsed_body["steps"].find { |row| row["step_key"] == "drop_tax_checks" }
    expect(drop["prerequisite"]).to include("satisfied" => true)

    patch_step("prep_tax_checks", status: "in_progress")
    expect(response).to have_http_status(:unprocessable_content)
    expect(response.parsed_body["error"]).to include("Reopen “Drop FIT/GRT checks (Treasurer of Guam)” first")
    get base, headers: headers
    prep = response.parsed_body["steps"].find { |row| row["step_key"] == "prep_tax_checks" }
    expect(prep["reopen_blocked_by"]).to eq("Drop FIT/GRT checks (Treasurer of Guam)")

    patch_step("drop_tax_checks", status: "not_started")
    expect(response).to have_http_status(:ok), response.body
    patch_step("prep_tax_checks", status: "in_progress")
    expect(response).to have_http_status(:ok), response.body
    expect(step("prep_tax_checks")).to have_attributes(status: "in_progress", completed_at: nil, completed_by_id: nil)
    expect(event_types("prep_tax_checks")).to eq(%w[generated status_changed completed reopened])

    # A not-applicable prerequisite never holds its dependent step back.
    step("prep_payroll_checks").update_columns(status: "not_applicable")
    patch_step("deliver_payroll_checks", status: "in_progress")
    expect(response).to have_http_status(:ok), response.body
    patch_step("prep_payroll_checks", status: "in_progress")
    expect(response).to have_http_status(:unprocessable_content)
    expect(response.parsed_body["error"]).to include("doesn't apply")
  end

  it "requires a blocker reason, records blocker updates, and clears the reason when work resumes" do
    patch_step("prep_payroll_checks", status: "blocked")
    expect(response).to have_http_status(:unprocessable_content)
    expect(response.parsed_body["error"]).to eq("Add a reason this step is blocked.")

    patch_step("prep_payroll_checks", status: "blocked", blocker_reason: "Check stock is out")
    expect(response).to have_http_status(:ok), response.body
    patch_step("prep_payroll_checks", blocker_reason: "Check stock arrives Tuesday")
    expect(response).to have_http_status(:ok), response.body
    patch_step("prep_payroll_checks", status: "in_progress")
    expect(response).to have_http_status(:ok), response.body

    expect(step("prep_payroll_checks")).to have_attributes(status: "in_progress", blocker_reason: nil)
    expect(step("prep_payroll_checks").events.order(:id).pluck(:event_type, :from_status, :to_status, :note).drop(1)).to eq([
      [ "status_changed", "not_started", "blocked", "Check stock is out" ],
      [ "status_changed", "blocked", "blocked", "Blocker updated: Check stock arrives Tuesday" ],
      [ "status_changed", "blocked", "in_progress", nil ]
    ])
  end

  it "refuses a stale lock version with 409 and leaves the step unchanged" do
    version = step("prep_tax_checks").lock_version
    patch_step("prep_tax_checks", version: version, status: "in_progress")
    expect(response).to have_http_status(:ok), response.body

    patch_step("prep_tax_checks", version: version, status: "blocked", blocker_reason: "Second tab")
    expect(response).to have_http_status(:conflict)
    expect(response.parsed_body).to include("code" => "stale_step")
    expect(step("prep_tax_checks")).to have_attributes(status: "in_progress", blocker_reason: nil, lock_version: version + 1)
    expect(event_types("prep_tax_checks")).to eq(%w[generated status_changed])

    patch "#{base}/#{step('prep_tax_checks').id}", params: { status: "done" }, headers: headers, as: :json
    expect(response).to have_http_status(:unprocessable_content)
    expect(response.parsed_body["error"]).to include("version is missing")
  end

  it "serializes a change through the canonical lock chain and locks the run's steps in position order" do
    statements = []
    collector = ->(*, payload) { statements << payload[:sql] if payload[:sql].match?(/\bFOR (UPDATE|SHARE|NO KEY UPDATE|KEY SHARE)\b/) }
    ActiveSupport::Notifications.subscribed(collector, "sql.active_record") { patch_step("prep_tax_checks", status: "in_progress") }
    expect(response).to have_http_status(:ok), response.body

    tables = statements.map { |sql| sql[/FROM "?(\w+)"?/, 1] }
    order = %w[organizations companies company_module_switches pay_periods pay_period_fulfillment_steps]
    positions = order.map { |table| tables.index(table) }
    expect(positions).to all(be_present), tables.inspect
    expect(positions).to eq(positions.sort)
    expect(statements.find { |sql| sql.include?('FROM "pay_period_fulfillment_steps"') })
      .to match(/ORDER BY "pay_period_fulfillment_steps"\."position" ASC, "pay_period_fulfillment_steps"\."id" ASC.*FOR UPDATE/)
  end

  it "requires proof or a receipt reference to complete a proof-required step" do
    patch_step("prep_tax_checks", status: "done")
    patch_step("drop_tax_checks", status: "done")
    expect(response).to have_http_status(:unprocessable_content)
    expect(response.parsed_body["error"]).to eq(FulfillmentSteps::TransitionService::PROOF_MESSAGE)

    patch_step("drop_tax_checks", status: "done", proof_note: "   ")
    expect(response).to have_http_status(:unprocessable_content)

    patch_step("drop_tax_checks", status: "done", proof_note: "Treasurer receipt 88213")
    expect(response).to have_http_status(:ok), response.body
    completed = step("drop_tax_checks").events.find_by!(event_type: "completed")
    expect(completed).to have_attributes(note: "Treasurer receipt 88213", actor_id: accountant.id)

    patch_step("drop_tax_checks", proof_note: "")
    expect(response).to have_http_status(:unprocessable_content)
    expect(step("drop_tax_checks").proof_note).to eq("Treasurer receipt 88213")

    # Steps without required proof complete without one.
    patch_step("prep_payroll_checks", status: "done")
    expect(response).to have_http_status(:ok), response.body
  end

  it "uploads and replaces staff-only proof, keeps every proof file retained after switch-off, and hides it from clients" do
    patch_step("prep_payroll_checks", status: "done")
    upload_proof("deliver_payroll_checks", file: upload_file("delivery-slip.txt"))
    expect(response).to have_http_status(:ok), response.body
    first = step("deliver_payroll_checks").proof_document
    expect(first).to have_attributes(visible_to_client: false, shared_by_staff: true, category: "misc", company_id: company.id)

    replacement = staff_document(title: "Signed delivery slip", category: "misc")
    post "#{base}/#{step('deliver_payroll_checks').id}/proof",
      params: { expected_lock_version: step("deliver_payroll_checks").lock_version, client_document_id: replacement.id }, headers: headers
    expect(response).to have_http_status(:ok), response.body
    expect(step("deliver_payroll_checks").proof_document_id).to eq(replacement.id)
    expect(step("deliver_payroll_checks").events.where.not(client_document_id: nil).order(:id).pluck(:event_type, :client_document_id))
      .to eq([ [ "proof_attached", first.id ], [ "proof_replaced", replacement.id ] ])
    expect(AuditLog.find_by!(action: "pay_period_fulfillment_step#proof_replaced"))
      .to have_attributes(user_id: accountant.id, company_id: company.id)

    patch_step("deliver_payroll_checks", status: "done")
    expect(response).to have_http_status(:ok), response.body
    expect(step("deliver_payroll_checks").events.find_by!(event_type: "completed").client_document_id).to eq(replacement.id)

    firm_ops_off!
    [ first, replacement ].each do |document|
      expect(document.reload.hard_retained_evidence?).to be(true)
      expect { document.destroy! }.to raise_error(ActiveRecord::RecordNotDestroyed)
      expect { ClientDocument.transaction(requires_new: true) { ClientDocument.where(id: document.id).delete_all } }
        .to raise_error(ActiveRecord::StatementInvalid, /Retained compliance evidence cannot be deleted/)
      expect { ClientDocument.transaction(requires_new: true) { ClientDocument.where(id: document.id).update_all(archived_at: Time.current) } }
        .to raise_error(ActiveRecord::StatementInvalid, /Retained compliance evidence cannot be archived/)
    end

    get base, headers: headers
    expect(response).to have_http_status(:ok), response.body
    deliver = response.parsed_body["steps"].find { |row| row["step_key"] == "deliver_payroll_checks" }
    expect(deliver).to include("status" => "done", "editable" => false)
    expect(deliver.dig("proof_document", "id")).to eq(replacement.id)
    get "#{base}/#{step('deliver_payroll_checks').id}/proof_documents/#{first.id}", headers: headers
    expect(response).to have_http_status(:ok)
    expect(response.headers["Content-Disposition"]).to include("attachment")
    expect(AuditLog.where(action: "pay_period_fulfillment_step#download_proof", record_id: first.id).count).to eq(1)
    get "#{base}/#{step('deliver_payroll_checks').id}/proof_documents/#{staff_document.id}", headers: headers
    expect(response).to have_http_status(:not_found)

    sign_in(client_user)
    [ first, replacement ].each do |document|
      get "/api/v1/client/documents/#{document.id}/download", headers: headers
      expect(response).to have_http_status(:not_found)
    end
    get "/api/v1/client/documents", headers: headers
    expect(response.parsed_body.to_s).not_to include("delivery-slip.txt")
  end

  it "holds an upload for its safety check and refuses linking a file that hasn't passed one" do
    scanner = enforce_upload_scans!
    patch_step("prep_tax_checks", status: "done")

    upload_proof("drop_tax_checks")
    expect(response).to have_http_status(:ok), response.body
    uploaded = step("drop_tax_checks").proof_document
    expect(uploaded.scan_status).to eq("pending")
    proof = response.parsed_body["steps"].find { |row| row["step_key"] == "drop_tax_checks" }["proof_document"]
    expect(proof).to include("id" => uploaded.id, "available" => false)
    get "#{base}/#{step('drop_tax_checks').id}/proof_documents/#{uploaded.id}", headers: headers
    expect(response).to have_http_status(:unprocessable_content)

    pending_file = staff_document(scan_status: "pending")
    infected = staff_document(scan_status: "infected")
    [ pending_file, infected ].each do |document|
      post "#{base}/#{step('drop_tax_checks').id}/proof",
        params: { expected_lock_version: step("drop_tax_checks").lock_version, client_document_id: document.id }, headers: headers
      expect(response).to have_http_status(:unprocessable_content)
      expect(response.parsed_body["error"]).to include("safety check")
    end
    expect(step("drop_tax_checks").proof_document_id).to eq(uploaded.id)
    expect(scanner.scanned_keys).to be_empty

    get "#{base}/linkable_documents", headers: headers
    expect(response.parsed_body["data"].pluck("id")).not_to include(pending_file.id, infected.id, uploaded.id)
  end

  it "never lets proof that failed its safety check complete a step, and reports the failed scan" do
    patch_step("prep_tax_checks", status: "done")
    patch_step("prep_payroll_checks", status: "done")
    upload_proof("drop_tax_checks")
    upload_proof("deliver_payroll_checks")
    step("drop_tax_checks").proof_document.update_columns(scan_status: "infected")
    step("deliver_payroll_checks").proof_document.update_columns(scan_status: "error")

    %w[drop_tax_checks deliver_payroll_checks].each do |key|
      patch_step(key, status: "done")
      expect(response).to have_http_status(:unprocessable_content)
      expect(response.parsed_body["error"]).to eq(FulfillmentSteps::TransitionService::FAILED_PROOF_MESSAGE)
      expect(step(key).status).to eq("not_started")
    end

    get base, headers: headers
    proofs = response.parsed_body["steps"].to_h { |row| [ row["step_key"], row["proof_document"] ] }
    expect(proofs["drop_tax_checks"]).to include("scan_status" => "infected", "available" => false)
    expect(proofs["deliver_payroll_checks"]).to include("scan_status" => "error", "available" => false)

    # A receipt reference still completes the step, and a pending scan counts as proof.
    patch_step("drop_tax_checks", status: "done", proof_note: "Treasurer receipt 5521")
    expect(response).to have_http_status(:ok), response.body
    step("deliver_payroll_checks").proof_document.update_columns(scan_status: "pending")
    patch_step("deliver_payroll_checks", status: "done")
    expect(response).to have_http_status(:ok), response.body

    # Reassigning a done step never trips over proof that failed afterwards.
    step("deliver_payroll_checks").proof_document.update_columns(scan_status: "infected")
    patch_step("deliver_payroll_checks", assigned_to_id: accountant.id)
    expect(response).to have_http_status(:ok), response.body
  end

  it "answers storage failures with a clean 503 instead of an error page" do
    storage = R2StorageService.new
    allow(R2StorageService).to receive(:new).and_return(storage)
    allow(storage).to receive(:upload).and_raise(R2StorageService::UploadError, "File upload failed. Please try again.")
    upload_proof("prep_tax_checks")
    expect(response).to have_http_status(:service_unavailable)
    expect(response.parsed_body).to eq("error" => "File upload failed. Please try again.", "code" => "storage_unavailable")
    expect(ClientDocument.where(company: company)).to be_empty

    document = staff_document
    post "#{base}/#{step('prep_tax_checks').id}/proof",
      params: { expected_lock_version: step("prep_tax_checks").lock_version, client_document_id: document.id }, headers: headers
    expect(response).to have_http_status(:ok), response.body
    allow(storage).to receive(:download).and_raise(R2StorageService::DownloadError, "File download failed. Please try again.")
    get "#{base}/#{step('prep_tax_checks').id}/proof_documents/#{document.id}", headers: headers
    expect(response).to have_http_status(:service_unavailable)
    expect(response.parsed_body).to include("code" => "storage_unavailable")
  end

  it "loads checklist assignees in one query and evaluates each close-out hint once" do
    3.times do |index|
      PayPeriodCustomChecklistItem.create!(company: company, pay_period: period, item_key: "company_item_#{index}", label: "Item #{index}",
        category: "tax_remittance", auto_check_signal: index.even? ? "eftps_recorded" : "guam_withholding_recorded", position: index,
        assignee: accountant)
    end
    firm_ops_off!
    statements = []
    collector = ->(*, payload) { statements << payload[:sql] unless payload[:cached] || payload[:name] == "SCHEMA" }
    view = ActiveSupport::Notifications.subscribed(collector, "sql.active_record") { FulfillmentSteps::Presenter.call(pay_period: period.reload) }

    expect(view[:custom_items].pluck(:assignee)).to all(eq(id: accountant.id, name: "Casey Preparer"))
    expect(statements.grep(/FROM "users"/).size).to eq(1)
    expect(statements.grep(/FROM "remittance_settlements"/).size).to eq(2)
  end

  it "refuses another company's file as not found and a client-visible file as invalid" do
    other_company = create(:company, organization: organization)
    foreign = staff_document(other_company)
    shared = create(:client_document, company: company, uploaded_by: admin, visible_to_client: true)
    archived = staff_document(archived_at: Time.current)

    post "#{base}/#{step('prep_tax_checks').id}/proof", params: { expected_lock_version: 0, client_document_id: foreign.id }, headers: headers
    expect(response).to have_http_status(:not_found)
    post "#{base}/#{step('prep_tax_checks').id}/proof", params: { expected_lock_version: 0, client_document_id: shared.id }, headers: headers
    expect(response).to have_http_status(:unprocessable_content)
    expect(response.parsed_body["error"]).to include("staff-only")
    post "#{base}/#{step('prep_tax_checks').id}/proof", params: { expected_lock_version: 0, client_document_id: archived.id }, headers: headers
    expect(response).to have_http_status(:unprocessable_content)
    post "#{base}/#{step('prep_tax_checks').id}/proof", params: { expected_lock_version: 0 }, headers: headers
    expect(response).to have_http_status(:unprocessable_content)

    expect(step("prep_tax_checks").proof_document_id).to be_nil
    expect(PayPeriodFulfillmentStepEvent.where.not(client_document_id: nil)).to be_empty
    get "#{base}/linkable_documents", headers: headers
    expect(response.parsed_body["data"].pluck("id")).not_to include(foreign.id, shared.id, archived.id)
  end

  it "keeps steps, history, custom items and live signals readable after switch-off while refusing every change" do
    patch_step("prep_tax_checks", status: "done")
    item = PayPeriodCustomChecklistItem.create!(company: company, pay_period: period, item_key: "company_child_support",
      label: "Child support", category: "garnishment_remittance", position: 0)
    firm_ops_off!

    get base, headers: headers
    expect(response).to have_http_status(:ok), response.body
    body = response.parsed_body
    expect(body).to include("firm_ops_enabled" => false, "editable" => false, "can_initialize" => false, "eligible_assignees" => [])
    expect(body["steps"].pluck("step_key", "status").first).to eq([ "prep_tax_checks", "done" ])
    expect(body["steps"].first["events"].pluck("event_type")).to eq(%w[generated completed])
    expect(body["steps"].first.dig("completed_by", "name")).to eq("Casey Preparer")
    expect(body["custom_items"].pluck("id")).to eq([ item.id ])
    expect(body["live_signals"].keys).to contain_exactly("tax_checks", "form_500", "payroll_checks", "auto_checks")
    expect(body["progress"]).to include("done" => 1, "applicable" => 5, "label" => "1 of 5")

    patch_step("drop_tax_checks", status: "in_progress")
    expect(response).to have_http_status(:unprocessable_content)
    expect(response.parsed_body).to include("code" => "firm_ops_off")
    upload_proof("drop_tax_checks")
    expect(response).to have_http_status(:unprocessable_content)
    expect(response.parsed_body).to include("code" => "firm_ops_off")
    post "#{base}/initialize", headers: headers, as: :json
    expect(response).to have_http_status(:unprocessable_content)
    expect(response.parsed_body).to include("code" => "firm_ops_off")
    expect(step("drop_tax_checks").status).to eq("not_started")
    expect(ClientDocument.where(company: company)).to be_empty
  end

  it "answers 403 to client users on every admin step endpoint" do
    sign_in(client_user)
    target = step("prep_tax_checks")
    get base, headers: headers
    expect(response).to have_http_status(:forbidden)
    patch "#{base}/#{target.id}", params: { expected_lock_version: 0, status: "done" }, headers: headers, as: :json
    expect(response).to have_http_status(:forbidden)
    post "#{base}/#{target.id}/proof", params: { expected_lock_version: 0, file: upload_file }, headers: headers
    expect(response).to have_http_status(:forbidden)
    get "#{base}/#{target.id}/proof_documents/1", headers: headers
    expect(response).to have_http_status(:forbidden)
    get "#{base}/linkable_documents", headers: headers
    expect(response).to have_http_status(:forbidden)
    post "#{base}/initialize", headers: headers, as: :json
    expect(response).to have_http_status(:forbidden)
    expect(target.reload.status).to eq("not_started")
  end

  it "validates assignees and never names staff outside the company's current organization" do
    other_org = create(:organization)
    outsider = create(:user, organization: other_org, company: create(:company, organization: other_org), role: "accountant")
    patch_step("prep_tax_checks", assigned_to_id: outsider.id)
    expect(response).to have_http_status(:unprocessable_content)
    expect(response.parsed_body["error"]).to include("active staff member")

    patch_step("prep_tax_checks", assigned_to_id: accountant.id)
    expect(response).to have_http_status(:ok), response.body
    patch_step("prep_tax_checks", status: "done")
    expect(response.parsed_body["eligible_assignees"].pluck("id")).to include(accountant.id)
    expect(response.parsed_body["steps"].first).to include("assigned_to" => { "id" => accountant.id, "name" => "Casey Preparer" })
    expect(event_types("prep_tax_checks")).to eq(%w[generated assigned completed])

    new_org = create(:organization, name: "Second Firm")
    company.update_columns(organization_id: new_org.id)
    new_admin = create(:user, organization: new_org, company: company, role: "admin")
    sign_in(new_admin)
    get base, headers: headers
    expect(response).to have_http_status(:ok), response.body
    prep = response.parsed_body["steps"].first
    expect(prep["assigned_to"]).to eq("id" => accountant.id, "name" => nil)
    expect(prep["completed_by"]).to eq("id" => accountant.id, "name" => nil)
    expect(prep["events"].filter_map { |event| event["actor"] }).to all(include("name" => nil))
    expect(response.body).not_to include("Casey Preparer", accountant.email, "Avery Admin")
  end

  it "surfaces live Payroll signals and close-out hints without completing anything" do
    paycheck.update!(check_printed_at: Time.current)
    create(:check_event, payroll_item: paycheck, user: admin, event_type: "delivered", effective_on: Date.new(2026, 12, 4))
    fit = create(:non_employee_check, company: company, pay_period: period, check_type: "tax_deposit", amount: 210, printed_at: Time.current,
      auto_generated_type: NonEmployeeCheck::AUTO_GENERATED_TYPES.fetch(:fit_deposit), payable_to: "Treasurer of Guam")
    Form500Filing.create!(company: company, pay_period: period, status: "paid", payment_amount: 210, fields: { "notes" => "Synthetic" })
    remittance = CompanyModuleSwitch.create!(company: company, key: RemittanceSettlement::SWITCH_KEY, turned_on_at: Time.current, turned_on_by: admin)
    RemittanceSettlement.create!(company: company, authority: PayrollLiabilityPostingService::US_TREASURY, amount: 90, payer: "client",
      payer_name: "Example Client", method: "eftps", evidence_kind: "electronic_confirmation", date_attested_by: admin,
      recorded_by: admin, settled_on: Date.new(2026, 12, 5), reference: "EFTPS-QA", idempotency_key: SecureRandom.uuid,
      intended_allocation: [ { pay_period_id: period.id, category: "federal_income_tax", amount: 90 } ], module_switch: remittance)
    eftps_item = PayPeriodCustomChecklistItem.create!(company: company, pay_period: period, item_key: "federal_deposit",
      label: "Federal deposit", category: "tax_remittance", auto_check_signal: "eftps_recorded", position: 0)
    PayPeriodCustomChecklistItem.create!(company: company, pay_period: period, item_key: "guam_withholding", label: "Guam withholding",
      category: "tax_remittance", auto_check_signal: "guam_withholding_recorded", position: 1, status: "completed",
      completed_at: Time.current, completed_by_name: "Avery Admin")

    get base, headers: headers
    expect(response).to have_http_status(:ok), response.body
    signals = response.parsed_body["live_signals"]
    expect(signals["tax_checks"]).to include("count" => 1, "printed_count" => 1, "paid_count" => 0,
      "link" => "/companies/#{company.id}/pay-runs/#{period.id}/checks")
    expect(signals.dig("tax_checks", "items", 0)).to include("id" => fit.id, "fit_deposit" => true, "status" => "printed")
    expect(signals["form_500"]).to include("status" => "paid", "link" => "/pay-periods/#{period.id}/form-500")
    expect(signals["payroll_checks"]).to include("paper_count" => 1, "printed_count" => 1, "delivered_count" => 1)
    expect(signals["auto_checks"].to_h { |check| [ check["signal"], check["signal_status"] ] })
      .to eq("eftps_recorded" => "met", "guam_withholding_recorded" => "not_met")
    items = response.parsed_body["custom_items"]
    expect(items.first).to include("id" => eftps_item.id, "status" => "pending", "signal_status" => "met")
    expect(items.second).to include("status" => "completed", "signal_status" => "not_met")
    expect(response.parsed_body["progress"]).to include("done" => 1, "applicable" => 6, "label" => "1 of 6")

    # A met hint never completes the item and an unmet one never blocks it.
    expect(eftps_item.reload.status).to eq("pending")
    patch "/api/v1/admin/pay_periods/#{period.id}/custom_checklist_items/#{items.second['id']}", params: { status: "pending" },
      headers: headers, as: :json
    expect(response).to have_http_status(:ok), response.body
    expect(PayPeriodFulfillmentStep.where(pay_period_id: period.id, status: "done")).to be_empty
  end

  it "offers initialization on a recently committed run with no steps yet" do
    fresh = create(:pay_period, :committed, company: company, start_date: Date.new(2026, 11, 1), end_date: Date.new(2026, 11, 14),
      pay_date: Date.new(2026, 11, 20))
    get "/api/v1/admin/pay_periods/#{fresh.id}/fulfillment_steps", headers: headers
    expect(response).to have_http_status(:ok), response.body
    expect(response.parsed_body).to include("can_initialize" => true, "steps" => [], "editable" => true)

    get base, headers: headers
    expect(response.parsed_body["can_initialize"]).to be(false)
  end

  describe "ledger non-mutation" do
    LEDGER_TABLES = %w[
      payroll_items check_print_runs check_events non_employee_checks remittance_settlements
      wage_delivery_attestations form500_filings payroll_filing_records
    ].freeze

    def ledger_digest
      LEDGER_TABLES.to_h do |table|
        quoted = ActiveRecord::Base.connection.quote_table_name(table)
        [ table, ActiveRecord::Base.connection.select_value("SELECT md5(coalesce(string_agg(t::text, '|' ORDER BY t.id), '')) || ':' || count(*) FROM #{quoted} t") ]
      end
    end

    it "never writes payroll, check, remittance, delivery, Form 500 or filing records" do
      create(:check_event, payroll_item: paycheck, user: admin, event_type: "printed")
      create(:non_employee_check, company: company, pay_period: period, check_type: "grt", payment_method: "ach",
        confirmation_number: "ACH-GRT", paid_at: Time.current, paid_by: admin)
      Form500Filing.create!(company: company, pay_period: period, status: "prepared", fields: { "notes" => "Synthetic" })
      CheckPrintRun.create!(company: company, pay_period: period, created_by: admin, status: "generated",
        check_stock_type: company.check_stock_type, generated_at: Time.current, starting_slot: 1, selected_count: 1,
        storage_key: SecureRandom.uuid, filename: "run.pdf", sha256: "a" * 64, byte_size: 100,
        calibration_snapshot: CheckRenderSettings.resolve(company: company, actor: admin).snapshot,
        manifest: [ {
          "key" => "payroll_item:#{paycheck.id}", "source_type" => "payroll_item", "source_id" => paycheck.id,
          "check_number" => paycheck.check_number, "amount" => format("%.2f", paycheck.net_pay),
          "source_updated_at" => paycheck.updated_at.iso8601(6), "print_count" => 0, "printed_at" => nil,
          "render_input_digest" => CheckPrintRenderFingerprint.for_record(paycheck, company: company, check_stock_type: company.check_stock_type)
        } ])
      PayrollFilingRecord.create!(company: company, filing_type: "federal_941", tax_year: 2026, quarter: 4, status: "submitted",
        submitted_at: Time.current, confirmation_number: "MEF-Q4", source_fingerprint: "c" * 64)
      remittance = CompanyModuleSwitch.create!(company: company, key: RemittanceSettlement::SWITCH_KEY, turned_on_at: Time.current, turned_on_by: admin)
      RemittanceSettlement.create!(company: company, authority: PayrollLiabilityPostingService::GUAM_DRT, amount: 40, payer: "client",
        payer_name: "Example Client", method: "ach", evidence_kind: "electronic_confirmation", date_attested_by: admin, recorded_by: admin,
        settled_on: Date.new(2026, 12, 5), reference: "ACH-QA", idempotency_key: SecureRandom.uuid,
        intended_allocation: [ { pay_period_id: period.id, category: "guam_income_tax_withheld", amount: 40 } ], module_switch: remittance)
      WageDeliveryAttestation.create!(company: company, pay_period: period, delivered_on: period.pay_date, basis: "client_confirmation",
        attested_by: admin, module_switch: remittance)
      before = ledger_digest
      expect(before.values).to all(end_with(":1"))

      patch_step("prep_tax_checks", status: "done")
      patch_step("drop_tax_checks", status: "done", proof_note: "Receipt 77")
      patch_step("prep_payroll_checks", status: "blocked", blocker_reason: "Printer jam")
      patch_step("prep_payroll_checks", status: "done")
      upload_proof("deliver_payroll_checks")
      patch_step("deliver_payroll_checks", status: "done")
      patch_step("deliver_payroll_checks", status: "in_progress")
      patch_step("drop_tax_checks", status: "not_started")
      patch_step("prep_tax_checks", status: "not_started")
      expect(response).to have_http_status(:ok), response.body
      expect(step("prep_tax_checks").events.count).to be > 2

      expect(ledger_digest).to eq(before)
    end
  end
end
