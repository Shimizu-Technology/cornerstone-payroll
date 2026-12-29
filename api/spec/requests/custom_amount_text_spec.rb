# frozen_string_literal: true

require "rails_helper"

# Issue #1407: a custom earning typed as "500abc" paid 500.00, "1,000" paid
# 1.00, and the same text in a deduction or add or subtract line was dropped
# without a word. Every place an amount is typed refuses text that isn't a
# plain number, naming the person and the text (PayrollAmountText).
RSpec.describe "Custom amounts typed as text", type: :request do
  let(:company) { create(:company) }
  let(:department) { create(:department, company: company) }
  let(:actor) { create(:user, role: "org_admin", company: company, organization: company.organization) }
  let(:period) { create(:pay_period, company: company, start_date: Date.new(2026, 12, 14), end_date: Date.new(2026, 12, 27), pay_date: Date.new(2026, 12, 31)) }
  let(:employee) { create(:employee, company: company, department: department, first_name: "Theo", last_name: "Sample", pay_rate: 15) }

  def words(text, whose)
    "#{whose}: \u201C#{text}\u201D isn't an amount of money. Type only the number, like 1000.00."
  end

  before do
    ensure_verified_test_tax_years(2026)
    allow_any_instance_of(ApplicationController).to receive(:auth_disabled?).and_return(true)
    allow_any_instance_of(ApplicationController).to receive(:current_user).and_return(actor)
    allow_any_instance_of(ApplicationController).to receive(:current_user_id).and_return(actor.id)
  end

  describe "the worksheet's Calculate" do
    let(:path) { "/api/v1/admin/pay_periods/#{period.id}/run_payroll" }

    def calculate(**lines)
      post path, params: { employee_ids: [ employee.id ], hours: { employee.id.to_s => { regular: 40 } },
                           **lines.transform_values { |list| { employee.id.to_s => list } } }, as: :json
    end

    def refusal
      expect(response).to have_http_status(:ok), response.body
      response.parsed_body.dig("results", "errors").sole
    end

    it "refuses a custom earning of 500abc, which paid nothing here and 500.00 on Edit paycheck" do
      calculate(custom_earnings: [ { label: "Bonus", amount: "500abc" } ])

      expect(refusal).to include("employee_id" => employee.id, "name" => "Theo Sample",
        "error" => words("500abc", "Theo Sample's Bonus"))
      expect(period.payroll_items.where(employee: employee)).to be_empty
    end

    it "refuses 1,000 in a custom deduction and in an add or subtract line" do
      calculate(custom_deductions: [ { label: "Uniform", amount: "1,000" } ])
      expect(refusal).to include("error" => words("1,000", "Theo Sample's Uniform"))

      calculate(payroll_adjustments: [ { label: "Phone", amount: "$25", treatment: "post_tax_deduction" } ])
      expect(refusal).to include("error" => words("$25", "Theo Sample's Phone"))
    end

    it "pays plain amounts exactly as typed: 40 hours at 15.00 and a 500.00 earning" do
      calculate(custom_earnings: [ { label: "Bonus", amount: "500.00" } ])

      expect(response.parsed_body.dig("results", "errors")).to be_empty
      expect(period.payroll_items.find_by!(employee: employee).gross_pay.to_d).to eq(BigDecimal("1100.00"))
    end
  end

  describe "Edit paycheck" do
    let!(:item) do
      create(:payroll_item, pay_period: period, company: company, employee: employee, hours_worked: 40, pay_rate: 15,
        custom_earnings: [ { "label" => "Bonus", "amount" => 50.0 } ])
    end
    let(:path) { "/api/v1/admin/pay_periods/#{period.id}/payroll_items/#{item.id}" }

    it "refuses text in a company payroll field, which was dropped without a word" do
      field = PayrollFieldDefinition.create!(company: company, name: "Phone Allowance", kind: "addition",
        category: "other", tax_treatment: "taxable_addition", amount_type: "fixed")
      patch path, params: { payroll_item: { payroll_field_entries: [
        { payroll_field_definition_id: field.id, label: "Phone Allowance", amount: "1,000", source: "manual" }
      ] } }, as: :json

      expect(response).to have_http_status(:unprocessable_content), response.body
      expect(response.parsed_body["errors"]).to eq([ words("1,000", "Theo Sample's Phone Allowance") ])
      expect(item.reload.payroll_item_field_entries).to be_empty
    end

    it "refuses a custom earning of 500abc and keeps the saved one" do
      patch path, params: { payroll_item: { custom_earnings: [ { label: "Bonus", amount: "500abc" } ] } }, as: :json

      expect(response).to have_http_status(:unprocessable_content), response.body
      expect(response.parsed_body["errors"]).to eq([ words("500abc", "Theo Sample's Bonus") ])
      expect(item.reload.custom_earnings).to eq([ { "label" => "Bonus", "amount" => 50.0 } ])
    end

    it "refuses 1,000 in a custom deduction, which was dropped without a word" do
      patch path, params: { payroll_item: { custom_deductions: [ { label: "Uniform", amount: "1,000" } ] } }, as: :json

      expect(response).to have_http_status(:unprocessable_content), response.body
      expect(response.parsed_body["errors"]).to eq([ words("1,000", "Theo Sample's Uniform") ])
    end

    it "refuses text on a new paycheck too" do
      other = create(:employee, company: company, department: department, first_name: "Ana", last_name: "Example", pay_rate: 12)
      post "/api/v1/admin/pay_periods/#{period.id}/payroll_items", params: { employee_id: other.id,
        payroll_item: { hours_worked: 10, custom_earnings: [ { label: "Tips", amount: "12.5.0" } ] } }, as: :json

      expect(response).to have_http_status(:unprocessable_content), response.body
      expect(response.parsed_body["errors"]).to eq([ words("12.5.0", "Ana Example's Tips") ])
      expect(period.payroll_items.where(employee: other)).to be_empty
    end

    it "still saves plain amounts" do
      patch path, params: { payroll_item: { custom_deductions: [ { label: "Uniform", amount: "25.00" } ] } }, as: :json

      expect(response).to have_http_status(:ok), response.body
      expect(item.reload.custom_deductions).to eq([ { "label" => "Uniform", "amount" => 25.0 } ])
    end
  end

  describe "an employee's usual pay" do
    it "is refused for staff, naming the person" do
      employee.update_columns(default_payroll_adjustments: [ { "label" => "Phone", "amount" => 25.0, "treatment" => "post_tax_deduction", "active" => true } ])
      patch "/api/v1/admin/employees/#{employee.id}", params: { employee: {
        default_payroll_adjustments: [ { label: "Phone", amount: "25 dollars", treatment: "post_tax_deduction", active: true } ]
      } }, as: :json

      expect(response).to have_http_status(:unprocessable_content), response.body
      expect(response.parsed_body["error"]).to eq(words("25 dollars", "Theo Sample's Phone"))
      expect(employee.reload.default_payroll_adjustments.sole["amount"]).to eq(25.0)
    end

    it "is refused when staff add a new person" do
      post "/api/v1/admin/employees", params: { employee: { first_name: "Ana", last_name: "Example",
        default_custom_earnings: [ { label: "Stipend", amount: "1,000" } ] } }, as: :json

      expect(response).to have_http_status(:unprocessable_content), response.body
      expect(response.parsed_body["error"]).to eq(words("1,000", "Ana Example's Stipend"))
    end

    context "from the client portal" do
      let(:client_user) { create(:user, company: company, role: "client") }

      before do
        CompanyAssignment.create!(user: client_user, company: company)
        allow_any_instance_of(ApplicationController).to receive(:current_user).and_return(client_user)
        allow_any_instance_of(ApplicationController).to receive(:current_user_id).and_return(client_user.id)
        allow_any_instance_of(Api::V1::Client::EmployeesController).to receive(:current_company_id).and_return(company.id)
        allow_any_instance_of(Api::V1::Client::EmployeesController).to receive(:current_company).and_return(company)
      end

      it "is refused, naming the person" do
        patch "/api/v1/client/employees/#{employee.id}", params: { employee: {
          default_payroll_adjustments: [ { label: "Phone", amount: "25abc", treatment: "post_tax_deduction", active: true } ]
        } }, as: :json

        expect(response).to have_http_status(:unprocessable_content), response.body
        expect(response.parsed_body["error"]).to eq(words("25abc", "Theo Sample's Phone"))
      end

      it "names no one at another company" do
        other_company = create(:company)
        stranger = create(:employee, company: other_company, department: create(:department, company: other_company))
        patch "/api/v1/client/employees/#{stranger.id}", params: { employee: {
          default_payroll_adjustments: [ { label: "Phone", amount: "25abc", treatment: "post_tax_deduction", active: true } ]
        } }, as: :json

        expect(response).to have_http_status(:not_found)
        expect(response.body).not_to include(stranger.full_name)
      end
    end
  end
end
