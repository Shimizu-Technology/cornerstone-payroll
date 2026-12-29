# frozen_string_literal: true

require "rails_helper"

# Every example runs at one frozen instant, setup included: before hooks stamp
# switch turn-on times and election created_at, which W-4 lookups use to break
# ties. Most run at 2026-06-15 02:00 UTC; examples set their own frozen_at.
RSpec.describe "Staff paper W-4 entry and exempt renewal list", type: :request,
  frozen_at: Time.utc(2026, 6, 15, 2) do
  include W4ReviewSpecHelpers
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

  describe "when hr.w4_digital is on" do
    before { enable_w4_digital! }

    it "exposes w4_digital_enabled to payroll staff and client managers for paper entry" do
      get "/api/v1/companies", headers: auth_headers(accountant)
      expect(response).to have_http_status(:ok)
      staff_company = response.parsed_body.fetch("companies").find { |item| item["id"] == company.id }
      expect(staff_company["w4_digital_enabled"]).to be(true)

      get "/api/v1/companies", headers: auth_headers(client_manager)
      expect(response).to have_http_status(:ok)
      client_company = response.parsed_body.fetch("companies").find { |item| item["id"] == company.id }
      expect(client_company["w4_digital_enabled"]).to be(true)

      get "/api/v1/admin/w4_exempt_renewals", headers: auth_headers(client_manager)
      expect(response).to have_http_status(:forbidden)
    end

    it "records a staff paper exempt W-4 with W4Timing validation and produces a zero-income-tax paycheck while FICA continues" do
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

    it "rejects SSNs in original location, invalid dates, illegal effective dates, and corrections of e-signed forms" do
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
        employee_w4_signature: e_signed_w4_evidence!(employee, signed_on: "2026-06-10"),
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

    it "returns the exempt W-4 renewal list with edition deadlines and evaluates lapse/replacement statuses through as_of", frozen_at: Time.utc(2027, 2, 20, 2) do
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
      # Later replacement effective Mar 1: lapsed on Feb 20, renewed on Mar 5
      lapsed_emp.employee_w4_elections.create!(
        company: company,
        effective_on: Date.new(2027, 3, 1),
        filing_status: "married",
        w4_form_version: 2026,
        w4_signed_on: Date.new(2027, 2, 19),
        received_on: Date.new(2027, 2, 19),
        receipt_method: "paper",
        withholding_exempt: false,
        w4_source_reference: "Client office: Binder 3",
        source: "paper",
        reason: "Post-lapse replacement",
        created_by: admin
      )

      # On Feb 16 (before lapse effective date): lapsed_emp is still renewal_required
      get "/api/v1/admin/w4_exempt_renewals", params: { as_of: "2027-02-16" }, headers: auth_headers(accountant)
      expect(response).to have_http_status(:ok), response.body
      feb16_by_emp = response.parsed_body.dig("data", "employees").index_by { |row| row["employee_id"] }
      expect(feb16_by_emp.fetch(employee.id)["renewal_status"]).to eq("renewal_required")
      expect(feb16_by_emp.fetch(lapsed_emp.id)["renewal_status"]).to eq("renewal_required")
      expect(feb16_by_emp.fetch(renewed_emp.id)["renewal_status"]).to eq("renewed")

      # On Feb 20 (between Feb 17 lapse and Mar 1 replacement): lapsed_emp is lapsed with upcoming replacement
      get "/api/v1/admin/w4_exempt_renewals", headers: auth_headers(accountant)
      expect(response).to have_http_status(:ok), response.body
      body = response.parsed_body.fetch("data")

      expect(body["counts"]).to include("total" => 3, "overdue" => 1, "renewal_required" => 0, "lapsed" => 1, "renewed" => 1)
      by_emp = body["employees"].index_by { |row| row["employee_id"] }
      expect(by_emp.fetch(employee.id)).to include(
        "exempt_tax_year" => 2026,
        "renewal_due_on" => "2027-02-16",
        "lapse_effective_on" => "2027-02-17",
        "renewal_status" => "overdue"
      )
      expect(by_emp.fetch(lapsed_emp.id)).to include(
        "renewal_status" => "lapsed",
        "upcoming_replacement_effective_on" => "2027-03-01"
      )
      expect(by_emp.fetch(renewed_emp.id)["renewal_status"]).to eq("renewed")

      # On Mar 5 (on/after Mar 1 replacement): lapsed_emp now counts as renewed
      get "/api/v1/admin/w4_exempt_renewals", params: { as_of: "2027-03-05" }, headers: auth_headers(accountant)
      expect(response).to have_http_status(:ok), response.body
      mar5_by_emp = response.parsed_body.dig("data", "employees").index_by { |row| row["employee_id"] }
      expect(mar5_by_emp.fetch(lapsed_emp.id)).to include(
        "renewal_status" => "renewed",
        "replacement_effective_on" => "2027-03-01",
        "upcoming_replacement_effective_on" => nil
      )
    end

    it "lets a client manager replace an exempt employee's W-4 with Married (non-exempt) without inheriting exempt" do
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

    context "with a 2027 paper form received in December" do
      # The final 2027 form went up on irs.gov on December 19, 2026 (Guam).
      let(:received_on) { Date.new(2026, 12, 19) }
      let(:effective_on) { Date.new(2027, 1, 1) }
      let(:entry) do
        {
          received_on: received_on.iso8601, w4_signed_on: received_on.iso8601, w4_form_version: 2027,
          filing_status: "married", w4_dependent_credit: 2_300, w4_effective_on: effective_on.iso8601,
          w4_original_holder: "client_office", w4_original_location: "HR folder", w4_change_reason: "Synthetic replacement"
        }
      end
      let(:entry_path) { "/api/v1/admin/employees/#{employee.id}/w4_paper_entry" }
      let(:december_payroll) do
        create(:pay_period, company: company, start_date: Date.new(2026, 12, 1),
          end_date: Date.new(2026, 12, 14), pay_date: Date.new(2026, 12, 22))
      end
      let(:january_payroll) do
        create(:pay_period, company: company, start_date: Date.new(2026, 12, 15),
          end_date: Date.new(2026, 12, 28), pay_date: Date.new(2027, 1, 5))
      end

      around do |example|
        travel_to(Time.utc(2026, 12, 19, 2)) { example.run }
      end

      it "offers the 2027 amount and applies the election from the first 2027 paycheck" do
        prior = employee.w4_election_on(december_payroll.pay_date)
        january_pay_date = january_payroll.pay_date

        get "#{entry_path}/timing", params: {
          received_on: received_on.iso8601, signed_on: received_on.iso8601, form_year: 2027
        }, headers: auth_headers(admin)
        expect(response).to have_http_status(:ok), response.body
        timing = response.parsed_body.fetch("data")
        expect(timing.fetch("editions")).to include(a_hash_including("year" => 2027, "step3_child_amount" => 2_300.0))
        expect(timing.fetch("targets")).to contain_exactly(
          a_hash_including("pay_date" => january_pay_date.iso8601, "effective_on" => effective_on.iso8601)
        )

        post entry_path, params: { w4_paper_entry: entry.merge(w4_effective_on: december_payroll.pay_date.iso8601) },
          headers: auth_headers(admin)
        expect(response).to have_http_status(:unprocessable_content), response.body
        expect(response.parsed_body.dig("details", "w4_effective_on").first).to include("January 1")

        post entry_path, params: { w4_paper_entry: entry }, headers: auth_headers(admin)
        expect(response).to have_http_status(:created), response.body
        election = employee.employee_w4_elections.find(response.parsed_body.dig("data", "id"))
        expect(election).to have_attributes(effective_on: effective_on, received_on: received_on, w4_form_version: 2027)
        expect(employee.w4_election_on(december_payroll.pay_date)).to eq(prior)
        expect(employee.w4_election_on(january_pay_date)).to eq(election)
        summary = EmployeeW4SummaryBuilder.new(employee: employee, as_of_pay_date: december_payroll.pay_date).call
        expect(summary[:effective_election]).to include(id: prior.id)
        expect(summary[:upcoming_election]).to include(id: election.id)
      end

      it "refuses the form while the 2027 edition is absent from the registry" do
        stub_const("W4FormEdition::EDITIONS", W4FormEdition::EDITIONS.except(2027).freeze)

        expect {
          post entry_path, params: { w4_paper_entry: entry }, headers: auth_headers(admin)
        }.not_to change { employee.employee_w4_elections.count }
        expect(response).to have_http_status(:unprocessable_content), response.body
        expect(response.parsed_body.dig("details", "w4_form_version")).to eq(
          [ "Form W-4 (2027) is not available for paper entry" ]
        )
      end

      it "counts a December exempt claim as a timely renewal in February" do
        prior = employee.employee_w4_elections.create!(
          company: company, source: "paper", receipt_method: "paper", received_on: Date.new(2026, 2, 1),
          effective_on: Date.new(2026, 2, 1), w4_signed_on: Date.new(2026, 2, 1), w4_form_version: 2026,
          filing_status: "single", withholding_exempt: true, exempt_tax_year: 2026,
          w4_source_reference: "Client office: HR folder", reason: "Prior exempt form", created_by: admin
        )

        post entry_path, params: { w4_paper_entry: entry.merge(
          filing_status: "single", w4_dependent_credit: 0, withholding_exempt: true, exempt_tax_year: 2027
        ) }, headers: auth_headers(admin)
        expect(response).to have_http_status(:created), response.body
        renewal = employee.employee_w4_elections.find(response.parsed_body.dig("data", "id"))
        expect(renewal).to have_attributes(received_on: received_on, effective_on: effective_on, exempt_tax_year: 2027)
        expect(employee.w4_election_on(received_on)).to eq(prior)

        after_deadline = Date.new(2027, 2, 17)
        expect(W4ExemptLapseService.run_for_company!(company.id, as_of: after_deadline).lapsed_employee_ids).to be_empty
        expect(employee.w4_election_on(after_deadline)).to eq(renewal)
        get "/api/v1/admin/w4_exempt_renewals", params: { tax_year: 2026, as_of: after_deadline.iso8601 },
          headers: auth_headers(admin)
        expect(response).to have_http_status(:ok), response.body
        expect(response.parsed_body.dig("data", "employees")).to contain_exactly(
          a_hash_including("exempt_election_id" => prior.id, "renewal_status" => "renewed", "replacement_election_id" => renewal.id)
        )
      end
    end

    it "keeps an exempt election in force across February 16 when staff record a timely paper renewal", frozen_at: Time.utc(2027, 2, 16, 2) do
      deadline = Date.new(2027, 2, 16)
      prior = employee.employee_w4_elections.create!(
        company: company, source: "paper", receipt_method: "paper", received_on: Date.new(2026, 2, 1),
        effective_on: Date.new(2026, 2, 1), w4_signed_on: Date.new(2026, 2, 1), w4_form_version: 2026,
        filing_status: "single", withholding_exempt: true, exempt_tax_year: 2026,
        w4_source_reference: "Client office: HR folder", reason: "Prior exempt form", created_by: admin
      )
      create(:pay_period, :committed, company: company, start_date: deadline - 17, end_date: deadline - 4, pay_date: deadline)
      next_period = create(:pay_period, company: company, start_date: deadline - 3, end_date: deadline + 10, pay_date: deadline + 15)

      post "/api/v1/admin/employees/#{employee.id}/w4_paper_entry",
        params: {
          w4_paper_entry: {
            received_on: deadline.iso8601, w4_signed_on: deadline.iso8601, w4_form_version: 2027,
            withholding_exempt: true, exempt_tax_year: 2027, w4_effective_on: deadline.next_day.iso8601,
            w4_original_holder: "client_office", w4_original_location: "HR folder", w4_change_reason: "Synthetic renewal"
          }
        }, headers: auth_headers(admin)

      expect(response).to have_http_status(:created), response.body

      renewal = employee.employee_w4_elections.find(response.parsed_body.dig("data", "id"))
      expect(renewal).to have_attributes(received_on: deadline, exempt_tax_year: 2027, effective_on: deadline.next_day)
      expect(employee.w4_election_on(deadline)).to eq(prior)
      expect(W4ExemptLapseService.run_for_company!(company.id, as_of: deadline.next_day).lapsed_employee_ids).to be_empty
      expect(employee.w4_election_on(next_period.pay_date)).to eq(renewal)
    end

    it "lapses an unrenewed 2026 exempt claim at Guam midnight after February 16, not at UTC midnight",
      frozen_at: Time.utc(2027, 2, 16, 2) do
      employee.employee_w4_elections.create!(
        company: company, source: "paper", receipt_method: "paper", received_on: Date.new(2026, 2, 1),
        effective_on: Date.new(2026, 2, 1), w4_signed_on: Date.new(2026, 2, 1), w4_form_version: 2026,
        filing_status: "single", withholding_exempt: true, exempt_tax_year: 2026,
        w4_source_reference: "Client office: HR folder", reason: "Prior exempt form", created_by: admin
      )

      # 13:59 UTC on Feb 16 is 23:59 on Feb 16 in Guam: still in time.
      travel_to(Time.utc(2027, 2, 16, 13, 59)) do
        expect(W4ExemptLapseService.run_for_company!(company.id).lapsed_employee_ids).to be_empty
      end
      # 14:30 UTC on Feb 16 is Feb 17 in Guam: the claim has lapsed.
      travel_to(Time.utc(2027, 2, 16, 14, 30)) do
        expect(W4ExemptLapseService.run_for_company!(company.id).lapsed_employee_ids).to eq([ employee.id ])
      end
    end

    describe "saving an employee without touching the W-4" do
      let(:worker) do
        create(:employee, company: company, department: department, hire_date: Date.new(2026, 1, 5), employment_type: "hourly",
          w4_form_version: 2026, w4_effective_on: Date.new(2026, 1, 5), w4_signed_on: nil, w4_source_reference: nil)
      end

      def record_w4(effective_on, filing_status, **values)
        worker.employee_w4_elections.create!(company: company, effective_on: effective_on, filing_status: filing_status,
          w4_form_version: 2026, source: "legacy_profile", reason: "On file", created_by: admin, **values)
      end

      # What EmployeeForm.tsx sends back from the employee it loaded.
      def form_echo
        get "/api/v1/admin/employees/#{worker.id}", headers: auth_headers(admin)
        shown = response.parsed_body.fetch("data")
        amounts = %w[allowances additional_withholding w4_dependent_credit w4_step4a_other_income w4_step4b_deductions]
        amounts.index_with { |field| shown[field].to_f }.merge(
          "filing_status" => shown["filing_status"] == "married_separate" ? "single" : shown["filing_status"],
          "w4_step2_multiple_jobs" => shown["w4_step2_multiple_jobs"] == true, "w4_form_version" => shown["w4_form_version"],
          "w4_effective_on" => shown["w4_effective_on"] || "", "w4_signed_on" => shown["w4_signed_on"],
          "w4_source_reference" => shown["w4_source_reference"] || ""
        )
      end

      def save(attributes)
        patch "/api/v1/admin/employees/#{worker.id}", params: { employee: attributes }, headers: auth_headers(admin), as: :json
      end

      {
        "no source on file" => ->(example) { example.record_w4(Date.new(2026, 1, 5), "single") },
        "a later W-4 already scheduled, with no source" => lambda { |example|
          example.record_w4(Date.new(2026, 1, 5), "single")
          example.record_w4(Date.new(2026, 7, 6), "married")
        },
        "a later W-4 already scheduled, with a source" => lambda { |example|
          example.record_w4(Date.new(2026, 1, 5), "single")
          example.record_w4(Date.new(2026, 7, 6), "married", w4_source_reference: "HR folder", additional_withholding: 12.5)
        },
        "married filing separately on file" => ->(example) { example.record_w4(Date.new(2026, 1, 5), "married_separate") },
        "no W-4 recorded" => ->(example) { example.worker.update_columns(additional_withholding: nil) }
      }.each do |name, setup|
        it "saves an SSN correction: #{name}" do
          worker
          setup.call(self)
          echo = form_echo
          before = worker.reload.slice(*EmployeeW4Election::PROFILE_ATTRIBUTES)

          expect { save(echo.merge(ssn: "900-42-1112", ssn_confirmation: "900-42-1112")) }
            .not_to change { worker.employee_w4_elections.count }
          expect(response).to have_http_status(:ok), response.body
          expect(worker.reload.ssn_digits).to eq("900421112")
          expect(worker.slice(*EmployeeW4Election::PROFILE_ATTRIBUTES)).to eq(before)
        end
      end

      it "never drops a change that matches only the current W-4 behind a scheduled one" do
        record_w4(Date.new(2026, 1, 5), "single")
        record_w4(Date.new(2026, 7, 6), "married", w4_source_reference: "HR folder")

        [ { filing_status: "single" }, { w4_source_reference: "" } ].each do |change|
          save(change.merge(first_name: "Changed"))
          expect(response).to have_http_status(:unprocessable_entity)
          expect(response.parsed_body.dig("details", "received_on")).to be_present
          expect(worker.reload.first_name).not_to eq("Changed")
        end
      end

      {
        "no longer a nonresident alien" => [ { filing_status: "single", nonresident_alien: false }, { nonresident_alien: true } ],
        "extra withholding taken away" => [ { additional_withholding: 0 }, { additional_withholding: 25 } ],
        "the source taken away" => [ { w4_source_reference: "" }, { w4_source_reference: "HR folder" } ]
      }.each do |name, (change, on_file)|
        it "asks for the paper form instead of dropping a change: #{name}" do
          record_w4(Date.new(2026, 1, 5), "married_separate", **on_file)
          save(change.merge(first_name: "Changed"))
          expect(response).to have_http_status(:unprocessable_entity)
          expect(response.parsed_body.dig("details", "received_on")).to be_present
          expect(worker.reload.first_name).not_to eq("Changed")
        end
      end

      it "doesn't take a mistyped extra amount for the form's own zero" do
        worker.update_columns(additional_withholding: nil)
        save(additional_withholding: ".", first_name: "Changed")
        expect(response).to have_http_status(:unprocessable_entity)
        expect(worker.reload.first_name).not_to eq("Changed")
      end
    end

    it "still asks for the paper form when a source is typed without one" do
      patch "/api/v1/admin/employees/#{employee.id}", params: { employee: { w4_source_reference: "Other form" } },
        headers: auth_headers(admin), as: :json
      expect(response).to have_http_status(:unprocessable_entity)
      expect(response.parsed_body.dig("details", "received_on")).to be_present
    end

    it "updates ordinary employee fields with echoed W-4 values, then rolls back an explicit paper entry with missing evidence" do
      path = "/api/v1/admin/employees/#{employee.id}"
      echoed_profile = { filing_status: "single", w4_effective_on: "2026-01-05", w4_paper_entry: false }

      expect {
        patch path, params: { employee: echoed_profile.merge(first_name: "Casey") }, headers: auth_headers(admin), as: :json
      }.not_to change { employee.employee_w4_elections.count }
      expect(response).to have_http_status(:ok), response.body
      expect(employee.reload.first_name).to eq("Casey")

      expect {
        patch path, params: { employee: echoed_profile.merge(first_name: "Jordan", w4_paper_entry: true) },
          headers: auth_headers(admin), as: :json
      }.not_to change { employee.employee_w4_elections.count }
      expect(response).to have_http_status(:unprocessable_entity)
      expect(response.parsed_body.dig("details", "received_on")).to be_present
      expect(employee.reload.first_name).to eq("Casey")
    end

    it "produces a $0 income-tax paycheck while FICA continues and Box 1 wages stay unchanged after staff paper exempt entry" do
      allow($stdout).to receive(:puts)
      load Rails.root.join("db/seeds/tax_configs.rb")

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

    it "creates a new W-2 hire atomically with a valid paper W-4, refuses legacy payloads without paper metadata, and honors explicit incomplete-intake deferral" do
      base_employee = {
        first_name: "Casey",
        last_name: "Newhire",
        employment_type: "salary",
        salary_type: "annual",
        pay_rate: 52_000,
        pay_frequency: "biweekly",
        hire_date: "2026-06-10",
        ssn: "900-70-4321",
        ssn_confirmation: "900-70-4321",
        address_line1: "200 Synthetic Blvd",
        city: "Hagatna",
        state: "GU",
        zip: "96910",
        filing_status: "married",
        w4_form_version: 2026
      }

      # Omitting paper metadata (legacy payload) when switch is on and incomplete intake is off -> 422 and no employee persisted
      expect {
        post "/api/v1/admin/employees",
          params: {
            employee: base_employee.merge(w4_effective_on: "2026-06-12", w4_signed_on: "2026-06-10")
          },
          headers: auth_headers(admin)
      }.not_to change(Employee, :count)
      expect(response).to have_http_status(:unprocessable_entity)
      expect(response.parsed_body.dig("details", "received_on")).to be_present

      # Valid paper W-4 on new hire with incomplete intake OFF -> 201 atomically with paper election
      expect {
        post "/api/v1/admin/employees",
          params: {
            employee: base_employee.merge(
              w4_paper_entry: true,
              received_on: "2026-06-12",
              w4_signed_on: "2026-06-10",
              w4_effective_on: "2026-06-12",
              w4_original_holder: "client_office",
              w4_original_location: "HR cabinet A"
            )
          },
          headers: auth_headers(admin)
      }.to change(Employee, :count).by(1)
      expect(response).to have_http_status(:created)

      created = Employee.order(:id).last
      expect(created.w4_effective_on).to eq(Date.new(2026, 6, 12))
      election = created.employee_w4_elections.recent_first.first
      expect(election).to have_attributes(
        source: "paper",
        receipt_method: "paper",
        filing_status: "married",
        received_on: Date.new(2026, 6, 12),
        w4_signed_on: Date.new(2026, 6, 10),
        effective_on: Date.new(2026, 6, 12),
        w4_source_reference: "Client office: HR cabinet A"
      )

      # Explicit incomplete-intake deferral when enabled and no W-4 submitted -> 201 with intake_exception
      company.update!(
        employee_intake_expires_at: 2.hours.from_now,
        employee_intake_reason: "Waiting on signed paper W-4",
        employee_intake_enabled_by_id: admin.id
      )
      expect {
        post "/api/v1/admin/employees",
          params: {
            employee: {
              first_name: "Devon",
              last_name: "Deferred",
              employment_type: "salary",
              salary_type: "annual",
              pay_rate: 48_000,
              pay_frequency: "biweekly"
            }
          },
          headers: auth_headers(admin)
      }.to change(Employee, :count).by(1)
      expect(response).to have_http_status(:created)
      deferred = Employee.order(:id).last
      expect(deferred.intake_exception["deferred_fields"]).to include("withholding_election")
    end

    it "rejects an exempt claim after its edition deadline and editions before their available_on date in both timing preview and save" do
      travel_to(Time.utc(2027, 2, 20, 2)) do
        # Timing preview rejects 2026 exempt after Feb 16, 2027
        get "/api/v1/admin/employees/#{employee.id}/w4_paper_entry/timing",
          params: {
            received_on: "2027-02-20",
            signed_on: "2027-02-19",
            form_year: 2026,
            withholding_exempt: "true",
            exempt_tax_year: 2026
          },
          headers: auth_headers(admin)
        expect(response).to have_http_status(:unprocessable_entity)
        expect(response.parsed_body["error"]).to include("2027-02-16")

        # Save rejects 2026 exempt effective Feb 20, 2027
        post "/api/v1/admin/employees/#{employee.id}/w4_paper_entry",
          params: {
            w4_paper_entry: {
              received_on: "2027-02-20",
              w4_signed_on: "2027-02-19",
              w4_form_version: 2026,
              withholding_exempt: true,
              exempt_tax_year: 2026,
              w4_original_holder: "client_office",
              w4_original_location: "HR binder",
              w4_effective_on: "2027-02-20",
              w4_change_reason: "Late 2026 exempt form"
            }
          },
          headers: auth_headers(admin)
        expect(response).to have_http_status(:unprocessable_entity)
        expect(response.parsed_body.dig("details", "withholding_exempt").first).to include("2027-02-16")
      end

      # Also reject when received before deadline (Feb 15) but only eligible effective_on is after Feb 16 (due to committed Feb 16 run)
      travel_to(Time.utc(2027, 2, 15, 2)) do
        create(:pay_period, :committed, company: company,
          start_date: Date.new(2027, 2, 1), end_date: Date.new(2027, 2, 14), pay_date: Date.new(2027, 2, 16))
        create(:pay_period, company: company, status: "draft",
          start_date: Date.new(2027, 2, 15), end_date: Date.new(2027, 2, 28), pay_date: Date.new(2027, 3, 2))

        get "/api/v1/admin/employees/#{employee.id}/w4_paper_entry/timing",
          params: {
            received_on: "2027-02-15",
            signed_on: "2027-02-14",
            form_year: 2026,
            withholding_exempt: "true",
            exempt_tax_year: 2026
          },
          headers: auth_headers(admin)
        expect(response).to have_http_status(:unprocessable_entity)
        expect(response.parsed_body["error"]).to include("2027-02-16")

        post "/api/v1/admin/employees/#{employee.id}/w4_paper_entry",
          params: {
            w4_paper_entry: {
              received_on: "2027-02-15",
              w4_signed_on: "2027-02-14",
              w4_form_version: 2026,
              withholding_exempt: true,
              exempt_tax_year: 2026,
              w4_original_holder: "client_office",
              w4_original_location: "HR binder",
              w4_effective_on: "2027-02-17",
              w4_change_reason: "Exempt claim after Feb 16 committed payroll"
            }
          },
          headers: auth_headers(admin)
        expect(response).to have_http_status(:unprocessable_entity)
        expect(response.parsed_body.dig("details", "w4_effective_on").first).to include("2027-02-16")
      end

      # Edition availability: 2026 edition cannot be signed before 2026-01-01
      travel_to(Time.utc(2026, 6, 15, 2)) do
        get "/api/v1/admin/employees/#{employee.id}/w4_paper_entry/timing",
          params: { received_on: "2026-01-05", signed_on: "2025-12-20", form_year: 2026 },
          headers: auth_headers(admin)
        expect(response).to have_http_status(:unprocessable_entity)
        expect(response.parsed_body.dig("details", "w4_form_version").first).to include("not available")
      end
    end

    it "blocks SSNs with Unicode dash/space separators and omits free-text filing locations from renewal lists" do
      [
        "Folder 900\u201342\u20141111", # en-dash and em-dash
        "Folder 900\u201142\u22121111", # non-breaking hyphen and minus sign
        "Folder 900\u00A042\u200B1111"  # non-breaking space and zero-width space
      ].each do |bad_location|
        post "/api/v1/admin/employees/#{employee.id}/w4_paper_entry",
          params: {
            w4_paper_entry: {
              received_on: "2026-06-12",
              w4_signed_on: "2026-06-11",
              w4_form_version: 2026,
              filing_status: "single",
              w4_original_holder: "client_office",
              w4_original_location: bad_location,
              w4_effective_on: "2026-06-12",
              w4_change_reason: "Paper form received"
            }
          },
          headers: auth_headers(admin)
        expect(response).to have_http_status(:unprocessable_entity)
        expect(response.parsed_body.dig("details", "w4_original_location").first).to include("Social Security")
      end

      # Even if a legacy election had a free-text w4_source_reference, renewal lists never include it
      employee.employee_w4_elections.create!(
        company: company,
        effective_on: Date.new(2026, 6, 12),
        filing_status: "single",
        w4_form_version: 2026,
        w4_signed_on: Date.new(2026, 6, 11),
        received_on: Date.new(2026, 6, 12),
        receipt_method: "paper",
        withholding_exempt: true,
        exempt_tax_year: 2026,
        w4_source_reference: "Client office: Binder 900\u201342\u20141111",
        source: "paper",
        reason: "Legacy note",
        created_by: admin
      )

      get "/api/v1/admin/w4_exempt_renewals", headers: auth_headers(admin)
      expect(response).to have_http_status(:ok)
      row = response.parsed_body.dig("data", "employees").first
      expect(row).not_to have_key("w4_source_reference")
      expect(response.body).not_to include("900\u201342\u20141111")
      expect(response.body).not_to include("900-42-1111")
      expect(response.body).not_to include("Binder")
    end

    it "supports same-day paper corrections (with working W-4 summary) and prospective corrections after committed payroll" do
      # 1. Same-effective-day correction + W-4 summary renders cleanly (no Array > NoMethodError)
      travel_to(Time.utc(2026, 6, 15, 2)) do
        first = employee.employee_w4_elections.create!(
          company: company,
          effective_on: Date.new(2026, 6, 12),
          filing_status: "single",
          w4_form_version: 2026,
          w4_signed_on: Date.new(2026, 6, 11),
          received_on: Date.new(2026, 6, 12),
          receipt_method: "paper",
          withholding_exempt: true,
          exempt_tax_year: 2026,
          w4_source_reference: "Client office: Binder A",
          source: "paper",
          reason: "Initial paper entry",
          created_by: admin
        )

        post "/api/v1/admin/employees/#{employee.id}/w4_paper_entry",
          params: {
            w4_paper_entry: {
              received_on: "2026-06-12",
              w4_signed_on: "2026-06-11",
              w4_form_version: 2026,
              filing_status: "married",
              withholding_exempt: false,
              w4_original_holder: "client_office",
              w4_original_location: "Binder A",
              w4_effective_on: "2026-06-12",
              w4_change_reason: "Fixed mistaken exempt checkbox",
              w4_corrects_election_id: first.id
            }
          },
          headers: auth_headers(admin)
        expect(response).to have_http_status(:created)

        get "/api/v1/admin/employees/#{employee.id}/w4_summary", headers: auth_headers(admin)
        expect(response).to have_http_status(:ok)
        expect(response.parsed_body.dig("data", "effective_election", "filing_status")).to eq("married")
      end

      # 2. Prospective correction after committed payroll leaves closed payroll alone and preserves receipt evidence
      travel_to(Time.utc(2026, 7, 20, 2)) do
        committed = create(:pay_period, :committed, company: company,
          start_date: Date.new(2026, 6, 29), end_date: Date.new(2026, 7, 12), pay_date: Date.new(2026, 7, 17))
        open_draft = create(:pay_period, company: company, status: "draft",
          start_date: Date.new(2026, 7, 13), end_date: Date.new(2026, 7, 26), pay_date: Date.new(2026, 7, 31))

        original = employee.employee_w4_elections.recent_first.first

        get "/api/v1/admin/employees/#{employee.id}/w4_paper_entry/timing",
          params: {
            received_on: "2026-06-12",
            signed_on: "2026-06-11",
            form_year: 2026,
            corrects_election_id: original.id
          },
          headers: auth_headers(admin)
        expect(response).to have_http_status(:ok)
        body = response.parsed_body.fetch("data")
        expect(body["prospective_correction"]).to eq(true)
        expect(body["conflict"]).to be_nil
        expect(body["default_effective_on"]).to eq((committed.pay_date + 1).iso8601)
        expect(body["targets"].map { |t| t["pay_date"] }).to include(open_draft.pay_date.iso8601)

        post "/api/v1/admin/employees/#{employee.id}/w4_paper_entry",
          params: {
            w4_paper_entry: {
              received_on: "2026-06-12",
              w4_signed_on: "2026-06-11",
              w4_form_version: 2026,
              filing_status: "head_of_household",
              w4_original_holder: "client_office",
              w4_original_location: "Binder A",
              w4_effective_on: (committed.pay_date + 1).iso8601,
              w4_change_reason: "Fixed filing status typo prospectively after committed run",
              w4_corrects_election_id: original.id
            }
          },
          headers: auth_headers(admin)
        expect(response).to have_http_status(:created)
        corrected = employee.employee_w4_elections.recent_first.first
        expect(corrected).to have_attributes(
          source: "paper",
          receipt_method: "paper",
          filing_status: "head_of_household",
          received_on: Date.new(2026, 6, 12),
          w4_signed_on: Date.new(2026, 6, 11),
          effective_on: committed.pay_date + 1
        )
        # Committed payroll still resolves the prior election
        expect(employee.w4_election_on(committed.pay_date).id).to eq(original.id)
        expect(employee.w4_election_on(open_draft.pay_date).id).to eq(corrected.id)
      end
    end

    it "includes a December-received 2026 exemption effective Jan 4 on the Jan 12 renewal list and serves a minimal tenant-scoped client list", frozen_at: Time.utc(2027, 1, 12, 2) do
      # Non-exempt on Dec 31, 2026, then a Dec-received 2026 exempt W-4 first governing Jan 4, 2027
      employee.employee_w4_elections.create!(
        company: company,
        effective_on: Date.new(2026, 1, 10),
        filing_status: "married",
        w4_form_version: 2026,
        w4_signed_on: Date.new(2026, 1, 5),
        source: "staff",
        reason: "Initial non-exempt",
        created_by: admin
      )
      employee.employee_w4_elections.create!(
        company: company,
        effective_on: Date.new(2027, 1, 4),
        filing_status: "single",
        w4_form_version: 2026,
        w4_signed_on: Date.new(2026, 12, 28),
        received_on: Date.new(2026, 12, 29),
        receipt_method: "paper",
        withholding_exempt: true,
        exempt_tax_year: 2026,
        w4_source_reference: "Client office: Year-end folder",
        source: "paper",
        reason: "Late December 2026 exempt form effective first January payroll",
        created_by: admin
      )

      # Other company's exempt employee must never leak into client list
      other_company = create(:company, organization: organization, name: "Other Synthetic Co")
      other_emp = create(:employee, company: other_company, first_name: "Other", last_name: "Tenant", hire_date: Date.new(2026, 1, 5))
      other_emp.employee_w4_elections.create!(
        company: other_company,
        effective_on: Date.new(2026, 2, 1),
        filing_status: "single",
        w4_form_version: 2026,
        w4_signed_on: Date.new(2026, 2, 1),
        received_on: Date.new(2026, 2, 1),
        receipt_method: "paper",
        withholding_exempt: true,
        exempt_tax_year: 2026,
        source: "paper",
        reason: "Other tenant exempt",
        created_by: admin
      )

      # Staff list includes the Dec-received Jan-4-effective employee
      get "/api/v1/admin/w4_exempt_renewals", headers: auth_headers(admin)
      expect(response).to have_http_status(:ok)
      staff_rows = response.parsed_body.dig("data", "employees")
      expect(staff_rows.map { |r| r["employee_id"] }).to eq([ employee.id ])
      expect(staff_rows.first["renewal_status"]).to eq("renewal_required")
      expect(staff_rows.first["renewal_due_on"]).to eq("2027-02-16")

      # Client manager list is tenant-scoped and returns ONLY minimal fields (name + deadline + status, no tax details)
      get "/api/v1/client/w4_exempt_renewals", headers: auth_headers(client_manager)
      expect(response).to have_http_status(:ok)
      expect(response.headers["Cache-Control"]).to include("no-store")
      client_rows = response.parsed_body.dig("data", "employees")
      expect(client_rows.size).to eq(1)
      expect(client_rows.first.keys.sort).to eq(%w[employee_id employee_name renewal_due_on renewal_status])
      expect(client_rows.first).to eq(
        "employee_id" => employee.id,
        "employee_name" => employee.full_name,
        "renewal_due_on" => "2027-02-16",
        "renewal_status" => "renewal_required"
      )

      # Staff cannot enter the client namespace
      get "/api/v1/client/w4_exempt_renewals", headers: auth_headers(admin)
      expect(response).to have_http_status(:forbidden)
    end

    it "constrains paper corrections to the original election's governing interval and derives receipt/signature dates server-side", frozen_at: Time.utc(2026, 7, 20, 2) do
      june_paper = employee.employee_w4_elections.create!(
        company: company,
        effective_on: Date.new(2026, 6, 12),
        filing_status: "single",
        w4_form_version: 2026,
        w4_signed_on: Date.new(2026, 6, 10),
        received_on: Date.new(2026, 6, 12),
        receipt_method: "paper",
        w4_source_reference: "Client office: June binder",
        source: "paper",
        reason: "June paper W-4",
        created_by: admin
      )
      july_replacement = employee.employee_w4_elections.create!(
        company: company,
        effective_on: Date.new(2026, 7, 4),
        filing_status: "married",
        w4_form_version: 2026,
        w4_signed_on: Date.new(2026, 7, 1),
        received_on: Date.new(2026, 7, 2),
        receipt_method: "paper",
        w4_source_reference: "Client office: July binder",
        source: "paper",
        reason: "July replacement W-4",
        created_by: admin
      )
      create(:pay_period, :committed, company: company,
        start_date: Date.new(2026, 6, 29), end_date: Date.new(2026, 7, 12), pay_date: Date.new(2026, 7, 17))
      open_july31 = create(:pay_period, company: company, status: "draft",
        start_date: Date.new(2026, 7, 13), end_date: Date.new(2026, 7, 26), pay_date: Date.new(2026, 7, 31))

      # Timing preview and save both refuse correcting the superseded June form prospectively
      get "/api/v1/admin/employees/#{employee.id}/w4_paper_entry/timing",
        params: { received_on: "2026-06-12", signed_on: "2026-06-10", form_year: 2026, corrects_election_id: june_paper.id },
        headers: auth_headers(admin)
      expect(response).to have_http_status(:unprocessable_entity)
      expect(response.parsed_body.dig("details", "w4_corrects_election_id").first).to include("2026-07-04")

      post "/api/v1/admin/employees/#{employee.id}/w4_paper_entry",
        params: {
          w4_paper_entry: {
            received_on: "2026-07-19",
            w4_signed_on: "2026-07-19",
            w4_form_version: 2026,
            filing_status: "head_of_household",
            w4_original_holder: "client_office",
            w4_original_location: "June binder",
            w4_effective_on: "2026-07-18",
            w4_change_reason: "Attempt to correct June form after July replacement",
            w4_corrects_election_id: june_paper.id
          }
        },
        headers: auth_headers(admin)
      expect(response).to have_http_status(:unprocessable_entity)
      expect(employee.w4_election_on(open_july31.pay_date).id).to eq(july_replacement.id)

      # Correcting the active July replacement ignores client-supplied dates and keeps July's original dates
      post "/api/v1/admin/employees/#{employee.id}/w4_paper_entry",
        params: {
          w4_paper_entry: {
            received_on: "2026-07-19",
            w4_signed_on: "2026-07-18",
            w4_form_version: 2026,
            filing_status: "head_of_household",
            w4_original_holder: "client_office",
            w4_original_location: "July binder",
            w4_effective_on: "2026-07-18",
            w4_change_reason: "Fix filing status typo on July form",
            w4_corrects_election_id: july_replacement.id
          }
        },
        headers: auth_headers(admin)
      expect(response).to have_http_status(:created)
      corrected = employee.employee_w4_elections.recent_first.first
      expect(corrected).to have_attributes(
        received_on: Date.new(2026, 7, 2),
        w4_signed_on: Date.new(2026, 7, 1),
        effective_on: Date.new(2026, 7, 18),
        filing_status: "head_of_household"
      )
    end

    it "rejects full-width digit SSNs and filters paper filing location and reason from Rails logs" do
      [
        "Folder \uFF19\uFF10\uFF10\uFF0D\uFF14\uFF12\uFF0D\uFF11\uFF11\uFF11\uFF11",
        "Folder \uFF19\uFF10\uFF10\uFF14\uFF12\uFF11\uFF11\uFF11\uFF11"
      ].each do |full_width_ssn|
        post "/api/v1/admin/employees/#{employee.id}/w4_paper_entry",
          params: {
            w4_paper_entry: {
              received_on: "2026-06-12",
              w4_signed_on: "2026-06-11",
              w4_form_version: 2026,
              filing_status: "single",
              w4_original_holder: "client_office",
              w4_original_location: full_width_ssn,
              w4_effective_on: "2026-06-12",
              w4_change_reason: "Paper W-4 received"
            }
          },
          headers: auth_headers(admin)
        expect(response).to have_http_status(:unprocessable_entity)
        expect(response.parsed_body.dig("details", "w4_original_location").first).to include("Social Security")
      end

      filter = ActiveSupport::ParameterFilter.new(Rails.application.config.filter_parameters)
      filtered = filter.filter(
        "w4_paper_entry" => {
          "w4_original_location" => "Cabinet 900-42-1111",
          "w4_change_reason" => "Note 900-42-1111",
          "w4_source_reference" => "Ref 900-42-1111",
          "filing_status" => "single"
        },
        "employee" => {
          "w4_original_location" => "Drawer 900-42-1111",
          "w4_change_reason" => "Reason 900-42-1111"
        }
      )
      expect(filtered.dig("w4_paper_entry", "w4_original_location")).to eq("[FILTERED]")
      expect(filtered.dig("w4_paper_entry", "w4_change_reason")).to eq("[FILTERED]")
      expect(filtered.dig("w4_paper_entry", "w4_source_reference")).to eq("[FILTERED]")
      expect(filtered.dig("employee", "w4_original_location")).to eq("[FILTERED]")
      expect(filtered.dig("employee", "w4_change_reason")).to eq("[FILTERED]")
      expect(filtered.dig("w4_paper_entry", "filing_status")).to eq("single")
    end

    it "appends a paper election with receipt evidence even when matching a legacy staff election, and keeps exact retries idempotent" do
      legacy = employee.employee_w4_elections.create!(
        company: company,
        effective_on: Date.new(2026, 6, 12),
        filing_status: "single",
        w4_form_version: 2026,
        w4_signed_on: Date.new(2026, 6, 11),
        w4_source_reference: "Client office: HR drawer",
        source: "staff",
        reason: "Legacy staff entry",
        created_by: admin
      )

      payload = {
        w4_paper_entry: {
          received_on: "2026-06-12",
          w4_signed_on: "2026-06-11",
          w4_form_version: 2026,
          filing_status: "single",
          w4_original_holder: "client_office",
          w4_original_location: "HR drawer",
          w4_effective_on: "2026-06-12",
          w4_change_reason: "Recorded signed paper W-4 receipt"
        }
      }

      expect {
        post "/api/v1/admin/employees/#{employee.id}/w4_paper_entry", params: payload, headers: auth_headers(admin)
      }.to change { employee.employee_w4_elections.count }.by(1)
        .and change { AuditLog.where(action: "employee_w4#paper_recorded").count }.by(1)
      expect(response).to have_http_status(:created)

      paper = employee.employee_w4_elections.recent_first.first
      expect(paper.id).not_to eq(legacy.id)
      expect(paper).to have_attributes(
        source: "paper",
        receipt_method: "paper",
        received_on: Date.new(2026, 6, 12),
        w4_signed_on: Date.new(2026, 6, 11)
      )

      # Exact retry is idempotent: no duplicate election and no duplicate audit entry
      expect {
        post "/api/v1/admin/employees/#{employee.id}/w4_paper_entry", params: payload, headers: auth_headers(admin)
      }.not_to change { employee.employee_w4_elections.count }
      expect(response).to have_http_status(:created)
      expect(response.parsed_body.dig("data", "id")).to eq(paper.id)
      expect(AuditLog.where(action: "employee_w4#paper_recorded").count).to eq(1)
    end

    it "rejects non-default W-4 values without paper metadata during incomplete intake while allowing default deferral" do
      company.update!(
        employee_intake_expires_at: 2.hours.from_now,
        employee_intake_reason: "Waiting on paper W-4",
        employee_intake_enabled_by_id: admin.id
      )

      # Non-default W-4 value (additional_withholding: 100) without paper metadata -> 422
      expect {
        post "/api/v1/admin/employees",
          params: {
            employee: {
              first_name: "Jordan",
              last_name: "Nondefault",
              employment_type: "salary",
              salary_type: "annual",
              pay_rate: 52_000,
              pay_frequency: "biweekly",
              filing_status: "single",
              additional_withholding: 100
            }
          },
          headers: auth_headers(admin)
      }.not_to change(Employee, :count)
      expect(response).to have_http_status(:unprocessable_entity)
      expect(response.parsed_body.dig("details", "received_on")).to be_present

      # Default/empty W-4 fields still defer cleanly under incomplete intake -> 201
      expect {
        post "/api/v1/admin/employees",
          params: {
            employee: {
              first_name: "Riley",
              last_name: "Defaultdefer",
              employment_type: "salary",
              salary_type: "annual",
              pay_rate: 52_000,
              pay_frequency: "biweekly",
              filing_status: "single",
              allowances: 0,
              additional_withholding: 0,
              w4_dependent_credit: 0,
              w4_step2_multiple_jobs: false,
              w4_step4a_other_income: 0,
              w4_step4b_deductions: 0,
              w4_form_version: 2026
            }
          },
          headers: auth_headers(admin)
      }.to change(Employee, :count).by(1)
      expect(response).to have_http_status(:created)
      expect(Employee.order(:id).last.intake_exception["deferred_fields"]).to include("withholding_election")
    end

    it "persists a readiness-gated employee's first paper W-4 via PATCH /api/v1/admin/employees/:id" do
      gated = create(:employee, company: company, first_name: "Quinn", last_name: "Readiness",
        hire_date: Date.new(2026, 6, 10), readiness_gate_enforced: true, w4_effective_on: nil, w4_signed_on: nil)
      gated.employee_w4_elections.delete_all

      patch "/api/v1/admin/employees/#{gated.id}",
        params: {
          employee: {
            w4_paper_entry: true,
            received_on: "2026-06-12",
            w4_signed_on: "2026-06-10",
            w4_form_version: 2026,
            filing_status: "married",
            w4_dependent_credit: 2200,
            w4_original_holder: "client_office",
            w4_original_location: "HR cabinet B",
            w4_effective_on: "2026-06-12"
          }
        },
        headers: auth_headers(admin)
      expect(response).to have_http_status(:ok), response.body

      election = gated.reload.employee_w4_elections.recent_first.first
      expect(election).to have_attributes(
        source: "paper",
        receipt_method: "paper",
        filing_status: "married",
        w4_dependent_credit: BigDecimal("2200"),
        received_on: Date.new(2026, 6, 12),
        w4_signed_on: Date.new(2026, 6, 10),
        effective_on: Date.new(2026, 6, 12)
      )
    end

    it "bounds paper corrections below by the original election's effective_on in both timing preview and save" do
      prior = employee.employee_w4_elections.create!(
        company: company,
        effective_on: Date.new(2026, 6, 1),
        filing_status: "single",
        w4_form_version: 2026,
        w4_signed_on: Date.new(2026, 6, 1),
        source: "staff",
        reason: "Prior June 1 election",
        created_by: admin
      )
      june26_paper = employee.employee_w4_elections.create!(
        company: company,
        effective_on: Date.new(2026, 6, 26),
        filing_status: "married",
        w4_form_version: 2026,
        w4_signed_on: Date.new(2026, 6, 10),
        received_on: Date.new(2026, 6, 12),
        receipt_method: "paper",
        w4_source_reference: "Client office: June binder",
        source: "paper",
        reason: "June paper W-4 scheduled for June 26",
        created_by: admin
      )
      june19_run = create(:pay_period, company: company, status: "draft",
        start_date: Date.new(2026, 6, 8), end_date: Date.new(2026, 6, 14), pay_date: Date.new(2026, 6, 19))
      june26_run = create(:pay_period, company: company, status: "draft",
        start_date: Date.new(2026, 6, 15), end_date: Date.new(2026, 6, 21), pay_date: Date.new(2026, 6, 26))
      create(:pay_period, company: company, status: "draft",
        start_date: Date.new(2026, 6, 22), end_date: Date.new(2026, 6, 28), pay_date: Date.new(2026, 7, 3))

      # Timing preview must not offer June 19 or any effective_on before 2026-06-26
      get "/api/v1/admin/employees/#{employee.id}/w4_paper_entry/timing",
        params: { received_on: "2026-06-12", signed_on: "2026-06-10", form_year: 2026, corrects_election_id: june26_paper.id },
        headers: auth_headers(admin)
      expect(response).to have_http_status(:ok), response.body
      targets = response.parsed_body.dig("data", "targets")
      expect(targets).not_to be_empty
      expect(targets.map { |t| t["pay_date"] }).not_to include("2026-06-19")
      expect(targets.all? { |t| Date.iso8601(t["effective_on"]) >= Date.new(2026, 6, 26) }).to be(true)
      expect(targets.first).to include("pay_date" => "2026-06-26", "effective_on" => "2026-06-26")

      # Attempting to save the correction effective 2026-06-12 must return 422 and leave June 19 governed by prior
      expect {
        post "/api/v1/admin/employees/#{employee.id}/w4_paper_entry",
          params: {
            w4_paper_entry: {
              received_on: "2026-06-12",
              w4_signed_on: "2026-06-10",
              w4_form_version: 2026,
              filing_status: "head_of_household",
              w4_original_holder: "client_office",
              w4_original_location: "June binder",
              w4_effective_on: "2026-06-12",
              w4_change_reason: "Correct filing status",
              w4_corrects_election_id: june26_paper.id
            }
          },
          headers: auth_headers(admin)
      }.not_to change { employee.employee_w4_elections.count }
      expect(response).to have_http_status(:unprocessable_entity)
      expect(response.parsed_body.dig("details", "w4_effective_on").first).to include("2026-06-26")
      expect(employee.w4_election_on(june19_run.pay_date).id).to eq(prior.id)

      # Saving within the original's governing interval (2026-06-26) succeeds without affecting June 19
      post "/api/v1/admin/employees/#{employee.id}/w4_paper_entry",
        params: {
          w4_paper_entry: {
            received_on: "2026-06-12",
            w4_signed_on: "2026-06-10",
            w4_form_version: 2026,
            filing_status: "head_of_household",
            w4_original_holder: "client_office",
            w4_original_location: "June binder",
            w4_effective_on: "2026-06-26",
            w4_change_reason: "Correct filing status",
            w4_corrects_election_id: june26_paper.id
          }
        },
        headers: auth_headers(admin)
      expect(response).to have_http_status(:created), response.body
      expect(employee.w4_election_on(june19_run.pay_date).id).to eq(prior.id)
      expect(employee.w4_election_on(june26_run.pay_date).filing_status).to eq("head_of_household")
    end

    it "returns exact paper replays idempotently without requiring a reason or duplicating rows when a later election is scheduled" do
      fresh = create(:employee, company: company, first_name: "Avery", last_name: "Replay", hire_date: Date.new(2026, 6, 10))
      fresh.employee_w4_elections.delete_all

      first_payload = {
        w4_paper_entry: {
          received_on: "2026-06-12",
          w4_signed_on: "2026-06-10",
          w4_form_version: 2026,
          filing_status: "single",
          w4_original_holder: "client_office",
          w4_original_location: "HR binder A",
          w4_effective_on: "2026-06-12",
          w4_change_reason: ""
        }
      }

      # First paper W-4 succeeds with no change reason
      expect {
        post "/api/v1/admin/employees/#{fresh.id}/w4_paper_entry", params: first_payload, headers: auth_headers(admin)
      }.to change { fresh.employee_w4_elections.count }.by(1)
        .and change { AuditLog.where(action: "employee_w4#paper_recorded").count }.by(1)
      expect(response).to have_http_status(:created), response.body
      june12_election = fresh.employee_w4_elections.recent_first.first

      # Case B: Replaying the first paper W-4 with no change reason returns the same row idempotently (no 422, no duplicate row/audit)
      expect {
        post "/api/v1/admin/employees/#{fresh.id}/w4_paper_entry", params: first_payload, headers: auth_headers(admin)
      }.not_to change { fresh.employee_w4_elections.count }
      expect(response).to have_http_status(:created), response.body
      expect(response.parsed_body.dig("data", "id")).to eq(june12_election.id)
      expect(AuditLog.where(action: "employee_w4#paper_recorded").count).to eq(1)

      # Schedule a later July 10 paper election
      create(:pay_period, company: company, status: "draft",
        start_date: Date.new(2026, 6, 22), end_date: Date.new(2026, 7, 5), pay_date: Date.new(2026, 7, 9))
      create(:pay_period, company: company, status: "draft",
        start_date: Date.new(2026, 7, 6), end_date: Date.new(2026, 7, 9), pay_date: Date.new(2026, 7, 10))
      expect {
        post "/api/v1/admin/employees/#{fresh.id}/w4_paper_entry",
          params: {
            w4_paper_entry: {
              received_on: "2026-06-15",
              w4_signed_on: "2026-06-14",
              w4_form_version: 2026,
              filing_status: "married",
              w4_original_holder: "client_office",
              w4_original_location: "HR binder B",
              w4_effective_on: "2026-07-10",
              w4_change_reason: "Scheduled July 10 change"
            }
          },
          headers: auth_headers(admin)
      }.to change { fresh.employee_w4_elections.count }.by(1)
        .and change { AuditLog.where(action: "employee_w4#paper_recorded").count }.by(1)
      expect(response).to have_http_status(:created), response.body
      july10_election = fresh.employee_w4_elections.recent_first.first

      # Case A: Retrying the June 12 entry while July 10 is scheduled returns June 12 idempotently and leaves July 10 untouched
      expect {
        post "/api/v1/admin/employees/#{fresh.id}/w4_paper_entry", params: first_payload, headers: auth_headers(admin)
      }.not_to change { fresh.employee_w4_elections.count }
      expect(response).to have_http_status(:created), response.body
      expect(response.parsed_body.dig("data", "id")).to eq(june12_election.id)
      expect(AuditLog.where(action: "employee_w4#paper_recorded").count).to eq(2)
      expect(fresh.reload.w4_election_on(Date.new(2026, 7, 10)).id).to eq(july10_election.id)

      # Genuinely new change without a reason is still rejected with 422
      post "/api/v1/admin/employees/#{fresh.id}/w4_paper_entry",
        params: {
          w4_paper_entry: first_payload[:w4_paper_entry].merge(filing_status: "head_of_household")
        },
        headers: auth_headers(admin)
      expect(response).to have_http_status(:unprocessable_entity)
      expect(response.parsed_body.dig("details", "w4_change_reason")).to be_present
    end

    it "keeps the next-created correction fallback available when only an earlier draft exists before original.effective_on" do
      prior = employee.employee_w4_elections.create!(
        company: company,
        effective_on: Date.new(2026, 6, 1),
        filing_status: "single",
        w4_form_version: 2026,
        w4_signed_on: Date.new(2026, 6, 1),
        source: "staff",
        reason: "Prior June 1 election",
        created_by: admin
      )
      june26_paper = employee.employee_w4_elections.create!(
        company: company,
        effective_on: Date.new(2026, 6, 26),
        filing_status: "married",
        w4_form_version: 2026,
        w4_signed_on: Date.new(2026, 6, 10),
        received_on: Date.new(2026, 6, 12),
        receipt_method: "paper",
        w4_source_reference: "Client office: June binder",
        source: "paper",
        reason: "June paper W-4 scheduled for June 26",
        created_by: admin
      )
      # Only a June 19 draft remains (June 25 / June 26 drafts deleted, no predictable schedule)
      june19_run = create(:pay_period, company: company, status: "draft",
        start_date: Date.new(2026, 6, 8), end_date: Date.new(2026, 6, 14), pay_date: Date.new(2026, 6, 19))

      get "/api/v1/admin/employees/#{employee.id}/w4_paper_entry/timing",
        params: { received_on: "2026-06-12", signed_on: "2026-06-10", form_year: 2026, corrects_election_id: june26_paper.id },
        headers: auth_headers(admin)
      expect(response).to have_http_status(:ok), response.body
      targets = response.parsed_body.dig("data", "targets")
      expect(targets.size).to eq(1)
      expect(targets.first).to include("pay_date" => nil, "effective_on" => "2026-06-26")
      expect(response.parsed_body.dig("data", "default_effective_on")).to eq("2026-06-26")

      post "/api/v1/admin/employees/#{employee.id}/w4_paper_entry",
        params: {
          w4_paper_entry: {
            received_on: "2026-06-12",
            w4_signed_on: "2026-06-10",
            w4_form_version: 2026,
            filing_status: "head_of_household",
            w4_original_holder: "client_office",
            w4_original_location: "June binder",
            w4_effective_on: "2026-06-26",
            w4_change_reason: "Correct filing status after deleting June 26 draft",
            w4_corrects_election_id: june26_paper.id
          }
        },
        headers: auth_headers(admin)
      expect(response).to have_http_status(:created), response.body
      expect(employee.reload.w4_election_on(june19_run.pay_date).id).to eq(prior.id)
      expect(employee.w4_election_on(Date.new(2026, 6, 26)).filing_status).to eq("head_of_household")
    end

    it "rejects grouped or invalid monetary inputs on all four amount fields before exact-replay matching" do
      fresh = create(:employee, company: company, first_name: "Casey", last_name: "Currency", hire_date: Date.new(2026, 6, 10))
      fresh.employee_w4_elections.delete_all

      base_payload = {
        received_on: "2026-06-12",
        w4_signed_on: "2026-06-10",
        w4_form_version: 2026,
        filing_status: "single",
        w4_dependent_credit: "1.00",
        w4_step4a_other_income: "1.00",
        w4_step4b_deductions: "1.00",
        additional_withholding: "1.00",
        w4_original_holder: "client_office",
        w4_original_location: "HR binder C",
        w4_effective_on: "2026-06-12",
        w4_change_reason: ""
      }

      post "/api/v1/admin/employees/#{fresh.id}/w4_paper_entry",
        params: { w4_paper_entry: base_payload },
        headers: auth_headers(admin)
      expect(response).to have_http_status(:created), response.body
      stored = fresh.employee_w4_elections.recent_first.first

      %i[w4_dependent_credit w4_step4a_other_income w4_step4b_deductions additional_withholding].each do |field|
        %w[1,000 abc -1].each do |bad_value|
          post "/api/v1/admin/employees/#{fresh.id}/w4_paper_entry",
            params: { w4_paper_entry: base_payload.merge(field => bad_value) },
            headers: auth_headers(admin)
          expect(response).to have_http_status(:unprocessable_entity),
            "Expected 422 for #{field}=#{bad_value.inspect}, got #{response.status}: #{response.body}"
          expect(response.parsed_body.dig("details", field.to_s)).to be_present
        end
      end

      # Valid matching decimal still resolves as an exact idempotent replay
      expect {
        post "/api/v1/admin/employees/#{fresh.id}/w4_paper_entry",
          params: { w4_paper_entry: base_payload },
          headers: auth_headers(admin)
      }.not_to change { fresh.employee_w4_elections.count }
      expect(response).to have_http_status(:created), response.body
      expect(response.parsed_body.dig("data", "id")).to eq(stored.id)
    end

    it "rejects a post-deadline payroll as an exempt target, allows a draft paid on the deadline, and annotates next-created exempt targets", frozen_at: Time.utc(2027, 2, 16, 2) do
      # Case 1: Only draft pays Feb 19 (after Feb 16 deadline) -> both preview and save reject
      feb19 = create(:pay_period, company: company, status: "draft",
        start_date: Date.new(2027, 2, 1), end_date: Date.new(2027, 2, 14), pay_date: Date.new(2027, 2, 19))

      get "/api/v1/admin/employees/#{employee.id}/w4_paper_entry/timing",
        params: { received_on: "2027-02-16", signed_on: "2027-02-16", form_year: 2026, withholding_exempt: true, exempt_tax_year: 2026 },
        headers: auth_headers(admin)
      expect(response).to have_http_status(:unprocessable_entity)
      expect(response.parsed_body.dig("details", "w4_effective_on").first).to include("2027-02-16")

      post "/api/v1/admin/employees/#{employee.id}/w4_paper_entry",
        params: {
          w4_paper_entry: {
            received_on: "2027-02-16",
            w4_signed_on: "2027-02-16",
            w4_form_version: 2026,
            withholding_exempt: true,
            exempt_tax_year: 2026,
            w4_original_holder: "client_office",
            w4_original_location: "HR binder Feb",
            w4_effective_on: "2027-02-16",
            w4_change_reason: "Late 2026 exempt W-4"
          }
        },
        headers: auth_headers(admin)
      expect(response).to have_http_status(:unprocessable_entity)
      expect(response.parsed_body.dig("details", "w4_effective_on").first).to include("2027-02-16")

      # Case 2: Draft paid ON the deadline (Feb 16) stays eligible while Feb 19 stays excluded
      create(:pay_period, company: company, status: "draft",
        start_date: Date.new(2027, 2, 1), end_date: Date.new(2027, 2, 14), pay_date: Date.new(2027, 2, 16))

      get "/api/v1/admin/employees/#{employee.id}/w4_paper_entry/timing",
        params: { received_on: "2027-02-16", signed_on: "2027-02-16", form_year: 2026, withholding_exempt: true, exempt_tax_year: 2026 },
        headers: auth_headers(admin)
      expect(response).to have_http_status(:ok), response.body
      targets = response.parsed_body.dig("data", "targets")
      expect(targets.map { |t| t["pay_date"] }).to eq([ "2027-02-16" ])

      # Case 3: No drafts exist -> next-created target includes must_pay_on_or_before deadline
      company.pay_periods.where(id: [ feb19.id ]).delete_all
      company.pay_periods.where(pay_date: Date.new(2027, 2, 16)).delete_all

      get "/api/v1/admin/employees/#{employee.id}/w4_paper_entry/timing",
        params: { received_on: "2027-02-16", signed_on: "2027-02-16", form_year: 2026, withholding_exempt: true, exempt_tax_year: 2026 },
        headers: auth_headers(admin)
      expect(response).to have_http_status(:ok), response.body
      next_target = response.parsed_body.dig("data", "targets").first
      expect(next_target).to include("pay_date" => nil, "effective_on" => "2027-02-16", "must_pay_on_or_before" => "2027-02-16")
    end

    it "rejects w4_corrects_election_id on new-hire create, receipt-only updates when digital W-4 is on, and non-blank exempt_tax_year during incomplete intake" do
      # Item 2: New-hire create with w4_corrects_election_id -> 422 on w4_corrects_election_id
      expect {
        post "/api/v1/admin/employees",
          params: {
            employee: {
              first_name: "Morgan",
              last_name: "Badcorrect",
              employment_type: "salary",
              salary_type: "annual",
              pay_rate: 52_000,
              pay_frequency: "biweekly",
              hire_date: "2026-06-10",
              ssn: "900-44-1122",
              ssn_confirmation: "900-44-1122",
              address_line1: "200 Test St",
              city: "Hagatna",
              state: "GU",
              zip: "96910",
              w4_paper_entry: true,
              received_on: "2026-06-12",
              w4_signed_on: "2026-06-10",
              w4_form_version: 2026,
              filing_status: "single",
              w4_original_holder: "client_office",
              w4_original_location: "HR binder 1",
              w4_effective_on: "2026-06-12",
              w4_corrects_election_id: 999_999
            }
          },
          headers: auth_headers(admin)
      }.not_to change(Employee, :count)
      expect(response).to have_http_status(:unprocessable_entity)
      expect(response.parsed_body.dig("details", "w4_corrects_election_id")).to be_present

      # Item 3: Receipt-only update while hr.w4_digital is on -> 422 on w4_election_received
      patch "/api/v1/admin/employees/#{employee.id}",
        params: { employee: { w4_election_received: true } },
        headers: auth_headers(admin)
      expect(response).to have_http_status(:unprocessable_entity)
      expect(response.parsed_body.dig("details", "w4_election_received").first).to include("paper W-4 entry")

      # Non-W-4 update without w4_election_received still succeeds with 200
      patch "/api/v1/admin/employees/#{employee.id}",
        params: { employee: { job_title: "Lead Analyst" } },
        headers: auth_headers(admin)
      expect(response).to have_http_status(:ok), response.body

      # Item 4: Non-blank exempt_tax_year during incomplete intake triggers paper validation (422)
      company.update!(
        employee_intake_expires_at: 2.hours.from_now,
        employee_intake_reason: "Waiting on paper W-4",
        employee_intake_enabled_by_id: admin.id
      )
      expect {
        post "/api/v1/admin/employees",
          params: {
            employee: {
              first_name: "Devon",
              last_name: "Exemptyear",
              employment_type: "salary",
              salary_type: "annual",
              pay_rate: 52_000,
              pay_frequency: "biweekly",
              exempt_tax_year: 2026
            }
          },
          headers: auth_headers(admin)
      }.not_to change(Employee, :count)
      expect(response).to have_http_status(:unprocessable_entity)
      expect(response.parsed_body.dig("details", "received_on")).to be_present
    end

    it "reports invalid exempt_tax_year on exempt_tax_year in timing preview" do
      get "/api/v1/admin/employees/#{employee.id}/w4_paper_entry/timing",
        params: {
          received_on: "2026-06-12",
          signed_on: "2026-06-10",
          form_year: 2026,
          withholding_exempt: true,
          exempt_tax_year: "abc"
        },
        headers: auth_headers(admin)
      expect(response).to have_http_status(:unprocessable_entity)
      expect(response.parsed_body.dig("details", "exempt_tax_year")).to be_present
      expect(response.parsed_body.dig("details", "w4_form_version")).to be_nil
    end

    it "makes exact correction retries and initial paper retries after a same-day correction idempotent" do
      fresh = create(:employee, company: company, first_name: "Taylor", last_name: "CorrectionRetry", hire_date: Date.new(2026, 6, 10))
      fresh.employee_w4_elections.delete_all

      initial_payload = {
        w4_paper_entry: {
          received_on: "2026-06-12",
          w4_signed_on: "2026-06-10",
          w4_form_version: 2026,
          filing_status: "single",
          w4_original_holder: "client_office",
          w4_original_location: "HR binder D",
          w4_effective_on: "2026-06-12",
          w4_change_reason: ""
        }
      }
      post "/api/v1/admin/employees/#{fresh.id}/w4_paper_entry", params: initial_payload, headers: auth_headers(admin)
      expect(response).to have_http_status(:created), response.body
      original = fresh.employee_w4_elections.recent_first.first

      correction_payload = {
        w4_paper_entry: {
          received_on: "2026-06-12",
          w4_signed_on: "2026-06-10",
          w4_form_version: 2026,
          filing_status: "married",
          w4_original_holder: "client_office",
          w4_original_location: "HR binder D",
          w4_effective_on: "2026-06-12",
          w4_change_reason: "Fixed filing status typo",
          w4_corrects_election_id: original.id
        }
      }
      expect {
        post "/api/v1/admin/employees/#{fresh.id}/w4_paper_entry", params: correction_payload, headers: auth_headers(admin)
      }.to change { fresh.employee_w4_elections.count }.by(1)
        .and change { AuditLog.where(action: "employee_w4#paper_corrected").count }.by(1)
      expect(response).to have_http_status(:created), response.body
      corrected = fresh.employee_w4_elections.recent_first.first

      # Item 8: Exact retry of the accepted correction returns the saved row idempotently with no new audit entry
      expect {
        post "/api/v1/admin/employees/#{fresh.id}/w4_paper_entry", params: correction_payload, headers: auth_headers(admin)
      }.not_to change { fresh.employee_w4_elections.count }
      expect(response).to have_http_status(:created), response.body
      expect(response.parsed_body.dig("data", "id")).to eq(corrected.id)
      expect(AuditLog.where(action: "employee_w4#paper_corrected").count).to eq(1)

      # A different correction against the superseded original still fails with 422
      post "/api/v1/admin/employees/#{fresh.id}/w4_paper_entry",
        params: {
          w4_paper_entry: correction_payload[:w4_paper_entry].merge(filing_status: "head_of_household")
        },
        headers: auth_headers(admin)
      expect(response).to have_http_status(:unprocessable_entity)
      expect(response.parsed_body.dig("details", "w4_corrects_election_id").first).to include("superseded")

      # Item 9: Exact retry of the initial June 12 entry after the same-day correction finds the original row idempotently
      expect {
        post "/api/v1/admin/employees/#{fresh.id}/w4_paper_entry", params: initial_payload, headers: auth_headers(admin)
      }.not_to change { fresh.employee_w4_elections.count }
      expect(response).to have_http_status(:created), response.body
      expect(response.parsed_body.dig("data", "id")).to eq(original.id)
      # And the governing election on June 12 remains the corrected row (not superseded by a duplicate original)
      expect(fresh.reload.w4_election_on(Date.new(2026, 6, 12)).id).to eq(corrected.id)
    end

    describe "correction retries" do
      let(:fresh) { create(:employee, company: company, first_name: "Riley", last_name: "LinkedRetry", hire_date: Date.new(2026, 6, 10)) }
      let(:entry) do
        {
          received_on: "2026-06-12",
          w4_signed_on: "2026-06-10",
          w4_form_version: 2026,
          filing_status: "married",
          w4_original_holder: "client_office",
          w4_original_location: "HR binder D",
          w4_effective_on: "2026-06-12",
          w4_change_reason: "Fixed filing status typo"
        }
      end
      let!(:original) do
        fresh.employee_w4_elections.delete_all
        fresh.employee_w4_elections.create!(
          company: company, effective_on: Date.new(2026, 6, 12), filing_status: "single", w4_form_version: 2026,
          w4_signed_on: Date.new(2026, 6, 10), received_on: Date.new(2026, 6, 12), receipt_method: "paper", source: "paper",
          w4_source_reference: "Client office: HR binder D", reason: "Initial paper W-4 received", created_by: admin
        )
      end

      def saved_correction(**overrides)
        fresh.employee_w4_elections.create!({
          company: company, effective_on: Date.new(2026, 6, 12), filing_status: "married", w4_form_version: 2026,
          w4_signed_on: Date.new(2026, 6, 10), received_on: Date.new(2026, 6, 12), receipt_method: "paper", source: "paper",
          w4_source_reference: "Client office: HR binder D", created_by: admin
        }.merge(overrides))
      end

      def post_correction
        post "/api/v1/admin/employees/#{fresh.id}/w4_paper_entry",
          params: { w4_paper_entry: entry.merge(w4_corrects_election_id: original.id) }, headers: auth_headers(admin)
      end

      around { |example| travel_to(Time.utc(2026, 6, 15, 2)) { example.run } }

      it "stores the corrected election id on the new row" do
        post_correction
        expect(response).to have_http_status(:created), response.body

        corrected = fresh.employee_w4_elections.recent_first.first
        expect(corrected.id).not_to eq(original.id)
        expect(corrected.corrects_election_id).to eq(original.id)
        expect(original.reload.corrects_election_id).to be_nil
      end

      it "recognizes a retry from the link when the saved reason has no correction prefix" do
        correction = saved_correction(reason: "Fixed filing status typo", corrects_election_id: original.id)

        expect { post_correction }.not_to change { fresh.employee_w4_elections.count }
        expect(response).to have_http_status(:created), response.body
        expect(response.parsed_body.dig("data", "id")).to eq(correction.id)
        expect(AuditLog.where(action: "employee_w4#paper_corrected").count).to eq(0)
      end

      def record_correction_audit(election, corrected_id:)
        AuditLog.record!(
          user: admin, company_id: company.id, organization_id: company.organization_id,
          action: "employee_w4#paper_corrected", record_type: "EmployeeW4Election", record_id: election.id,
          subject_name: fresh.full_name, event_category: "compliance",
          metadata: { employee_id: fresh.id, corrects_election_id: corrected_id }
        )
      end

      it "still recognizes a retry of a correction saved before the link existed by its correction audit event" do
        legacy = saved_correction(reason: "Correction to election ##{original.id}: Fixed filing status typo")
        record_correction_audit(legacy, corrected_id: original.id)
        expect(legacy.corrects_election_id).to be_nil

        expect { post_correction }.not_to change { fresh.employee_w4_elections.count }
        expect(response).to have_http_status(:created), response.body
        expect(response.parsed_body.dig("data", "id")).to eq(legacy.id)
      end

      # An ordinary paper entry for the same date, entered before the original so it does not supersede it.
      def saved_earlier_ordinary_entry(reason:)
        saved_correction(reason: reason, created_at: original.created_at - 1.hour)
      end

      it "does not take an ordinary paper entry whose reason starts like a correction for a retry of one" do
        ordinary = saved_earlier_ordinary_entry(reason: "Correction to election ##{original.id}: Fixed filing status typo")
        expect(ordinary.corrects_election_id).to be_nil
        expect(AuditLog.where(action: "employee_w4#paper_corrected", record_id: ordinary.id)).to be_empty

        expect { post_correction }.to change { fresh.employee_w4_elections.count }.by(1)
        expect(response).to have_http_status(:created), response.body
        corrected = fresh.employee_w4_elections.find(response.parsed_body.dig("data", "id"))
        expect(corrected.id).not_to eq(ordinary.id)
        expect(corrected.corrects_election_id).to eq(original.id)
        expect(AuditLog.where(action: "employee_w4#paper_corrected", record_id: corrected.id).count).to eq(1)
      end

      it "does not take a later ordinary paper entry with a correction-style reason for a retry, and says the original is superseded" do
        saved_correction(reason: "Correction to election ##{original.id}: Fixed filing status typo")

        expect { post_correction }.not_to change { fresh.employee_w4_elections.count }
        expect(response).to have_http_status(:unprocessable_entity)
        expect(response.parsed_body.dig("details", "w4_corrects_election_id").first).to include("superseded")
        expect(AuditLog.where(action: "employee_w4#paper_corrected").count).to eq(0)
      end

      it "does not take a correction audited against another election for a retry of this one" do
        legacy = saved_earlier_ordinary_entry(reason: "Correction to election ##{original.id}: Fixed filing status typo")
        record_correction_audit(legacy, corrected_id: original.id + 1000)

        expect { post_correction }.to change { fresh.employee_w4_elections.count }.by(1)
        expect(response).to have_http_status(:created), response.body
        expect(response.parsed_body.dig("data", "id")).not_to eq(legacy.id)
      end

      it "does not take an unlinked row with other reason text for a correction of the original" do
        saved_correction(reason: "Fixed filing status typo")

        expect { post_correction }.not_to change { fresh.employee_w4_elections.count }
        expect(response).to have_http_status(:unprocessable_entity)
        expect(response.parsed_body.dig("details", "w4_corrects_election_id").first).to include("superseded")
      end

      it "does not take a correction linked to another election for a retry of this one" do
        other = saved_correction(reason: "Earlier paper W-4", effective_on: Date.new(2026, 6, 12), filing_status: "head_of_household")
        saved_correction(reason: "Correction to election ##{original.id}: Fixed filing status typo", corrects_election_id: other.id)

        post_correction
        expect(response).to have_http_status(:unprocessable_entity)
      end
    end

    it "does not treat default_withholding as a post-deadline exempt replacement in the renewal list", frozen_at: Time.utc(2027, 2, 20, 2) do
      emp = create(:employee, company: company, first_name: "Jamie", last_name: "DefaultPost", hire_date: Date.new(2026, 1, 5))
      emp.employee_w4_elections.create!(
        company: company,
        effective_on: Date.new(2026, 2, 1),
        filing_status: "single",
        w4_form_version: 2026,
        w4_signed_on: Date.new(2026, 1, 20),
        received_on: Date.new(2026, 1, 22),
        receipt_method: "paper",
        withholding_exempt: true,
        exempt_tax_year: 2026,
        w4_source_reference: "Client office: Binder Z",
        source: "paper",
        reason: "2026 exempt claim",
        created_by: admin
      )
      emp.employee_w4_elections.create!(
        company: company,
        effective_on: Date.new(2027, 2, 17),
        filing_status: "single",
        w4_form_version: 2026,
        source: "default_withholding",
        reason: "Approved default withholding",
        created_by: admin
      )

      get "/api/v1/admin/w4_exempt_renewals", params: { tax_year: 2026 }, headers: auth_headers(admin)
      expect(response).to have_http_status(:ok), response.body
      row = response.parsed_body.dig("data", "employees").find { |r| r["employee_id"] == emp.id }
      expect(row).to include(
        "renewal_status" => "lapsed",
        "replacement_election_id" => nil,
        "replacement_effective_on" => nil
      )
    end
  end
end
