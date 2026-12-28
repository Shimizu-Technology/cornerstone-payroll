# frozen_string_literal: true

require "rails_helper"

RSpec.describe "Lost check reissue", :check_write_guard, type: :request do
  before { ensure_verified_test_tax_years(2026) }

  let(:lost_reason) { "Lost check — stop payment requested at bank" }
  let!(:company) { create(:company, name: "Sample Grill", next_check_number: 4100, check_stock_type: "bottom_check") }
  let!(:admin) { User.create!(company: company, email: "lost-check-admin@example.com", name: "Lost Check Admin", role: "admin", active: true) }
  let!(:pay_period) do
    create(:pay_period, :committed, company: company,
      start_date: Date.new(2026, 3, 1), end_date: Date.new(2026, 3, 14), pay_date: Date.new(2026, 3, 19))
  end
  let!(:item) do
    create(:payroll_item, :with_check, pay_period: pay_period, employee: create(:employee, company: company),
      check_number: "4000", net_pay: 960.00, gross_pay: 1200.00, total_deductions: 240.00)
  end

  def sign_in_as(user)
    user.update!(clerk_id: "user_#{SecureRandom.hex(6)}")
    allow_any_instance_of(ApplicationController).to receive(:auth_disabled?).and_return(false)
    allow_any_instance_of(ApplicationController).to receive(:verify_clerk_token)
      .and_return({ "sub" => user.clerk_id, "iat" => Time.current.to_i, "fva" => [ 0, 0 ], "two_factor_enabled" => true })
    { "Authorization" => "Bearer fake.jwt.token" }
  end

  def reissue(target, headers: {}, number: target.check_number, bank_answer: "requested")
    post "/api/v1/admin/payroll_items/#{target.id}/reprint",
      params: { expected_check_number: number, purpose: "lost_check", bank_stop_payment: bank_answer, reason: "Caller-supplied text" }, headers:, as: :json
  end

  def record_package(*checks)
    manifest = checks.map do |check|
      {
        "source_type" => check.class.model_name.singular,
        "source_id" => check.id,
        "check_number" => check.check_number,
        "source_updated_at" => check.updated_at.iso8601(6)
      }
    end
    CheckPrintRun.create!(company:, pay_period:, created_by: admin, status: "prepared",
      check_stock_type: "bottom_check", starting_slot: 1, selected_count: checks.length,
      manifest:, storage_key: SecureRandom.uuid, filename: "test.pdf", sha256: "a" * 64,
      byte_size: 20, generated_at: Time.current)
  end

  def lose_payment(payment, number: payment.check_number, bank_answer: "requested")
    post "/api/v1/admin/non_employee_checks/#{payment.id}/void_check", params: {
      expected_check_number: number, purpose: "lost_check", bank_stop_payment: bank_answer, reason: "Caller-supplied text"
    }, as: :json
  end

  def unchanged!(target, number)
    target.reload
    expect(target.check_number).to eq(number)
    expect(target.reprint_of_check_number).to be_nil
    expect(target.check_events.where(event_type: %w[voided reprinted])).to be_empty
  end

  it "uses the Payments & check register page name in live activity" do
    expect(ActivityPresence::Areas.label_for("checks_payments")).to eq("Payments & check register")
  end

  it "keeps the amount and voids only the old number, with the lost reason in the audit trail" do
    reissue(item)

    expect(response).to have_http_status(:created)
    item.reload
    expect(item).to have_attributes(check_number: "4100", reprint_of_check_number: "4000", net_pay: 960, gross_pay: 1200, voided: false)
    expect(item.check_events.find_by(event_type: "voided", check_number: "4000").reason).to eq(lost_reason)
    expect(PayrollItem.where(pay_period: pay_period).count).to eq(1)
  end

  it "refuses another company's check for a staff member assigned only to this one" do
    other_company = create(:company, name: "Other Sample Cafe", next_check_number: 7100)
    other_period = create(:pay_period, :committed, company: other_company,
      start_date: Date.new(2026, 3, 1), end_date: Date.new(2026, 3, 14), pay_date: Date.new(2026, 3, 19))
    other_item = create(:payroll_item, :with_check, pay_period: other_period,
      employee: create(:employee, company: other_company), check_number: "7000")
    accountant = create(:user, company: company, organization: company.organization, role: "accountant")
    CompanyAssignment.create!(user: accountant, company: company)

    reissue(other_item, headers: sign_in_as(accountant).merge("X-Company-Id" => company.id.to_s))

    expect(response.status).to be_in([ 403, 404 ])
    unchanged!(other_item, "7000")
    expect(other_company.reload.next_check_number).to eq(7100)
  end

  it "refuses client managers and viewers, as staff-only" do
    %w[manager viewer].each do |level|
      client = create(:user, company: company, role: "client", client_access_level: level)
      CompanyAssignment.create!(user: client, company: company)

      reissue(item, headers: sign_in_as(client).merge("X-Company-Id" => company.id.to_s))

      expect(response).to have_http_status(:forbidden)
    end
    unchanged!(item, "4000")
  end

  it "refuses a view-only reviewer in a test workspace" do
    workspace = create(:company, organization: company.organization, payroll_environment: "migration_rehearsal",
      test_workspace_purpose: "training_replay", migration_source_company: company, migration_rehearsal_status: "ready")
    reviewer = create(:user, company: company, organization: company.organization, role: "accountant")
    CompanyAssignment.create!(user: reviewer, company: workspace, workspace_access_level: "reviewer")

    workspace_period = create(:pay_period, :calculated, company: workspace,
      start_date: Date.new(2026, 3, 1), end_date: Date.new(2026, 3, 14), pay_date: Date.new(2026, 3, 19))
    workspace_item = create(:payroll_item, :with_check, pay_period: workspace_period,
      employee: create(:employee, company: workspace), check_number: "4000")

    reissue(workspace_item, headers: sign_in_as(reviewer).merge("X-Company-Id" => workspace.id.to_s))

    expect(response).to have_http_status(:forbidden)
    expect(response.parsed_body["error"]).to eq("Your test workspace access does not allow this action")
    unchanged!(workspace_item, "4000")
  end

  it "refuses a second operator's reissue and void of the number both saw" do
    reissue(item, number: "4000")
    expect(response).to have_http_status(:created)
    initial_events = item.check_events.count

    reissue(item, number: "4000")
    expect(response).to have_http_status(:unprocessable_entity)
    expect(response.parsed_body["error"]).to eq("This check was already replaced by #4100")

    post "/api/v1/admin/payroll_items/#{item.id}/void",
      params: { expected_check_number: "4000", reason: "Old check was damaged" }, as: :json
    expect(response).to have_http_status(:unprocessable_entity)
    expect(response.parsed_body["error"]).to eq("This check was already replaced by #4100")
    expect(item.reload).to have_attributes(check_number: "4100", voided: false)
    expect(item.check_events.count).to eq(initial_events)
    expect(company.reload.next_check_number).to eq(4101)
  end

  it "asks an older page to refresh when it submits without a reviewed number" do
    post "/api/v1/admin/payroll_items/#{item.id}/reprint", params: { reason: "Old check was damaged" }
    expect(response).to have_http_status(:unprocessable_entity)
    expect(response.parsed_body["error"]).to include("Refresh the page and review the check number")
    unchanged!(item, "4000")
  end

  it "requires the bank answer and records the answer the operator actually chose" do
    reissue(item, bank_answer: nil)
    expect(response).to have_http_status(:unprocessable_entity)
    expect(response.parsed_body["error"]).to eq("Answer the stop payment question before replacing this check")
    unchanged!(item, "4000")

    reissue(item, bank_answer: "destroyed_or_never_left")
    expect(response).to have_http_status(:created)
    expect(item.check_events.find_by!(event_type: "voided").reason).to eq(
      "Lost check — stop payment not requested because the check was destroyed or never left the office"
    )
  end

  it "reports the old print package after a pay date correction changed the live check data" do
    record_package(item)
    pay_period.update!(pay_date: pay_period.pay_date + 1.day)
    item.touch

    get "/api/v1/admin/pay_periods/#{pay_period.id}/checks"
    expect(response).to have_http_status(:ok)
    expect(response.parsed_body.fetch("checks").first).to include(
      "check_status" => "unprinted", "check_exposure_recorded" => true
    )

    reissue(item)
    expect(response).to have_http_status(:created)
    expect(response.parsed_body.fetch("reprint")).to include("check_exposure_recorded" => false)
  end

  context "with a non-employee tax check" do
    let!(:payment) do
      NonEmployeeCheck.create!(company:, pay_period:, created_by: admin, check_number: "4050", amount: 125,
        payable_to: "Treasurer of Guam", check_type: "tax_deposit", payment_method: "check")
    end

    it "shows historical package evidence and refuses to void a renumbered payment" do
      record_package(payment)
      get "/api/v1/admin/non_employee_checks/#{payment.id}"
      expect(response.parsed_body.fetch("non_employee_check")).to include("check_exposure_recorded" => true)

      payment.update!(check_number: "4051")
      lose_payment(payment, number: "4050")
      expect(response).to have_http_status(:unprocessable_entity)
      expect(response.parsed_body["error"]).to include("The check number changed to #4051")
      expect(payment.reload).to have_attributes(check_number: "4051", voided: false)
    end

    it "replaces the tax reservation once, keeping the exact allocations and nothing available to pay twice" do
      item.update!(withholding_tax: 125)
      posting = PayrollLiabilityPostingService.post!(pay_period:, actor: admin)
      entry = posting.entries.find_by!(category: "guam_income_tax_withheld")
      PayrollLiabilityCheckAllocationService.allocate!(non_employee_check: payment, entry_ids: [ entry.id ])
      original_allocations = payment.payroll_liability_check_allocations.pluck(:payroll_liability_entry_id, :amount)
      record_package(payment)

      lose_payment(payment, bank_answer: nil)
      expect(response).to have_http_status(:unprocessable_entity)
      expect(payment.reload).not_to be_voided

      expect { lose_payment(payment, bank_answer: "destroyed_or_never_left") }.to change(NonEmployeeCheck, :count).by(1)
      expect(response).to have_http_status(:ok)
      expect(payment.reload).to be_voided
      expect(payment.void_reason).to eq(CheckActionReview::BANK_ANSWERS.fetch("destroyed_or_never_left"))
      replacement = NonEmployeeCheck.find(response.parsed_body.dig("replacement_check", "id"))
      expect(replacement).to have_attributes(amount: payment.amount, check_number: nil, paid_at: nil, voided: false)
      expect(replacement.payroll_liability_check_allocations.pluck(:payroll_liability_entry_id, :amount)).to eq(original_allocations)
      expect { lose_payment(payment) }.not_to change(NonEmployeeCheck, :count)
      expect(response).to have_http_status(:unprocessable_entity)

      get "/api/v1/admin/payroll_liability_center", headers: { "X-Company-Id" => company.id.to_s }
      expect(response).to have_http_status(:ok)
      obligation = response.parsed_body.dig("payroll_liability_center", "obligations")
        .find { |row| row["authority"] == PayrollLiabilityPostingService::GUAM_DRT }
      expect(obligation).to include("prepared_amount" => 125.0, "unreserved_amount" => 0.0)
    end

    it "makes the new check for a federal income tax check that was never linked to Taxes owed" do
      payment.update!(auto_generated_type: "fit_deposit")
      record_package(payment)

      expect { lose_payment(payment) }.to change(NonEmployeeCheck, :count).by(1)
      expect(response).to have_http_status(:ok)
      expect(payment.reload).to be_voided
      replacement = NonEmployeeCheck.find(response.parsed_body.dig("replacement_check", "id"))
      expect(replacement).to have_attributes(amount: payment.amount, payable_to: payment.payable_to, check_number: nil,
        auto_generated_type: "fit_deposit", voided: false)
      expect(replacement.payroll_liability_check_allocations).to be_empty
    end

    it "links the new check to the payroll's posted tax, so Taxes owed can't pay it again" do
      item.update!(withholding_tax: 125)
      PayrollLiabilityPostingService.post!(pay_period:, actor: admin)
      payment.update!(auto_generated_type: "fit_deposit")

      lose_payment(payment)
      expect(response).to have_http_status(:ok)
      replacement = NonEmployeeCheck.find(response.parsed_body.dig("replacement_check", "id"))
      expect(replacement.payroll_liability_check_allocations.sum(:amount)).to eq(125)

      get "/api/v1/admin/payroll_liability_center", headers: { "X-Company-Id" => company.id.to_s }
      obligation = response.parsed_body.dig("payroll_liability_center", "obligations")
        .find { |row| row["authority"] == PayrollLiabilityPostingService::GUAM_DRT }
      expect(obligation).to include("unreserved_amount" => 0.0)
    end

    it "changes nothing when another payment already covers an unlinked check's tax" do
      item.update!(withholding_tax: 125)
      posting = PayrollLiabilityPostingService.post!(pay_period:, actor: admin)
      payment.update!(auto_generated_type: "fit_deposit")
      combined = NonEmployeeCheck.create!(company:, created_by: admin, amount: 125, payable_to: "Treasurer of Guam",
        check_type: "tax_deposit", payment_method: "check")
      PayrollLiabilityCheckAllocationService.allocate!(non_employee_check: combined,
        entry_ids: posting.entries.where(category: "guam_income_tax_withheld").pluck(:id))

      expect { lose_payment(payment) }.not_to change(NonEmployeeCheck, :count)
      expect(response).to have_http_status(:unprocessable_entity)
      expect(response.parsed_body["error"]).to include("already on another payment", "choose Void")
      expect(payment.reload).not_to be_voided
    end

    it "changes nothing when the payroll's posted taxes have no income tax to pay" do
      item.update!(withholding_tax: 0, social_security_tax: 62, employer_social_security_tax: 62)
      PayrollLiabilityPostingService.post!(pay_period:, actor: admin)
      expect(PayrollLiabilityEntry.where(company:).pluck(:category)).to be_present.and(satisfy { |found| found.exclude?("guam_income_tax_withheld") })
      payment.update!(auto_generated_type: "fit_deposit")

      expect { lose_payment(payment) }.not_to change(NonEmployeeCheck, :count)
      expect(response).to have_http_status(:unprocessable_entity)
      expect(response.parsed_body["error"]).to include("the payroll owes less than this check", "choose Void")
      expect(payment.reload).not_to be_voided
    end

    it "says so when the check isn't made out to the tax office, and changes nothing" do
      item.update!(withholding_tax: 150)
      PayrollLiabilityPostingService.post!(pay_period:, actor: admin)
      payment.update!(auto_generated_type: "fit_deposit", payable_to: "Guam DRT")

      expect { lose_payment(payment) }.not_to change(NonEmployeeCheck, :count)
      expect(response).to have_http_status(:unprocessable_entity)
      expect(response.parsed_body["error"]).to include("Payment recipient must be Treasurer of Guam", "choose Void")
      expect(response.parsed_body["error"]).not_to include("another payment")
      expect(payment.reload).not_to be_voided
    end

    it "makes no new check for a payment that isn't a payroll tax check" do
      vendor = NonEmployeeCheck.create!(company:, pay_period:, created_by: admin, check_number: "4060", amount: 40,
        payable_to: "Harbor Supply Demo", check_type: "vendor", payment_method: "check")

      expect { lose_payment(vendor) }.not_to change(NonEmployeeCheck, :count)
      expect(response).to have_http_status(:ok)
      expect(response.parsed_body).not_to have_key("replacement_check")
    end

    it "keeps a replaced Auto FIT check as the pay run's FIT check, so Generate FIT check finds it" do
      item.update!(withholding_tax: 125)
      PayrollLiabilityPostingService.post!(pay_period:, actor: admin)
      payment.update!(auto_generated_type: "fit_deposit")
      PayrollLiabilityFitPaymentConnector.connect!(non_employee_check: payment, pay_period:, actor: admin)
      record_package(payment)

      lose_payment(payment)
      expect(response).to have_http_status(:ok)
      replacement = NonEmployeeCheck.find(response.parsed_body.dig("replacement_check", "id"))
      expect(replacement.auto_generated_type).to eq("fit_deposit")

      expect { post "/api/v1/admin/pay_periods/#{pay_period.id}/generate_fit_check", as: :json }.not_to change(NonEmployeeCheck, :count)
      expect(response).to have_http_status(:ok)
      expect(response.parsed_body).to include("check_id" => replacement.id, "outcome" => "draft", "created" => false)
    end
  end

  it "won't make a second check for one the register shows as cleared" do
    item.mark_printed!(user: admin)
    item.mark_delivered!(expected_fingerprint: item.issue_fingerprint, expected_check_number: item.check_number, expected_net_pay: item.net_pay,
      user: admin, delivered_on: item.pay_period.pay_date, delivery_method: "hand_delivery", attestation: true)
    CheckReconciliationEventService.new(company: company, actor: admin, attributes: {
      source_type: "payroll_item", source_id: item.id, event_type: "cleared", effective_on: database_guam_today,
      evidence_type: "bank_statement", evidence_reference: "Statement line 4", idempotency_key: SecureRandom.uuid
    }).call

    reissue(item)

    expect(response).to have_http_status(:unprocessable_entity)
    expect(response.parsed_body["error"]).to eq("Reverse the clearing evidence before reissuing this check")
    expect(item.reload.check_number).to eq("4000")
  end
end
