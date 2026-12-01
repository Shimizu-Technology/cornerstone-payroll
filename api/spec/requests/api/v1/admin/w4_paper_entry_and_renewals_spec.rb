# frozen_string_literal: true

require "rails_helper"

RSpec.describe "Staff paper W-4 entry and exempt renewal list", type: :request do
  include EmployeeLinkHelpers
  include ActiveSupport::Testing::TimeHelpers

  let(:organization) { create(:organization) }
  let(:company) { create(:company, organization: organization, name: "Harbor Synthetic Co", auto_create_fit_check: false) }
  let(:department) { create(:department, company: company, name: "Operations") }
  let(:admin) { create(:user, organization: organization, company: company, role: "org_admin", clerk_id: "clerk_w4_2b_admin", name: "Alex Admin") }
  let(:accountant) do
    user = create(:user, organization: organization, company: company, role: "accountant", clerk_id: "clerk_w4_2b_acct", name: "Casey Accountant")
    create(:company_assignment, user: user, company: company, granted_by: admin)
    user
  end
  let(:client_manager) do
    create(:user, :with_client_assignment, organization: organization, company: company, role: "client",
      client_access_level: "manager", clerk_id: "clerk_w4_2b_client", name: "Pat Manager")
  end
  let(:employee) do
    create(
      :employee,
      company: company,
      department: department,
      first_name: "Taylor",
      last_name: "Synthetic",
      ssn_encrypted: "900-42-1111",
      hire_date: Date.new(2026, 1, 5),
      employment_type: "hourly",
      pay_rate: 25,
      pay_frequency: "biweekly"
    )
  end

  def auth_headers(user)
    bearer(user.clerk_id, fva: [ 0, 0 ], two_factor_enabled: true)
      .merge("X-Company-Id" => company.id.to_s)
  end

  def enable_w4_digital!
    ModuleSwitch.turn_on!(company, "hr.w4_summary", actor: admin, expected_id: nil)
    ModuleSwitch.turn_on!(
      company,
      "hr.w4_digital",
      actor: admin,
      expected_id: nil,
      checks: { "staff_script" => "Staff walkthrough passed" },
      session_claims: { "sub" => admin.clerk_id, "iat" => Time.current.to_i, "fva" => [ 0, 1 ], "two_factor_enabled" => true }
    )
  end

  before do
    allow($stdout).to receive(:puts)
    load Rails.root.join("db/seeds/tax_configs.rb")
    employee.employee_w4_elections.create!(
      company: company,
      effective_on: Date.new(2026, 1, 5),
      filing_status: "single",
      w4_form_version: 2026,
      w4_signed_on: Date.new(2026, 1, 5),
      w4_source_reference: "Initial hire form",
      source: "employee_creation",
      reason: "Initial W-4",
      created_by: admin
    )
  end

  describe "when hr.w4_digital is off" do
    it "returns 404 module_switched_off for digital W-4 endpoints, omits w4_digital_enabled, and leaves staff edits unchanged" do
      travel_to(Time.utc(2026, 6, 15, 2)) do
        get "/api/v1/admin/employees/#{employee.id}/w4_paper_entry/timing",
          params: { received_on: "2026-06-10" }, headers: auth_headers(admin)
        expect(response).to have_http_status(:not_found)
        expect(response.parsed_body["code"]).to eq("module_switched_off")

        post "/api/v1/admin/employees/#{employee.id}/w4_paper_entry",
          params: { w4_paper_entry: { received_on: "2026-06-10", w4_signed_on: "2026-06-10" } },
          headers: auth_headers(admin)
        expect(response).to have_http_status(:not_found)
        expect(response.parsed_body["code"]).to eq("module_switched_off")

        get "/api/v1/admin/w4_exempt_renewals", headers: auth_headers(admin)
        expect(response).to have_http_status(:not_found)
        expect(response.parsed_body["code"]).to eq("module_switched_off")

        get "/api/v1/companies", headers: auth_headers(admin)
        expect(response).to have_http_status(:ok)
        listed = response.parsed_body.fetch("companies").find { |item| item["id"] == company.id }
        expect(listed).not_to have_key("w4_digital_enabled")

        period = create(:pay_period, company: company, start_date: Date.new(2026, 6, 1), end_date: Date.new(2026, 6, 14),
          pay_date: Date.new(2026, 6, 19))
        before_fp = PayrollCalculationContext.paycheck_input_fingerprint(employee: employee, pay_period: period)

        patch "/api/v1/admin/employees/#{employee.id}",
          params: {
            employee: {
              filing_status: "married",
              w4_form_version: 2026,
              w4_effective_on: "2026-06-15",
              w4_signed_on: "2026-06-12",
              w4_change_reason: "Legacy staff update",
              withholding_exempt: true,
              exempt_tax_year: 2026,
              received_on: "2026-06-12"
            }
          },
          headers: auth_headers(admin)
        expect(response).to have_http_status(:ok), response.body

        latest = employee.employee_w4_elections.recent_first.first
        expect(latest).to have_attributes(
          source: "staff",
          receipt_method: nil,
          received_on: nil,
          withholding_exempt: false,
          exempt_tax_year: nil,
          filing_status: "married"
        )
        expect(PayrollCalculationContext.paycheck_input_fingerprint(employee: employee.reload, pay_period: period)).not_to eq(before_fp)
      end
    end
  end

  describe "when hr.w4_digital is on" do
    before { enable_w4_digital! }

    it "exposes w4_digital_enabled to staff only, never to client managers" do
      get "/api/v1/companies", headers: auth_headers(accountant)
      expect(response).to have_http_status(:ok)
      staff_company = response.parsed_body.fetch("companies").find { |item| item["id"] == company.id }
      expect(staff_company["w4_digital_enabled"]).to be(true)

      get "/api/v1/companies", headers: auth_headers(client_manager)
      expect(response).to have_http_status(:ok)
      client_company = response.parsed_body.fetch("companies").find { |item| item["id"] == company.id }
      expect(client_company).not_to have_key("w4_digital_enabled")

      get "/api/v1/admin/w4_exempt_renewals", headers: auth_headers(client_manager)
      expect(response).to have_http_status(:forbidden)
    end

    it "records a staff paper exempt W-4 with W4Timing validation and produces a zero-income-tax paycheck while FICA continues" do
      travel_to(Time.utc(2026, 6, 15, 2)) do
        create(:pay_period, company: company, status: "calculated",
          start_date: Date.new(2026, 6, 1), end_date: Date.new(2026, 6, 14), pay_date: Date.new(2026, 6, 19))
        draft_period = create(:pay_period, company: company, status: "draft",
          start_date: Date.new(2026, 6, 15), end_date: Date.new(2026, 6, 28), pay_date: Date.new(2026, 7, 3))

        get "/api/v1/admin/employees/#{employee.id}/w4_paper_entry/timing",
          params: { received_on: "2026-06-12", signed_on: "2026-06-11", form_year: 2026, withholding_exempt: "true" },
          headers: auth_headers(accountant)
        expect(response).to have_http_status(:ok), response.body

        timing_data = response.parsed_body.fetch("data")
        expect(timing_data["default_effective_on"]).to eq("2026-06-20")
        expect(timing_data["targets"].map { |t| [ t["pay_date"], t["effective_on"], t["recalculation_needed"] ] }).to eq([
          [ "2026-06-19", "2026-06-12", true ],
          [ "2026-07-03", "2026-06-20", false ]
        ])

        # Record exempt paper W-4 through Admin::EmployeesController (default target: July 3 pay date -> effective 2026-06-20)
        patch "/api/v1/admin/employees/#{employee.id}",
          params: {
            employee: {
              w4_paper_entry: true,
              received_on: "2026-06-12",
              w4_signed_on: "2026-06-11",
              w4_form_version: 2026,
              withholding_exempt: true,
              exempt_tax_year: 2026,
              nonresident_alien: false,
              w4_original_holder: "client_office",
              w4_original_location: "HR binder drawer 2",
              w4_effective_on: "2026-06-20",
              w4_change_reason: "2026 paper exempt W-4 received"
            }
          },
          headers: auth_headers(accountant)
        expect(response).to have_http_status(:ok), response.body

        exempt_election = employee.employee_w4_elections.recent_first.first
        expect(exempt_election).to have_attributes(
          source: "paper",
          receipt_method: "paper",
          received_on: Date.new(2026, 6, 12),
          w4_signed_on: Date.new(2026, 6, 11),
          effective_on: Date.new(2026, 6, 20),
          withholding_exempt: true,
          exempt_tax_year: 2026,
          nonresident_alien: false,
          filing_status: "single",
          w4_source_reference: "Client office: HR binder drawer 2"
        )

        # Acceptance (§11): exempt entry produces $0 income tax while FICA continues and Box 1 wages are unchanged.
        item = draft_period.payroll_items.build(
          employee: employee.reload,
          employment_type: "hourly",
          pay_rate: 25,
          hours_worked: 80
        )
        PayrollCalculator.for(employee, item).calculate
        expect(item.gross_pay.to_d).to eq(BigDecimal("2000.00"))
        expect(item.fit_taxable_wages.to_d).to eq(BigDecimal("2000.00"))
        expect(item.withholding_tax.to_d).to eq(BigDecimal("0.00"))
        expect(item.additional_withholding.to_d).to eq(BigDecimal("0.00"))
        expect(item.social_security_tax.to_d).to be > 0
        expect(item.medicare_tax.to_d).to be > 0

        # Unrelated profile edit preserves the exempt election without appending a row.
        patch "/api/v1/admin/employees/#{employee.id}",
          params: { employee: { job_title: "Lead Associate" } },
          headers: auth_headers(accountant)
        expect(response).to have_http_status(:ok), response.body
        expect(employee.employee_w4_elections.count).to eq(2)
        expect(employee.w4_election_on(Date.new(2026, 7, 3))).to eq(exempt_election)
      end
    end

    it "rejects SSNs in original location, invalid dates, illegal effective dates, and corrections of e-signed forms" do
      travel_to(Time.utc(2026, 6, 15, 2)) do
        create(:pay_period, company: company, status: "draft",
          start_date: Date.new(2026, 6, 15), end_date: Date.new(2026, 6, 28), pay_date: Date.new(2026, 7, 3))

        # SSN pattern guard (#708)
        post "/api/v1/admin/employees/#{employee.id}/w4_paper_entry",
          params: {
            w4_paper_entry: {
              received_on: "2026-06-12",
              w4_signed_on: "2026-06-12",
              w4_form_version: 2026,
              filing_status: "married",
              w4_original_holder: "cornerstone_file",
              w4_original_location: "Folder for 900-42-1111",
              w4_effective_on: "2026-06-12",
              w4_change_reason: "Paper form received"
            }
          },
          headers: auth_headers(admin)
        expect(response).to have_http_status(:unprocessable_entity)
        expect(response.parsed_body.dig("details", "w4_original_location").first).to include("Social Security")

        # Received date after today
        post "/api/v1/admin/employees/#{employee.id}/w4_paper_entry",
          params: {
            w4_paper_entry: {
              received_on: "2026-06-20",
              w4_signed_on: "2026-06-12",
              w4_form_version: 2026,
              filing_status: "married",
              w4_original_holder: "cornerstone_file",
              w4_original_location: "Cabinet A",
              w4_effective_on: "2026-06-20",
              w4_change_reason: "Future receipt date"
            }
          },
          headers: auth_headers(admin)
        expect(response).to have_http_status(:unprocessable_entity)
        expect(response.parsed_body.dig("details", "received_on").first).to include("after today")

        # Cannot correct an employee e-signed election
        esigned = employee.employee_w4_elections.create!(
          company: company,
          effective_on: Date.new(2026, 6, 10),
          filing_status: "single",
          w4_form_version: 2026,
          w4_signed_on: Date.new(2026, 6, 10),
          received_on: Date.new(2026, 6, 10),
          receipt_method: "employee_esign",
          source: "employee_esigned",
          reason: "Employee e-signed W-4",
          created_by: admin
        )
        post "/api/v1/admin/employees/#{employee.id}/w4_paper_entry",
          params: {
            w4_paper_entry: {
              received_on: "2026-06-12",
              w4_signed_on: "2026-06-12",
              w4_form_version: 2026,
              filing_status: "married",
              w4_original_holder: "cornerstone_file",
              w4_original_location: "Cabinet A",
              w4_effective_on: "2026-06-12",
              w4_change_reason: "Attempt to edit e-signed form",
              w4_corrects_election_id: esigned.id
            }
          },
          headers: auth_headers(admin)
        expect(response).to have_http_status(:unprocessable_entity)
        expect(response.parsed_body.dig("details", "w4_corrects_election_id").first).to include("e-signed")
      end
    end

    it "returns the exempt W-4 renewal list with edition deadlines and statuses" do
      travel_to(Time.utc(2027, 1, 15, 2)) do
        renewed_emp = create(:employee, company: company, first_name: "Avery", last_name: "Renewed", hire_date: Date.new(2026, 1, 5))
        lapsed_emp = create(:employee, company: company, first_name: "Blake", last_name: "Lapsed", hire_date: Date.new(2026, 1, 5))

        [ employee, renewed_emp, lapsed_emp ].each do |emp|
          emp.employee_w4_elections.create!(
            company: company,
            effective_on: Date.new(2026, 1, 15),
            filing_status: "single",
            w4_form_version: 2026,
            w4_signed_on: Date.new(2026, 1, 10),
            received_on: Date.new(2026, 1, 10),
            receipt_method: "paper",
            withholding_exempt: true,
            exempt_tax_year: 2026,
            w4_source_reference: "Client office: Binder 1",
            source: "paper",
            reason: "2026 exempt W-4",
            created_by: admin
          )
        end

        renewed_emp.employee_w4_elections.create!(
          company: company,
          effective_on: Date.new(2027, 1, 15),
          filing_status: "married",
          w4_form_version: 2026,
          w4_signed_on: Date.new(2027, 1, 12),
          received_on: Date.new(2027, 1, 12),
          receipt_method: "paper",
          withholding_exempt: false,
          w4_source_reference: "Client office: Binder 2",
          source: "paper",
          reason: "2027 non-exempt replacement",
          created_by: admin
        )
        lapsed_emp.employee_w4_elections.create!(
          company: company,
          effective_on: Date.new(2027, 2, 17),
          filing_status: "single",
          w4_form_version: 2026,
          receipt_method: "system",
          source: "system_exempt_lapse",
          reason: "Automatic exempt lapse"
        )

        get "/api/v1/admin/w4_exempt_renewals", headers: auth_headers(accountant)
        expect(response).to have_http_status(:ok), response.body
        body = response.parsed_body.fetch("data")

        expect(body["counts"]).to include("total" => 3, "renewal_required" => 1, "lapsed" => 1, "renewed" => 1, "overdue" => 0)
        by_emp = body["employees"].index_by { |row| row["employee_id"] }
        expect(by_emp.fetch(employee.id)).to include(
          "exempt_tax_year" => 2026,
          "renewal_due_on" => "2027-02-16",
          "lapse_effective_on" => "2027-02-17",
          "renewal_status" => "renewal_required"
        )
        expect(by_emp.fetch(lapsed_emp.id)["renewal_status"]).to eq("lapsed")
        expect(by_emp.fetch(renewed_emp.id)["renewal_status"]).to eq("renewed")
      end
    end

    it "lets a client manager replace an exempt employee's W-4 with Married (non-exempt) without inheriting exempt" do
      travel_to(Time.utc(2026, 6, 15, 2)) do
        employee.employee_w4_elections.create!(
          company: company,
          effective_on: Date.new(2026, 2, 1),
          filing_status: "single",
          w4_form_version: 2026,
          w4_signed_on: Date.new(2026, 2, 1),
          received_on: Date.new(2026, 2, 1),
          receipt_method: "paper",
          withholding_exempt: true,
          exempt_tax_year: 2026,
          w4_source_reference: "Client office: HR drawer",
          source: "paper",
          reason: "2026 exempt claim",
          created_by: admin
        )

        # Client manager submits a W-4 change request (approval-first company); Cornerstone approves it.
        change_request = EmployeeChangeRequest.create!(
          company: company,
          employee: employee,
          requested_by: client_manager,
          request_kind: "update",
          status: "pending",
          proposed_changes: {
            "filing_status" => "married",
            "w4_form_version" => 2026,
            "w4_effective_on" => "2026-06-15",
            "w4_signed_on" => "2026-06-14",
            "w4_source_reference" => "Signed June paper W-4"
          },
          original_values: { "filing_status" => "single" }
        )

        change_request.apply!(actor: admin)

        latest = employee.employee_w4_elections.recent_first.first
        expect(latest).to have_attributes(
          source: "client_approved",
          filing_status: "married",
          withholding_exempt: false,
          exempt_tax_year: nil,
          nonresident_alien: false
        )
      end
    end

    it "produces a $0 income-tax paycheck while FICA continues and Box 1 wages stay unchanged after staff paper exempt entry" do
      allow($stdout).to receive(:puts)
      load Rails.root.join("db/seeds/tax_configs.rb")

      travel_to(Time.utc(2026, 6, 15, 2)) do
        pay_period = create(
          :pay_period,
          company: company,
          start_date: Date.new(2026, 6, 1),
          end_date: Date.new(2026, 6, 14),
          pay_date: Date.new(2026, 6, 19),
          status: "draft"
        )

        # Baseline non-exempt calculation
        baseline = pay_period.payroll_items.build(employee: employee, employment_type: "hourly", pay_rate: 30, hours_worked: 80)
        PayrollCalculator.for(employee, baseline).calculate
        expect(baseline.withholding_tax).to be_positive

        # Staff records an exempt paper Form W-4 through the API effective for this pay date
        post "/api/v1/admin/employees/#{employee.id}/w4_paper_entry",
          params: {
            w4_paper_entry: {
              received_on: "2026-06-12",
              w4_signed_on: "2026-06-11",
              w4_form_version: 2026,
              withholding_exempt: true,
              exempt_tax_year: 2026,
              w4_original_holder: "client_office",
              w4_original_location: "HR binder 2026",
              w4_effective_on: "2026-06-12",
              w4_change_reason: "Signed 2026 paper exempt W-4"
            }
          },
          headers: auth_headers(admin)

        expect(response).to have_http_status(:created)

        employee.reload
        employee.employee_w4_elections.reset
        exempt_item = pay_period.payroll_items.build(employee: employee, employment_type: "hourly", pay_rate: 30, hours_worked: 80)
        PayrollCalculator.for(employee, exempt_item).calculate

        expect(exempt_item.withholding_tax).to eq(0)
        expect(exempt_item.additional_withholding).to eq(0)
        expect(exempt_item.social_security_tax).to eq(baseline.social_security_tax)
        expect(exempt_item.social_security_tax).to be_positive
        expect(exempt_item.medicare_tax).to eq(baseline.medicare_tax)
        expect(exempt_item.medicare_tax).to be_positive
        expect(exempt_item.fit_taxable_wages).to eq(exempt_item.gross_pay)
        expect(exempt_item.fit_taxable_wages).to eq(baseline.fit_taxable_wages)
      end
    end
  end
end
