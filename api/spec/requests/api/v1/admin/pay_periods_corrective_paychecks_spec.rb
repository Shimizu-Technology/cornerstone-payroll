# frozen_string_literal: true

require "rails_helper"

RSpec.describe "Api::V1::Admin::PayPeriods corrective paychecks", type: :request do
  let!(:tax_table) { create(:tax_table) }
  let!(:organization) { create(:organization, name: "Correction Firm") }
  let!(:company) { Company.create!(name: "CorrCo", organization: organization, auto_create_fit_check: false) }
  let!(:department) { Department.create!(name: "Eng", company: company) }
  let!(:admin_user) do
    User.create!(company: company, email: "admin-corr@example.com",
                 name: "Admin", role: "admin", active: true)
  end
  let!(:employee) do
    Employee.create!(
      company: company, department: department,
      first_name: "Jane", last_name: "Doe", email: "jane@example.com",
      employment_type: "hourly", pay_rate: 15.00, pay_frequency: "biweekly",
      ssn_encrypted: "900-70-0001",
      filing_status: "single", allowances: 0, status: "active",
      address_line1: "123 Correction Way", city: "Hagatna", state: "GU", zip: "96910",
      hire_date: Date.new(2024, 1, 1)
    )
  end
  let!(:original_period) do
    PayPeriod.create!(
      company: company,
      start_date: Date.new(2024, 1, 1),
      end_date:   Date.new(2024, 1, 14),
      pay_date:   Date.new(2024, 1, 19),
      status:     "committed",
      committed_at: Time.current
    )
  end
  let!(:original_item) do
    item = original_period.payroll_items.build(
      employee: employee, company_id: company.id,
      employment_type: "hourly", pay_rate: 15.00, hours_worked: 60
    )
    PayrollCalculator.for(employee, item).calculate
    item.save!
    EmployeeYtdTotal.find_or_create_by!(employee_id: employee.id, year: 2024).add_payroll_item!(item)
    CompanyYtdTotal.find_or_create_by!(company_id: company.id, year: 2024).add_payroll_item!(item)
    company.assign_check_numbers!([ item ])
    item.reload
  end

  before do
    allow_any_instance_of(Api::V1::Admin::PayPeriodsController).to receive(:current_company_id).and_return(company.id)
    allow_any_instance_of(Api::V1::Admin::PayPeriodsController).to receive(:current_user).and_return(admin_user)
    allow_any_instance_of(Api::V1::Admin::PayPeriodsController).to receive(:current_user_id).and_return(admin_user.id)
  end

  # The review covers the pay date, so it is the one the issue requests use.
  def review_digest(inputs = {}, pay_date: Date.new(2024, 1, 26), **fields)
    IssueCorrectivePaycheckService.preview(original_pay_period: original_period, employee: employee, corrected_inputs: inputs.merge(fields),
      pay_date: pay_date)
      .fetch(:meta).fetch(:review_digest)
  end

  describe "POST /api/v1/admin/pay_periods/:id/corrective_paycheck_preview" do
    it "returns deltas without persisting" do
      expect {
        post "/api/v1/admin/pay_periods/#{original_period.id}/corrective_paycheck_preview",
             params: { employee_id: employee.id, corrected_inputs: { hours_worked: 80 } },
             as: :json
      }.not_to change(PayPeriod, :count)

      expect(response).to have_http_status(:ok)
      json = JSON.parse(response.body)
      expect(json["original"]["gross_pay"]).to be_within(0.01).of(900.00)
      expect(json["corrected"]["gross_pay"]).to be_within(0.01).of(1200.00)
      expect(json["deltas"]["gross_pay"]).to be_within(0.01).of(300.00)
      expect(json["meta"]["will_generate_check"]).to eq(true)
    end

    it "404s when employee is not in this company" do
      other_company = Company.create!(name: "Other", organization: create(:organization, name: "Other Correction Firm"))
      other_dept = Department.create!(name: "X", company: other_company)
      other_emp = Employee.create!(
        company: other_company, department: other_dept,
        first_name: "X", last_name: "Y", email: "x@y.com",
        employment_type: "hourly", pay_rate: 10, pay_frequency: "biweekly",
        ssn_encrypted: "900-70-0002",
        filing_status: "single", allowances: 0, status: "active",
        address_line1: "456 Other Way", city: "Hagatna", state: "GU", zip: "96910",
        hire_date: Date.today
      )
      post "/api/v1/admin/pay_periods/#{original_period.id}/corrective_paycheck_preview",
           params: { employee_id: other_emp.id, corrected_inputs: { hours_worked: 80 } },
           as: :json

      expect(response).to have_http_status(:not_found)
    end

    it "422s when service raises (e.g. employee not in original period)" do
      lone_emp = Employee.create!(
        company: company, department: department,
        first_name: "L", last_name: "Z", email: "l@z.com",
        employment_type: "hourly", pay_rate: 10, pay_frequency: "biweekly",
        ssn_encrypted: "900-70-0003",
        filing_status: "single", allowances: 0, status: "active",
        address_line1: "789 Lone Way", city: "Hagatna", state: "GU", zip: "96910",
        hire_date: Date.today
      )
      post "/api/v1/admin/pay_periods/#{original_period.id}/corrective_paycheck_preview",
           params: { employee_id: lone_emp.id, corrected_inputs: { hours_worked: 80 } },
           as: :json

      expect(response).to have_http_status(:unprocessable_entity)
    end
  end

  describe "saved pay lines" do
    let!(:sam) do
      Employee.create!(company: company, department: department, first_name: "Sam", last_name: "Sample", email: "sam@example.com",
        employment_type: "hourly", pay_rate: 15.00, pay_frequency: "biweekly", ssn_encrypted: "900-70-0009",
        filing_status: "single", allowances: 0, status: "active", address_line1: "1 Sample Way", city: "Hagatna",
        state: "GU", zip: "96910", hire_date: Date.new(2024, 1, 1))
    end
    let!(:sam_item) do
      item = original_period.payroll_items.build(employee: sam, company_id: company.id, employment_type: "hourly", pay_rate: 15.00, hours_worked: 60,
        payroll_adjustments: [ { "label" => "Bonus", "amount" => 80, "treatment" => "taxable_addition" } ])
      item.mark_payroll_adjustments_overridden!
      PayrollCalculator.for(sam, item).calculate
      item.save!
      EmployeeYtdTotal.find_or_create_by!(employee_id: sam.id, year: 2024).add_payroll_item!(item)
      CompanyYtdTotal.find_or_create_by!(company_id: company.id, year: 2024).add_payroll_item!(item)
      item.reload
    end

    def preview_lines(lines, employee_id: sam.id)
      post "/api/v1/admin/pay_periods/#{original_period.id}/corrective_paycheck_preview",
        params: { employee_id: employee_id, corrected_inputs: { pay_lines: lines } }, as: :json
    end

    it "lists the saved lines with their recorded amounts and previews a new amount" do
      preview_lines([ { key: "adjustment:0", amount: "30" } ])
      expect(response).to have_http_status(:ok), response.body
      json = response.parsed_body
      expect(json.dig("meta", "pay_lines")).to eq([ { "key" => "adjustment:0", "label" => "Bonus", "kind" => "taxable_addition",
        "source" => "payroll_adjustment", "recorded" => 80.0, "corrected" => 30.0, "origin" => "pay-period adjustment" } ])
      expect(json.dig("deltas", "gross_pay")).to eq(-50.0)
    end

    it "issues the new amount and refuses a renamed line out loud" do
      digest = IssueCorrectivePaycheckService.preview(original_pay_period: original_period, employee: sam,
        corrected_inputs: { pay_lines: [ { key: "adjustment:0", amount: "30" } ] }, pay_date: "2024-01-26").dig(:meta, :review_digest)
      post "/api/v1/admin/pay_periods/#{original_period.id}/corrective_paychecks",
        params: { employee_id: sam.id, corrected_inputs: { pay_lines: [ { key: "adjustment:0", amount: "30", label: "Gift" } ] },
          pay_date: "2024-01-26", expected_review_digest: digest, reason: "Bonus was too high" }, as: :json
      expect(response).to have_http_status(:unprocessable_entity)
      expect(response.parsed_body["error"]).to match(/Only the amount of Bonus can change/)
      expect(original_period.supplemental_pay_periods).to be_empty

      post "/api/v1/admin/pay_periods/#{original_period.id}/corrective_paychecks",
        params: { employee_id: sam.id, corrected_inputs: { pay_lines: [ { key: "adjustment:0", amount: "30" } ] },
          pay_date: "2024-01-26", expected_review_digest: digest, reason: "Bonus was too high" }, as: :json
      expect(response).to have_http_status(:created), response.body
      expect(response.parsed_body.dig("corrective_payroll_item", "gross_pay").to_d).to eq(-50)
      # The payroll's tax as it stands once this correction is in; this
      # payroll has no tax check on record, so no figures.
      expect(response.parsed_body["income_tax"]).to include("auto_income_tax_deposits" => false, "income_tax_checks_on_record" => nil)
    end

    it "returns the payroll's Guam income tax figures counted after issuing" do
      company.update!(auto_create_fit_check: true)
      expect(sam_item.withholding_tax).to be_positive
      create(:non_employee_check, company: company, pay_period: original_period, payable_to: "Treasurer of Guam",
        amount: original_period.payroll_items.sum(:withholding_tax), check_type: "tax_deposit", tax_year: 2024, tax_month: nil,
        auto_generated_type: NonEmployeeCheck::AUTO_GENERATED_TYPES[:fit_deposit], payment_period_type: "pay_period", payment_date: original_period.pay_date)
      digest = IssueCorrectivePaycheckService.preview(original_pay_period: original_period, employee: sam,
        corrected_inputs: { pay_lines: [ { key: "adjustment:0", amount: "0" } ] }, pay_date: "2024-01-26").dig(:meta, :review_digest)
      post "/api/v1/admin/pay_periods/#{original_period.id}/corrective_paychecks",
        params: { employee_id: sam.id, corrected_inputs: { pay_lines: [ { key: "adjustment:0", amount: "0" } ] },
          pay_date: "2024-01-26", expected_review_digest: digest, reason: "Bonus was not owed" }, as: :json
      expect(response).to have_http_status(:created), response.body
      taxes = response.parsed_body["income_tax"]
      withheld = PayrollItem.where(pay_period_id: [ original_period.id, *original_period.supplemental_pay_periods.ids ]).sum(:withholding_tax)
      expect(taxes).to include("income_tax_after_correction" => withheld.to_f)
      expect(taxes.keys).not_to include("income_tax_deposit_state", "income_tax_check_count")
      expect(taxes["income_tax_deposit_difference"]).to eq((taxes["income_tax_checks_on_record"].to_d - withheld).round(2).to_f)
    end

    it "refuses a pay cut dated in a later quarter with the date that works" do
      post "/api/v1/admin/pay_periods/#{original_period.id}/corrective_paycheck_preview",
        params: { employee_id: sam.id, corrected_inputs: { pay_lines: [ { key: "adjustment:0", amount: "30" } ] }, pay_date: "2024-04-05" }, as: :json
      expect(response).to have_http_status(:unprocessable_entity)
      expect(response.parsed_body).to include("code" => "pay_date_outside_quarter", "suggested_pay_date" => "2024-03-31", "form_941_amendment" => nil)
      expect(response.parsed_body["error"]).to start_with("This correction lowers taxable wages")

      post "/api/v1/admin/pay_periods/#{original_period.id}/corrective_paychecks",
        params: { employee_id: sam.id, corrected_inputs: { pay_lines: [ { key: "adjustment:0", amount: "30" } ] },
          pay_date: "2024-04-05", expected_review_digest: "0" * 64, reason: "Bonus was too high" }, as: :json
      expect(response).to have_http_status(:unprocessable_entity)
      expect(response.parsed_body).to include("code" => "pay_date_outside_quarter", "suggested_pay_date" => "2024-03-31")
      expect(original_period.supplemental_pay_periods).to be_empty
    end

    it "refuses a new adjustment list instead of dropping it" do
      post "/api/v1/admin/pay_periods/#{original_period.id}/corrective_paycheck_preview",
        params: { employee_id: sam.id, corrected_inputs: { payroll_adjustments: [ { label: "Bonus", amount: 30, treatment: "taxable_addition" } ] } }, as: :json
      expect(response).to have_http_status(:unprocessable_entity)
      expect(response.parsed_body["error"]).to match(/Change the amount on the saved line/)
    end

    it "does not show another company's person" do
      other = Company.create!(name: "Other Lines", organization: create(:organization, name: "Other Lines Firm"))
      other_employee = create(:employee, company: other, department: Department.create!(name: "Y", company: other))
      preview_lines([ { key: "adjustment:0", amount: "30" } ], employee_id: other_employee.id)
      expect(response).to have_http_status(:not_found)
      expect(response.body).not_to include("Bonus")
    end

    { "view-only client" => { role: "client", client_access_level: "viewer" }, "client manager" => { role: "client", client_access_level: "manager" },
      "employee app" => { role: "portal_employee" }, "employee" => { role: "employee" } }.each do |name, attributes|
      it "refuses a #{name} login" do
        user = create(:user, company: company, **attributes)
        allow_any_instance_of(Api::V1::Admin::PayPeriodsController).to receive(:current_user).and_return(user)
        allow_any_instance_of(Api::V1::Admin::PayPeriodsController).to receive(:current_user_id).and_return(user.id)
        preview_lines([ { key: "adjustment:0", amount: "30" } ])
        expect(response).to have_http_status(:forbidden)
        expect(response.body).not_to include("Bonus")
      end
    end
  end

  describe "POST /api/v1/admin/pay_periods/:id/corrective_paychecks" do
    it "creates and commits the supplemental period and returns the corrective item" do
      expect {
        post "/api/v1/admin/pay_periods/#{original_period.id}/corrective_paychecks",
             params: {
               employee_id:      employee.id,
               corrected_inputs: { hours_worked: 80 },
               expected_review_digest: review_digest(hours_worked: 80),
               pay_date:         "2024-01-26",
               reason:           "Wrong hours reported"
             },
             as: :json
      }.to change(PayPeriod, :count).by(1)
        .and change(PayrollItem, :count).by(1)

      expect(response).to have_http_status(:created)
      json = JSON.parse(response.body)
      expect(json["original_pay_period_id"]).to eq(original_period.id)
      expect(json["supplemental_pay_period"]["cycle"]).to eq("supplemental")
      expect(json["supplemental_pay_period"]["corrects_pay_period_id"]).to eq(original_period.id)
      expect(json["supplemental_pay_period"]["status"]).to eq("committed")
      supplemental = PayPeriod.find(json["supplemental_pay_period"]["id"])
      expect(supplemental.payroll_liability_postings.find_by(posting_type: "commit")).to be_present
      expect(json["corrective_payroll_item"]["correction_reason"]).to eq("Wrong hours reported")
      expect(json["corrective_payroll_item"]["check_number"]).to be_present
    end

    it "422s on bad params" do
      post "/api/v1/admin/pay_periods/#{original_period.id}/corrective_paychecks",
           params: {
             employee_id:      employee.id,
             corrected_inputs: { hours_worked: 60 }, # no change
             expected_review_digest: review_digest(hours_worked: 60),
             pay_date:         "2024-01-26",
             reason:           "no-op"
           },
           as: :json

      expect(response).to have_http_status(:unprocessable_entity)
    end

    it "422s when reason is missing" do
      post "/api/v1/admin/pay_periods/#{original_period.id}/corrective_paychecks",
           params: {
             employee_id:      employee.id,
             corrected_inputs: { hours_worked: 80 },
             expected_review_digest: review_digest(hours_worked: 80),
             pay_date:         "2024-01-26"
           },
           as: :json

      expect(response).to have_http_status(:unprocessable_entity)
    end

    # Regression for the strong-params controller-layer fix (Greptile P2).
    # Until this commit the controller called `params[:corrected_inputs].to_unsafe_h`,
    # which forwarded *every* key the client sent into the service. The
    # service's own `.slice(*CORRECTABLE_INPUT_FIELDS)` still dropped
    # unknown keys before they reached AR — so this was safe in practice
    # — but the controller layer was no longer expressing the
    # permitted shape. Now we permit explicitly: arbitrary extra keys
    # (`voided`, `id`, `gross_pay`, `withholding_tax`, etc.) must be
    # dropped before the service ever sees them.
    it "drops keys outside CORRECTABLE_INPUT_FIELDS at the controller layer" do
      expect(IssueCorrectivePaycheckService).to receive(:issue!) do |**kwargs|
        # The controller helper is the layer being tested — assert that
        # it only forwards keys we explicitly permit, no matter what
        # the client sends.
        forwarded = kwargs[:corrected_inputs]
        expect(forwarded.keys.map(&:to_s)).to contain_exactly("hours_worked", "bonus")
        expect(forwarded).not_to have_key("voided")
        expect(forwarded).not_to have_key("id")
        expect(forwarded).not_to have_key("gross_pay")
        expect(forwarded).not_to have_key("withholding_tax")
        # Stub a successful return so the controller can render a 201.
        # The shape only needs to satisfy `pay_period_json` /
        # `payroll_item_summary_json` enough to render — easiest is to
        # reuse real records from the let! blocks.
        [ original_period, original_period.payroll_items.first ]
      end

      post "/api/v1/admin/pay_periods/#{original_period.id}/corrective_paychecks",
           params: {
             employee_id: employee.id,
             corrected_inputs: {
               hours_worked:    80,
               bonus:           50,
               voided:          true,        # not in allow-list — must be dropped
               id:              999_999,     # not in allow-list — must be dropped
               gross_pay:       9_999.99,    # service-computed — must be dropped
               withholding_tax: 1_234.56     # service-computed — must be dropped
             },
             pay_date: "2024-01-26",
             expected_review_digest: review_digest(hours_worked: 80, bonus: 50),
             reason:   "Strong-params drop check"
           },
           as: :json
    end

    # Regression for the `audit_actions` registration (Greptile P2).
    # `:corrective_paychecks` was missing from the allow-list, so
    # admin actions on this endpoint were being made invisible to the
    # generic AuditLog stream that powers the compliance/admin
    # activity views. The new endpoint mutates payroll state (creates
    # a supplemental period + corrective item, mutates YTD), so it
    # belongs in the same stream as commit/void/run_payroll.
    it "writes a generic AuditLog row when issuing a corrective paycheck" do
      expect {
        post "/api/v1/admin/pay_periods/#{original_period.id}/corrective_paychecks",
             params: {
               employee_id:      employee.id,
               corrected_inputs: { hours_worked: 80 },
               pay_date:         "2024-01-26",
               reason:           "Audit-log regression",
               expected_review_digest: review_digest(hours_worked: 80)
             },
             as: :json
      }.to change { AuditLog.where(action: "pay_periods#corrective_paychecks").count }.by(1)

      expect(response).to have_http_status(:created)
      log = AuditLog.where(action: "pay_periods#corrective_paychecks").last
      expect(log.user_id).to eq(admin_user.id)
      expect(log.record_type).to eq("pay_periods")
      expect(log.record_id.to_s).to eq(original_period.id.to_s)
    end
  end

  describe "review proof at issue" do
    def issue_reviewed(inputs, digest:)
      post "/api/v1/admin/pay_periods/#{original_period.id}/corrective_paychecks",
        params: { employee_id: employee.id, corrected_inputs: inputs, expected_review_digest: digest,
          pay_date: "2024-01-26", reason: "Verified target" }, as: :json
    end

    it "asks about the exact high corrected total before creating a supplemental" do
      inputs = { hours_worked: 80, overtime_hours: 6, holiday_hours: 84 }
      path = "/api/v1/admin/pay_periods/#{original_period.id}/corrective_paychecks"
      payload = { employee_id: employee.id, corrected_inputs: inputs, expected_review_digest: review_digest(inputs),
                  pay_date: "2024-01-26", reason: "Verified target" }
      expect { post path, params: payload, as: :json }.not_to change(PayPeriod, :count)
      expect(response).to have_http_status(:unprocessable_entity)
      expect(response.parsed_body).to include("code" => "high_hours_confirmation_required",
        "error" => include(employee.full_name, "170 hours"))

      confirmation = response.parsed_body.dig("high_hours_question", "hours")
      expect {
        post path, params: payload.merge(high_hours_confirmations: { employee.id.to_s => confirmation }), as: :json
      }.to change(PayPeriod, :count).by(1)
      expect(response).to have_http_status(:created), response.body
    end

    it "refuses a submitted rate bucket beside impossible scalar hours without issuing a correction" do
      inputs = { hours_worked: 400, custom_columns_data: {
        wage_rate_hours: [ { label: " ", rate: 15, regular_hours: 10 } ]
      } }
      digest = review_digest(hours_worked: 80)
      state = lambda do
        [ PayPeriod.count, PayrollItem.count, original_item.reload.attributes,
          employee.ytd_totals_for(2024).reload.attributes, company.reload.next_check_number ]
      end

      expect { issue_reviewed(inputs, digest: digest) }.not_to change(&state)
      expect(response).to have_http_status(:unprocessable_entity)
      expect(response.parsed_body.fetch("error")).to include("category-level review")
    end

    it "requires proof without changing payroll, checks or YTD" do
      baseline = employee.ytd_totals_for(2024).reload.attributes
      expect { issue_reviewed({ hours_worked: 80 }, digest: nil) }.not_to change(PayPeriod, :count)
      expect(response).to have_http_status(:unprocessable_entity)
      expect(JSON.parse(response.body)["error"]).to match(/Refresh.*preview/i)
      expect(employee.ytd_totals_for(2024).reload.attributes).to eq(baseline)
    end

    it "rejects tampered proof and a target different from the reviewed inputs" do
      proof = review_digest(hours_worked: 80)
      [ "0" * 64, proof ].each do |digest|
        expect { issue_reviewed({ hours_worked: 65 }, digest: digest) }.not_to change(PayPeriod, :count)
        expect(response).to have_http_status(:unprocessable_entity)
        expect(JSON.parse(response.body)["error"]).to match(/preview changed/i)
      end
    end

    it "refuses to issue on a pay date other than the one reviewed, with the usual review-again answer" do
      proof = review_digest({ hours_worked: 80 }, pay_date: Date.new(2024, 1, 26))
      expect {
        post "/api/v1/admin/pay_periods/#{original_period.id}/corrective_paychecks",
          params: { employee_id: employee.id, corrected_inputs: { hours_worked: 80 }, pay_date: "2024-01-29",
            expected_review_digest: proof, reason: "Hours were short" }, as: :json
      }.not_to change(PayPeriod, :count)
      expect(response).to have_http_status(:unprocessable_entity)
      expect(JSON.parse(response.body)["error"]).to match(/preview changed/i)
    end

    it "rejects a stale positive preview after another target was committed and accepts only a refreshed review" do
      proof = review_digest(hours_worked: 65)
      IssueCorrectivePaycheckService.issue!(original_pay_period: original_period, employee: employee,
        corrected_inputs: { hours_worked: 80 }, pay_date: Date.new(2024, 1, 26), reason: "Other operator", actor: admin_user)
      baseline = employee.ytd_totals_for(2024).reload.attributes
      expect { issue_reviewed({ hours_worked: 65 }, digest: proof) }.not_to change(PayPeriod, :count)
      expect(response).to have_http_status(:unprocessable_entity)
      expect(employee.ytd_totals_for(2024).reload.attributes).to eq(baseline)
      issue_reviewed({ hours_worked: 65 }, digest: review_digest(hours_worked: 65))
      expect(response).to have_http_status(:created)
      expect(PayrollItem.find(JSON.parse(response.body).dig("corrective_payroll_item", "id")).gross_pay).to eq(-225)
    end
  end

  describe "GET /api/v1/admin/pay_periods/:id/supplemental_pay_periods" do
    it "lists supplementals linked to the original period" do
      IssueCorrectivePaycheckService.issue!(
        original_pay_period: original_period,
        employee: employee,
        corrected_inputs: { hours_worked: 80 },
        pay_date: Date.new(2024, 1, 26),
        reason: "first",
        actor: admin_user
      )

      get "/api/v1/admin/pay_periods/#{original_period.id}/supplemental_pay_periods"

      expect(response).to have_http_status(:ok)
      json = JSON.parse(response.body)
      expect(json["supplemental_pay_periods"].length).to eq(1)
      sp = json["supplemental_pay_periods"].first
      expect(sp["cycle"]).to eq("supplemental")
      expect(sp["payroll_items"].length).to eq(1)
      expect(sp["payroll_items"].first["correction_reason"]).to eq("first")
      expect(sp["totals"]["gross_delta"]).to be_within(0.01).of(300.00)
    end

    it "422s when called on a supplemental itself" do
      _, _ = IssueCorrectivePaycheckService.issue!(
        original_pay_period: original_period,
        employee: employee,
        corrected_inputs: { hours_worked: 80 },
        pay_date: Date.new(2024, 1, 26),
        reason: "first",
        actor: admin_user
      )
      supplemental = PayPeriod.supplemental_cycle.first

      get "/api/v1/admin/pay_periods/#{supplemental.id}/supplemental_pay_periods"
      expect(response).to have_http_status(:unprocessable_entity)
    end
  end

  describe "GET /api/v1/admin/pay_periods/:id (show) on a regular period" do
    it "exposes the new correction-related fields in pay_period_json" do
      get "/api/v1/admin/pay_periods/#{original_period.id}"

      expect(response).to have_http_status(:ok)
      json = JSON.parse(response.body)
      pp = json["pay_period"]
      expect(pp["cycle"]).to eq("regular")
      expect(pp).to have_key("can_issue_corrective_paycheck")
      expect(pp["can_issue_corrective_paycheck"]).to eq(true)
      expect(pp["supplemental_pay_periods_count"]).to eq(0)
    end
  end
end
