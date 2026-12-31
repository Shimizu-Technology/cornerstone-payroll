# frozen_string_literal: true

require "rails_helper"

RSpec.describe "Api::V1::Admin::Timecards", type: :request do
  include UploadScanHelpers
  let!(:company) { create(:company) }
  let!(:admin_user) do
    User.create!(
      company: company,
      email: "timecards-admin@example.com",
      name: "Timecards Admin",
      role: "admin",
      active: true
    )
  end
  let!(:pay_period) { create(:pay_period, company: company, status: "draft") }
  let!(:employee) do
    create(:employee, company: company, first_name: "Multi", last_name: "Rate", employment_type: "hourly", pay_rate: 30)
  end
  let!(:flight_rate) do
    EmployeeWageRate.create!(employee: employee, label: "Flight Hours", rate: 30, is_primary: true, active: true)
  end
  let!(:admin_rate) do
    EmployeeWageRate.create!(employee: employee, label: "Admin Duties", rate: 10, is_primary: false, active: true)
  end
  let!(:legacy_rate) do
    EmployeeWageRate.create!(employee: employee, label: "Legacy Training", rate: 20, is_primary: false, active: false)
  end
  let!(:timecard) do
    Timecard.create!(
      company: company,
      pay_period: pay_period,
      employee_name: employee.full_name,
      ocr_status: "reviewed",
      reviewed_by_name: "Admin",
      reviewed_at: Time.current,
      period_start: pay_period.start_date,
      period_end: pay_period.end_date
    )
  end

  before do
    allow_any_instance_of(Api::V1::Admin::TimecardsController).to receive(:current_user).and_return(admin_user)
    allow_any_instance_of(Api::V1::Admin::TimecardsController).to receive(:current_company_id).and_return(company.id)
    allow_any_instance_of(PayrollItem).to receive(:calculate!) do |item|
      item.save!
    end

    PunchEntry.create!(
      timecard: timecard,
      card_day: 1,
      date: pay_period.start_date,
      clock_in: "08:00",
      clock_out: "13:00",
      confidence: 0.95,
      review_state: "approved",
      reviewed_by_name: "Admin"
    )
  end

  it "rejects a scan above its file limit before segmentation" do
    stub_const("Api::V1::Admin::TimecardsController::MAX_SCAN_BYTES", 8)
    upload = Rack::Test::UploadedFile.new(StringIO.new("synthetic scan"), "application/pdf", original_filename: "scan.pdf")
    expect(TimecardOcr::CardSegmentationService).not_to receive(:segment)

    post "/api/v1/admin/timecards", params: { image: upload }

    expect(response).to have_http_status(413)
    expect(response.parsed_body.fetch("error")).to include("Timecard scans must be 50 MiB or smaller")
  end

  describe "POST /api/v1/admin/pay_periods/:id/preview_timecard_import" do
    # The controller reads pay_period_id (see pay_periods_lifecycle_pr2_spec H2), so send it explicitly.
    let(:path) { "/api/v1/admin/pay_periods/#{pay_period.id}/preview_timecard_import" }
    let(:csv) { "Employee Name,Regular Hours\nMulti Rate,8\n" }

    before do
      allow_any_instance_of(Api::V1::Admin::TimecardImportsController).to receive(:current_user).and_return(admin_user)
      allow_any_instance_of(Api::V1::Admin::TimecardImportsController).to receive(:current_company_id).and_return(company.id)
      stub_const("Api::V1::Admin::TimecardImportsController::MAX_CSV_BYTES", csv.bytesize)
    end

    it "parses an uploaded CSV at the file limit" do
      upload = Rack::Test::UploadedFile.new(StringIO.new(csv), "text/csv", original_filename: "hours.csv")

      post path, params: { pay_period_id: pay_period.id, file: upload }

      expect(response).to have_http_status(:ok)
      expect(response.parsed_body.fetch("matched")).to eq(1)
    end

    it "rejects a CSV upload above the file limit before reading it" do
      upload = Rack::Test::UploadedFile.new(StringIO.new(csv + "\n"), "text/csv", original_filename: "hours.csv")
      expect_any_instance_of(ActionDispatch::Http::UploadedFile).not_to receive(:read)

      post path, params: { pay_period_id: pay_period.id, file: upload }

      expect(response).to have_http_status(413)
      expect(response.parsed_body.fetch("error")).to include("Timecard CSVs must be 10 MiB or smaller")
    end

    it "also enforces the byte limit on pasted CSV text" do
      post path, params: { pay_period_id: pay_period.id, csv_text: csv + "\n" }, as: :json

      expect(response).to have_http_status(413)
      expect(response.parsed_body.fetch("error")).to include("Timecard CSVs must be 10 MiB or smaller")
    end
  end

  describe "POST /api/v1/admin/timecards/:id/apply_to_payroll" do
    it "keeps approval and commit blocked when applying hours to a stale payroll item" do
      allow_any_instance_of(PayrollItem).to receive(:calculate!).and_call_original
      ensure_verified_test_tax_years(2026)
      pay_period.update!(start_date: "2026-11-01", end_date: "2026-11-14", pay_date: "2026-11-20")
      timecard.update!(period_start: pay_period.start_date, period_end: pay_period.end_date)
      timecard.punch_entries.update_all(date: pay_period.start_date)
      single_rate_employee = create(:employee, :hourly, company: company, pay_rate: 35)
      item = create(:payroll_item, pay_period: pay_period, employee: single_rate_employee, company: company,
        employment_type: "hourly", pay_rate: 30, hours_worked: 8, import_source: "timecard_ocr",
        calculation_context_snapshot: { PayrollCompensationImpact::RECALCULATION_KEY => true })

      post "/api/v1/admin/timecards/#{timecard.id}/apply_to_payroll",
        params: { pay_period_id: pay_period.id, employee_id: single_rate_employee.id }

      expect(response.status).to eq(200), response.body
      expect(item.reload).to have_attributes(hours_worked: 5, pay_rate: 30)

      expect(PayrollCompensationImpact.recalculation_required?(item.reload)).to be(true)
      lifecycle = PayPeriodLifecycleService.new(pay_period: pay_period, actor: admin_user)
      pay_period.update_columns(status: "calculated", calculated_at: Time.current)
      expect { lifecycle.approve! }.to raise_error(PayPeriodLifecycleService::InvalidTransitionError, /Recalculate payroll/)
      pay_period.update_columns(status: "approved")
      expect { lifecycle.commit! }.to raise_error(PayPeriodLifecycleService::InvalidTransitionError, /Recalculate payroll/)
    end

    it "requires a wage-rate choice for multi-rate employees" do
      post "/api/v1/admin/timecards/#{timecard.id}/apply_to_payroll",
        params: { pay_period_id: pay_period.id, employee_id: employee.id }

      expect(response).to have_http_status(:unprocessable_entity)
      expect(response.parsed_body["error"]).to include("Choose which earning type")
    end

    it "does not re-add an employee explicitly excluded from the pay period" do
      PayPeriodExcludedEmployee.create!(
        pay_period: pay_period,
        employee: employee,
        excluded_by: admin_user,
        reason: "Operator removed employee"
      )

      expect {
        post "/api/v1/admin/timecards/#{timecard.id}/apply_to_payroll",
          params: { pay_period_id: pay_period.id, employee_id: employee.id, wage_rate_id: flight_rate.id }
      }.not_to change(PayrollItem, :count)

      expect(response).to have_http_status(:unprocessable_entity)
      expect(response.parsed_body["error"]).to eq("Employee is excluded from this pay period")
      expect(timecard.reload.applied_payroll_item_id).to be_nil
    end

    it "applies OCR hours to the selected wage rate without removing other rates" do
      item = create(:payroll_item, pay_period: pay_period, employee: employee, company: company, employment_type: "hourly", import_source: "timecard_ocr")
      item.wage_rate_hours = [
        { employee_wage_rate_id: flight_rate.id, label: "Flight Hours", rate: 30, regular_hours: 2, overtime_hours: 0, active: true, is_primary: true },
        { employee_wage_rate_id: admin_rate.id, label: "Admin Duties", rate: 10, regular_hours: 3, overtime_hours: 0, active: true, is_primary: false }
      ]
      item.save!

      post "/api/v1/admin/timecards/#{timecard.id}/apply_to_payroll",
        params: { pay_period_id: pay_period.id, employee_id: employee.id, wage_rate_id: flight_rate.id }

      expect(response).to have_http_status(:ok)
      wage_rates = item.reload.wage_rate_hours
      expect(wage_rates.map { |rate| rate["label"] }).to contain_exactly("Flight Hours", "Admin Duties")
      expect(wage_rates.find { |rate| rate["label"] == "Flight Hours" }["regular_hours"]).to eq(5.0)
      expect(wage_rates.find { |rate| rate["label"] == "Admin Duties" }["regular_hours"]).to eq(3.0)
      expect(response.parsed_body.dig("payroll_item", "state_withheld")).to be_nil
    end

    it "refreshes employee defaults on an existing non-overridden payroll item" do
      old_default = { "label" => "Reimbursement", "amount" => 25.0, "treatment" => "non_taxable_addition", "active" => true }
      bonus_default = { "label" => "Bonus", "amount" => 1_234.56, "treatment" => "taxable_addition", "active" => true }
      expected_adjustments = [ old_default, bonus_default ]
      employee.update!(default_payroll_adjustments: [ old_default ])
      item = create(
        :payroll_item,
        pay_period: pay_period,
        employee: employee,
        company: company,
        employment_type: "hourly",
        hours_worked: 0,
        payroll_adjustments: [ old_default ]
      )
      employee.update!(default_payroll_adjustments: expected_adjustments)

      post "/api/v1/admin/timecards/#{timecard.id}/apply_to_payroll",
        params: { pay_period_id: pay_period.id, employee_id: employee.id, wage_rate_id: flight_rate.id }

      expect(response).to have_http_status(:ok)
      expect(response.parsed_body.dig("payroll_item", "payroll_adjustments")).to eq(expected_adjustments)
      expect(item.reload.payroll_adjustments).to eq(expected_adjustments)
    end

    it "applies recalculated punch-pair hours instead of stale stored hours" do
      timecard.punch_entries.destroy_all
      stale_entry = PunchEntry.create!(
        timecard: timecard,
        card_day: 26,
        date: Date.new(2026, 4, 26),
        clock_in: "08:25",
        lunch_out: "12:02",
        confidence: 0.95,
        review_state: "approved",
        reviewed_by_name: "Admin"
      )
      stale_entry.update_column(:hours_worked, 10.77)

      post "/api/v1/admin/timecards/#{timecard.id}/apply_to_payroll",
        params: { pay_period_id: pay_period.id, employee_id: employee.id, wage_rate_id: flight_rate.id }

      expect(response).to have_http_status(:ok)
      expect(response.parsed_body.dig("payroll_item", "wage_rate_hours").find { |rate| rate["label"] == "Flight Hours" }["regular_hours"]).to eq(3.62)
      expect(response.parsed_body.dig("timecard", "punch_entries").first["hours_worked"]).to eq(3.62)
    end

    it "preserves hours from inactive wage rates when re-applying OCR hours" do
      item = create(:payroll_item, pay_period: pay_period, employee: employee, company: company, employment_type: "hourly", import_source: "timecard_ocr")
      item.wage_rate_hours = [
        { employee_wage_rate_id: flight_rate.id, label: "Flight Hours", rate: 30, regular_hours: 2, overtime_hours: 0, active: true, is_primary: true },
        { employee_wage_rate_id: admin_rate.id, label: "Admin Duties", rate: 10, regular_hours: 3, overtime_hours: 0, active: true, is_primary: false },
        { employee_wage_rate_id: legacy_rate.id, label: "Legacy Training", rate: 20, regular_hours: 4, overtime_hours: 0, active: false, is_primary: false }
      ]
      item.save!

      post "/api/v1/admin/timecards/#{timecard.id}/apply_to_payroll",
        params: { pay_period_id: pay_period.id, employee_id: employee.id, wage_rate_id: admin_rate.id }

      expect(response).to have_http_status(:ok)
      wage_rates = item.reload.wage_rate_hours
      expect(wage_rates.map { |rate| rate["label"] }).to contain_exactly("Flight Hours", "Admin Duties", "Legacy Training")
      expect(wage_rates.find { |rate| rate["label"] == "Admin Duties" }["regular_hours"]).to eq(5.0)
      expect(wage_rates.find { |rate| rate["label"] == "Flight Hours" }["regular_hours"]).to eq(2.0)
      expect(wage_rates.find { |rate| rate["label"] == "Legacy Training" }["regular_hours"]).to eq(4.0)
      expect(item.reload.hours_worked).to eq(11.0)
    end

    it "clears stale overtime and holiday hours from the selected wage rate, and keeps its paid time off, when re-applying OCR hours" do
      item = create(:payroll_item, pay_period: pay_period, employee: employee, company: company, employment_type: "hourly", import_source: "timecard_ocr")
      item.wage_rate_hours = [
        { employee_wage_rate_id: flight_rate.id, label: "Flight Hours", rate: 30, regular_hours: 40, overtime_hours: 5, holiday_hours: 2, pto_hours: 1, active: true, is_primary: true },
        { employee_wage_rate_id: admin_rate.id, label: "Admin Duties", rate: 10, regular_hours: 3, overtime_hours: 4, holiday_hours: 0, pto_hours: 0, active: true, is_primary: false }
      ]
      item.save!

      post "/api/v1/admin/timecards/#{timecard.id}/apply_to_payroll",
        params: { pay_period_id: pay_period.id, employee_id: employee.id, wage_rate_id: flight_rate.id }

      expect(response).to have_http_status(:ok)
      wage_rates = item.reload.wage_rate_hours
      flight_entry = wage_rates.find { |rate| rate["label"] == "Flight Hours" }
      admin_entry = wage_rates.find { |rate| rate["label"] == "Admin Duties" }

      expect(flight_entry["regular_hours"]).to eq(5.0)
      expect(flight_entry["overtime_hours"]).to eq(0.0)
      expect(flight_entry["holiday_hours"]).to eq(0.0)
      expect(flight_entry["pto_hours"]).to eq(1.0)
      expect(admin_entry["overtime_hours"]).to eq(4.0)
      expect(item.hours_worked).to eq(8.0)
      expect(item.overtime_hours).to eq(4.0)
      expect(item.holiday_hours).to eq(0.0)
      expect(item.pto_hours).to eq(1.0)
    end

    it "does not double-count wage-rate hours when entries contain string and symbol keys" do
      controller = Api::V1::Admin::TimecardsController.new

      hours = controller.send(
        :entry_hours,
        { regular_hours: 5, "regular_hours" => 5 },
        :regular_hours
      )

      expect(hours).to eq(5.0)
    end

    it "serializes payroll items without department fields when the employee is missing" do
      item = build_stubbed(:payroll_item, pay_period: pay_period, employee: employee, company: company)
      allow(item).to receive(:employee).and_return(nil)
      allow(item).to receive(:employee_full_name).and_return("Deleted Employee")
      controller = Api::V1::Admin::TimecardsController.new

      payload = controller.send(:payroll_item_json, item)

      expect(payload[:department_id]).to be_nil
      expect(payload[:department_name]).to be_nil
    end

    it "returns the withholding hold without applying timecard hours to 2027 payroll" do
      config = create(:annual_tax_config, tax_year: 2027)
      config.update_columns(verification_status: "verified", verified_at: Time.current, verified_by: "manual update")
      pay_period.update!(start_date: "2026-12-14", end_date: "2026-12-27", pay_date: "2027-01-01")
      allow_any_instance_of(PayrollItem).to receive(:calculate!).and_call_original

      expect {
        post "/api/v1/admin/timecards/#{timecard.id}/apply_to_payroll",
          params: { pay_period_id: pay_period.id, employee_id: employee.id, wage_rate_id: flight_rate.id }
      }.not_to change(PayrollItem, :count)

      expect(response).to have_http_status(:unprocessable_entity)
      expect(response.parsed_body.fetch("error")).to eq(AnnualTaxConfig.unverified_message(2027))
      expect(timecard.reload).to have_attributes(applied_payroll_item_id: nil, applied_to_payroll_at: nil)
    end

    it "returns a friendly error when payroll calculation fails" do
      allow_any_instance_of(PayrollItem).to receive(:calculate!).and_raise(StandardError, "calculation exploded")

      post "/api/v1/admin/timecards/#{timecard.id}/apply_to_payroll",
        params: { pay_period_id: pay_period.id, employee_id: employee.id, wage_rate_id: flight_rate.id }

      expect(response).to have_http_status(:unprocessable_entity)
      expect(response.parsed_body["error"]).to eq("Failed to apply timecard to payroll")
      expect(timecard.reload.applied_payroll_item_id).to be_nil
      expect(timecard.applied_to_payroll_at).to be_nil
    end

    it "returns 409 Conflict with organization_changed when the company's organization changes while acquiring locks" do
      allow(ModuleSwitch).to receive(:with_open_locks).and_raise(
        ModuleSwitch::OrganizationChanged,
        "Company ##{company.id} organization changed while acquiring locks"
      )

      post "/api/v1/admin/timecards/#{timecard.id}/apply_to_payroll",
        params: { pay_period_id: pay_period.id, employee_id: employee.id, wage_rate_id: flight_rate.id }

      expect(response).to have_http_status(:conflict)
      expect(response.parsed_body).to eq(
        "error" => "This company's organization changed while your request was being processed. Refresh and retry.",
        "code" => "organization_changed"
      )
      expect(timecard.reload.applied_payroll_item_id).to be_nil
      expect(timecard.applied_to_payroll_at).to be_nil
    end

    it "resets overtime and holiday hours, and keeps paid time off, when applying OCR hours to a single-rate employee" do
      single_rate_employee = create(:employee, company: company, first_name: "Single", last_name: "Rate", employment_type: "hourly", pay_rate: 22)
      single_rate_timecard = Timecard.create!(
        company: company,
        pay_period: pay_period,
        employee_name: single_rate_employee.full_name,
        ocr_status: "reviewed",
        reviewed_by_name: "Admin",
        reviewed_at: Time.current,
        period_start: pay_period.start_date,
        period_end: pay_period.end_date
      )
      PunchEntry.create!(
        timecard: single_rate_timecard,
        card_day: 1,
        date: pay_period.start_date,
        clock_in: "08:00",
        clock_out: "13:00",
        confidence: 0.95,
        review_state: "approved",
        reviewed_by_name: "Admin"
      )
      item = create(
        :payroll_item,
        pay_period: pay_period,
        employee: single_rate_employee,
        company: company,
        employment_type: "hourly",
        import_source: "timecard_ocr",
        hours_worked: 1,
        overtime_hours: 2,
        holiday_hours: 3,
        pto_hours: 4
      )

      post "/api/v1/admin/timecards/#{single_rate_timecard.id}/apply_to_payroll",
        params: { pay_period_id: pay_period.id, employee_id: single_rate_employee.id }

      expect(response).to have_http_status(:ok)
      expect(item.reload.hours_worked).to eq(5.0)
      expect(item.overtime_hours).to eq(0)
      expect(item.holiday_hours).to eq(0)
      expect(item.pto_hours).to eq(4)
    end
  end

  it "issues image links while scanner enforcement is off, and withholds them until the scan is clean when it is on" do
    timecard.update!(image_url: "#{company.id}/#{SecureRandom.uuid}/original.jpg", preprocessed_image_url: "#{company.id}/pre.jpg")

    get "/api/v1/admin/timecards/#{timecard.id}"
    expect(response).to have_http_status(:ok)
    expect(response.parsed_body).to include("image_url" => be_present, "preprocessed_image_url" => be_present)
    expect(response.parsed_body).not_to have_key("image_withheld_until_scanned")

    enforce_upload_scans!
    %w[not_scanned pending infected error].each do |status|
      Timecard.where(id: timecard.id).update_all(scan_status: status)
      get "/api/v1/admin/timecards/#{timecard.id}"
      expect(response.parsed_body).to include("image_url" => nil, "preprocessed_image_url" => nil, "image_withheld_until_scanned" => true)
    end

    Timecard.where(id: timecard.id).update_all(scan_status: "clean")
    get "/api/v1/admin/timecards/#{timecard.id}"
    expect(response.parsed_body).to include("image_url" => be_present, "preprocessed_image_url" => be_present)
    expect(response.parsed_body).not_to have_key("image_withheld_until_scanned")
  end
end
