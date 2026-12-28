require "rails_helper"

RSpec.describe "PayPeriods run_payroll", type: :request do
  let!(:company) { create(:company) }
  let!(:admin_user) do
    User.create!(
      company: company,
      email: "payroll-run-spec@example.com",
      name: "Payroll Spec Admin",
      role: :admin,
      invitation_status: "accepted"
    )
  end
  let!(:employee) do
    create(
      :employee,
      company: company,
      employment_type: "hourly",
      pay_rate: 10.00
    )
  end
  let!(:pay_period) { create(:pay_period, :calculated, company: company) }

  describe "POST /api/v1/admin/pay_periods/:id/run_payroll" do
    before do
      allow_any_instance_of(PayrollItem).to receive(:calculate!) do |item|
        additions = Array(item.payroll_adjustments).sum { |entry| entry["amount"].to_d }
        item.gross_pay = item.hours_worked.to_d * item.pay_rate.to_d + additions
        item.net_pay = item.gross_pay
        item.save!
      end
    end

    %w[inactive terminated].each do |status|
      it "retains stale #{status} payroll items for explicit operator removal" do
        date = pay_period.start_date - 1.day
        employee.update!(status: status, termination_date: status == "terminated" ? date : nil)
        employee.employee_status_events.create!(company: company, event_type: status == "inactive" ? "deactivated" : "terminated",
          previous_status: "active", resulting_status: status, effective_date: date, source: "operator")
        create(:payroll_item, employee: employee, company: company, pay_period: pay_period)
        post "/api/v1/admin/pay_periods/#{pay_period.id}/run_payroll", params: { employee_ids: [ employee.id ] }, headers: { "X-Company-Id" => company.id.to_s }
        expect(response).to have_http_status(:ok)
        expect(pay_period.payroll_items.where(employee_id: employee.id)).to exist
        expect(response.parsed_body.dig("results", "success")).to be_empty
      end
    end

    %w[final correction adjustment].each do |purpose|
      it "allows an explicitly selected deactivated worker on a #{purpose} run" do
        employee.update!(status: "inactive")
        employee.employee_status_events.create!(company: company, event_type: "deactivated", previous_status: "active", resulting_status: "inactive", effective_date: pay_period.start_date - 1.day, source: "operator")
        pay_period.update!(status: "draft")
        pay_period.update!(run_purpose: purpose)
        post "/api/v1/admin/pay_periods/#{pay_period.id}/run_payroll", params: { employee_ids: [ employee.id ], hours: { employee.id.to_s => { regular: 10 } } }, headers: { "X-Company-Id" => company.id.to_s }
        expect(response).to have_http_status(:ok)
        expect(pay_period.payroll_items.where(employee_id: employee.id)).to exist
      end
    end

    it "keeps a terminated worker's final-pay row when recalculated from the list without selections" do
      employee.update!(status: "terminated", termination_date: pay_period.start_date - 1.day)
      pay_period.update!(status: "draft")
      pay_period.update!(run_purpose: "final")
      pay_period.update!(status: "calculated")
      item = create(:payroll_item, employee: employee, company: company, pay_period: pay_period, hours_worked: 8)
      before = item.attributes
      post "/api/v1/admin/pay_periods/#{pay_period.id}/run_payroll", headers: { "X-Company-Id" => company.id.to_s }
      expect(response).to have_http_status(:ok)
      expect(item.reload.attributes).to eq(before)
    end

    it "never destroys an ineligible AIRE-allocated item during calculation" do
      employee.update!(status: "inactive")
      item = create(:payroll_item, employee: employee, company: company, pay_period: pay_period)
      source = create(:time_tracking_source, company: company, source_type: "aire_services")
      import = create(:time_tracking_import, pay_period: pay_period, time_tracking_source: source)
      allocation = TimeTrackingEntryAllocation.create!(company: company, time_tracking_source: source,
        time_tracking_import: import, pay_period: pay_period, payroll_item: item, employee: employee,
        source_user_id: "91", source_time_entry_id: "41", line_key: "flight:41", source_kind: "current",
        original_work_date: pay_period.start_date, total_hours: 6, regular_hours: 5, overtime_hours: 1)
      post "/api/v1/admin/pay_periods/#{pay_period.id}/run_payroll", headers: { "X-Company-Id" => company.id.to_s }
      expect(response).to have_http_status(:ok)
      expect(item.reload).to be_persisted
      expect(allocation.reload.payroll_item_id).to eq(item.id)
    end

    it "refreshes an existing single-rate payroll item from the employee pay rate" do
      payroll_item = create(
        :payroll_item,
        pay_period: pay_period,
        employee: employee,
        company: company,
        pay_rate: 9.98,
        employment_type: "hourly",
        hours_worked: 10
      )
      payroll_item.wage_rate_hours = [
        {
          label: "Regular",
          rate: 9.98,
          regular_hours: 10,
          overtime_hours: 0,
          is_primary: true,
          active: true
        }
      ]
      payroll_item.save!

      post "/api/v1/admin/pay_periods/#{pay_period.id}/run_payroll",
           params: {
             hours: {
               employee.id.to_s => {
                 regular: 10,
                 overtime: 0
               }
             }
           },
           headers: { "X-Company-Id" => company.id.to_s }

      expect(response).to have_http_status(:ok)
      refreshed_item = pay_period.payroll_items.find_by(employee_id: employee.id)&.reload
      expect(refreshed_item&.pay_rate.to_f).to eq(10.0)
      expect(refreshed_item&.wage_rate_hours).to eq([])
    end

    it "refreshes wage-rate entries from the employee wage rates on rerun" do
      primary_rate = EmployeeWageRate.create!(
        employee: employee,
        label: "Regular",
        rate: 10.00,
        is_primary: true,
        active: true
      )

      payroll_item = create(
        :payroll_item,
        pay_period: pay_period,
        employee: employee,
        company: company,
        pay_rate: 9.98,
        employment_type: "hourly",
        hours_worked: 8
      )
      payroll_item.wage_rate_hours = [
        {
          employee_wage_rate_id: primary_rate.id,
          label: "Regular",
          rate: 9.98,
          regular_hours: 8,
          overtime_hours: 0,
          is_primary: true,
          active: true
        }
      ]
      payroll_item.save!

      post "/api/v1/admin/pay_periods/#{pay_period.id}/run_payroll",
           params: {
             hours: {
               employee.id.to_s => {
                 regular: 8,
                 overtime: 0,
                 wage_rates: [
                   {
                     employee_wage_rate_id: primary_rate.id,
                     label: "Regular",
                     rate: 10.00,
                     regular_hours: 8,
                     overtime_hours: 0,
                     holiday_hours: 0,
                     pto_hours: 0,
                     is_primary: true,
                     active: true
                   }
                 ]
               }
             }
           },
           headers: { "X-Company-Id" => company.id.to_s }

      expect(response).to have_http_status(:ok)
      refreshed_item = pay_period.payroll_items.find_by(employee_id: employee.id)&.reload
      expect(refreshed_item&.pay_rate.to_f).to eq(10.0)
      expect(refreshed_item&.wage_rate_hours&.first&.dig("rate")).to eq(10.0)
    end

    it "reproduces and repairs the production-shaped recurring bonus mismatch" do
      existing_adjustments_employee = employee
      existing_defaults = [
        { "label" => "Fixture reimbursement A", "amount" => 111.11, "treatment" => "non_taxable_addition", "active" => true },
        { "label" => "Fixture reimbursement B", "amount" => 222.22, "treatment" => "non_taxable_addition", "active" => true },
        { "label" => "Fixture reimbursement C", "amount" => 33.33, "treatment" => "non_taxable_addition", "active" => true },
        { "label" => "Fixture reimbursement D", "amount" => 44.44, "treatment" => "non_taxable_addition", "active" => true },
        { "label" => "Fixture reimbursement E", "amount" => 55.55, "treatment" => "non_taxable_addition", "active" => true }
      ]
      existing_adjustments_employee.update!(
        first_name: "Bonus",
        last_name: "Alpha",
        default_payroll_adjustments: existing_defaults
      )
      existing_adjustments_item = create(
        :payroll_item,
        pay_period: pay_period,
        employee: existing_adjustments_employee,
        company: company,
        payroll_adjustments: existing_adjustments_employee.default_payroll_adjustments
      )

      empty_adjustments_employee = create(
        :employee,
        company: company,
        first_name: "Bonus",
        last_name: "Beta",
        default_payroll_adjustments: []
      )
      empty_adjustments_item = create(
        :payroll_item,
        pay_period: pay_period,
        employee: empty_adjustments_employee,
        company: company,
        payroll_adjustments: []
      )

      existing_bonus = { "label" => "Bonus", "amount" => 1_234.56, "treatment" => "taxable_addition", "active" => true }
      comparison_bonus = { "label" => "Bonus", "amount" => 876.54, "treatment" => "taxable_addition", "active" => true }
      existing_adjustments_employee.update!(default_payroll_adjustments: existing_defaults + [ existing_bonus ])
      empty_adjustments_employee.update!(
        default_payroll_adjustments: [ comparison_bonus ]
      )

      post "/api/v1/admin/pay_periods/#{pay_period.id}/run_payroll",
           params: { employee_ids: [ existing_adjustments_employee.id, empty_adjustments_employee.id ] },
           headers: { "X-Company-Id" => company.id.to_s }

      expect(response).to have_http_status(:ok)
      response_items = response.parsed_body.dig("pay_period", "payroll_items")
      response_existing_item = response_items.find { |item| item.fetch("employee_id") == existing_adjustments_employee.id }
      response_comparison_item = response_items.find { |item| item.fetch("employee_id") == empty_adjustments_employee.id }
      expect(response_existing_item.fetch("payroll_adjustments")).to eq(existing_defaults + [ existing_bonus ])
      expect(response_comparison_item.fetch("payroll_adjustments")).to eq([ comparison_bonus ])
      expect(existing_adjustments_item.reload.payroll_adjustments).to eq(existing_defaults + [ existing_bonus ])
      expect(empty_adjustments_item.reload.payroll_adjustments).to eq([ comparison_bonus ])
    end

    it "includes submitted hourly employees when imported payroll items already exist" do
      allow_any_instance_of(PayrollItem).to receive(:calculate!) do |item|
        custom_total = Array(item.custom_earnings).sum { |earning| earning["amount"].to_f }
        item.gross_pay = (item.hours_worked.to_f * item.pay_rate.to_f) + custom_total
        item.save!
      end

      imported_employee = create(:employee, company: company, employment_type: "hourly", pay_rate: 20.00)
      create(
        :payroll_item,
        pay_period: pay_period,
        employee: imported_employee,
        company: company,
        import_source: "manual_import",
        employment_type: "hourly",
        hours_worked: 8
      )

      employee.update!(
        default_custom_earnings: [
          { "label" => "Training Stipend", "amount" => 25.0 }
        ]
      )

      post "/api/v1/admin/pay_periods/#{pay_period.id}/run_payroll",
           params: {
             hours: {
               employee.id.to_s => {
                 regular: 6,
                 overtime: 0
               }
             },
             custom_earnings: {
               employee.id.to_s => [
                 { label: "Training Stipend", amount: "Infinity" },
                 { label: "Safe Bonus", amount: "12.345" }
               ]
             },
             custom_deductions: {
               employee.id.to_s => [
                 { label: "Cash Advance", amount: "Infinity" },
                 { label: "Uniform Repayment", amount: "5.555" }
               ]
             }
           },
           headers: { "X-Company-Id" => company.id.to_s }

      expect(response).to have_http_status(:ok)
      submitted_item = pay_period.payroll_items.find_by(employee_id: employee.id)&.reload
      expect(submitted_item).to be_present
      expect(submitted_item.hours_worked.to_f).to eq(6.0)
      expect(submitted_item.custom_earnings).to eq([
        { "label" => "Safe Bonus", "amount" => 12.35 }
      ])
      expect(submitted_item.custom_deductions).to eq([
        { "label" => "Uniform Repayment", "amount" => 5.56 }
      ])
      expect(submitted_item.gross_pay.to_f).to eq(72.35)
    end

    it "serializes payroll items without department fields when the employee is missing" do
      item = build_stubbed(:payroll_item, pay_period: pay_period, employee: employee, company: company)
      allow(item).to receive(:employee).and_return(nil)
      allow(item).to receive(:employee_full_name).and_return("Deleted Employee")
      controller = Api::V1::Admin::PayPeriodsController.new

      payload = controller.send(:payroll_item_json, item, pay_period: pay_period)

      expect(payload[:department_id]).to be_nil
      expect(payload[:department_name]).to be_nil
    end

    it "includes a terminated employee when the termination falls inside the pay period" do
      employee.update!(status: "terminated", termination_date: Date.new(2024, 1, 5))

      post "/api/v1/admin/pay_periods/#{pay_period.id}/run_payroll",
           params: { hours: { employee.id.to_s => { regular: 8 } } },
           headers: { "X-Company-Id" => company.id.to_s }

      expect(response).to have_http_status(:ok)
      expect(pay_period.payroll_items.find_by(employee_id: employee.id)).to be_present
    end

    it "excludes a terminated employee from regular payroll after their effective termination" do
      employee.update!(status: "terminated", termination_date: Date.new(2023, 12, 31))

      post "/api/v1/admin/pay_periods/#{pay_period.id}/run_payroll",
           headers: { "X-Company-Id" => company.id.to_s }

      expect(response).to have_http_status(:ok)
      expect(pay_period.payroll_items.find_by(employee_id: employee.id)).to be_nil
    end

    it "refuses worksheet hours no paycheck in the period could hold and saves none of that employee's row" do
      pay_period.update!(status: "draft")
      post "/api/v1/admin/pay_periods/#{pay_period.id}/run_payroll",
           params: { employee_ids: [ employee.id ], hours: { employee.id.to_s => { regular: 9080 } } },
           headers: { "X-Company-Id" => company.id.to_s }

      errors = response.parsed_body.dig("results", "errors")
      expect(errors.sole).to include("employee_id" => employee.id, "error" => "9,080 hours is too many for one paycheck. Check the regular, overtime and holiday hours.")
      expect(pay_period.payroll_items.find_by(employee_id: employee.id)).to be_nil
    end

    it "refuses one employee's impossible hours, saves the other's, and leaves the refused employee's saved paycheck and the draft period alone" do
      pay_period.update!(status: "draft")
      other = create(:employee, company: company, employment_type: "hourly", pay_rate: 12.00)
      kept = create(:payroll_item, employee: employee, company: company, pay_period: pay_period, hours_worked: 40)
      post "/api/v1/admin/pay_periods/#{pay_period.id}/run_payroll",
           params: { employee_ids: [ employee.id, other.id ],
                     hours: { employee.id.to_s => { regular: 9080 }, other.id.to_s => { regular: 38 } } },
           headers: { "X-Company-Id" => company.id.to_s }

      expect(response).to have_http_status(:ok), response.body
      results = response.parsed_body["results"]
      expect(results["errors"].sole).to include("employee_id" => employee.id,
        "error" => "9,080 hours is too many for one paycheck. Check the regular, overtime and holiday hours.")
      expect(results["success"].map { |row| row["employee_id"] }).to eq([ other.id ])
      expect(pay_period.payroll_items.find_by(employee_id: other.id).hours_worked).to eq(38)
      expect(kept.reload.hours_worked).to eq(40)
      expect(pay_period.reload.status).to eq("draft")
    end

    it "never refuses worksheet hours a paycheck already has, and skips correction entries" do
      pay_period.update!(status: "draft")
      item = create(:payroll_item, employee: employee, company: company, pay_period: pay_period, hours_worked: 500)
      post "/api/v1/admin/pay_periods/#{pay_period.id}/run_payroll",
           params: { employee_ids: [ employee.id ], hours: { employee.id.to_s => { regular: 500 } } },
           headers: { "X-Company-Id" => company.id.to_s }
      expect(response.parsed_body.dig("results", "errors").to_json).not_to include("too many for one paycheck")

      original = create(:payroll_item, employee: employee, company: company, pay_period: create(:pay_period, :committed, company: company,
        start_date: Date.new(2023, 12, 18), end_date: Date.new(2023, 12, 31), pay_date: Date.new(2024, 1, 5)))
      item.update_columns(correction_for_payroll_item_id: original.id, hours_worked: 80)
      post "/api/v1/admin/pay_periods/#{pay_period.id}/run_payroll",
           params: { employee_ids: [ employee.id ], hours: { employee.id.to_s => { regular: 9080 } } },
           headers: { "X-Company-Id" => company.id.to_s }
      expect(response.parsed_body.dig("results", "errors").to_json).not_to include("too many for one paycheck")
    end
  end
end
