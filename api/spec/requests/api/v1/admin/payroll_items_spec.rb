# frozen_string_literal: true

require "rails_helper"

RSpec.describe "Api::V1::Admin::PayrollItems", type: :request do
  let!(:organization) { create(:organization) }
  let!(:company) { create(:company, organization: organization) }
  let!(:admin_user) { create(:user, company: company, role: "admin") }
  let!(:employee) { create(:employee, company: company) }
  let!(:pay_period) { create(:pay_period, company: company, status: "calculated") }
  let!(:payroll_item) do
    create(
      :payroll_item,
      pay_period: pay_period,
      company: company,
      employee: employee,
      employment_type: employee.employment_type,
      pay_rate: employee.pay_rate
    )
  end

  describe "high hours on manual paycheck writes" do
    let(:pay_period) { create(:pay_period, company: company, status: "calculated",
      start_date: Date.new(2026, 12, 14), end_date: Date.new(2026, 12, 27), pay_date: Date.new(2026, 12, 31)) }
    let(:collection) { "/api/v1/admin/pay_periods/#{pay_period.id}/payroll_items" }
    let(:paycheck) { "#{collection}/#{payroll_item.id}" }

    it "rejects an older tab's unconfirmed new paycheck and accepts the exact confirmed hours" do
      payroll_item.destroy!
      payload = { employee_id: employee.id, payroll_item: { hours_worked: 80, overtime_hours: 6, holiday_hours: 84 } }

      expect { post collection, params: payload, as: :json }.not_to change(PayrollItem, :count)
      expect(response).to have_http_status(:unprocessable_entity)
      expect(response.parsed_body).to include("code" => "high_hours_confirmation_required",
        "error" => include(employee.full_name, "170 hours", "Nothing was saved"))

      confirmation = response.parsed_body.dig("high_hours_question", "hours")
      post collection, params: payload.merge(high_hours_confirmations: { employee.id.to_s => confirmation }), as: :json
      expect(response).to have_http_status(:created), response.body
      expect(pay_period.payroll_items.find_by!(employee: employee).holiday_hours).to eq(84)
    end

    [ false, true ].each do |calculate|
      it "leaves inputs and pay intact when high hours are unconfirmed (auto_calculate: #{calculate})" do
        payroll_item.update!(hours_worked: 80, overtime_hours: 6, holiday_hours: 0)
        payload = { payroll_item: { holiday_hours: 84, bonus: 100 } }
        payload[:auto_calculate] = true if calculate

        expect { patch paycheck, params: payload, as: :json }.not_to change { payroll_item.reload.attributes }
        expect(response).to have_http_status(:unprocessable_entity)
        expect(response.parsed_body).to include("code" => "high_hours_confirmation_required",
          "error" => include(employee.full_name, "170 hours"))
      end
    end

    it "uses the confirmed job hours for the saved paycheck totals" do
      first = create(:employee_wage_rate, employee: employee, label: "Counter", rate: 15, is_primary: true)
      second = create(:employee_wage_rate, employee: employee, label: "Kitchen", rate: 20)
      jobs = [
        { employee_wage_rate_id: first.id, label: first.label, rate: first.rate, regular_hours: 40, overtime_hours: 6 },
        { employee_wage_rate_id: second.id, label: second.label, rate: second.rate, regular_hours: 40, holiday_hours: 84 }
      ]
      payload = { payroll_item: { hours_worked: 200, wage_rate_hours: jobs } }
      patch paycheck, params: payload, as: :json
      expect(response.parsed_body).to include("code" => "high_hours_confirmation_required", "error" => include("170 hours"))

      confirmation = response.parsed_body.dig("high_hours_question", "hours")
      patch paycheck, params: payload.merge(high_hours_confirmations: { employee.id.to_s => confirmation }), as: :json
      expect(response).to have_http_status(:ok), response.body
      expect(payroll_item.reload).to have_attributes(hours_worked: 80, overtime_hours: 6, holiday_hours: 84)
    end

    [ 80, 500 ].each do |typed_regular|
      it "saves only rate-bucket leave and certified worked hours when typed regular hours are #{typed_regular}" do
        rate = create(:employee_wage_rate, employee: employee, label: "Counter", rate: 15, is_primary: true)
        payroll_item.wage_rate_hours = [
          { employee_wage_rate_id: rate.id, label: rate.label, rate: rate.rate, regular_hours: 80 }
        ]
        payroll_item.update!(hours_worked: 80, overtime_hours: 0)
        switch = CompanyModuleSwitch.create!(company: company, key: ModuleSwitch::CERTIFIED_PAYROLL_KEY,
          turned_on_at: Time.current, turned_on_by: admin_user)
        payroll_item.update_columns(certified_calculated_at: Time.current, certified_calculated_switch_id: switch.id)
        jobs = [ { employee_wage_rate_id: rate.id, label: rate.label, regular_hours: 80, holiday_hours: 16, pto_hours: 3 } ]

        patch paycheck, params: { payroll_item: {
          hours_worked: typed_regular, holiday_hours: 500, pto_hours: 500, wage_rate_hours: jobs
        } }, as: :json

        expect(response).to have_http_status(:ok), response.body
        expect(payroll_item.reload).to have_attributes(hours_worked: 80, overtime_hours: 0, holiday_hours: 16, pto_hours: 3)
      end
    end

    it "refuses an unlabeled rate row with hours on both create and update" do
      typed = { hours_worked: 400, wage_rate_hours: [ { label: " ", rate: 15, regular_hours: 10 } ] }
      expect { patch paycheck, params: { payroll_item: typed }, as: :json }
        .not_to change { payroll_item.reload.attributes }
      expect(response).to have_http_status(:unprocessable_entity)
      expect(response.parsed_body.fetch("errors").first).to include("label")

      payroll_item.destroy!
      expect { post collection, params: { employee_id: employee.id, payroll_item: typed }, as: :json }
        .not_to change(PayrollItem, :count)
      expect(response).to have_http_status(:unprocessable_entity)
      expect(response.parsed_body.fetch("errors").first).to include("label")
    end

    it "takes a job's saved name when a row names the job only by its id" do
      kitchen = create(:employee_wage_rate, employee: employee, label: "Kitchen", rate: 16.50)
      patch paycheck, params: { payroll_item: { wage_rate_hours: [
        { employee_wage_rate_id: kitchen.id, rate: kitchen.rate, regular_hours: 40 }
      ] } }, as: :json

      expect(response).to have_http_status(:ok), response.body
      expect(payroll_item.reload.hours_worked).to eq(40)
      expect(payroll_item.wage_rate_hours.first).to include("label" => "Kitchen", "regular_hours" => 40)
    end

    it "clears client regular-hours evidence when rate rows zero the saved total" do
      payroll_item.update!(hours_worked: 80, overtime_hours: 0, custom_columns_data: {
        "client_change_evidence" => { "kind" => "extra_hours", "delta_regular_hours" => 80 }
      })
      patch paycheck, params: { payroll_item: {
        wage_rate_hours: [ { label: "Counter", rate: 15, regular_hours: 0 } ]
      } }, as: :json

      expect(response).to have_http_status(:ok), response.body
      expect(payroll_item.reload.hours_worked).to eq(0)
      expect(payroll_item.custom_columns_data["client_change_evidence"]).to be_nil
    end

    it "refuses impossible hours first and allows fixing other pay at the saved high hours" do
      payroll_item.update!(hours_worked: 170)
      patch paycheck, params: { payroll_item: { hours_worked: 400 } }, as: :json
      expect(response.parsed_body.fetch("errors").first).to include("too many for one paycheck")
      patch paycheck, params: { payroll_item: { hours_worked: 170, bonus: 100 } }, as: :json
      expect(response).to have_http_status(:ok), response.body
      expect(payroll_item.reload.bonus).to eq(100)
    end
  end

  it "keeps scalar PATCH hours on the reviewed MoSa job instead of its old zero-hour allocation" do
    rate = create(:employee_wage_rate, employee: employee, label: "Shared Kitchen", rate: 16.50)
    payroll_item.update!(hours_worked: 0, import_source: "mosa_revel")
    payroll_item.wage_rate_hours = [ { employee_wage_rate_id: rate.id, label: rate.label, rate: rate.rate, regular_hours: 0 } ]
    payroll_item.custom_columns_data = payroll_item.custom_columns_data.merge("mosa_wage_rate_choice" => { "employee_wage_rate_id" => rate.id })
    payroll_item.save!

    patch "/api/v1/admin/pay_periods/#{pay_period.id}/payroll_items/#{payroll_item.id}",
      params: { payroll_item: { hours_worked: 26 } }, as: :json

    expect(response).to have_http_status(:ok), response.body
    expect(payroll_item.reload.hours_worked).to eq(26)
    expect(payroll_item.wage_rate_hours.first).to include("regular_hours" => 26, "rate" => 16.50)
  end

  it "saves an explicit split across a reviewed MoSa item's jobs even when the totals change" do
    kitchen = create(:employee_wage_rate, employee: employee, label: "Shared Kitchen", rate: 16.50)
    joint = create(:employee_wage_rate, employee: employee, label: "Joint", rate: 15.50)
    payroll_item.update!(hours_worked: 0, import_source: "mosa_revel")
    payroll_item.wage_rate_hours = [ { employee_wage_rate_id: kitchen.id, label: kitchen.label, rate: kitchen.rate, regular_hours: 0 } ]
    payroll_item.custom_columns_data = payroll_item.custom_columns_data.merge("mosa_wage_rate_choice" => { "employee_wage_rate_id" => kitchen.id })
    payroll_item.save!

    patch "/api/v1/admin/pay_periods/#{pay_period.id}/payroll_items/#{payroll_item.id}",
      params: { payroll_item: { wage_rate_hours: [
        { employee_wage_rate_id: kitchen.id, label: kitchen.label, rate: kitchen.rate, regular_hours: 10 },
        { employee_wage_rate_id: joint.id, label: joint.label, rate: joint.rate, regular_hours: 16 }
      ] } }, as: :json

    expect(response).to have_http_status(:ok), response.body
    expect(payroll_item.reload.hours_worked).to eq(26)
    expect(payroll_item.wage_rate_hours.map { |entry| entry["regular_hours"] }).to eq([ 10, 16 ])
  end

  before do
    allow_any_instance_of(Api::V1::Admin::PayrollItemsController).to receive(:current_company_id).and_return(company.id)
    allow_any_instance_of(Api::V1::Admin::PayrollItemsController).to receive(:current_user).and_return(admin_user)
  end

  it "reports base, additional and total withholding in the payroll items summary" do
    payroll_item.update!(withholding_tax: 120.11, additional_withholding: 50.22)

    get "/api/v1/admin/pay_periods/#{pay_period.id}/payroll_items"

    expect(response).to have_http_status(:ok)
    expect(response.parsed_body.fetch("summary").transform_values(&:to_d)).to include(
      "total_withholding" => 120.11.to_d, "total_additional_withholding" => 50.22.to_d,
      "total_income_tax_withheld" => 170.33.to_d
    )
  end

  describe "GET /api/v1/admin/pay_periods/:pay_period_id/payroll_items/:id" do
    it "returns the exact payroll item within the active company" do
      get "/api/v1/admin/pay_periods/#{pay_period.id}/payroll_items/#{payroll_item.id}"

      expect(response).to have_http_status(:ok)
      json = JSON.parse(response.body)
      expect(json.dig("payroll_item", "id")).to eq(payroll_item.id)
      expect(json.dig("payroll_item", "employee_id")).to eq(employee.id)
      expect(json.dig("payroll_item", "component_disclosure", "reconciliation", "net_pay")).to eq(payroll_item.net_pay.to_f)
    end

    it "returns the committed payment method with the exact payroll item" do
      payroll_item.update!(payment_delivery_method: "direct_deposit", check_number: nil)

      get "/api/v1/admin/pay_periods/#{pay_period.id}/payroll_items/#{payroll_item.id}"

      expect(response).to have_http_status(:ok)
      expect(response.parsed_body.dig("payroll_item", "payment_delivery_method")).to eq("direct_deposit")
    end

    %w[prepared printed delivered].each do |state|
      it "returns authoritative fresh #{state} check status without changing saved evidence" do
        ensure_verified_test_tax_years(2024, 2026)
        pay_period.update!(status: "committed")
        payroll_item.update!(payment_delivery_method: "paper_check", check_number: "8101", gross_pay: 1200, net_pay: 960)
        payroll_item.mark_package_prepared!(user: admin_user)
        payroll_item.update!(check_printed_at: Time.current, check_print_count: 1) if state.in?(%w[printed delivered])
        if state == "delivered"
          CheckEvent.create!(payroll_item: payroll_item, user: admin_user, event_type: "delivered", check_number: "8101", effective_on: PayrollBusinessClock.today - 1.day, evidence_type: "hand_delivery")
        end
        before = [ payroll_item.reload.attributes, CheckEvent.count, CheckPrintRun.count, AirePayrollEntryAcknowledgement.count ]
        get "/api/v1/admin/pay_periods/#{pay_period.id}/payroll_items/#{payroll_item.id}"
        expect(response).to have_http_status(:ok)
        expect(response.parsed_body.dig("payroll_item", "check_status")).to eq(state)
        expect([ payroll_item.reload.attributes, CheckEvent.count, CheckPrintRun.count, AirePayrollEntryAcknowledgement.count ]).to eq(before)
      end
    end

    it "returns persisted bank confirmation evidence on the exact scoped detail without mutating payment history" do
      ensure_verified_test_tax_years(2024, 2026)
      pay_period.update!(status: "committed")
      payroll_item.update!(payment_delivery_method: "direct_deposit", check_number: nil, gross_pay: 100, net_pay: 92.35, total_deductions: 7.65)
      confirmation = DirectDepositPaymentConfirmation.create!(payroll_item: payroll_item, user: admin_user,
        settled_on: PayrollBusinessClock.today - 1.day, bank_reference: "SYNTHETIC-DETAIL-BANK")
      before = [ payroll_item.reload.attributes, confirmation.reload.attributes, CheckEvent.count,
        DirectDepositPaymentConfirmation.count, EmployeeYtdTotal.count, AirePayrollEntryAcknowledgement.count ]

      get "/api/v1/admin/pay_periods/#{pay_period.id}/payroll_items/#{payroll_item.id}"

      expect(response).to have_http_status(:ok)
      expect(response.parsed_body.fetch("payroll_item").fetch("payment_confirmation")).to eq(
        "settled_on" => confirmation.settled_on.iso8601,
        "bank_reference" => confirmation.bank_reference,
        "confirmed_at" => confirmation.created_at.iso8601
      )
      expect([ payroll_item.reload.attributes, confirmation.reload.attributes, CheckEvent.count,
        DirectDepositPaymentConfirmation.count, EmployeeYtdTotal.count, AirePayrollEntryAcknowledgement.count ]).to eq(before)
    end

    it "returns no confirmation for an eligible direct-deposit item without a persisted confirmation" do
      ensure_verified_test_tax_years(2024, 2026)
      pay_period.update!(status: "committed")
      payroll_item.update!(payment_delivery_method: "direct_deposit", check_number: nil, gross_pay: 100, net_pay: 92.35, total_deductions: 7.65)
      get "/api/v1/admin/pay_periods/#{pay_period.id}/payroll_items/#{payroll_item.id}"
      expect(response).to have_http_status(:ok)
      expect(response.parsed_body.fetch("payroll_item").fetch("payment_confirmation")).to be_nil
      expect(DirectDepositPaymentConfirmation.count).to eq(0)
    end

    it "does not return another item bank confirmation through the requested item" do
      ensure_verified_test_tax_years(2024, 2026)
      pay_period.update!(status: "committed")
      other_employee = create(:employee, company: company)
      other = create(:payroll_item, company: company, pay_period: pay_period, employee: other_employee,
        payment_delivery_method: "direct_deposit", gross_pay: 100, net_pay: 92.35)
      DirectDepositPaymentConfirmation.create!(payroll_item: other, user: admin_user,
        settled_on: PayrollBusinessClock.today - 1.day, bank_reference: "SYNTHETIC-OTHER-ITEM")
      get "/api/v1/admin/pay_periods/#{pay_period.id}/payroll_items/#{payroll_item.id}"
      expect(response).to have_http_status(:ok)
      expect(response.parsed_body.fetch("payroll_item").fetch("payment_confirmation")).to be_nil
      expect(response.body).not_to include("SYNTHETIC-OTHER-ITEM")
    end

    it "returns immutable source evidence for imported period pay and typed one-time items" do
      payroll_item.update!(
        salary_override: 9_000,
        custom_columns_data: {
          "period_pay_evidence" => {
            "amount" => "9000.0",
            "scope" => "THIS EMPLOYEE ONLY",
            "source" => "Owner instruction",
            "source_type" => "mosa_change_workbook"
          }
        }
      )
      PayrollItemFieldEntry.create!(
        payroll_item: payroll_item,
        label: "Travel reimbursement",
        kind: "addition",
        tax_treatment: "non_taxable_addition",
        category: "reimbursement",
        amount: 150,
        source: "import",
        metadata: {
          "effective_pay_date" => pay_period.pay_date.iso8601,
          "source" => "Approved receipt",
          "component_type" => "REIMBURSEMENT"
        }
      )

      get "/api/v1/admin/pay_periods/#{pay_period.id}/payroll_items/#{payroll_item.id}"

      expect(response).to have_http_status(:ok)
      item = response.parsed_body.fetch("payroll_item")
      expect(item.fetch("period_pay_evidence")).to include(
        "amount" => "9000.0",
        "scope" => "THIS EMPLOYEE ONLY",
        "source" => "Owner instruction"
      )
      expect(item.fetch("payroll_field_entries")).to contain_exactly(include(
        "label" => "Travel reimbursement",
        "source" => "import",
        "metadata" => include(
          "effective_pay_date" => pay_period.pay_date.iso8601,
          "source" => "Approved receipt"
        )
      ))
    end

    it "records an explicit zero bonus as a manual input" do
      patch "/api/v1/admin/pay_periods/#{pay_period.id}/payroll_items/#{payroll_item.id}",
        params: { payroll_item: { bonus: 0 } }

      expect(response).to have_http_status(:ok)
      expect(payroll_item.reload.bonus_source).to eq("manual")
      expect(JSON.parse(response.body).dig("payroll_item", "bonus_source")).to eq("manual")
    end

    it "replaces imported period-pay evidence when staff enters pay manually" do
      payroll_item.update!(
        salary_override: 9_000,
        custom_columns_data: {
          "period_pay_evidence" => {
            "amount" => "9000.0",
            "source_type" => "mosa_change_workbook"
          }
        }
      )

      patch "/api/v1/admin/pay_periods/#{pay_period.id}/payroll_items/#{payroll_item.id}",
        params: { payroll_item: { salary_override: 9_500 } }

      expect(response).to have_http_status(:ok)
      expect(payroll_item.reload).to have_attributes(salary_override: 9_500.to_d)
      expect(payroll_item.custom_columns_data).not_to have_key("period_pay_evidence")
    end

    it "keeps imported period-pay evidence when the item is saved without changing its amount" do
      evidence = {
        "amount" => "9000.0",
        "source_type" => "mosa_change_workbook",
        "source" => "Owner instruction"
      }
      payroll_item.update!(salary_override: 9_000, custom_columns_data: { "period_pay_evidence" => evidence })

      patch "/api/v1/admin/pay_periods/#{pay_period.id}/payroll_items/#{payroll_item.id}",
        params: { payroll_item: { salary_override: 9_000 } }

      expect(response).to have_http_status(:ok)
      expect(payroll_item.reload.custom_columns_data.fetch("period_pay_evidence")).to eq(evidence)
    end

    it "invalidates a generated client review revision when an employee payroll row changes" do
      company.update!(client_payroll_approval_required: true)
      pay_period.update!(calculated_at: Time.current)
      review_package = PayrollReview::RevisionService.new(pay_period: pay_period, actor: admin_user).issue!

      patch "/api/v1/admin/pay_periods/#{pay_period.id}/payroll_items/#{payroll_item.id}",
        params: { payroll_item: { hours_worked: 12 } }

      expect(response).to have_http_status(:ok), response.body
      expect(pay_period.reload).to have_attributes(status: "draft", calculated_at: nil)
      expect(review_package.reload).to have_attributes(status: "superseded", superseded_at: be_present)
    end

    it "does not reveal a payroll item through another company's pay run" do
      other_company = create(:company, organization: organization)
      other_employee = create(:employee, company: other_company)
      other_pay_period = create(:pay_period, company: other_company, status: "calculated")
      other_item = create(:payroll_item, company: other_company, employee: other_employee, pay_period: other_pay_period)

      get "/api/v1/admin/pay_periods/#{other_pay_period.id}/payroll_items/#{other_item.id}"

      expect(response).to have_http_status(:not_found)
      expect(JSON.parse(response.body)).to eq("error" => "Pay period not found", "details" => {})
      expect(response.body).not_to include(other_employee.full_name)
    end

    it "does not return an item through a different pay run in the same company" do
      other_pay_period = create(:pay_period, company: company, status: "calculated")

      get "/api/v1/admin/pay_periods/#{other_pay_period.id}/payroll_items/#{payroll_item.id}"

      expect(response).to have_http_status(:not_found)
      expect(JSON.parse(response.body)).to eq("error" => "Payroll item not found", "details" => {})
    end

    it "returns not found when the parent pay period does not exist" do
      get "/api/v1/admin/pay_periods/0/payroll_items/#{payroll_item.id}"

      expect(response).to have_http_status(:not_found)
      expect(JSON.parse(response.body)).to eq("error" => "Pay period not found", "details" => {})
    end
  end

  describe "PATCH /api/v1/admin/pay_periods/:pay_period_id/payroll_items/:id/payment_method" do
    let(:path) { "/api/v1/admin/pay_periods/#{pay_period.id}/payroll_items/#{payroll_item.id}/payment_method" }
    before { payroll_item.update!(gross_pay: 600, net_pay: 500) }

    it "changes only this calculated run through the HTTP endpoint" do
      original_net = payroll_item.net_pay

      patch path, params: { payment_delivery_method: "direct_deposit" }

      expect(response).to have_http_status(:ok)
      expect(response.parsed_body.dig("payroll_item", "effective_payment_delivery_method")).to eq("direct_deposit")
      expect(response.parsed_body.fetch("pay_period_status")).to eq("calculated")
      expect(payroll_item.reload).to have_attributes(payment_delivery_method: "direct_deposit", net_pay: original_net)
      expect(employee.reload.payment_delivery_method).to be_nil
      expect(response.parsed_body.dig("payroll_item", "payment_method_change")).to include(
        "eligible" => true, "mode" => "simple", "target_method" => "paper_check"
      )
    end

    it "saves this run and its future default in one request" do
      ensure_verified_test_tax_years(2024, 2026)
      pay_period.update!(status: "approved", approved_by_id: admin_user.id, approved_at: Time.current)
      patch path, params: { payment_delivery_method: "direct_deposit", update_employee_default: true }
      expect(response).to have_http_status(:ok)
      expect(employee.reload.payment_delivery_method).to eq("direct_deposit")
      expect(response.parsed_body.dig("payroll_item", "employee_payment_delivery_method")).to eq("direct_deposit")
      expect(response.parsed_body.dig("payment_method_review", "reapproval_pay_period_ids")).to eq([ pay_period.id ])
    end

    it "requires an explicit retirement mode and cancellation evidence for a prepared check" do
      ensure_verified_test_tax_years(2024, 2026)
      pay_period.update!(status: "committed")
      payroll_item.update!(payment_delivery_method: "paper_check", check_number: "2000")
      payroll_item.mark_package_prepared!(user: admin_user)
      patch path, params: {
        payment_delivery_method: "direct_deposit", reason: "Original check retained and destroyed",
        confirm_not_paid: true, retire_existing_check: true, expected_check_number: "2000",
        confirm_check_cancelled: true, cancellation_evidence_reference: "Payroll cancellation log 2"
      }
      expect(response).to have_http_status(:ok)
      expect(payroll_item.reload).to have_attributes(check_number: nil, payment_delivery_method: "direct_deposit", voided: false)
    end

    it "rejects an unsupported method without changing the run" do
      patch path, params: { payment_delivery_method: "wire" }

      expect(response).to have_http_status(:unprocessable_entity)
      expect(response.parsed_body.fetch("error")).to include("Choose paper check or direct deposit")
      expect(payroll_item.reload.payment_delivery_method).to be_nil
    end

    it "retains explicit JSON null as an optimistic expectation of no assigned check" do
      ensure_verified_test_tax_years(2024, 2026)
      pay_period.update!(status: "committed")
      payroll_item.update!(payment_delivery_method: "paper_check", check_number: "2000")
      patch path, params: {
        payment_delivery_method: "direct_deposit", reason: "Payment was not issued",
        confirm_not_paid: true, expected_check_number: nil
      }, as: :json
      expect(response).to have_http_status(:unprocessable_entity)
      expect(response.parsed_body.fetch("error")).to include("number changed")
      expect(payroll_item.reload).to have_attributes(payment_delivery_method: "paper_check", check_number: "2000")
    end

    it "rejects a committed switch without a no-payment attestation" do
      ensure_verified_test_tax_years(2024, 2026)
      pay_period.update!(status: "committed")
      payroll_item.update!(payment_delivery_method: "paper_check", check_number: "2000")

      patch path, params: { payment_delivery_method: "direct_deposit", reason: "No payment was issued" }

      expect(response).to have_http_status(:unprocessable_entity)
      expect(response.parsed_body.fetch("error")).to include("Confirm that no payment has been issued")
      expect(payroll_item.reload).to have_attributes(payment_delivery_method: "paper_check", check_number: "2000")
    end
  end

  describe "POST /api/v1/admin/pay_periods/:pay_period_id/payroll_items" do
    let(:create_params) do
      {
        employee_id: employee.id,
        payroll_item: {
          employment_type: employee.employment_type,
          pay_rate: employee.pay_rate,
          hours_worked: 8,
          overtime_hours: 0,
          holiday_hours: 0,
          pto_hours: 0
        }
      }
    end

    before do
      payroll_item.destroy!
    end

    it "clears an existing exclusion when the employee is re-added" do
      exclusion = PayPeriodExcludedEmployee.create!(pay_period: pay_period, employee: employee, excluded_by: admin_user)

      expect {
        post "/api/v1/admin/pay_periods/#{pay_period.id}/payroll_items", params: create_params
      }.to change(PayrollItem, :count).by(1)

      expect(response).to have_http_status(:created)
      expect(PayPeriodExcludedEmployee.where(id: exclusion.id)).not_to exist
      expect(pay_period.payroll_items.where(employee_id: employee.id)).to exist
    end

    it "rolls back the payroll item if clearing the exclusion fails" do
      exclusion = PayPeriodExcludedEmployee.create!(pay_period: pay_period, employee: employee, excluded_by: admin_user)
      allow_any_instance_of(PayPeriodExcludedEmployee).to receive(:destroy!)
        .and_raise(ActiveRecord::RecordNotDestroyed.new("Could not clear exclusion", exclusion))

      expect {
        post "/api/v1/admin/pay_periods/#{pay_period.id}/payroll_items", params: create_params
      }.not_to change(PayrollItem, :count)

      expect(response).to have_http_status(:unprocessable_entity)
      expect(PayPeriodExcludedEmployee.where(id: exclusion.id)).to exist
      expect(pay_period.payroll_items.where(employee_id: employee.id)).not_to exist
    end

    it "returns a validation response if field entry ids are submitted on create" do
      payroll_item.destroy!
      field = PayrollFieldDefinition.create!(
        company: company,
        name: "Loan",
        kind: "deduction",
        tax_treatment: "post_tax_deduction",
        category: "loan"
      )

      post "/api/v1/admin/pay_periods/#{pay_period.id}/payroll_items", params: create_params.deep_merge(
        payroll_item: {
          payroll_field_entries: [
            {
              id: 123,
              payroll_field_definition_id: field.id,
              label: "Loan",
              kind: "deduction",
              tax_treatment: "post_tax_deduction",
              category: "loan",
              amount: 10,
              active: true
            }
          ]
        }
      )

      expect(response).to have_http_status(:unprocessable_entity)
      expect(JSON.parse(response.body).fetch("errors").first).to include("Payroll field entry IDs cannot be submitted")
    end

    it "returns a validation response for stale payroll field definitions" do
      payroll_item.destroy!

      post "/api/v1/admin/pay_periods/#{pay_period.id}/payroll_items", params: create_params.deep_merge(
        payroll_item: {
          payroll_field_entries: [
            {
              payroll_field_definition_id: 999_999,
              label: "Stale Field",
              kind: "deduction",
              tax_treatment: "post_tax_deduction",
              category: "loan",
              amount: 10,
              active: true
            }
          ]
        }
      )

      expect(response).to have_http_status(:unprocessable_entity)
      expect(JSON.parse(response.body).fetch("errors").first).to include("Payroll field definition no longer exists")
    end

    it "returns a validation response if a concurrent add creates the same payroll item" do
      allow_any_instance_of(PayrollItem).to receive(:save!)
        .and_raise(ActiveRecord::RecordNotUnique.new("duplicate key value violates unique constraint"))

      expect {
        post "/api/v1/admin/pay_periods/#{pay_period.id}/payroll_items", params: create_params
      }.not_to change(PayrollItem, :count)

      expect(response).to have_http_status(:unprocessable_entity)
      expect(JSON.parse(response.body).fetch("errors").first).to include("duplicate key value")
    end

    it "returns a validation response when calculation rules reject the employee W-4" do
      allow_any_instance_of(PayrollItem).to receive(:calculate!)
        .and_raise(ArgumentError, "Pre-2020 Form W-4 calculations are not supported")

      post "/api/v1/admin/pay_periods/#{pay_period.id}/payroll_items", params: create_params.merge(auto_calculate: true)

      expect(response).to have_http_status(:unprocessable_entity)
      expect(response.parsed_body.fetch("errors")).to include("Pre-2020 Form W-4 calculations are not supported")
    end

    it "preserves submitted period adjustments as a manual override" do
      employee.update!(
        default_payroll_adjustments: [
          { "label" => "Employee default", "amount" => 25, "treatment" => "post_tax_deduction", "active" => true }
        ]
      )
      manual_adjustment = {
        label: "One-time adjustment",
        amount: 75,
        treatment: "taxable_addition",
        active: true
      }

      post "/api/v1/admin/pay_periods/#{pay_period.id}/payroll_items", params: create_params.deep_merge(
        payroll_item: { payroll_adjustments: [ manual_adjustment ] }
      )

      expect(response).to have_http_status(:created)
      created_item = pay_period.payroll_items.find_by!(employee: employee)
      expect(created_item.payroll_adjustments).to contain_exactly(include("label" => "One-time adjustment", "amount" => 75.0))
      expect(created_item).to be_payroll_adjustments_overridden
    end

    it "applies employee defaults when a client submits a null adjustment value" do
      employee.update!(
        default_payroll_adjustments: [
          { "label" => "Employee default", "amount" => 25, "treatment" => "post_tax_deduction", "active" => true }
        ]
      )

      post "/api/v1/admin/pay_periods/#{pay_period.id}/payroll_items", params: create_params.deep_merge(
        payroll_item: { payroll_adjustments: nil }
      )

      expect(response).to have_http_status(:created)
      created_item = pay_period.payroll_items.find_by!(employee: employee)
      expect(created_item.payroll_adjustments).to contain_exactly(include("label" => "Employee default", "amount" => 25.0))
      expect(created_item).not_to be_payroll_adjustments_overridden
    end
  end

  describe "PATCH /api/v1/admin/pay_periods/:pay_period_id/payroll_items/:id" do
    it "saves and recalculates mandatory service charges" do
      create(:tax_table)

      patch "/api/v1/admin/pay_periods/#{pay_period.id}/payroll_items/#{payroll_item.id}", params: {
        auto_calculate: true,
        payroll_item: { service_charge_wages: 25.00 }
      }

      expect(response).to have_http_status(:ok)
      expect(payroll_item.reload.service_charge_wages).to eq(25.00)
      expect(payroll_item.gross_pay).to eq(1225.00)
      expect(payroll_item.payroll_item_earnings.find_by(category: "service_charge")&.amount).to eq(25.00)
    end

    it "stores operator-reviewed qualified overtime separately from overtime pay" do
      patch "/api/v1/admin/pay_periods/#{pay_period.id}/payroll_items/#{payroll_item.id}", params: {
        payroll_item: {
          overtime_hours: 10,
          qualified_overtime_compensation: 75.00
        }
      }

      expect(response).to have_http_status(:ok)
      expect(payroll_item.reload.qualified_overtime_compensation).to eq(75.00)
    end

    it "returns a validation response when auto-calculation fails validation after update" do
      allow_any_instance_of(PayrollItem).to receive(:calculate!)
        .and_raise(ActiveRecord::RecordInvalid.new(payroll_item))

      patch "/api/v1/admin/pay_periods/#{pay_period.id}/payroll_items/#{payroll_item.id}", params: {
        auto_calculate: true,
        payroll_item: {
          hours_worked: 10
        }
      }

      expect(response).to have_http_status(:unprocessable_entity)
      expect(response.parsed_body.fetch("errors").first).to be_present
    end

    it "returns a validation response when calculation rules reject an update" do
      allow_any_instance_of(PayrollItem).to receive(:calculate!)
        .and_raise(ArgumentError, "Pre-2020 Form W-4 calculations are not supported")

      patch "/api/v1/admin/pay_periods/#{pay_period.id}/payroll_items/#{payroll_item.id}", params: {
        auto_calculate: true,
        payroll_item: { hours_worked: 10 }
      }

      expect(response).to have_http_status(:unprocessable_entity)
      expect(response.parsed_body.fetch("errors")).to include("Pre-2020 Form W-4 calculations are not supported")
    end

    it "returns a validation response when update hits a payroll field entry uniqueness race" do
      allow_any_instance_of(PayrollItem).to receive(:update)
        .and_raise(ActiveRecord::RecordNotUnique.new("duplicate key value violates unique constraint"))

      patch "/api/v1/admin/pay_periods/#{pay_period.id}/payroll_items/#{payroll_item.id}", params: {
        payroll_item: {
          hours_worked: 10
        }
      }

      expect(response).to have_http_status(:unprocessable_entity)
      expect(response.parsed_body.fetch("errors").first).to include("duplicate key value")
    end

    it "does not mark field entries overridden when normalization filters every submitted entry" do
      field = PayrollFieldDefinition.create!(
        company: company,
        name: "Bonus",
        kind: "addition",
        tax_treatment: "taxable_addition",
        category: "other"
      )
      payroll_item.payroll_item_field_entries.create!(
        payroll_field_definition: field,
        label: "Bonus",
        kind: "addition",
        tax_treatment: "taxable_addition",
        category: "other",
        amount: 10,
        source: "employee_default"
      )

      patch "/api/v1/admin/pay_periods/#{pay_period.id}/payroll_items/#{payroll_item.id}", params: {
        payroll_item: {
          payroll_field_entries: [
            {
              payroll_field_definition_id: field.id,
              label: "",
              kind: "addition",
              tax_treatment: "taxable_addition",
              category: "other",
              amount: 10,
              active: true
            }
          ]
        }
      }

      expect(response).to have_http_status(:ok)
      expect(payroll_item.reload.custom_columns_data || {}).not_to have_key("payroll_field_entries_overridden")
      expect(payroll_item.payroll_item_field_entries.active.count).to eq(1)
    end

    it "clears payroll field entry notes when blank notes are submitted" do
      field = PayrollFieldDefinition.create!(
        company: company,
        name: "Loan",
        kind: "deduction",
        tax_treatment: "post_tax_deduction",
        category: "loan"
      )
      entry = payroll_item.payroll_item_field_entries.create!(
        payroll_field_definition: field,
        label: "Loan",
        kind: "deduction",
        tax_treatment: "post_tax_deduction",
        category: "loan",
        amount: 10,
        source: "manual",
        notes: "Clear me"
      )

      patch "/api/v1/admin/pay_periods/#{pay_period.id}/payroll_items/#{payroll_item.id}", params: {
        payroll_item: {
          payroll_field_entries: [
            {
              id: entry.id,
              payroll_field_definition_id: field.id,
              label: "Loan",
              kind: "deduction",
              tax_treatment: "post_tax_deduction",
              category: "loan",
              amount: 10,
              notes: "",
              active: true
            }
          ]
        }
      }

      expect(response).to have_http_status(:ok)
      expect(entry.reload.notes).to be_nil
    end

    it "preserves capped-entry metadata when a submitted manual entry amount is unchanged" do
      field = PayrollFieldDefinition.create!(
        company: company,
        name: "Loan",
        kind: "deduction",
        tax_treatment: "post_tax_deduction",
        category: "loan"
      )
      entry = payroll_item.payroll_item_field_entries.create!(
        payroll_field_definition: field,
        label: "Loan",
        kind: "deduction",
        tax_treatment: "post_tax_deduction",
        category: "loan",
        amount: 0,
        source: "employee_default",
        metadata: { "uncapped_amount" => 500.0 }
      )

      patch "/api/v1/admin/pay_periods/#{pay_period.id}/payroll_items/#{payroll_item.id}", params: {
        payroll_item: {
          payroll_field_entries: [
            {
              id: entry.id,
              payroll_field_definition_id: field.id,
              label: "Loan",
              kind: "deduction",
              tax_treatment: "post_tax_deduction",
              category: "loan",
              amount: 0,
              source: "manual",
              active: true
            }
          ]
        }
      }

      expect(response).to have_http_status(:ok)
      expect(entry.reload.metadata).to include("uncapped_amount" => 500.0)
    end

    it "normalizes privileged payroll field entry sources from API clients to manual" do
      field = PayrollFieldDefinition.create!(
        company: company,
        name: "Loan",
        kind: "deduction",
        tax_treatment: "post_tax_deduction",
        category: "loan"
      )
      entry = payroll_item.payroll_item_field_entries.create!(
        payroll_field_definition: field,
        label: "Loan",
        kind: "deduction",
        tax_treatment: "post_tax_deduction",
        category: "loan",
        amount: 10,
        source: "employee_default"
      )

      patch "/api/v1/admin/pay_periods/#{pay_period.id}/payroll_items/#{payroll_item.id}", params: {
        payroll_item: {
          payroll_field_entries: [
            {
              id: entry.id,
              payroll_field_definition_id: field.id,
              label: "Loan",
              kind: "deduction",
              tax_treatment: "post_tax_deduction",
              category: "loan",
              amount: 10,
              source: "import",
              active: true
            }
          ]
        }
      }

      expect(response).to have_http_status(:ok)
      expect(entry.reload.source).to eq("manual")
    end

    it "clears capped-entry metadata when an admin manually overrides the amount" do
      field = PayrollFieldDefinition.create!(
        company: company,
        name: "Loan",
        kind: "deduction",
        tax_treatment: "post_tax_deduction",
        category: "loan"
      )
      entry = payroll_item.payroll_item_field_entries.create!(
        payroll_field_definition: field,
        label: "Loan",
        kind: "deduction",
        tax_treatment: "post_tax_deduction",
        category: "loan",
        amount: 0,
        source: "employee_default",
        metadata: { "uncapped_amount" => 500.0 }
      )

      patch "/api/v1/admin/pay_periods/#{pay_period.id}/payroll_items/#{payroll_item.id}", params: {
        payroll_item: {
          payroll_field_entries: [
            {
              id: entry.id,
              payroll_field_definition_id: field.id,
              label: "Loan",
              kind: "deduction",
              tax_treatment: "post_tax_deduction",
              category: "loan",
              amount: 25,
              source: "manual",
              active: true
            }
          ]
        }
      }

      expect(response).to have_http_status(:ok)
      expect(entry.reload.amount.to_f).to eq(25.0)
      expect(entry.metadata).not_to have_key("uncapped_amount")
    end

    it "accepts an explicit zero request replacement even when the applied deduction was already zero" do
      field = create(:payroll_field_definition, company: company, name: "Synthetic zero replacement", kind: "deduction",
        tax_treatment: "post_tax_deduction", category: "loan")
      entry = create(:payroll_item_field_entry, payroll_item: payroll_item, payroll_field_definition: field,
        amount: 0, source: "manual", metadata: { "uncapped_amount" => "400", "loan_requested_amount" => "500", "audit" => "keep" })
      patch "/api/v1/admin/pay_periods/#{pay_period.id}/payroll_items/#{payroll_item.id}", params: {
        payroll_item: { payroll_field_entries: [ { id: entry.id, payroll_field_definition_id: field.id, label: field.name,
          amount: 0, source: "manual", replace_request: true } ] }
      }, as: :json
      expect(response).to have_http_status(:ok)
      expect(entry.reload).to have_attributes(amount: 0.to_d, metadata: { "audit" => "keep" })
    end

    it "preserves the original request when a row editor echoes the requested value rather than its capped result" do
      field = create(:payroll_field_definition, company: company, name: "Synthetic request echo", kind: "deduction",
        tax_treatment: "post_tax_deduction", category: "loan")
      entry = create(:payroll_item_field_entry, payroll_item: payroll_item, payroll_field_definition: field,
        amount: 40, source: "manual", metadata: { "uncapped_amount" => "400", "loan_requested_amount" => "500" })
      patch "/api/v1/admin/pay_periods/#{pay_period.id}/payroll_items/#{payroll_item.id}", params: {
        payroll_item: { payroll_field_entries: [ { id: entry.id, payroll_field_definition_id: field.id, label: field.name,
          amount: 500, source: "manual", replace_request: false } ] }
      }, as: :json
      expect(response).to have_http_status(:ok)
      expect(entry.reload.metadata).to include("uncapped_amount" => "400", "loan_requested_amount" => "500")
    end

    it "rejects a string replacement flag rather than silently dropping the row" do
      field = create(:payroll_field_definition, company: company, name: "Synthetic invalid request flag", kind: "deduction",
        tax_treatment: "post_tax_deduction", category: "loan")
      entry = create(:payroll_item_field_entry, payroll_item: payroll_item, payroll_field_definition: field,
        amount: 40, source: "manual", metadata: { "uncapped_amount" => "400" })
      patch "/api/v1/admin/pay_periods/#{pay_period.id}/payroll_items/#{payroll_item.id}", params: {
        payroll_item: { payroll_field_entries: [ { id: entry.id, payroll_field_definition_id: field.id, label: field.name,
          amount: 0, source: "manual", replace_request: "false" } ] }
      }, as: :json
      expect(response).to have_http_status(:unprocessable_entity)
      expect(response.parsed_body.fetch("errors").join(" ")).to match(/must be a JSON boolean/)
      expect(entry.reload).to have_attributes(amount: 40.to_d, metadata: { "uncapped_amount" => "400" })
    end

    it "returns a validation response for stale payroll field definition ids" do
      patch "/api/v1/admin/pay_periods/#{pay_period.id}/payroll_items/#{payroll_item.id}", params: {
        payroll_item: {
          payroll_field_entries: [
            {
              payroll_field_definition_id: 999_999,
              label: "Stale Field",
              kind: "deduction",
              tax_treatment: "post_tax_deduction",
              category: "loan",
              amount: 10,
              active: true
            }
          ]
        }
      }

      expect(response).to have_http_status(:unprocessable_entity)
      expect(JSON.parse(response.body).fetch("errors").first).to include("Payroll field definition no longer exists")
    end

    it "returns a validation response for inactive payroll field entry edits" do
      field = PayrollFieldDefinition.create!(
        company: company,
        name: "Inactive Field",
        kind: "deduction",
        tax_treatment: "post_tax_deduction",
        category: "rent"
      )
      entry = payroll_item.payroll_item_field_entries.create!(
        payroll_field_definition: field,
        label: "Inactive Field",
        kind: "deduction",
        tax_treatment: "post_tax_deduction",
        category: "rent",
        amount: 10,
        source: "employee_default",
        active: false
      )

      patch "/api/v1/admin/pay_periods/#{pay_period.id}/payroll_items/#{payroll_item.id}", params: {
        payroll_item: {
          payroll_field_entries: [
            {
              id: entry.id,
              payroll_field_definition_id: field.id,
              label: "Inactive Field",
              kind: "deduction",
              tax_treatment: "post_tax_deduction",
              category: "rent",
              amount: 20,
              active: true
            }
          ]
        }
      }

      expect(response).to have_http_status(:unprocessable_entity)
      expect(response.parsed_body.fetch("errors").first).to include("inactive")
      expect(entry.reload.amount.to_f).to eq(10.0)
      expect(entry).not_to be_active
    end

    it "returns a validation response for stale payroll field entry ids" do
      field = PayrollFieldDefinition.create!(
        company: company,
        name: "Loan",
        kind: "deduction",
        tax_treatment: "post_tax_deduction",
        category: "loan"
      )

      patch "/api/v1/admin/pay_periods/#{pay_period.id}/payroll_items/#{payroll_item.id}", params: {
        payroll_item: {
          payroll_field_entries: [
            {
              id: 999_999,
              payroll_field_definition_id: field.id,
              label: "Loan",
              kind: "deduction",
              tax_treatment: "post_tax_deduction",
              category: "loan",
              amount: 10,
              active: true
            }
          ]
        }
      }

      expect(response).to have_http_status(:unprocessable_entity)
      expect(JSON.parse(response.body).fetch("errors").first).to include("Payroll field entry no longer exists")
    end
  end

  describe "POST /api/v1/admin/pay_periods/:pay_period_id/payroll_items/:id/recalculate" do
    it "returns saved zero contribution evidence without a false available-pay warning" do
      create(:tax_table, tax_year: pay_period.pay_date.year)
      change_compensation!(employee, pay_rate: 25)
      payroll_item.update!(hours_worked: 4, pay_rate: 25)

      post "/api/v1/admin/pay_periods/#{pay_period.id}/payroll_items/#{payroll_item.id}/recalculate"

      expect(response).to have_http_status(:ok)
      snapshot = response.parsed_body.dig("payroll_item", "retirement_rule_snapshot")
      expect(snapshot).to eq(payroll_item.reload.retirement_rule_snapshot)
      expect(snapshot.fetch("requested").values.sum(&:to_d)).to eq(0)
      expect(snapshot.fetch("applied").values.sum(&:to_d)).to eq(0)
      expect(snapshot.fetch("explanations")).not_to include(/enough available pay/)
      expect(response.parsed_body.dig("payroll_item", "gross_pay")).to eq("100.0")
    end

    it "refreshes changed employee defaults on a calculated non-overridden item" do
      employee.update!(
        default_payroll_adjustments: [
          { "label" => "Old default", "amount" => 10, "treatment" => "post_tax_deduction", "active" => true }
        ]
      )
      payroll_item.update!(
        payroll_adjustments: []
      )
      payroll_item.sync_default_payroll_adjustments!(employee)
      payroll_item.save!
      employee.update!(
        default_payroll_adjustments: [
          { "label" => "Current default", "amount" => 25, "treatment" => "taxable_addition", "active" => true }
        ]
      )
      allow_any_instance_of(PayrollItem).to receive(:calculate!) { |item| item.save! }

      post "/api/v1/admin/pay_periods/#{pay_period.id}/payroll_items/#{payroll_item.id}/recalculate"

      expect(response).to have_http_status(:ok)
      expect(payroll_item.reload.payroll_adjustments).to contain_exactly(
        include("label" => "Current default", "amount" => 25.0, "treatment" => "taxable_addition")
      )
      expect(response.parsed_body.dig("payroll_item", "payroll_adjustments")).to contain_exactly(
        include("label" => "Current default", "amount" => 25.0, "treatment" => "taxable_addition")
      )
    end

    it "returns a validation response when recalculation fails validation" do
      allow_any_instance_of(PayrollItem).to receive(:calculate!)
        .and_raise(ActiveRecord::RecordInvalid.new(payroll_item))

      post "/api/v1/admin/pay_periods/#{pay_period.id}/payroll_items/#{payroll_item.id}/recalculate"

      expect(response).to have_http_status(:unprocessable_entity)
      expect(response.parsed_body.fetch("errors").first).to be_present
    end
    it "returns a validation response when calculation rules reject recalculation" do
      allow_any_instance_of(PayrollItem).to receive(:calculate!)
        .and_raise(ArgumentError, "Pre-2020 Form W-4 calculations are not supported")

      post "/api/v1/admin/pay_periods/#{pay_period.id}/payroll_items/#{payroll_item.id}/recalculate"

      expect(response).to have_http_status(:unprocessable_entity)
      expect(response.parsed_body.fetch("errors")).to include("Pre-2020 Form W-4 calculations are not supported")
    end
  end

  describe "DELETE /api/v1/admin/pay_periods/:pay_period_id/payroll_items/:id" do
    it "records the employee as excluded from the pay period" do
      expect {
        delete "/api/v1/admin/pay_periods/#{pay_period.id}/payroll_items/#{payroll_item.id}"
      }.to change(PayPeriodExcludedEmployee, :count).by(1)

      expect(response).to have_http_status(:no_content)
      exclusion = PayPeriodExcludedEmployee.last
      expect(exclusion.pay_period_id).to eq(pay_period.id)
      expect(exclusion.employee_id).to eq(employee.id)
      expect(exclusion.excluded_by_id).to eq(admin_user.id)
      expect(pay_period.payroll_items.where(employee_id: employee.id)).not_to exist
    end

    %w[aire tax].each do |evidence|
      it "returns actionable 422 and preserves #{evidence} evidence" do
        retained = if evidence == "tax"
          PayrollItemFicaBasisProof.create!(payroll_item: payroll_item, company: company, created_by: admin_user,
            review_reference: "Synthetic reviewed proof", plan_digest: "a" * 64, tax_year: pay_period.pay_date.year, evidence: { "reviewed" => true })
        else
          source = create(:time_tracking_source, company: company, source_type: "aire_services")
          import = create(:time_tracking_import, pay_period: pay_period, time_tracking_source: source)
          TimeTrackingEntryAllocation.create!(company: company, time_tracking_source: source,
            time_tracking_import: import, pay_period: pay_period, payroll_item: payroll_item, employee: employee,
            source_user_id: "91", source_time_entry_id: "41", line_key: "flight:41", source_kind: "current",
            original_work_date: pay_period.start_date, total_hours: 6, regular_hours: 5, overtime_hours: 1)
        end
        employee.update!(status: "inactive")
        message = "This paycheck has AIRE time allocated or tax evidence. Reactivate #{employee.full_name} or correct the source time first."
        expect(PayrollRunEligibility.new(pay_period).payload.sole[:resolution]).to eq(message)
        expect {
          delete "/api/v1/admin/pay_periods/#{pay_period.id}/payroll_items/#{payroll_item.id}"
        }.not_to change(PayPeriodExcludedEmployee, :count)
        expect(response).to have_http_status(:unprocessable_entity)
        expect(response.parsed_body["errors"]).to include(message)
        expect(payroll_item.reload).to be_persisted
        expect(retained.reload).to be_persisted
      end
    end

    # Loan schedule lines are frozen while a run is approved, so removal
    # invalidates the approval before it deletes the paycheck and its lines.
    it "invalidates an approval before removing a paycheck with loan schedule lines" do
      loan = scheduled_loan!(employee, actor: admin_user)
      line = schedule_line!(item: payroll_item, loan: loan, activation: schedule_activation!(company, admin_user))
      ensure_verified_test_tax_years(2024, 2026)
      pay_period.update!(status: "approved", approved_by_id: admin_user.id, approved_at: Time.current)

      delete "/api/v1/admin/pay_periods/#{pay_period.id}/payroll_items/#{payroll_item.id}"

      expect(response).to have_http_status(:no_content), response.body
      expect(pay_period.reload).to have_attributes(status: "draft", approved_at: nil)
      expect(PayrollItemLoanScheduleLine.where(id: line.id)).to be_empty
      expect(PayrollItem.where(id: payroll_item.id)).to be_empty
    end

    it "rolls back the exclusion if removing the payroll item fails" do
      allow_any_instance_of(PayrollItem).to receive(:destroy!)
        .and_raise(ActiveRecord::RecordNotDestroyed.new("Could not remove payroll item", payroll_item))

      expect {
        delete "/api/v1/admin/pay_periods/#{pay_period.id}/payroll_items/#{payroll_item.id}"
      }.not_to change(PayPeriodExcludedEmployee, :count)

      expect(response).to have_http_status(:unprocessable_entity)
      expect(pay_period.payroll_items.where(employee_id: employee.id)).to exist
    end

    # The approval is invalidated before the paycheck is removed, inside the
    # same transaction, so a failed removal leaves the run approved.
    it "keeps an approved run approved if removing the payroll item fails" do
      ensure_verified_test_tax_years(2024, 2026)
      approved_at = 1.hour.ago.change(usec: 0)
      pay_period.update!(status: "approved", approved_by_id: admin_user.id, approved_at: approved_at)
      allow_any_instance_of(PayrollItem).to receive(:destroy!)
        .and_raise(ActiveRecord::RecordNotDestroyed.new("Could not remove payroll item", payroll_item))

      expect {
        delete "/api/v1/admin/pay_periods/#{pay_period.id}/payroll_items/#{payroll_item.id}"
      }.not_to change(PayPeriodExcludedEmployee, :count)

      expect(response).to have_http_status(:unprocessable_entity)
      expect(pay_period.reload).to have_attributes(status: "approved", approved_at: approved_at,
        approved_by_id: admin_user.id, unapproved_at: nil)
      expect(pay_period.payroll_items.where(employee_id: employee.id)).to exist
    end
  end

  # The server's half of the Edit paycheck window's hours limit (PayrollHoursLimit).
  describe "hours no paycheck could hold" do
    let(:path) { "/api/v1/admin/pay_periods/#{pay_period.id}/payroll_items/#{payroll_item.id}" }

    it "refuses 9,080 typed hours and saves nothing" do
      payroll_item.update!(hours_worked: 80)
      patch path, params: { payroll_item: { hours_worked: 9080 } }, as: :json

      expect(response).to have_http_status(:unprocessable_entity)
      expect(response.parsed_body["errors"]).to eq([ "9,080 hours is too many for one paycheck. Check the regular, overtime and holiday hours." ])
      expect(payroll_item.reload.hours_worked).to eq(80)
    end

    it "adds up regular, overtime and holiday hours, and refuses PTO past a year" do
      patch path, params: { payroll_item: { hours_worked: 300, overtime_hours: 30, holiday_hours: 7 } }, as: :json
      expect(response.parsed_body["errors"]).to eq([ "337 hours is too many for one paycheck. Check the regular, overtime and holiday hours." ])

      patch path, params: { payroll_item: { pto_hours: 9080 } }, as: :json
      expect(response.parsed_body["errors"]).to eq([ "9,080 PTO hours is too many for one paycheck. Check the PTO hours." ])
    end

    it "refuses too many hours split across rate entries" do
      kitchen = create(:employee_wage_rate, employee: employee, label: "Kitchen", rate: 16.50)
      joint = create(:employee_wage_rate, employee: employee, label: "Joint", rate: 15.50)
      patch path, params: { payroll_item: { wage_rate_hours: [
        { employee_wage_rate_id: kitchen.id, label: kitchen.label, rate: kitchen.rate, regular_hours: 9000 },
        { employee_wage_rate_id: joint.id, label: joint.label, rate: joint.rate, regular_hours: 80 }
      ] } }, as: :json

      expect(response).to have_http_status(:unprocessable_entity)
      expect(response.parsed_body["errors"]).to eq([ "9,080 hours is too many for one paycheck. Check the regular, overtime and holiday hours." ])
      expect(payroll_item.reload.wage_rate_hours).to be_empty
    end

    it "refuses hours typed as text instead of paying them as a number" do
      kitchen = create(:employee_wage_rate, employee: employee, label: "Kitchen", rate: 16.50)
      payroll_item.update!(hours_worked: 80)
      patch path, params: { payroll_item: { wage_rate_hours: [
        { employee_wage_rate_id: kitchen.id, label: kitchen.label, rate: kitchen.rate, regular_hours: "400 hours" }
      ] } }, as: :json

      expect(response).to have_http_status(:unprocessable_entity)
      expect(response.parsed_body["errors"]).to eq([ "\u201C400 hours\u201D isn't a number of hours. Type only the number, like 40." ])
      expect(payroll_item.reload).to have_attributes(hours_worked: 80, wage_rate_hours: [])

      patch path, params: { payroll_item: { hours_worked: "forty" } }, as: :json
      expect(response.parsed_body["errors"]).to eq([ "\u201Cforty\u201D isn't a number of hours. Type only the number, like 40." ])
      expect(payroll_item.reload.hours_worked).to eq(80)
    end

    it "refuses text and impossible hours before asking which hours to use" do
      payroll_item.update_columns(hours_worked: 80, import_source: "mosa_revel")

      patch path, params: { payroll_item: { hours_worked: "forty" } }, as: :json
      expect(response).to have_http_status(:unprocessable_entity)
      expect(response.parsed_body["errors"]).to eq([ "\u201Cforty\u201D isn't a number of hours. Type only the number, like 40." ])

      patch path, params: { payroll_item: { hours_worked: 9080 } }, as: :json
      expect(response).to have_http_status(:unprocessable_entity)
      expect(response.parsed_body["errors"]).to eq([ "9,080 hours is too many for one paycheck. Check the regular, overtime and holiday hours." ])
      expect(payroll_item.reload).to have_attributes(hours_worked: 80, import_source: "mosa_revel")

      patch path, params: { payroll_item: { hours_worked: 81 } }, as: :json
      expect(response).to have_http_status(:conflict), response.body
      expect(response.parsed_body["code"]).to eq("hours_source_conflict")
    end

    it "checks the hours that will be saved after someone keeps the saved hours" do
      payroll_item.update_columns(hours_worked: 80, overtime_hours: 0, holiday_hours: 0, import_source: "mosa_revel")
      typed = { hours_worked: 0, holiday_hours: 300 }
      patch path, params: { payroll_item: typed }, as: :json
      expect(response).to have_http_status(:conflict), response.body
      token = response.parsed_body.dig("hours_source_conflict", "token")

      patch path, params: { payroll_item: typed, hours_source_choices: { employee.id.to_s => { choice: "keep", token: token } } }, as: :json
      expect(response).to have_http_status(:unprocessable_entity), response.body
      expect(response.parsed_body["errors"]).to eq([ "380 hours is too many for one paycheck. Check the regular, overtime and holiday hours." ])
      expect(payroll_item.reload).to have_attributes(hours_worked: 80, holiday_hours: 0)
    end

    it "refuses text on a correction paycheck too, and lets it take hours back" do
      original = create(:payroll_item, employee: employee, company: company, pay_period: create(:pay_period, :committed, company: company,
        start_date: Date.new(2023, 12, 18), end_date: Date.new(2023, 12, 31), pay_date: Date.new(2024, 1, 5)))
      payroll_item.update_columns(correction_for_payroll_item_id: original.id, hours_worked: 0)

      patch path, params: { payroll_item: { hours_worked: "8 hours" } }, as: :json
      expect(response).to have_http_status(:unprocessable_entity)
      expect(response.parsed_body["errors"]).to eq([ "\u201C8 hours\u201D isn't a number of hours. Type only the number, like 40." ])
      expect(payroll_item.reload.hours_worked).to eq(0)

      patch path, params: { payroll_item: { hours_worked: -8 } }, as: :json
      expect(response.body).not_to include("isn't a number of hours")
      expect(response.body).not_to include("below zero")
    end

    it "grows the limit with the days in the period" do
      pay_period.update_columns(start_date: Date.new(2024, 1, 1), end_date: Date.new(2024, 1, 31), pay_date: Date.new(2024, 2, 5))
      patch path, params: { payroll_item: { hours_worked: 744 } }, as: :json
      expect(response.parsed_body).to include("code" => "high_hours_confirmation_required")
      confirmation = response.parsed_body.dig("high_hours_question", "hours")
      patch path, params: { payroll_item: { hours_worked: 744 }, high_hours_confirmations: { employee.id.to_s => confirmation } }, as: :json
      expect(response).to have_http_status(:ok), response.body

      patch path, params: { payroll_item: { hours_worked: 745 } }, as: :json
      expect(response.parsed_body["errors"]).to eq([ "745 hours is too many for one paycheck. Check the regular, overtime and holiday hours." ])
    end

    it "never refuses hours the paycheck already has, so its other amounts can still change" do
      payroll_item.update_columns(hours_worked: 500)
      patch path, params: { payroll_item: { hours_worked: 500, bonus: 25 } }, as: :json
      expect(response).to have_http_status(:ok), response.body
      patch path, params: { payroll_item: { hours_worked: 400 } }, as: :json
      expect(response).to have_http_status(:ok), response.body
    end

    it "skips correction entries" do
      original = create(:payroll_item, employee: employee, company: company, pay_period: create(:pay_period, :committed, company: company,
        start_date: Date.new(2023, 12, 18), end_date: Date.new(2023, 12, 31), pay_date: Date.new(2024, 1, 5)))
      payroll_item.update_columns(correction_for_payroll_item_id: original.id, hours_worked: 80)
      patch path, params: { payroll_item: { hours_worked: 9080 } }, as: :json
      expect(response.body).not_to include("too many for one paycheck")
    end

    it "refuses text hours when a person is added to the payroll, which the calculator would have paid as 9,080" do
      payroll_item.destroy!
      expect do
        post "/api/v1/admin/pay_periods/#{pay_period.id}/payroll_items",
          params: { employee_id: employee.id, payroll_item: { employment_type: employee.employment_type, hours_worked: "9080 hours" } }, as: :json
      end.not_to change(PayrollItem, :count)
      expect(response).to have_http_status(:unprocessable_entity)
      expect(response.parsed_body["errors"]).to eq([ "\u201C9080 hours\u201D isn't a number of hours. Type only the number, like 40." ])
    end

    it "refuses 9,080 hours when a person is added to the payroll" do
      payroll_item.destroy!
      expect do
        post "/api/v1/admin/pay_periods/#{pay_period.id}/payroll_items",
          params: { employee_id: employee.id, payroll_item: { employment_type: employee.employment_type, hours_worked: 9080 } }, as: :json
      end.not_to change(PayrollItem, :count)
      expect(response).to have_http_status(:unprocessable_entity)
      expect(response.parsed_body["errors"]).to eq([ "9,080 hours is too many for one paycheck. Check the regular, overtime and holiday hours." ])
    end
  end
end
