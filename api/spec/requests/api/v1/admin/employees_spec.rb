# frozen_string_literal: true

require "rails_helper"
require "support/log_capture"

RSpec.describe "Api::V1::Admin::Employees", type: :request do
  include LogCapture
  before { ensure_verified_test_tax_years(2024, 2025, 2026) }
  let!(:company) { create(:company) }
  let!(:department) { create(:department, company: company) }
  let!(:admin_user) do
    User.create!(
      company: company,
      email: "admin-#{company.id}@example.com",
      name: "Admin User",
      role: "admin",
      active: true
    )
  end
  let!(:accountant_user) do
    User.create!(
      company: company,
      email: "accountant-#{company.id}@example.com",
      name: "Accountant User",
      role: "accountant",
      active: true
    )
  end
  let(:client_user) do
    User.create!(company: company, email: "client-#{company.id}@example.com", name: "Client User", role: "client", active: true)
  end

  before do
    allow_any_instance_of(Api::V1::Admin::EmployeesController).to receive(:current_company_id).and_return(company.id)
    allow_any_instance_of(Api::V1::Admin::EmployeesController).to receive(:current_user).and_return(admin_user)
  end

  it "lists exactly the server-side affected regular runs for the selected status date" do
    worker = create(:employee, company: company)
    runs = %w[draft calculated approved].map do |status|
      run = create(:pay_period, company: company, status: status, start_date: "2026-11-16", end_date: "2026-11-30", pay_date: "2026-12-04")
      create(:payroll_item, company: company, employee: worker, pay_period: run)
      run
    end
    [ { run_purpose: "final" }, { run_purpose: "correction" }, { run_purpose: "adjustment" },
      { start_date: "2026-11-01", end_date: "2026-11-14", pay_date: "2026-11-18" }, { status: "committed" } ].each do |attributes|
      run = create(:pay_period, company: company, **attributes)
      create(:payroll_item, company: company, employee: worker, pay_period: run)
    end
    get "/api/v1/admin/employees/#{worker.id}", params: { status_effective_date: "2026-11-15" }
    expect(response).to have_http_status(:ok)
    expect(response.parsed_body.dig("data", "open_pay_runs").pluck("id")).to eq(runs.map(&:id))
    expect(response.parsed_body.dig("data", "open_pay_runs").pluck("action")).to eq(%w[remove remove remove])
    get "/api/v1/admin/employees/#{worker.id}", params: { status_effective_date: "2026-11-20" }
    expect(response.parsed_body.dig("data", "open_pay_runs").pluck("action")).to eq(%w[check check check])
  end

  it "saves an Address for SSA filing beside the stored address and refuses one over 22 characters" do
    employee = create(:employee, company: company, department: department, address_line1: "777 Pale San Vitores Road #305")
    path = "/api/v1/admin/employees/#{employee.id}"

    patch path, params: { employee: { ssa_address_line1: "777 Pale San Vitores Rd #305" } }, as: :json
    expect(response).to have_http_status(:unprocessable_entity)
    expect(response.parsed_body.dig("details", "ssa_address_line1")).to include(/22 characters or fewer/)

    patch path, params: { employee: { ssa_address_line1: " 777 PSV Rd  #305 " } }, as: :json
    expect(response).to have_http_status(:ok)
    expect(response.parsed_body.dig("data", "ssa_address_line1")).to eq("777 PSV Rd #305")
    expect(employee.reload).to have_attributes(address_line1: "777 Pale San Vitores Road #305", ssa_address_line1: "777 PSV Rd #305")
  end

  it "refuses a taxpayer ID in a direct staff address edit and saves a real address" do
    employee = create(:employee, company: company, department: department)
    path = "/api/v1/admin/employees/#{employee.id}"
    synthetic_tin = "00-0000771"

    log = capture_rails_log do
      patch path, params: { employee: { address_line2: synthetic_tin } }, as: :json
    end
    expect(response).to have_http_status(:unprocessable_entity)
    expect(response.parsed_body.dig("details", "address_line2")).to include(/taxpayer ID/)
    expect(employee.reload.address_line2).to be_nil
    expect(log).not_to include(synthetic_tin)

    patch path, params: { employee: { address_line2: "Suite 7", zip: "96910-1234" } }, as: :json
    expect(response).to have_http_status(:ok)
    expect(employee.reload).to have_attributes(address_line2: "Suite 7", zip: "96910-1234")
  end

  it "allows unrelated staff edits when an existing address contains a legacy identifier" do
    employee = create(:employee, company: company, department: department)
    employee.update_columns(address_line2: "000-00-0780")

    patch "/api/v1/admin/employees/#{employee.id}", params: { employee: { first_name: "Updated" } }, as: :json

    expect(response).to have_http_status(:ok)
    expect(employee.reload.first_name).to eq("Updated")
  end

  describe "editing incomplete existing employees" do
    it "saves a name and wage change without requiring missing SSN, hire date or address" do
      employee = create(:employee, company: company, department: department)
      employee.update_columns(ssn_encrypted: nil, hire_date: nil, address_line1: nil, city: nil, state: nil, zip: nil)

      patch "/api/v1/admin/employees/#{employee.id}", params: { employee: { first_name: "Updated", pay_rate: 27, compensation_revision: EmployeeCompensationChangeService.revision(employee.reload) } }

      expect(response).to have_http_status(:ok)
      expect(employee.reload).to have_attributes(first_name: "Updated", pay_rate: 27, ssn_encrypted: nil, hire_date: nil, address_line1: nil)
    end

    it "audits a name suffix change, which the W-2 e-file reports" do
      employee = create(:employee, company: company, department: department)

      patch "/api/v1/admin/employees/#{employee.id}", params: { employee: { name_suffix: "Jr." } }

      expect(response).to have_http_status(:ok)
      audit = AuditLog.where(action: "employees#update", record_id: employee.id).last
      expect(audit.metadata).to include("changed_fields" => include("name_suffix"), "after_values" => include("name_suffix" => employee.reload.name_suffix))
    end

    it "allows personal details to remain blank but still rejects a malformed supplied SSN" do
      employee = create(:employee, company: company, department: department)
      employee.update_columns(hire_date: nil, address_line1: nil, city: nil, state: nil, zip: nil)
      patch "/api/v1/admin/employees/#{employee.id}", params: { employee: { hire_date: "", address_line1: "", city: "", state: "", zip: "" } }
      expect(response).to have_http_status(:ok)
      patch "/api/v1/admin/employees/#{employee.id}", params: { employee: { ssn: "123", ssn_confirmation: "123" } }
      expect(response).to have_http_status(:unprocessable_entity)
      expect(response.parsed_body.to_s).to include("9 digits")
    end
  end

  describe "GET /api/v1/admin/employees" do
    context "with employees" do
      before do
        create_list(:employee, 3, company: company, department: department)
        create(:employee, company: company, status: "terminated")
      end

      it "returns paginated employees" do
        get "/api/v1/admin/employees", params: { company_id: company.id }

        expect(response).to have_http_status(:ok)
        json = response.parsed_body
        expect(json["data"].length).to eq(4)
        expect(json["meta"]).to include("current_page", "total_pages", "total_count", "per_page")
      end

      it "filters by status" do
        get "/api/v1/admin/employees", params: { company_id: company.id, status: "active" }

        expect(response).to have_http_status(:ok)
        json = response.parsed_body
        expect(json["data"].length).to eq(3)
        expect(json["data"].all? { |e| e["status"] == "active" }).to be true
      end

      it "uses pay-period eligibility for the payroll worksheet" do
        period = create(:pay_period, company: company, start_date: Date.new(2026, 9, 13), end_date: Date.new(2026, 9, 26), pay_date: Date.new(2026, 10, 2))
        future_hire = create(:employee, company: company, hire_date: Date.new(2027, 1, 1))
        recent_hire = create(:employee, company: company, hire_date: Date.new(2026, 9, 20))
        recently_terminated = create(:employee, company: company, status: "terminated", termination_date: Date.new(2026, 9, 18))

        get "/api/v1/admin/employees", params: { eligible_pay_period_id: period.id }

        expect(response).to have_http_status(:ok)
        employee_ids = response.parsed_body.fetch("data").pluck("id")
        expect(employee_ids).to include(recent_hire.id, recently_terminated.id)
        expect(employee_ids).not_to include(future_hire.id)
      end

      it "filters the migrated employee setup review queue" do
        review_employee = create(
          :employee,
          company:,
          configuration_source: "quickbooks_history",
          configuration_review_status: "needs_review",
          configuration_review_items: [
            { "code" => "time_off_setup_not_imported", "message" => "Review time off", "fields" => [] }
          ]
        )

        get "/api/v1/admin/employees", params: {
          company_id: company.id,
          configuration_review_status: "needs_review"
        }

        expect(response).to have_http_status(:ok)
        expect(response.parsed_body.fetch("data").pluck("id")).to eq([ review_employee.id ])
      end

      it "filters by department" do
        other_dept = create(:department, company: company)
        create(:employee, company: company, department: other_dept)

        get "/api/v1/admin/employees", params: { company_id: company.id, department_id: department.id }

        expect(response).to have_http_status(:ok)
        json = response.parsed_body
        expect(json["data"].length).to eq(3)
      end

      it "searches by name" do
        create(:employee, company: company, first_name: "Searchable", last_name: "Person")

        get "/api/v1/admin/employees", params: { company_id: company.id, search: "searchable" }

        expect(response).to have_http_status(:ok)
        json = response.parsed_body
        expect(json["data"].length).to eq(1)
        expect(json["data"].first["first_name"]).to eq("Searchable")
      end

      it "searches by full name across first and last name" do
        create(:employee, company: company, first_name: "Mindy", last_name: "Wilson")

        get "/api/v1/admin/employees", params: { company_id: company.id, search: "mindy wilson" }

        expect(response).to have_http_status(:ok)
        json = response.parsed_body
        expect(json["data"].length).to eq(1)
        expect(json["data"].first["first_name"]).to eq("Mindy")
        expect(json["data"].first["last_name"]).to eq("Wilson")
      end

      it "treats wildcard characters in search as literal input" do
        create(:employee, company: company, first_name: "100%Real", last_name: "Person")

        get "/api/v1/admin/employees", params: { company_id: company.id, search: "100%" }

        expect(response).to have_http_status(:ok)
        json = response.parsed_body
        expect(json["data"].length).to eq(1)
        expect(json["data"].first["first_name"]).to eq("100%Real")
      end

      it "paginates results" do
        get "/api/v1/admin/employees", params: { company_id: company.id, per_page: 2 }

        expect(response).to have_http_status(:ok)
        json = response.parsed_body
        expect(json["data"].length).to eq(2)
        expect(json["meta"]["total_pages"]).to eq(2)
        expect(json["meta"]["total_count"]).to eq(4)
      end

      it "sorts by pay rate descending" do
        create(:employee, company: company, department: department, first_name: "Low", last_name: "Rate", pay_rate: 10)
        create(:employee, company: company, department: department, first_name: "High", last_name: "Rate", pay_rate: 25)

        get "/api/v1/admin/employees", params: {
          company_id: company.id,
          sort_by: "rate",
          sort_direction: "desc"
        }

        expect(response).to have_http_status(:ok)
        json = response.parsed_body
        expect(json["data"].first["pay_rate"].to_f).to eq(25.0)
      end

      it "sorts by department name ascending" do
        alpha_department = create(:department, company: company, name: "Alpha")
        beta_department = create(:department, company: company, name: "Beta")
        create(:employee, company: company, department: beta_department, first_name: "Beta", last_name: "Employee")
        create(:employee, company: company, department: alpha_department, first_name: "Alpha", last_name: "Employee")

        get "/api/v1/admin/employees", params: {
          company_id: company.id,
          sort_by: "department",
          sort_direction: "asc"
        }

        expect(response).to have_http_status(:ok)
        json = response.parsed_body
        sorted_names = json["data"]
          .select { |employee| employee["last_name"] == "Employee" }
          .map { |employee| employee["first_name"] }

        expect(sorted_names).to eq(%w[Alpha Beta])
      end
    end

    context "with no employees" do
      it "returns empty array" do
        get "/api/v1/admin/employees", params: { company_id: company.id }

        expect(response).to have_http_status(:ok)
        json = response.parsed_body
        expect(json["data"]).to eq([])
        expect(json["meta"]["total_count"]).to eq(0)
      end
    end
  end

  describe "GET /api/v1/admin/employees/:id" do
    let!(:employee) do
      create(:employee,
        company: company,
        department: department,
        ssn_encrypted: "123-45-6789",
        job_title: "Payroll Specialist")
    end

    it "returns the employee" do
      get "/api/v1/admin/employees/#{employee.id}"

      expect(response).to have_http_status(:ok)
      json = response.parsed_body
      expect(json["data"]["id"]).to eq(employee.id)
      expect(json["data"]["first_name"]).to eq(employee.first_name)
      expect(json["data"]["job_title"]).to eq("Payroll Specialist")
    end

    it "includes SSN last 4 digits only" do
      get "/api/v1/admin/employees/#{employee.id}"

      json = response.parsed_body
      expect(json["data"]["ssn_last_four"]).to eq("6789")
      expect(json["data"]).not_to have_key("ssn_encrypted")
    end

    it "includes department info" do
      get "/api/v1/admin/employees/#{employee.id}"

      json = response.parsed_body
      expect(json["data"]["department"]).to include("id" => department.id, "name" => department.name)
    end

    it "includes the current, upcoming, and immutable retirement election history" do
      current = employee.employee_retirement_elections.create!(
        company: company,
        effective_on: Date.current - 30,
        participating: true,
        traditional_rate: 0.05,
        source: "staff",
        reason: "Initial signed election"
      )
      upcoming = employee.employee_retirement_elections.create!(
        company: company,
        effective_on: Date.current + 15,
        participating: true,
        traditional_rate: 0.07,
        source: "staff",
        reason: "Signed increase"
      )

      get "/api/v1/admin/employees/#{employee.id}"

      data = response.parsed_body.fetch("data")
      expect(data.dig("current_retirement_election", "id")).to eq(current.id)
      expect(data.dig("upcoming_retirement_election", "id")).to eq(upcoming.id)
      expect(data.fetch("retirement_elections").map { |row| row.fetch("id") }).to eq([ upcoming.id, current.id ])
    end

    it "returns 404 for non-existent employee" do
      get "/api/v1/admin/employees/99999"

      expect(response).to have_http_status(:not_found)
      json = response.parsed_body
      expect(json["error"]).to eq("Employee not found")
    end

    it "returns 404 for employee in another company" do
      other_company = create(:company)
      other_employee = create(:employee, company: other_company)

      get "/api/v1/admin/employees/#{other_employee.id}"

      expect(response).to have_http_status(:not_found)
    end
  end

  describe "POST /api/v1/admin/employees/:id/resolve_configuration_review_item" do
    let!(:employee) do
      create(
        :employee,
        company:,
        configuration_source: "quickbooks_history",
        configuration_review_status: "needs_review",
        configuration_review_items: [
          { "code" => "time_off_setup_not_imported", "message" => "Review time off", "fields" => [] }
        ]
      )
    end

    it "lets assigned Cornerstone accountants document and finish an imported setup review" do
      allow_any_instance_of(Api::V1::Admin::EmployeesController).to receive(:current_user).and_return(accountant_user)

      post "/api/v1/admin/employees/#{employee.id}/resolve_configuration_review_item", params: {
        code: "time_off_setup_not_imported",
        resolution_note: "Employer confirmed this balance is not carried into payroll.",
        acknowledgement: EmployeeConfigurationReviewService::ACKNOWLEDGEMENT
      }

      expect(response).to have_http_status(:ok)
      expect(response.parsed_body.dig("data", "configuration_review_status")).to eq("complete")
      expect(response.parsed_body.dig("data", "configuration_review_resolutions", 0)).to include(
        "item_code" => "time_off_setup_not_imported",
        "reviewed_by_name" => accountant_user.name
      )
    end

    it "does not accept a resolution without a documented review" do
      allow_any_instance_of(Api::V1::Admin::EmployeesController).to receive(:current_user).and_return(accountant_user)

      post "/api/v1/admin/employees/#{employee.id}/resolve_configuration_review_item", params: {
        code: "time_off_setup_not_imported",
        resolution_note: "",
        acknowledgement: EmployeeConfigurationReviewService::ACKNOWLEDGEMENT
      }

      expect(response).to have_http_status(:unprocessable_entity)
      expect(response.parsed_body.fetch("error")).to eq("Document what was verified or corrected")
      expect(employee.reload.configuration_review_status).to eq("needs_review")
    end

    it "returns the retained source and effective date for a certified setup item" do
      allow_any_instance_of(Api::V1::Admin::EmployeesController).to receive(:current_user).and_return(accountant_user)
      employee.update!(configuration_review_items: [ {
        "code" => "certify_employee_profile",
        "message" => "Certify employee profile",
        "fields" => %w[hire_date pay_rate]
      } ])

      post "/api/v1/admin/employees/#{employee.id}/resolve_configuration_review_item", params: {
        code: "certify_employee_profile",
        resolution_note: "Matched the current signed employee record.",
        source_reference: "Signed employee profile dated 09/01/2026",
        effective_on: "2026-09-01",
        acknowledgement: EmployeeConfigurationReviewService::ACKNOWLEDGEMENT
      }

      expect(response).to have_http_status(:ok)
      expect(response.parsed_body.dig("data", "configuration_review_resolutions", 0)).to include(
        "source_reference" => "Signed employee profile dated 09/01/2026",
        "effective_on" => "2026-09-01"
      )
    end

    it "returns forbidden without changing review evidence for an unauthorized actor" do
      inactive_accountant = create(
        :user,
        company:,
        organization: company.organization,
        role: "accountant",
        active: false
      )
      allow_any_instance_of(Api::V1::Admin::EmployeesController).to receive(:current_user).and_return(inactive_accountant)
      original_items = employee.configuration_review_items.deep_dup

      expect do
        post "/api/v1/admin/employees/#{employee.id}/resolve_configuration_review_item", params: {
          code: "time_off_setup_not_imported",
          resolution_note: "Attempted client review.",
          acknowledgement: EmployeeConfigurationReviewService::ACKNOWLEDGEMENT
        }
      end.not_to change(EmployeeConfigurationReviewResolution, :count)

      expect(response).to have_http_status(:forbidden)
      expect(response.parsed_body).to eq("error" => "Cornerstone payroll access is required")
      expect(employee.reload.configuration_review_items).to eq(original_items)
      expect(employee.configuration_review_status).to eq("needs_review")
    end
  end

  describe "POST /api/v1/admin/employees" do
    let(:valid_params) do
      {
        employee: {
          first_name: "John",
          last_name: "Doe",
          job_title: "Controller",
          email: "john.doe@example.com",
          ssn: "123-45-6789",
          ssn_confirmation: "123-45-6789",
          hire_date: "2024-01-15",
          w4_effective_on: "2024-01-15",
          date_of_birth: "1990-05-20",
          employment_type: "hourly",
          pay_rate: 15.00,
          filing_status: "single",
          allowances: 1,
          department_id: department.id,
          company_id: company.id,
          address_line1: "123 Test St",
          city: "Barrigada",
          state: "GU",
          zip: "96913"
        }
      }
    end

    context "with valid params" do
      it "creates an employee" do
        expect {
          post "/api/v1/admin/employees", params: valid_params
        }.to change(Employee, :count).by(1)

        expect(response).to have_http_status(:created)
        json = response.parsed_body
        expect(json["data"]["first_name"]).to eq("John")
        expect(json["data"]["last_name"]).to eq("Doe")
        expect(json["data"]["job_title"]).to eq("Controller")
        expect(json["data"]["email"]).to eq("john.doe@example.com")
        expect(Employee.last.employee_document_requirements.pluck(:requirement_type)).to contain_exactly(
          "identity_and_work_authorization",
          "withholding_election"
        )
        expect(json["data"]["document_readiness"]).to include(
          "total" => 2,
          "required" => 2,
          "satisfied" => 0,
          "ready_for_payroll" => false
        )
      end

      it "routes recurring components to typed payroll fields during creation" do
        params_with_legacy_component = valid_params.deep_dup
        params_with_legacy_component[:employee][:default_custom_earnings] = [
          { label: "Chief Stipend", amount: "125.55" }
        ]

        expect {
          post "/api/v1/admin/employees", params: params_with_legacy_component
        }.not_to change(Employee, :count)

        expect(response).to have_http_status(:unprocessable_content)
        expect(response.parsed_body.dig("details", "payroll_components", 0)).to include("Assigned Payroll Fields")
      end

      it "encrypts SSN and returns only last 4" do
        post "/api/v1/admin/employees", params: valid_params

        json = response.parsed_body
        expect(json["data"]["ssn_last_four"]).to eq("6789")
        expect(json["data"]).not_to have_key("ssn")
        expect(json["data"]).not_to have_key("ssn_encrypted")

        employee = Employee.last
        expect(employee.ssn_encrypted).to eq("123-45-6789")
      end

      it "records the created employee id in the audit log" do
        expect {
          post "/api/v1/admin/employees", params: valid_params
        }.to change(AuditLog, :count).by(1)

        log = AuditLog.last
        expect(log.action).to eq("employees#create")
        expect(log.record_id.to_s).to eq(Employee.last.id.to_s)
      end

      it "rejects a W-2 employee when filing address fields are missing" do
        params_without_address = valid_params.deep_dup
        params_without_address[:employee].merge!(address_line1: "", city: "", state: "", zip: "")

        expect {
          post "/api/v1/admin/employees", params: params_without_address
        }.not_to change(Employee, :count)

        expect(response).to have_http_status(:unprocessable_entity)
        expect(response.parsed_body.fetch("details").keys).to include(
          "address_line1", "city", "state", "zip"
        )
      end

      it "rejects a department from another company" do
        other_department = create(:department, company: create(:company))
        cross_company_params = valid_params.deep_dup
        cross_company_params[:employee][:department_id] = other_department.id

        expect {
          post "/api/v1/admin/employees", params: cross_company_params
        }.not_to change(Employee, :count)

        expect(response).to have_http_status(:unprocessable_entity)
        expect(JSON.parse(response.body).dig("details", "department_id")).to include("does not belong to this company")
      end

      it "creates a salaried employee with a multi-million-dollar annual rate" do
        salary_params = valid_params.deep_dup
        salary_params[:employee].merge!(
          employment_type: "salary",
          salary_type: "annual",
          pay_frequency: "biweekly",
          pay_rate: 5_460_000
        )

        post "/api/v1/admin/employees", params: salary_params

        expect(response).to have_http_status(:created)
        expect(Employee.last.pay_rate).to eq(5_460_000)
      end

      it "creates a business contractor with legal name and EIN instead of SSN" do
        contractor_params = valid_params.deep_dup
        contractor_params[:employee].merge!(
          employment_type: "contractor",
          contractor_type: "business",
          contractor_pay_type: "flat_fee",
          business_name: "AIRE Services LLC",
          contractor_ein: "12-3456789",
          ssn: "",
          ssn_confirmation: ""
        )

        post "/api/v1/admin/employees", params: contractor_params

        expect(response).to have_http_status(:created)
        expect(Employee.last).to have_attributes(
          contractor_type: "business",
          business_name: "AIRE Services LLC",
          contractor_ein: "12-3456789",
          ssn_encrypted: nil
        )
      end
    end

    context "with invalid params" do
      it "rejects a missing SSN confirmation" do
        invalid_params = valid_params.deep_dup
        invalid_params[:employee].delete(:ssn_confirmation)

        post "/api/v1/admin/employees", params: invalid_params

        expect(response).to have_http_status(:unprocessable_entity)
        expect(response.parsed_body.dig("details", "ssn_confirmation")).to include("can't be blank")
      end

      it "rejects an SSN confirmation that does not match" do
        invalid_params = valid_params.deep_dup
        invalid_params[:employee][:ssn_confirmation] = "987-65-4321"

        post "/api/v1/admin/employees", params: invalid_params

        expect(response).to have_http_status(:unprocessable_entity)
        expect(response.parsed_body.dig("details", "ssn_confirmation")).to include("does not match Social Security Number")
      end

      it "returns errors for missing required fields" do
        post "/api/v1/admin/employees", params: { employee: { first_name: "" } }

        expect(response).to have_http_status(:unprocessable_entity)
        json = response.parsed_body
        expect(json["error"]).to eq("Validation failed")
        expect(json["details"]).to have_key("first_name")
      end

      it "returns error for invalid employment type" do
        invalid_params = valid_params.deep_dup
        invalid_params[:employee][:employment_type] = "invalid"

        post "/api/v1/admin/employees", params: invalid_params

        expect(response).to have_http_status(:unprocessable_entity)
        json = response.parsed_body
        expect(json["details"]).to have_key("employment_type")
      end

      it "returns error for negative pay rate" do
        invalid_params = valid_params.deep_dup
        invalid_params[:employee][:pay_rate] = -10

        post "/api/v1/admin/employees", params: invalid_params

        expect(response).to have_http_status(:unprocessable_entity)
        json = response.parsed_body
        expect(json["details"]).to have_key("pay_rate")
      end
    end

    it "allows accountants to create employees for their assigned client scope" do
      allow_any_instance_of(Api::V1::Admin::EmployeesController).to receive(:current_user).and_return(accountant_user)

      expect {
        post "/api/v1/admin/employees", params: valid_params
      }.to change(Employee, :count).by(1)

      expect(response).to have_http_status(:created)
    end
  end

  describe "a contractor's taxpayer ID already on another contractor record" do
    let(:contractor_params) do
      {
        employee: {
          first_name: "Sample", last_name: "Contractor", email: "sample.contractor@example.com",
          ssn: "100-70-9911", ssn_confirmation: "100-70-9911", hire_date: "2024-01-15",
          employment_type: "contractor", contractor_type: "individual", contractor_pay_type: "flat_fee", pay_rate: 500,
          department_id: department.id, address_line1: "123 Test St", city: "Barrigada", state: "GU", zip: "96913"
        }
      }
    end

    it "refuses a second contractor with the same SSN, naming the existing record and never the SSN" do
      existing = create(:employee, :contractor, company: company, first_name: "Sample", last_name: "Contractor",
        ssn_encrypted: "100709911", contractor_ein: nil, status: "inactive")

      expect { post "/api/v1/admin/employees", params: contractor_params }.not_to change(Employee, :count)

      expect(response).to have_http_status(:unprocessable_content)
      message = response.parsed_body.dig("details", "ssn", 0)
      expect(message).to eq("This taxpayer ID is already on file for Sample Contractor (inactive, record ##{existing.id}). " \
        "Open that record instead, or correct the taxpayer ID.")
      expect(response.body).not_to include("100-70-9911", "100709911")
    end

    it "refuses an EIN another business contractor has, and still allows a W-2 record with that SSN" do
      create(:employee, company: company, first_name: "Same", last_name: "Person", ssn_encrypted: "100-70-9911")
      post "/api/v1/admin/employees", params: contractor_params
      expect(response).to have_http_status(:created)

      other = create(:employee, :business_contractor, company: company, contractor_ein: "98-0000917")
      business = contractor_params.deep_dup
      business[:employee].merge!(first_name: "Second", contractor_type: "business", business_name: "Synthetic Works LLC",
        contractor_ein: "980000917", ssn: "", ssn_confirmation: "")
      post "/api/v1/admin/employees", params: business
      expect(response).to have_http_status(:unprocessable_content)
      expect(response.parsed_body.dig("details", "contractor_ein", 0)).to include("record ##{other.id}")
    end

    it "refuses changing a contractor's SSN to another contractor's, and leaves other edits alone" do
      first = create(:employee, :contractor, company: company, ssn_encrypted: "100-70-9921", contractor_ein: nil)
      second = create(:employee, :contractor, company: company, ssn_encrypted: "100-70-9922", contractor_ein: nil)

      patch "/api/v1/admin/employees/#{second.id}", params: { employee: { ssn: "100-70-9921", ssn_confirmation: "100-70-9921" } }
      expect(response).to have_http_status(:unprocessable_content)
      expect(response.parsed_body.dig("details", "ssn", 0)).to include("record ##{first.id}")
      expect(second.reload.ssn_digits).to eq("100709922")

      # Records that already share one (from before this check) can still be edited otherwise.
      second.update_columns(ssn_encrypted: Employee.find(first.id).ssn_encrypted)
      patch "/api/v1/admin/employees/#{second.id}", params: { employee: { job_title: "Synthetic title" } }
      expect(response).to have_http_status(:ok), response.body
    end
  end

  describe "GET /api/v1/admin/employees as accountant" do
    it "still allows read access" do
      allow_any_instance_of(Api::V1::Admin::EmployeesController).to receive(:current_user).and_return(accountant_user)

      get "/api/v1/admin/employees"

      expect(response).to have_http_status(:ok)
    end
  end

  describe "PATCH /api/v1/admin/employees/:id" do
    let!(:employee) { create(:employee, company: company, department: department, first_name: "Original") }

    it "uses the same tax ID masking as GET for staff verification fixes" do
      contractor = create(:employee, :business_contractor, company: company, department: department,
        business_name: "Synthetic Contracting LLC", contractor_ein: "98-0000913")
      employee.update!(ssn_encrypted: "900-70-1234")

      [ [ employee, "ssn_last_four", "1234" ], [ contractor, "contractor_ein_last_four", "0913" ] ].each do |worker, key, digits|
        patch "/api/v1/admin/employees/#{worker.id}", params: {
          mask_tax_ids: true, employee: { first_name: "Corrected" }
        }, as: :json

        expect(response).to have_http_status(:ok)
        data = response.parsed_body.fetch("data")
        expect(data).to include(key => digits, "first_name" => "Corrected")
        expect(data.keys).not_to include("ssn", "ssn_encrypted", "contractor_ein", "bank_account_number_encrypted", "bank_routing_number_encrypted")
        expect(worker.reload.first_name).to eq("Corrected")
      end
    end

    it "omits contractor_ein on a contact_revision_conflict when tax ID masking is requested" do
      contractor = create(:employee, :business_contractor, company: company, department: department,
        business_name: "Synthetic Contracting LLC", contractor_ein: "98-0000913", email: "contractor.old@example.net")
      opened_revision = contractor.contact_revision
      contractor.update_columns(email: "coworker.set@example.net", updated_at: contractor.updated_at + 2.seconds)

      patch "/api/v1/admin/employees/#{contractor.id}", params: {
        mask_tax_ids: true,
        row_revision: opened_revision,
        baseline_values: { email: "contractor.old@example.net" },
        employee: { email: "contractor.new@example.net" }
      }, as: :json

      expect(response).to have_http_status(:conflict), response.body
      expect(response.parsed_body).to include("code" => "contact_revision_conflict", "conflicting_fields" => [ "email" ])
      data = response.parsed_body.fetch("data")
      expect(data).to include("contractor_ein_last_four" => "0913", "email" => "coworker.set@example.net")
      expect(data.keys).not_to include("contractor_ein", "ssn", "ssn_encrypted", "bank_account_number_encrypted", "bank_routing_number_encrypted")
    end

    it "rejects a stale unbaselined job title even when the address baseline matches" do
      employee.update!(address_line1: "100 Original Way", city: "Hagatna", state: "GU", zip: "96910", job_title: "Clerk")
      opened_revision = employee.contact_revision
      employee.update_columns(job_title: "Supervisor", updated_at: employee.updated_at + 2.seconds)

      patch "/api/v1/admin/employees/#{employee.id}", params: {
        row_revision: opened_revision,
        baseline_values: { address_line1: "100 Original Way" },
        employee: { address_line1: "200 Form Way", job_title: "Clerk" }
      }, as: :json

      expect(response).to have_http_status(:conflict)
      expect(response.parsed_body).to include(
        "code" => "contact_revision_conflict",
        "conflicting_fields" => contain_exactly("address_line1", "job_title")
      )
      expect(employee.reload).to have_attributes(address_line1: "100 Original Way", job_title: "Supervisor")
    end

    it "returns 409 contact_revision_conflict when a full-form save sends a stale address baseline" do
      employee.update!(address_line1: "100 Original Way", city: "Hagatna", state: "GU", zip: "96910", job_title: "Clerk")
      opened_revision = employee.contact_revision
      employee.update_columns(address_line1: "300 Coworker Way", updated_at: employee.updated_at + 2.seconds)

      patch "/api/v1/admin/employees/#{employee.id}", params: {
        row_revision: opened_revision,
        baseline_values: { address_line1: "100 Original Way", job_title: "Clerk" },
        employee: { address_line1: "200 Form Way", job_title: "Lead Clerk" }
      }, as: :json

      expect(response).to have_http_status(:conflict), response.body
      body = response.parsed_body
      expect(body).to include(
        "code" => "contact_revision_conflict",
        "conflicting_fields" => [ "address_line1" ],
        "contact_revision" => employee.reload.contact_revision
      )
      expect(body.dig("data", "address_line1")).to eq("300 Coworker Way")
      expect(body.fetch("data")).not_to have_key("ssn")
      expect(employee).to have_attributes(address_line1: "300 Coworker Way", job_title: "Clerk")
    end

    it "merges a full-form address edit when a coworker changed an unrelated field" do
      employee.update!(address_line1: "100 Original Way", city: "Hagatna", state: "GU", zip: "96910", phone: "+16715550100", job_title: "Clerk")
      opened_revision = employee.contact_revision
      employee.update_columns(phone: "+16715550199", city: "Tamuning", updated_at: employee.updated_at + 2.seconds)

      patch "/api/v1/admin/employees/#{employee.id}", params: {
        row_revision: opened_revision,
        baseline_values: { address_line1: "100 Original Way", job_title: "Clerk" },
        employee: { address_line1: "200 Form Way", job_title: "Lead Clerk" }
      }, as: :json

      expect(response).to have_http_status(:ok), response.body
      expect(employee.reload).to have_attributes(
        address_line1: "200 Form Way",
        city: "Tamuning",
        phone: "+16715550199",
        job_title: "Lead Clerk"
      )
    end

    it "persists a correction without requiring the missing payroll setup of a gated hire" do
      incomplete = create(:employee, company: company, department: department, first_name: "Synthetic",
        readiness_gate_enforced: true, pay_rate: 0, ssn_encrypted: nil, hire_date: nil, w4_effective_on: nil)

      patch "/api/v1/admin/employees/#{incomplete.id}", params: {
        mask_tax_ids: true, employee: { first_name: "Corrected" }
      }, as: :json

      expect(response).to have_http_status(:ok)
      expect(incomplete.reload).to have_attributes(first_name: "Corrected", readiness_gate_enforced: true,
        pay_rate: 0, w4_effective_on: nil, ssn_encrypted: nil)
    end

    context "with valid params" do
      it "updates the employee" do
        patch "/api/v1/admin/employees/#{employee.id}", params: {
          employee: { first_name: "Updated" }
        }

        expect(response).to have_http_status(:ok)
        json = response.parsed_body
        expect(json["data"]["first_name"]).to eq("Updated")
        expect(employee.reload.first_name).to eq("Updated")

        audit = AuditLog.find_by!(action: "employees#update", record_id: employee.id)
        expect(audit.subject_name).to include("Updated")
        expect(audit.metadata.fetch("before_values")).to include("first_name" => "Original")
        expect(audit.metadata.fetch("after_values")).to include("first_name" => "Updated")
      end

      it "updates pay rate" do
        patch "/api/v1/admin/employees/#{employee.id}", params: {
          employee: { pay_rate: 25.00, compensation_revision: EmployeeCompensationChangeService.revision(employee.reload) }
        }

        expect(response).to have_http_status(:ok)
        expect(employee.reload.pay_rate).to eq(25.00)
      end

      it "records a verified payroll delivery method on the employee profile" do
        patch "/api/v1/admin/employees/#{employee.id}", params: {
          employee: { payment_delivery_method: "direct_deposit" }
        }

        expect(response).to have_http_status(:ok)
        expect(employee.reload.payment_delivery_method).to eq("direct_deposit")
        expect(response.parsed_body.dig("data", "payment_delivery_method")).to eq("direct_deposit")
      end

      it "preserves existing inherited payroll and audits other profile edits alongside a future default change" do
        period = create(:pay_period, company: company, status: "calculated")
        item = create(:payroll_item, company: company, pay_period: period, employee: employee,
          payment_delivery_method: nil, net_pay: 500)
        old_review = PayrollReview::RevisionService.new(pay_period: period).issue!
        period.update!(status: "approved", approved_at: Time.current)
        patch "/api/v1/admin/employees/#{employee.id}", params: {
          employee: { payment_delivery_method: "direct_deposit", first_name: "Updated" }
        }
        expect(response).to have_http_status(:ok)
        expect(item.reload.payment_delivery_method).to eq("paper_check")
        expect(old_review.reload).to be_superseded
        expect(response.parsed_body.dig("payment_method_review", "reapproval_pay_period_ids")).to eq([ period.id ])
        audit = AuditLog.where(action: "employees#update", record_id: employee.id.to_s).last
        expect(audit.metadata.fetch("after_values")).to include(
          "first_name" => "Updated", "payment_delivery_method" => "direct_deposit"
        )
      end

      it "requires an explicit effective date for the first election on update" do
        expect {
          patch "/api/v1/admin/employees/#{employee.id}", params: {
            employee: { filing_status: "married" }
          }
        }.not_to change(EmployeeW4Election, :count)

        expect(response).to have_http_status(:unprocessable_content)
        expect(response.parsed_body.dig("details", "w4_effective_on")).to include(
          "Enter an effective date for the first W-4 election."
        )
        expect(employee.reload.filing_status).to eq("single")
      end

      it "rejects a first election effective before the signature" do
        expect {
          patch "/api/v1/admin/employees/#{employee.id}", params: {
            employee: { filing_status: "married", w4_effective_on: "2024-06-01", w4_signed_on: "2024-06-10" }
          }
        }.not_to change(EmployeeW4Election, :count)

        expect(response).to have_http_status(:unprocessable_content)
        expect(response.parsed_body.dig("details", "w4_effective_on")).to include(
          "Set the effective date on or after the date the W-4 was signed."
        )
        expect(employee.reload.filing_status).to eq("single")
      end

      it "appends effective-dated W-4 history while leaving the prior election intact" do
        EmployeeW4ElectionChangeService.new(
          employee: employee,
          attributes: EmployeeW4Election::PROFILE_ATTRIBUTES.index_with { |attribute| employee.public_send(attribute) }
            .merge(w4_effective_on: Date.new(2024, 1, 1)),
          actor: admin_user,
          source: "employee_creation",
          reason: "Initial W-4"
        ).call!

        patch "/api/v1/admin/employees/#{employee.id}", params: {
          employee: {
            filing_status: "married",
            w4_effective_on: "2026-10-01",
            w4_change_reason: "New signed W-4 received"
          }
        }

        expect(response).to have_http_status(:ok)
        expect(employee.employee_w4_elections.count).to eq(2)
        employee.employee_w4_elections.reload
        expect(employee.w4_election_on(Date.new(2026, 9, 30)).filing_status).to eq("single")
        expect(employee.w4_election_on(Date.new(2026, 10, 1)).filing_status).to eq("married")
        expect(response.parsed_body.dig("data", "w4_elections").length).to eq(2)
      end

      it "rejects an unexplained W-4 change" do
        EmployeeW4ElectionChangeService.new(
          employee: employee,
          attributes: EmployeeW4Election::PROFILE_ATTRIBUTES.index_with { |attribute| employee.public_send(attribute) }
            .merge(w4_effective_on: Date.new(2024, 1, 1)),
          actor: admin_user,
          source: "employee_creation",
          reason: "Initial W-4"
        ).call!

        expect {
          patch "/api/v1/admin/employees/#{employee.id}", params: {
            employee: { filing_status: "married", w4_effective_on: "2026-10-01" }
          }
        }.not_to change(EmployeeW4Election, :count)

        expect(response).to have_http_status(:unprocessable_content)
        expect(response.parsed_body.dig("details", "w4_change_reason").join).to match(/explain/i)
        expect(employee.reload.filing_status).to eq("single")
      end

      it "updates and returns the employee job title" do
        patch "/api/v1/admin/employees/#{employee.id}", params: {
          employee: { job_title: "Senior Payroll Specialist" }
        }

        expect(response).to have_http_status(:ok)
        expect(response.parsed_body.dig("data", "job_title")).to eq("Senior Payroll Specialist")
        expect(employee.reload.job_title).to eq("Senior Payroll Specialist")
      end

      it "records an SSN-only update as a redacted audit change" do
        employee.update!(ssn_encrypted: "123-45-6789")

        patch "/api/v1/admin/employees/#{employee.id}", params: {
          employee: {
            ssn: "987-65-4321",
            ssn_confirmation: "987-65-4321"
          }
        }

        expect(response).to have_http_status(:ok)
        audit = AuditLog.where(action: "employees#update", record_id: employee.id).last
        expect(audit.metadata).to include(
          "changed_fields" => [ "ssn" ],
          "redacted_fields" => [ "ssn" ]
        )
        expect(audit.metadata).not_to have_key("before_values")
        expect(audit.metadata).not_to have_key("after_values")
      end

      it "allows changing between hourly and salary within W-2 treatment" do
        patch "/api/v1/admin/employees/#{employee.id}", params: {
          employee: { employment_type: "salary", salary_type: "annual", pay_rate: 52_000, compensation_revision: EmployeeCompensationChangeService.revision(employee.reload) }
        }

        expect(response).to have_http_status(:ok)
        expect(employee.reload).to have_attributes(employment_type: "salary", pay_rate: 52_000.to_d)
      end

      it "routes new recurring earnings to typed payroll fields" do
        patch "/api/v1/admin/employees/#{employee.id}", params: {
          employee: {
            default_custom_earnings: [
              { label: "Chief Stipend", amount: "125.55" }
            ]
          }
        }

        expect(response).to have_http_status(:unprocessable_content)
        expect(response.parsed_body.dig("details", "payroll_components", 0)).to include("Assigned Payroll Fields")
        expect(employee.reload.default_custom_earnings).to be_empty
      end

      it "saves a verified hire date with unchanged unformatted imported SSN and preserves address review" do
        review_items = [
          { "code" => "verify_hire_date", "message" => "Verify hire date", "fields" => [ "hire_date" ] },
          { "code" => "employee_address_missing", "message" => "Verify address", "fields" => %w[address_line1 city state zip] }
        ]
        # Seed a retained import snapshot, rather than clearing a completed profile through an edit.
        employee.update_columns(configuration_source: "quickbooks_history", configuration_review_status: "needs_review",
          configuration_review_items: review_items, ssn_encrypted: "000000001", hire_date: nil,
          address_line1: nil, city: nil, state: nil, zip: nil)
        original_rate = employee.pay_rate
        patch "/api/v1/admin/employees/#{employee.id}", params: {
          employee: { hire_date: "2025-05-28", ssn: "000-00-0001" }
        }

        expect(response).to have_http_status(:ok)
        expect(employee.reload.hire_date).to eq(Date.new(2025, 5, 28))
        expect(employee.configuration_review_items).to eq(review_items)
        expect(employee.configuration_review_status).to eq("needs_review")
        expect(employee.address_line1).to be_nil
        expect(employee.pay_rate).to eq(original_rate)
      end

      it "still requires confirmation for a genuine identifier change" do
        patch "/api/v1/admin/employees/#{employee.id}", params: { employee: { ssn: "000-00-0099" } }

        expect(response).to have_http_status(:unprocessable_entity)
        expect(response.parsed_body.dig("details", "ssn_confirmation")).to include("can't be blank")
      end

      it "rejects an implausible hire year without saving other submitted changes" do
        original_name = employee.first_name
        patch "/api/v1/admin/employees/#{employee.id}", params: {
          employee: { hire_date: "0006-04-20", first_name: "Changed" }
        }

        expect(response).to have_http_status(:unprocessable_entity)
        expect(response.parsed_body.dig("details", "hire_date")).to include("must have a year between 1900 and next year")
        expect(employee.reload.first_name).to eq(original_name)
      end

      it "saves ordinary edits while legacy filing details are outstanding" do
        employee.update_columns(address_line1: nil, city: nil, state: nil, zip: nil)

        patch "/api/v1/admin/employees/#{employee.id}", params: {
          employee: { first_name: "No Address Yet" }
        }

        expect(response).to have_http_status(:ok)
        expect(employee.reload.first_name).to eq("No Address Yet")
        expect(employee.address_line1).to be_nil
      end
    end

    context "with invalid params" do
      it "rejects a department from another company without changing the employee" do
        original_department_id = employee.department_id
        other_department = create(:department, company: create(:company))

        patch "/api/v1/admin/employees/#{employee.id}", params: {
          employee: { department_id: other_department.id }
        }

        expect(response).to have_http_status(:unprocessable_entity)
        expect(JSON.parse(response.body).dig("details", "department_id")).to include("does not belong to this company")
        expect(employee.reload.department_id).to eq(original_department_id)
      end

      it "rejects an in-place W-2 to 1099 change" do
        patch "/api/v1/admin/employees/#{employee.id}", params: {
          employee: {
            employment_type: "contractor",
            contractor_type: "individual",
            contractor_pay_type: "flat_fee",
            compensation_revision: EmployeeCompensationChangeService.revision(employee)
          }
        }

        expect(response).to have_http_status(:unprocessable_entity)
        expect(response.parsed_body.dig("details", "employment_type")).to include(
          "cannot change between W-2 and 1099 in place; create a new worker record"
        )
        expect(employee.reload.employment_type).to eq("hourly")
      end

      it "rejects an invalid replacement SSN even when its confirmation matches" do
        patch "/api/v1/admin/employees/#{employee.id}", params: {
          employee: {
            ssn: "123-45-67",
            ssn_confirmation: "123-45-67"
          }
        }

        expect(response).to have_http_status(:unprocessable_entity)
        expect(response.parsed_body.dig("details", "ssn")).to include("must contain exactly 9 digits")
      end

      it "returns validation errors" do
        patch "/api/v1/admin/employees/#{employee.id}", params: {
          employee: { pay_rate: -5, compensation_revision: EmployeeCompensationChangeService.revision(employee.reload) }
        }

        expect(response).to have_http_status(:unprocessable_entity)
        json = response.parsed_body
        expect(json["details"]).to have_key("pay_rate")
      end
    end

    it "allows accountants to update employees" do
      allow_any_instance_of(Api::V1::Admin::EmployeesController).to receive(:current_user).and_return(accountant_user)

      patch "/api/v1/admin/employees/#{employee.id}", params: {
        employee: { first_name: "Accountant Updated" }
      }

      expect(response).to have_http_status(:ok)
      expect(employee.reload.first_name).to eq("Accountant Updated")
    end
  end

  describe "POST /api/v1/admin/employees/:id/transition_tax_classification" do
    let!(:contractor) do
      create(:employee, :contractor,
        company: company,
        first_name: "Transition",
        last_name: "Worker",
        ssn_encrypted: "123-45-6789",
        hire_date: Date.new(2024, 1, 1),
        address_line1: "123 Marine Corps Dr",
        city: "Hagatna",
        state: "GU",
        zip: "96910")
    end
    let(:transition_params) do
      {
        transition: {
          employment_type: "hourly",
          effective_date: Date.current.iso8601,
          reason: "Worker begins W-2 employment",
          pay_rate: 9.25,
          pay_frequency: "semimonthly",
          filing_status: "single",
          ssn: "123-45-6789",
          ssn_confirmation: "123-45-6789"
        }
      }
    end

    it "rejects non-super-admin users" do
      post "/api/v1/admin/employees/#{contractor.id}/transition_tax_classification",
        params: transition_params,
        as: :json

      expect(response).to have_http_status(:forbidden)
      expect(contractor.reload).to be_active
    end

    it "creates a linked successor for a super admin" do
      super_admin = create(:user, company: company, role: "super_admin")
      allow_any_instance_of(Api::V1::Admin::EmployeesController).to receive(:current_user).and_return(super_admin)

      expect {
        post "/api/v1/admin/employees/#{contractor.id}/transition_tax_classification",
          params: transition_params,
          as: :json
      }.to change(Employee, :count).by(1)

      expect(response).to have_http_status(:created)
      successor = Employee.order(:id).last
      expect(response.parsed_body.dig("data", "id")).to eq(successor.id)
      expect(response.parsed_body.dig("data", "classification_history", "previous_employee", "id")).to eq(contractor.id)
      expect(contractor.reload.status).to eq("terminated")
      expect(successor.previous_employee_id).to eq(contractor.id)
    end
  end

  describe "DELETE /api/v1/admin/employees/:id" do
    let!(:employee) { create(:employee, company: company, status: "active") }

    it "requires the explicit termination workflow instead of guessing today's date" do
      delete "/api/v1/admin/employees/#{employee.id}"

      expect(response).to have_http_status(:unprocessable_content)
      expect(response.parsed_body.fetch("error")).to match(/termination workflow/)
      expect(employee.reload).to be_active
    end

    it "does not hard delete the employee" do
      expect {
        delete "/api/v1/admin/employees/#{employee.id}"
      }.not_to change(Employee, :count)
    end

    it "returns 404 for non-existent employee" do
      delete "/api/v1/admin/employees/99999"

      expect(response).to have_http_status(:not_found)
    end
  end


  describe "POST /api/v1/admin/employees/:id/terminate" do
    let!(:employee) { create(:employee, company: company, status: "active", hire_date: Date.new(2024, 1, 1)) }
    let(:payload) do
      {
        termination: {
          effective_date: "2024-03-15",
          last_worked_on: "2024-03-14",
          reason_category: "voluntary",
          internal_notes: "Written notice received by the payroll team."
        }
      }
    end

    it "records an immutable effective-dated status event" do
      post "/api/v1/admin/employees/#{employee.id}/terminate", params: payload, as: :json

      expect(response).to have_http_status(:ok)
      expect(employee.reload).to have_attributes(status: "terminated", termination_date: Date.new(2024, 3, 15))
      expect(response.parsed_body.dig("data", "status_history", 0)).to include(
        "event_type" => "terminated",
        "effective_date" => "2024-03-15",
        "last_worked_on" => "2024-03-14",
        "internal_notes" => "Written notice received by the payroll team."
      )

      audit = AuditLog.where(action: "employees#terminate", record_id: employee.id).last
      expect(audit.metadata).to include(
        "changed_fields" => include("status", "termination_date"),
        "before_values" => include("status" => "active", "termination_date" => nil),
        "after_values" => include("status" => "terminated", "termination_date" => "2024-03-15")
      )
    end

    it "does not let an accountant terminate a worker" do
      allow_any_instance_of(Api::V1::Admin::EmployeesController).to receive(:current_user).and_return(accountant_user)

      post "/api/v1/admin/employees/#{employee.id}/terminate", params: payload, as: :json

      expect(response).to have_http_status(:forbidden)
      expect(employee.reload).to be_active
      expect(employee.employee_status_events).to be_empty
    end
  end

  describe "POST /api/v1/admin/employees/:id/deactivate" do
    let!(:employee) { create(:employee, company: company, status: "active", hire_date: "2024-01-01") }
    let(:payload) { { deactivation: { effective_date: "2024-03-15", reason_category: "other", internal_notes: "Seasonal pause" } } }

    it "saves history and audits the inactive status" do
      post "/api/v1/admin/employees/#{employee.id}/deactivate", params: payload, as: :json
      expect(response).to have_http_status(:ok)
      expect(employee.reload.status).to eq("inactive")
      expect(response.parsed_body.dig("data", "status_history", 0)).to include("event_type" => "deactivated", "previous_status" => "active", "resulting_status" => "inactive")
      expect(AuditLog.find_by!(action: "employees#deactivate", record_id: employee.id).metadata).to include("after_values" => include("status" => "inactive"))
    end

    it "lets an accountant mark a worker inactive and audits who did it" do
      allow_any_instance_of(Api::V1::Admin::EmployeesController).to receive(:current_user).and_return(accountant_user)
      post "/api/v1/admin/employees/#{employee.id}/deactivate", params: payload, as: :json
      expect(response).to have_http_status(:ok)
      expect(employee.reload.status).to eq("inactive")
      expect(employee.employee_status_events.sole).to have_attributes(event_type: "deactivated", actor_id: accountant_user.id)
      expect(AuditLog.find_by!(action: "employees#deactivate", record_id: employee.id).user_id).to eq(accountant_user.id)
    end

    it "rechecks the operator's access under the company lock" do
      allow_any_instance_of(Api::V1::Admin::EmployeesController).to receive(:current_user).and_return(accountant_user)
      allow_any_instance_of(Company).to receive(:lock!).and_wrap_original do |original, *args|
        accountant_user.update_columns(active: false) if original.receiver.id == company.id
        original.call(*args)
      end
      post "/api/v1/admin/employees/#{employee.id}/deactivate", params: payload, as: :json
      expect(response).to have_http_status(:forbidden)
      expect(response.parsed_body["code"]).to eq("company_context_unavailable")
      expect(employee.reload.status).to eq("active")
      expect(employee.employee_status_events).to be_empty
    end

    it "refuses client users" do
      allow_any_instance_of(Api::V1::Admin::EmployeesController).to receive(:current_user).and_return(client_user)
      post "/api/v1/admin/employees/#{employee.id}/deactivate", params: payload, as: :json
      expect(response).to have_http_status(:forbidden)
      expect(employee.reload.status).to eq("active")
      expect(employee.employee_status_events).to be_empty
    end
  end

  describe "POST /api/v1/admin/employees/:id/reactivate" do
    let!(:employee) { create(:employee, company: company, status: "inactive", termination_date: nil) }
    let(:payload) { { reactivation: { effective_date: "2024-04-01", internal_notes: "Returned to work" } } }

    it "returns the active profile and history and audits the inactive-to-active change" do
      post "/api/v1/admin/employees/#{employee.id}/reactivate", params: payload, as: :json

      expect(response).to have_http_status(:ok)
      expect(response.parsed_body.fetch("data")).to include("status" => "active", "termination_date" => nil)
      expect(response.parsed_body.dig("data", "status_history", 0)).to include(
        "event_type" => "reactivated", "previous_status" => "inactive", "resulting_status" => "active",
        "effective_date" => "2024-04-01", "internal_notes" => "Returned to work"
      )
      audit = AuditLog.find_by!(action: "employees#reactivate", record_id: employee.id)
      expect(audit.metadata).to include(
        "changed_fields" => include("status"),
        "before_values" => include("status" => "inactive"),
        "after_values" => include("status" => "active")
      )
      get "/api/v1/admin/employees", params: { eligible_pay_period_id: create(:pay_period, company: company, start_date: "2024-04-01", end_date: "2024-04-14", pay_date: "2024-04-19").id }
      expect(response.parsed_body.fetch("data").pluck("id")).to include(employee.id)
    end

    it "still accepts a terminated worker after their termination date" do
      employee.update!(status: "terminated", termination_date: "2024-03-15")
      post "/api/v1/admin/employees/#{employee.id}/reactivate", params: payload, as: :json
      expect(response).to have_http_status(:ok)
      expect(employee.reload).to have_attributes(status: "active", termination_date: nil)
    end

    it "refuses an active worker without adding history" do
      employee.update!(status: "active")
      post "/api/v1/admin/employees/#{employee.id}/reactivate", params: payload, as: :json
      expect(response).to have_http_status(:unprocessable_content)
      expect(employee.employee_status_events).to be_empty
    end

    it "lets an accountant reactivate an inactive worker and audits who did it" do
      allow_any_instance_of(Api::V1::Admin::EmployeesController).to receive(:current_user).and_return(accountant_user)
      post "/api/v1/admin/employees/#{employee.id}/reactivate", params: payload, as: :json
      expect(response).to have_http_status(:ok)
      expect(employee.reload.status).to eq("active")
      expect(employee.employee_status_events.sole).to have_attributes(event_type: "reactivated", actor_id: accountant_user.id)
      expect(AuditLog.find_by!(action: "employees#reactivate", record_id: employee.id).user_id).to eq(accountant_user.id)
    end

    it "keeps rehiring a terminated worker with managers and admins" do
      employee.update!(status: "terminated", termination_date: "2024-03-15")
      allow_any_instance_of(Api::V1::Admin::EmployeesController).to receive(:current_user).and_return(accountant_user)
      post "/api/v1/admin/employees/#{employee.id}/reactivate", params: payload, as: :json
      expect(response).to have_http_status(:forbidden)
      expect(response.parsed_body["error"]).to eq("A manager or admin can rehire a terminated worker")
      expect(employee.reload).to have_attributes(status: "terminated", termination_date: Date.new(2024, 3, 15))
      expect(employee.employee_status_events).to be_empty
    end

    it "refuses client users without adding history or a successful audit" do
      allow_any_instance_of(Api::V1::Admin::EmployeesController).to receive(:current_user).and_return(client_user)
      post "/api/v1/admin/employees/#{employee.id}/reactivate", params: payload, as: :json
      expect(response).to have_http_status(:forbidden)
      expect(employee.reload.status).to eq("inactive")
      expect(employee.employee_status_events).to be_empty
      expect(AuditLog.where(action: "employees#reactivate", record_id: employee.id)).to be_empty
    end

    it "does not expose a client portal reactivation endpoint" do
      post "/api/v1/client/employees/#{employee.id}/reactivate", params: payload, as: :json
      expect(response).to have_http_status(:not_found)
      expect(employee.reload.status).to eq("inactive")
    end
  end

  describe "PATCH /api/v1/admin/employees/:id legacy recurring components" do
    let!(:employee) do
      create(
        :employee,
        company: company,
        default_payroll_adjustments: [
          { "label" => "Legacy rent", "amount" => 25.0, "treatment" => "post_tax_deduction", "active" => true }
        ]
      )
    end

    it "blocks new free-text recurring payroll behavior" do
      patch "/api/v1/admin/employees/#{employee.id}", params: {
        employee: {
          default_payroll_adjustments: [
            { label: "Legacy rent", amount: 50, treatment: "post_tax_deduction", active: true }
          ]
        }
      }, as: :json

      expect(response).to have_http_status(:unprocessable_content)
      expect(response.parsed_body.dig("details", "payroll_components", 0)).to include("Assigned Payroll Fields")
      expect(employee.reload.default_payroll_adjustments.first.fetch("amount")).to eq(25.0)
    end

    it "allows an old row to be removed after its typed replacement is verified" do
      patch "/api/v1/admin/employees/#{employee.id}", params: {
        employee: { default_payroll_adjustments: [] }
      }, as: :json

      expect(response).to have_http_status(:ok)
      expect(employee.reload.default_payroll_adjustments).to be_empty
    end
  end
  it "rejects a newly submitted pre-tax health default and permits the existing row to be retained" do
    employee = create(:employee, company: company)
    adjustment = { label: "health_insurance", amount: 25, treatment: "pre_tax_deduction", active: true }
    payload = { employee: { default_payroll_adjustments: [ adjustment ] } }
    patch "/api/v1/admin/employees/#{employee.id}", params: payload, as: :json
    expect(response).to have_http_status(:unprocessable_content)
    expect(response.parsed_body.dig("details", "payroll_components")).to include(Section125Configuration::MESSAGE)
    employee.update!(default_payroll_adjustments: [ adjustment ])
    patch "/api/v1/admin/employees/#{employee.id}", params: payload, as: :json
    expect(response).to have_http_status(:ok)
  end
end
