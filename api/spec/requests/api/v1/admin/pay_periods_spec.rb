# frozen_string_literal: true

require "rails_helper"

RSpec.describe "Api::V1::Admin::PayPeriods", :check_write_guard, type: :request do
  before { ensure_verified_test_tax_years(2024, 2025, 2026) }
  let(:anchor_date) { Date.new(2026, 6, 15) }
  let!(:organization) { create(:organization, name: "Pay Period Firm") }
  let!(:company) { Company.create!(name: "Test Company", organization: organization) }
  let!(:department) { Department.create!(name: "Engineering", company: company) }
  let!(:admin_user) do
    User.create!(
      company: company,
      email: "admin-pay-periods-#{company.id}@example.com",
      name: "Pay Period Admin",
      role: "admin",
      active: true
    )
  end
  let!(:employee) do
    Employee.create!(
      company: company,
      department: department,
      first_name: "John",
      last_name: "Doe",
      email: "john@example.com",
      employment_type: "hourly",
      ssn_encrypted: "900-70-0010",
      pay_rate: 15.00,
      pay_frequency: "biweekly",
      filing_status: "single",
      allowances: 1,
      address_line1: "123 Payroll Way",
      city: "Hagatna",
      state: "GU",
      zip: "96910",
      status: "active",
      hire_date: anchor_date - 1.year
    )
  end
  let!(:pay_period) do
    PayPeriod.create!(
      company: company,
      start_date: anchor_date - 14.days,
      end_date: anchor_date,
      pay_date: anchor_date + 3.days,
      status: "draft"
    )
  end

  before do
    # Stub company_id for tests
    allow_any_instance_of(Api::V1::Admin::PayPeriodsController).to receive(:current_company_id).and_return(company.id)
    allow_any_instance_of(Api::V1::Admin::PayPeriodsController).to receive(:current_user).and_return(admin_user)
    allow_any_instance_of(Api::V1::Admin::PayPeriodsController).to receive(:current_user_id).and_return(1)
  end

  it "keeps the non-user current actor in automatic audit logs for a dual-role request" do
    actor = AuditActor.kiosk(id: "lobby", name: "Lobby kiosk")
    allow(Current).to receive(:actor).and_return(actor)

    post "/api/v1/admin/pay_periods", params: { pay_period: {
      start_date: pay_period.end_date + 1.day, end_date: pay_period.end_date + 14.days, pay_date: pay_period.end_date + 17.days
    } }

    expect(response).to have_http_status(:created)
    expect(AuditLog.find_by!(action: "pay_periods#create", company: company))
      .to have_attributes(user_id: nil, actor_type: "kiosk", actor_id: "lobby", actor_name: "Lobby kiosk")
  end

  it "records a wage review with a server-owned identity and time for the current warning only" do
    pay_period.update!(pay_date: pay_period.end_date + 8.days)
    url = "/api/v1/admin/pay_periods/#{pay_period.id}"
    get url
    warning = response.parsed_body.dig("pay_period", "wage_warnings").find { |entry| entry["code"] == "late_payday" }
    expect(warning).to include("review" => nil)

    post "#{url}/review_wage_warning", params: { warning_key: warning.fetch("key"), reason: "  " }
    expect(response).to have_http_status(:unprocessable_entity)

    expect do
      post "#{url}/review_wage_warning", params: { warning_key: warning.fetch("key"), reason: " Confirmed delivery date ", owner: "Other" }
      expect(response).to have_http_status(:ok)
    end.to change { AuditLog.where(action: PayrollWageWarnings::REVIEW_ACTION).count }.by(1)

    get url
    review = response.parsed_body.dig("pay_period", "wage_warnings", 0, "review")
    expect(review).to include("reason" => "Confirmed delivery date", "owner" => admin_user.name)
    expect(Time.iso8601(review.fetch("reviewed_at"))).to be_within(10.seconds).of(Time.current)

    pay_period.update!(pay_date: pay_period.end_date + 9.days)
    post "#{url}/review_wage_warning", params: { warning_key: warning.fetch("key"), reason: "Old date" }
    expect(response).to have_http_status(:conflict)
    get url
    expect(response.parsed_body.dig("pay_period", "wage_warnings", 0, "review")).to be_nil
  end

  describe "check numbering permissions and summary" do
    it "rejects a starting number from an accountant without changing the company" do
      admin_user.update!(role: "accountant")
      original = company.next_check_number
      post "/api/v1/admin/pay_periods", params: { pay_period: { start_date: anchor_date, end_date: anchor_date + 14, pay_date: anchor_date + 17, starting_check_number: "1250" } }
      expect(response).to have_http_status(:unprocessable_entity)
      expect(company.reload.next_check_number).to eq(original)
      expect(response.parsed_body["error"]).to include("access required")
    end

    it "reports the company counter and highest numeric check across both sources" do
      pay_period.update!(status: "approved")
      create(:payroll_item, employee: employee, pay_period: pay_period, check_number: "1234", replaced_check_number: "1800")
      create(:non_employee_check, company: company, check_number: "1500")
      get "/api/v1/admin/pay_periods/#{pay_period.id}"
      expect(response).to have_http_status(:ok)
      expect(response.parsed_body.dig("pay_period", "check_number_summary")).to include("next_check_number" => company.next_check_number, "last_used_check_number" => 1800, "can_change" => true)
      admin_user.update!(role: "accountant")
      get "/api/v1/admin/pay_periods/#{pay_period.id}"
      expect(response.parsed_body.dig("pay_period", "check_number_summary", "can_change")).to be(false)
    end
  end

  describe "GET /api/v1/admin/pay_periods" do
    it "returns all pay periods for the company" do
      get "/api/v1/admin/pay_periods"

      expect(response).to have_http_status(:ok)
      json = JSON.parse(response.body)
      expect(json["pay_periods"].length).to eq(1)
      expect(json["pay_periods"][0]["status"]).to eq("draft")
    end

    it "includes processing lifecycle fields for list transparency" do
      committed_at = Time.zone.parse("2026-03-30 05:00:06")
      pay_period.update!(status: "committed", committed_at: committed_at, created_by_id: admin_user.id)
      AuditLog.create!(
        user: admin_user,
        company: company,
        action: "pay_periods#commit",
        record_type: "pay_periods",
        record_id: pay_period.id,
        metadata: {},
        created_at: committed_at + 1.second
      )

      get "/api/v1/admin/pay_periods"

      json = JSON.parse(response.body)
      period = json["pay_periods"].first
      expect(period["processed_at"]).to be_present
      expect(period["processed_at"]).to match(/(?:Z|[+-]\d{2}:\d{2})\z/)
      expect(Time.iso8601(period["processed_at"])).to eq(committed_at)
      expect(period["processed_by_name"]).to eq("Pay Period Admin")
      expect(period.dig("lifecycle", "created", "actor_name")).to eq("Pay Period Admin")
      expect(period.dig("lifecycle", "committed", "actor_name")).to eq("Pay Period Admin")
      expect(period.dig("lifecycle", "committed")).not_to have_key("actor_id")
      expect(period.dig("lifecycle", "committed")).not_to have_key("actor_email")
    end

    it "shows the snapshot actor for lifecycle and pay-date corrections without a user" do
      actor = AuditActor.system_job("Payroll maintenance")
      AuditLog.record!(actor: actor, company_id: company.id, action: "pay_periods#commit",
        record_type: "pay_periods", record_id: pay_period.id)
      AuditLog.record!(actor: actor, company_id: company.id, action: "correct_committed_pay_date",
        record_type: "PayPeriod", record_id: pay_period.id)

      get "/api/v1/admin/pay_periods"

      expect(response).to have_http_status(:ok)
      period = response.parsed_body.fetch("pay_periods").first
      expect(period.dig("lifecycle", "committed", "actor_name")).to eq(actor.name)
      expect(period.dig("pay_date_corrections", 0, "corrected_by_name")).to eq(actor.name)
    end

    it "does not expose creator names from unrelated companies" do
      other_company = Company.create!(name: "Other Company", organization: create(:organization, name: "Other Firm"))
      other_user = User.create!(
        company: other_company,
        email: "other-creator@example.com",
        name: "Other Creator",
        role: "manager",
        active: true
      )
      pay_period.update!(created_by_id: other_user.id)

      get "/api/v1/admin/pay_periods"

      period = JSON.parse(response.body)["pay_periods"].first
      expect(period.dig("lifecycle", "created", "actor_name")).to be_nil
    end

    it "filters by status" do
      PayPeriod.create!(company: company, start_date: anchor_date - 28.days, end_date: anchor_date - 14.days, pay_date: anchor_date - 11.days, status: "committed")

      get "/api/v1/admin/pay_periods", params: { status: "draft" }

      json = JSON.parse(response.body)
      expect(json["pay_periods"].length).to eq(1)
      expect(json["pay_periods"][0]["status"]).to eq("draft")
    end

    it "orders newest pay periods first by period chronology instead of pay date chronology" do
      pay_period.destroy!

      mar_1_original = PayPeriod.create!(
        company: company,
        start_date: Date.new(2026, 3, 1),
        end_date: Date.new(2026, 3, 15),
        pay_date: Date.new(2026, 3, 30),
        status: "committed"
      )
      mar_1_correction = PayPeriod.create!(
        company: company,
        start_date: Date.new(2026, 3, 1),
        end_date: Date.new(2026, 3, 15),
        pay_date: Date.new(2026, 3, 30),
        status: "committed"
      )
      mar_16 = PayPeriod.create!(
        company: company,
        start_date: Date.new(2026, 3, 16),
        end_date: Date.new(2026, 3, 31),
        pay_date: Date.new(2026, 4, 16),
        status: "committed"
      )
      apr_1 = PayPeriod.create!(
        company: company,
        start_date: Date.new(2026, 4, 1),
        end_date: Date.new(2026, 4, 15),
        pay_date: Date.new(2026, 4, 15),
        status: "committed"
      )

      get "/api/v1/admin/pay_periods"

      ids = response.parsed_body.fetch("pay_periods").map { |period| period.fetch("id") }
      expect(ids).to eq([ apr_1.id, mar_16.id, mar_1_correction.id, mar_1_original.id ])
    end
  end

  describe "POST /api/v1/admin/pay_periods/:id/adopt_confirmed_workweek" do
    let!(:legacy_workweek) do
      company.company_workweeks.create!(
        starts_on_weekday: 0,
        starts_at_minutes: 0,
        timezone: "Pacific/Guam",
        source: "legacy_system_default",
        confirmation_status: "needs_confirmation",
        effective_on: Date.new(2026, 1, 1),
        ends_on: Date.new(2026, 8, 1)
      )
    end
    let!(:confirmed_workweek) do
      company.company_workweeks.create!(
        starts_on_weekday: 0,
        starts_at_minutes: 0,
        timezone: "Pacific/Guam",
        source: "operator_confirmed",
        confirmation_status: "confirmed",
        confirmed_by: admin_user,
        confirmed_at: Time.current,
        notes: "Confirmed with the employer",
        effective_on: Date.new(2026, 8, 2)
      )
    end

    before do
      pay_period.update_columns(
        start_date: Date.new(2026, 8, 2),
        end_date: Date.new(2026, 8, 15),
        pay_date: Date.new(2026, 8, 31),
        company_workweek_id: legacy_workweek.id
      )
    end

    it "adopts an exact matching confirmed workweek for an empty draft" do
      get "/api/v1/admin/pay_periods/#{pay_period.id}"

      expect(response).to have_http_status(:ok)
      expect(response.parsed_body.dig("pay_period", "confirmed_workweek_adoption", "available")).to be(true)

      expect {
        post "/api/v1/admin/pay_periods/#{pay_period.id}/adopt_confirmed_workweek"
      }.to change {
        AuditLog.where(action: "pay_periods#adopt_confirmed_workweek", record_id: pay_period.id).count
      }.by(1)

      expect(response).to have_http_status(:ok)
      expect(pay_period.reload.company_workweek).to eq(confirmed_workweek)
      expect(response.parsed_body.dig("pay_period", "compliance_warnings")).to be_empty
      expect(response.parsed_body.dig("pay_period", "confirmed_workweek_adoption", "available")).to be(false)
      expect(AuditLog.last).to have_attributes(
        user: admin_user,
        company: company,
        record_type: "PayPeriod"
      )
      expect(AuditLog.last.metadata).to include(
        "previous_company_workweek_id" => legacy_workweek.id,
        "confirmed_company_workweek_id" => confirmed_workweek.id,
        "starts_on_weekday" => 0,
        "starts_at_minutes" => 0,
        "timezone" => "Pacific/Guam"
      )
    end

    it "adopts the confirmed workweek for a populated draft and invalidates its prior calculation" do
      item = create(:payroll_item, pay_period: pay_period, employee: employee, company: company)
      pay_period.update_columns(calculated_at: Time.current, calculated_by_id: admin_user.id)

      post "/api/v1/admin/pay_periods/#{pay_period.id}/adopt_confirmed_workweek"

      expect(response).to have_http_status(:ok)
      expect(pay_period.reload).to have_attributes(
        company_workweek: confirmed_workweek,
        calculated_at: nil,
        calculated_by_id: nil
      )
      expect(pay_period.payroll_items).to contain_exactly(item)
      expect(response.parsed_body.dig("pay_period", "compliance_warnings")).to be_empty
      expect(AuditLog.last.metadata).to include("calculation_invalidated" => true)
    end

    it "refuses a confirmed workweek whose legal boundary does not match" do
      confirmed_workweek.update!(starts_on_weekday: 1)

      post "/api/v1/admin/pay_periods/#{pay_period.id}/adopt_confirmed_workweek"

      expect(response).to have_http_status(:unprocessable_entity)
      expect(response.parsed_body.fetch("error")).to include("same weekday, start time, and timezone")
      expect(pay_period.reload.company_workweek).to eq(legacy_workweek)
    end

    it "requires manager or admin access" do
      accountant = create(:user, company: company, organization: organization, role: "accountant")
      allow_any_instance_of(Api::V1::Admin::PayPeriodsController).to receive(:current_user).and_return(accountant)

      post "/api/v1/admin/pay_periods/#{pay_period.id}/adopt_confirmed_workweek"

      expect(response).to have_http_status(:forbidden)
      expect(response.parsed_body.fetch("error")).to eq("Manager, admin, or Client management access required")
      expect(pay_period.reload.company_workweek).to eq(legacy_workweek)
    end
  end

  describe "POST /api/v1/admin/pay_periods/:id/generate_fit_check" do
    before do
      pay_period.update!(status: "committed", committed_at: Time.current)
      company.update!(next_check_number: 8100)
    end

    it "creates the FIT check as a draft without a number, never using a number nobody saw" do
      create(:payroll_item,
        company: company,
        pay_period: pay_period,
        employee: employee,
        employment_type: "hourly",
        withholding_tax: 43.13,
        additional_withholding: 0,
        voided: false)

      post "/api/v1/admin/pay_periods/#{pay_period.id}/generate_fit_check"

      expect(response).to have_http_status(:ok)
      fit_check = pay_period.non_employee_checks.find_by!(auto_generated_type: "fit_deposit")
      expect(fit_check).to have_attributes(check_number: nil, check_status: "pending")
      expect(fit_check.payroll_liability_check_allocations.sum(:amount)).to eq(43.13)
      expect(company.reload.next_check_number).to eq(8100)
      expect(response.parsed_body).to include(
        "check_number" => nil,
        "created" => true,
        "number_assigned" => false
      )
      expect(response.parsed_body.fetch("message")).to include("draft")
    end

    it "leaves an existing unnumbered FIT check a draft when generation is requested again" do
      create(:payroll_item,
        company: company,
        pay_period: pay_period,
        employee: employee,
        employment_type: "hourly",
        withholding_tax: 43.13,
        additional_withholding: 0,
        voided: false)
      PayrollLiabilityPostingService.post!(pay_period: pay_period, actor: admin_user)
      fit_check = create(:non_employee_check,
        company: company,
        pay_period: pay_period,
        amount: 43.13,
        payable_to: "Treasurer of Guam",
        payment_period_type: "pay_period",
        tax_year: nil,
        tax_month: nil,
        auto_generated_type: "fit_deposit",
        check_type: "tax_deposit",
        check_number: nil)

      post "/api/v1/admin/pay_periods/#{pay_period.id}/generate_fit_check"

      expect(response).to have_http_status(:ok)
      expect(fit_check.reload.check_number).to be_nil
      expect(company.reload.next_check_number).to eq(8100)
      expect(fit_check.payroll_liability_check_allocations.sum(:amount)).to eq(fit_check.amount)
      expect(response.parsed_body).to include(
        "check_id" => fit_check.id,
        "check_number" => nil,
        "created" => false,
        "number_assigned" => false
      )
    end

    it "reports an existing electronic FIT payment as existing, never as a draft to number" do
      create(:payroll_item, company: company, pay_period: pay_period, employee: employee, employment_type: "hourly",
        withholding_tax: 43.13, additional_withholding: 0, voided: false)
      PayrollLiabilityPostingService.post!(pay_period: pay_period, actor: admin_user)
      eftps = create(:non_employee_check, company: company, pay_period: pay_period, amount: 43.13,
        payable_to: "Treasurer of Guam", payment_period_type: "pay_period", tax_year: nil, tax_month: nil,
        auto_generated_type: "fit_deposit", check_type: "tax_deposit", payment_method: "ach", check_number: nil)

      expect { post "/api/v1/admin/pay_periods/#{pay_period.id}/generate_fit_check" }
        .not_to change { [ NonEmployeeCheck.where(pay_period: pay_period).pluck(:id), company.reload.next_check_number ] }

      expect(response).to have_http_status(:ok)
      expect(response.parsed_body).to include("outcome" => "existing", "check_id" => eftps.id, "check_number" => nil,
        "created" => false, "number_assigned" => false)
      expect(response.parsed_body.fetch("message")).to include("electronic payment")
      expect(eftps.reload.check_number).to be_nil
    end

    it "says an already-paid FIT check with no number is paid, not a draft to number" do
      create(:payroll_item, company: company, pay_period: pay_period, employee: employee, employment_type: "hourly",
        withholding_tax: 43.13, additional_withholding: 0, voided: false)
      post "/api/v1/admin/pay_periods/#{pay_period.id}/generate_fit_check"
      fit_check = pay_period.non_employee_checks.find_by!(auto_generated_type: "fit_deposit")
      expect(fit_check.payroll_liability_check_allocations).to exist
      # Paid before this release, when a number could still be cleared.
      fit_check.update_columns(printed_at: 2.days.ago, paid_at: 1.day.ago, paid_by_id: admin_user.id)

      expect { post "/api/v1/admin/pay_periods/#{pay_period.id}/generate_fit_check" }
        .not_to change { [ NonEmployeeCheck.where(pay_period: pay_period).pluck(:id), company.reload.next_check_number ] }

      # Refused like any paid FIT check (Phase A), with its own answer.
      expect(response).to have_http_status(:unprocessable_content)
      expect(response.parsed_body).to include("outcome" => "paid_without_number", "check_id" => fit_check.id,
        "check_number" => nil, "created" => false, "number_assigned" => false)
      expect(response.parsed_body.fetch("error")).to include("already paid without a check number")
      expect(response.parsed_body.fetch("error")).not_to include("draft")
      expect(fit_check.reload.check_number).to be_nil
    end

    it "records generating the FIT check in Activity only when one is generated, and numbering only when it is numbered" do
      allow_any_instance_of(Api::V1::Admin::CheckNumbersController).to receive(:current_company_id).and_return(company.id)
      allow_any_instance_of(Api::V1::Admin::CheckNumbersController).to receive(:current_user).and_return(admin_user)
      create(:payroll_item, company: company, pay_period: pay_period, employee: employee, employment_type: "hourly",
        withholding_tax: 43.13, additional_withholding: 0, voided: false)
      generated = -> { AuditLog.where(company_id: company.id, action: "pay_periods#generate_fit_check").count }
      numbered = -> { AuditLog.where(company_id: company.id, action: "non_employee_checks#updated").count }

      post "/api/v1/admin/pay_periods/#{pay_period.id}/generate_fit_check"
      expect(response.parsed_body.fetch("created")).to be(true)
      fit_check = pay_period.non_employee_checks.find_by!(auto_generated_type: "fit_deposit")
      expect(generated.call).to eq(1)

      # Asked again before the number is saved: nothing is generated, so
      # Activity gains nothing, and no second check exists.
      expect { post "/api/v1/admin/pay_periods/#{pay_period.id}/generate_fit_check" }
        .not_to change { [ generated.call, numbered.call, NonEmployeeCheck.where(pay_period: pay_period).pluck(:id) ] }
      expect(response.parsed_body).to include("created" => false, "check_id" => fit_check.id)

      patch "/api/v1/admin/pay_periods/#{pay_period.id}/check_numbers", params: {
        changes: [ { source_type: "non_employee_check", source_id: fit_check.id, **reviewed_worksheet_row(fit_check), check_number: "8000" } ],
        reason: "Saved from the non-employee Checks worksheet"
      }, as: :json
      expect(response).to have_http_status(:ok)
      expect(fit_check.reload.check_number).to eq("8000")
      expect(numbered.call).to eq(1)

      # Asked again after numbering: still nothing recorded as generated.
      expect { post "/api/v1/admin/pay_periods/#{pay_period.id}/generate_fit_check" }.not_to change { [ generated.call, numbered.call ] }
    end

    it "rechecks a committed payroll voided after request loading before creating or numbering a FIT payment" do
      item = create(:payroll_item, company: company, pay_period: pay_period, employee: employee,
        withholding_tax: 43.13, additional_withholding: 5, voided: false)
      # Keep the controller's initially loaded instance stale so the financial
      # lock must reload it before checking the void state or using its items.
      allow_any_instance_of(Api::V1::Admin::PayPeriodsController).to receive(:set_pay_period).and_wrap_original do |original|
        original.call
        pay_period.update!(correction_status: "voided", voided_at: Time.current, void_reason: "Retained voided payroll")
      end
      retained_item = item.attributes

      expect do
        post "/api/v1/admin/pay_periods/#{pay_period.id}/generate_fit_check"
      end.not_to change {
        [ NonEmployeeCheck.count, PayrollLiabilityPosting.count, PayrollLiabilityEntry.count,
          PayrollLiabilityCheckAllocation.count, company.reload.next_check_number ]
      }

      expect(response).to have_http_status(:unprocessable_entity)
      expect(response.parsed_body["error"]).to eq("Cannot generate a FIT check for a voided payroll")
      expect(pay_period.reload).to have_attributes(status: "committed", correction_status: "voided")
      expect(pay_period.voided_at).to be_present
      expect(item.reload.attributes).to eq(retained_item)
    end

    it "rejects reuse of an unnumbered FIT payment after its committed payroll is voided" do
      create(:payroll_item, company: company, pay_period: pay_period, employee: employee,
        withholding_tax: 43.13, additional_withholding: 0, voided: false)
      PayrollLiabilityPostingService.post!(pay_period: pay_period, actor: admin_user)
      fit_check = create(:non_employee_check,
        company: company, pay_period: pay_period, amount: 43.13, payable_to: "Treasurer of Guam",
        payment_period_type: "pay_period", tax_year: nil, tax_month: nil,
        auto_generated_type: "fit_deposit", check_type: "tax_deposit", check_number: nil)
      pay_period.update!(correction_status: "voided", voided_at: Time.current, void_reason: "Retained voided payroll")
      retained_check = fit_check.attributes

      expect do
        post "/api/v1/admin/pay_periods/#{pay_period.id}/generate_fit_check"
      end.not_to change {
        [ NonEmployeeCheck.count, PayrollLiabilityPosting.count, PayrollLiabilityEntry.count,
          PayrollLiabilityCheckAllocation.count, company.reload.next_check_number ]
      }

      expect(response).to have_http_status(:unprocessable_entity)
      expect(response.parsed_body["error"]).to eq("Cannot generate a FIT check for a voided payroll")
      expect(fit_check.reload.attributes).to eq(retained_check)
    end
  end

  describe "GET /api/v1/admin/pay_periods/:id" do
    it "returns the pay period with payroll items" do
      get "/api/v1/admin/pay_periods/#{pay_period.id}"

      expect(response).to have_http_status(:ok)
      json = JSON.parse(response.body)
      expect(json["pay_period"]["id"]).to eq(pay_period.id)
      expect(json["pay_period"]).to have_key("payroll_items")
    end

    it "returns the item's own check-date override apart from the printed date, so an edit can't save the run's date as an override" do
      unset = create(:payroll_item, company: company, pay_period: pay_period, employee: employee, check_date: nil)
      overridden = create(:payroll_item, company: company, pay_period: pay_period, employee: create(:employee, company: company),
        check_date: pay_period.pay_date - 1)
      get "/api/v1/admin/pay_periods/#{pay_period.id}"
      rows = response.parsed_body.dig("pay_period", "payroll_items").index_by { |row| row["id"] }
      expect(rows.fetch(unset.id).values_at("check_date", "effective_check_date")).to eq([ nil, pay_period.pay_date.iso8601 ])
      expect(rows.fetch(overridden.id).values_at("check_date", "effective_check_date"))
        .to eq([ (pay_period.pay_date - 1).iso8601, (pay_period.pay_date - 1).iso8601 ])
    end

    it "exposes earning provenance for draft estimates without changing saved components" do
      item = create(:payroll_item, company: company, pay_period: pay_period, employee: employee,
        custom_earnings: [ { "label" => "One-time work", "amount" => 55 } ],
        custom_columns_data: { "custom_earnings_source" => "manual", "payroll_adjustments_overridden" => true })
      get "/api/v1/admin/pay_periods/#{pay_period.id}"
      row = response.parsed_body.fetch("pay_period").fetch("payroll_items").find { |entry| entry["id"] == item.id }
      expect(row.fetch("draft_earning_sources")).to include("custom_earnings" => "manual", "payroll_adjustments_overridden" => true)
      expect(item.reload.custom_earnings).to eq([ { "label" => "One-time work", "amount" => 55.0 } ])
    end

    it "batches payment activity across the whole run while preserving cancellation guards" do
      pay_period.update!(status: "committed", committed_at: Time.current)
      items = 4.times.map do |index|
        create(:payroll_item, company: company, pay_period: pay_period,
          employee: create(:employee, company: company), payment_delivery_method: "paper_check",
          check_number: (8301 + index).to_s, gross_pay: 600, net_pay: 500)
      end
      items[0].check_events.create!(user: admin_user, event_type: "printed", check_number: "8301")
      items[1].check_events.create!(user: admin_user, event_type: "printed", check_number: "old-8302")
      pay_period.check_print_runs.create!(company: company, created_by: admin_user,
        check_stock_type: "standard", storage_key: "synthetic-#{SecureRandom.uuid}",
        filename: "synthetic-checks.pdf", sha256: "a" * 64, byte_size: 100,
        selected_count: 2, generated_at: Time.current,
        manifest: [
          { "source_type" => "payroll_item", "source_id" => items[2].id },
          { "source_type" => "payroll_item", "source_id" => items[3].id, "check_number" => "old-8304" }
        ])
      queries = []
      callback = ->(_name, _start, _finish, _id, payload) { queries << payload[:sql] unless payload[:name] == "SCHEMA" }
      ActiveSupport::Notifications.subscribed(callback, "sql.active_record") do
        get "/api/v1/admin/pay_periods/#{pay_period.id}"
      end
      expect(response).to have_http_status(:ok)
      modes = response.parsed_body.dig("pay_period", "payroll_items").to_h do |row|
        [ row["id"], row.dig("payment_method_change", "mode") ]
      end
      expect(modes).to include(items[0].id => "retire_check", items[1].id => "simple",
        items[2].id => "retire_check", items[3].id => "simple")
      expect(queries.grep(/FROM "check_events"/).size).to eq(1)
      expect(queries.grep(/FROM "check_print_runs"/).size).to eq(1)
      expect(queries.grep(/FROM "check_reconciliation_events"/).size).to eq(1)
    end

    it "returns audit-backed lifecycle events" do
      AuditLog.create!(
        user: admin_user,
        company: company,
        action: "pay_periods#run_payroll",
        record_type: "pay_periods",
        record_id: pay_period.id,
        metadata: {}
      )
      AuditLog.create!(
        user: admin_user,
        company: company,
        action: "pay_periods#unapprove",
        record_type: "pay_periods",
        record_id: pay_period.id,
        metadata: {}
      )

      get "/api/v1/admin/pay_periods/#{pay_period.id}"

      json = JSON.parse(response.body)
      expect(json.dig("pay_period", "lifecycle", "created", "timestamp")).to be_present
      expect(json.dig("pay_period", "lifecycle", "calculated", "actor_name")).to eq("Pay Period Admin")
      expect(json.dig("pay_period", "lifecycle", "unapproved", "timestamp")).to be_present
      expect(json.dig("pay_period", "lifecycle", "unapproved")).not_to have_key("actor_id")
      expect(json.dig("pay_period", "lifecycle", "unapproved")).not_to have_key("actor_email")
    end

    it "counts each approval so a re-approval is not mistaken for the first" do
      2.times do
        AuditLog.create!(user: admin_user, company: company, action: "pay_periods#approve",
          record_type: "pay_periods", record_id: pay_period.id, metadata: {})
      end
      AuditLog.create!(user: admin_user, company: company, action: "pay_periods#unapprove",
        record_type: "pay_periods", record_id: pay_period.id, metadata: {})

      get "/api/v1/admin/pay_periods/#{pay_period.id}"

      lifecycle = response.parsed_body.dig("pay_period", "lifecycle")
      expect(lifecycle.dig("approved", "count")).to eq(2)
      expect(lifecycle.dig("unapproved", "count")).to eq(1)
    end

    it "counts only completed calculations as the calculation milestone" do
      completed = AuditLog.create!(user: admin_user, company: company, action: "pay_periods#run_payroll", record_type: "pay_periods",
        record_id: pay_period.id, metadata: { business_summary: { outcome: "completed" } }, created_at: 2.hours.ago)
      AuditLog.create!(user: admin_user, company: company, action: "pay_periods#run_payroll", record_type: "pay_periods",
        record_id: pay_period.id, metadata: { business_summary: { outcome: "partial" } }, created_at: 1.hour.ago)

      get "/api/v1/admin/pay_periods/#{pay_period.id}"

      calculated = response.parsed_body.dig("pay_period", "lifecycle", "calculated")
      expect(calculated["count"]).to eq(1)
      expect(Time.zone.parse(calculated["timestamp"])).to be_within(1.second).of(completed.created_at)
    end
  end

  describe "POST /api/v1/admin/pay_periods" do
    it "creates a new pay period" do
      params = {
        pay_period: {
          start_date: anchor_date,
          end_date: anchor_date + 14.days,
          pay_date: anchor_date + 17.days
        }
      }

      expect {
        post "/api/v1/admin/pay_periods", params: params
      }.to change(PayPeriod, :count).by(1)

      expect(response).to have_http_status(:created)
      json = JSON.parse(response.body)
      expect(json["pay_period"]["status"]).to eq("draft")
      creation = AuditLog.find_by!(record_type: "pay_periods", record_id: json["pay_period"]["id"], action: "pay_periods#create")
      expect(creation.user_id).to eq(admin_user.id)
      expect(json["pay_period"]["run_purpose"]).to eq("regular")
      expect(json["pay_period"]["includes_base_salary"]).to be(true)
      expect(json["pay_period"]["includes_recurring_items"]).to be(true)
    end

    it "creates only a parallel comparison when the successor cutover is not approved" do
      source_company = create(:company, organization: organization)
      batch = create(:historical_import_batch, company: company, status: "locked")
      PayrollGoLiveReview.create!(
        company: company,
        source_company: source_company,
        historical_import_batch: batch,
        effective_on: anchor_date,
        plan_digest: "d" * 64,
        status: "setup_applied"
      )

      post "/api/v1/admin/pay_periods", params: {
        pay_period: {
          start_date: anchor_date,
          end_date: anchor_date + 14.days,
          pay_date: anchor_date + 17.days
        }
      }

      expect(response).to have_http_status(:created)
      expect(response.parsed_body.dig("pay_period", "parallel_run")).to be(true)
      expect(PayPeriod.order(:id).last).to be_parallel_run
    end

    it "does not let a comparison run change the live check sequence" do
      source_company = create(:company, organization: organization)
      batch = create(:historical_import_batch, company: company, status: "locked")
      PayrollGoLiveReview.create!(
        company: company,
        source_company: source_company,
        historical_import_batch: batch,
        effective_on: anchor_date,
        plan_digest: "d" * 64,
        status: "setup_applied"
      )
      company.update!(next_check_number: 4100)

      post "/api/v1/admin/pay_periods", params: {
        pay_period: {
          start_date: anchor_date,
          end_date: anchor_date + 14.days,
          pay_date: anchor_date + 17.days,
          starting_check_number: "9900"
        }
      }

      expect(response).to have_http_status(:unprocessable_content)
      expect(response.parsed_body.fetch("error")).to eq("Starting check number is not used for comparison runs")
      expect(company.reload.next_check_number).to eq(4100)
    end

    it "defaults a non-regular run to no base salary" do
      post "/api/v1/admin/pay_periods", params: {
        pay_period: {
          start_date: anchor_date,
          end_date: anchor_date + 14.days,
          pay_date: anchor_date + 17.days,
          run_purpose: "bonus"
        }
      }

      expect(response).to have_http_status(:created)
      period = PayPeriod.order(:id).last
      expect(period.run_purpose).to eq("bonus")
      expect(period.includes_base_salary).to be(false)
      expect(period.includes_recurring_items).to be(false)
      expect(period.run_purpose_source).to eq("operator_selected")
    end

    it "allows an operator to explicitly include recurring setup on a special run" do
      post "/api/v1/admin/pay_periods", params: {
        pay_period: {
          start_date: anchor_date,
          end_date: anchor_date + 14.days,
          pay_date: anchor_date + 17.days,
          run_purpose: "bonus",
          includes_recurring_items: true
        }
      }

      expect(response).to have_http_status(:created)
      expect(PayPeriod.order(:id).last).to have_attributes(
        run_purpose: "bonus",
        includes_base_salary: false,
        includes_recurring_items: true
      )
    end

    it "rejects base salary on an off-cycle tips run" do
      post "/api/v1/admin/pay_periods", params: {
        pay_period: {
          start_date: anchor_date,
          end_date: anchor_date + 14.days,
          pay_date: anchor_date + 17.days,
          run_purpose: "off_cycle_tips",
          includes_base_salary: true
        }
      }

      expect(response).to have_http_status(:unprocessable_content)
      expect(response.parsed_body.fetch("errors").join(" ")).to match(/base salary/i)
    end

    it "records operator intent when a draft run purpose changes" do
      patch "/api/v1/admin/pay_periods/#{pay_period.id}", params: {
        pay_period: { run_purpose: "commission" }
      }

      expect(response).to have_http_status(:ok)
      expect(pay_period.reload.run_purpose).to eq("commission")
      expect(pay_period.includes_base_salary).to be(false)
      expect(pay_period.includes_recurring_items).to be(false)
      expect(pay_period.run_purpose_source).to eq("operator_selected")
    end

    it "optionally updates the company starting check number" do
      company.update!(next_check_number: 1000)

      post "/api/v1/admin/pay_periods", params: {
        pay_period: {
          start_date: anchor_date,
          end_date: anchor_date + 14.days,
          pay_date: anchor_date + 17.days,
          starting_check_number: "1250"
        }
      }

      expect(response).to have_http_status(:created)
      expect(company.reload.next_check_number).to eq(1250)
    end

    it "allows an unused starting check number that is lower than the current sequence" do
      company.update!(next_check_number: 1000)

      expect {
        post "/api/v1/admin/pay_periods", params: {
          pay_period: {
            start_date: anchor_date,
            end_date: anchor_date + 14.days,
            pay_date: anchor_date + 17.days,
            starting_check_number: "999"
          }
        }
      }.to change(PayPeriod, :count).by(1)

      expect(response).to have_http_status(:created)
      expect(company.reload.next_check_number).to eq(999)
    end

    it "rejects a starting check number that has already been used" do
      company.update!(next_check_number: 1000)
      create(:payroll_item, company: company, pay_period: pay_period, employee: employee, check_number: "999")

      expect {
        post "/api/v1/admin/pay_periods", params: {
          pay_period: {
            start_date: anchor_date,
            end_date: anchor_date + 14.days,
            pay_date: anchor_date + 17.days,
            starting_check_number: "999"
          }
        }
      }.not_to change(PayPeriod, :count)

      expect(response).to have_http_status(:unprocessable_content)
      expect(JSON.parse(response.body)["error"]).to match(/already used/i)
    end

    it "returns company validation errors when starting check number save fails" do
      invalid_company = company
      invalid_company.errors.add(:next_check_number, "is invalid")
      allow_any_instance_of(Company).to receive(:update!)
        .and_raise(ActiveRecord::RecordInvalid.new(invalid_company))

      post "/api/v1/admin/pay_periods", params: {
        pay_period: {
          start_date: anchor_date,
          end_date: anchor_date + 14.days,
          pay_date: anchor_date + 17.days,
          starting_check_number: "1250"
        }
      }

      expect(response).to have_http_status(:unprocessable_content)
      expect(JSON.parse(response.body)["errors"]).to include("Next check number is invalid")
    end

    it "returns errors for invalid data" do
      params = {
        pay_period: {
          start_date: anchor_date,
          end_date: anchor_date - 1.day, # End before start
          pay_date: anchor_date + 17.days
        }
      }

      post "/api/v1/admin/pay_periods", params: params

      expect(response).to have_http_status(:unprocessable_content)
    end
  end

  describe "PATCH /api/v1/admin/pay_periods/:id" do
    it "updates a draft pay period" do
      patch "/api/v1/admin/pay_periods/#{pay_period.id}", params: {
        pay_period: { notes: "Updated notes" }
      }

      expect(response).to have_http_status(:ok)
      expect(pay_period.reload.notes).to eq("Updated notes")
    end

    it "records safe before-and-after values for pay-period changes" do
      original_pay_date = pay_period.pay_date
      updated_pay_date = original_pay_date + 1.day

      expect {
        patch "/api/v1/admin/pay_periods/#{pay_period.id}", params: {
          pay_period: { pay_date: updated_pay_date, notes: "Moved for the bank holiday" }
        }
      }.to change { AuditLog.where(action: "pay_periods#update", record_id: pay_period.id).count }.by(1)

      expect(response).to have_http_status(:ok)
      metadata = AuditLog.where(action: "pay_periods#update", record_id: pay_period.id).last.metadata
      expect(metadata.fetch("changed_fields")).to contain_exactly("notes", "pay_date")
      expect(metadata.fetch("before_values")).to include("notes" => nil, "pay_date" => original_pay_date.iso8601)
      expect(metadata.fetch("after_values")).to include("notes" => "Moved for the bank holiday", "pay_date" => updated_pay_date.iso8601)
    end

    it "records the complete request delta when an edit also invalidates a calculation" do
      pay_period.update!(status: "calculated", notes: nil)

      patch "/api/v1/admin/pay_periods/#{pay_period.id}", params: {
        pay_period: { notes: "Updated after calculation" }
      }

      expect(response).to have_http_status(:ok)
      metadata = AuditLog.where(action: "pay_periods#update", record_id: pay_period.id).last.metadata
      expect(metadata.fetch("changed_fields")).to contain_exactly("notes", "status")
      expect(metadata.fetch("before_values")).to include("notes" => nil, "status" => "calculated")
      expect(metadata.fetch("after_values")).to include("notes" => "Updated after calculation", "status" => "draft")
    end

    it "cannot update a committed pay period" do
      pay_period.update!(status: "committed")

      patch "/api/v1/admin/pay_periods/#{pay_period.id}", params: {
        pay_period: { notes: "Try to update" }
      }

      expect(response).to have_http_status(:unprocessable_content)
    end

    it "explains that copied payroll history is locked reference evidence" do
      source_company = create(:company, organization: organization)
      source_period = create(:pay_period, :committed, company: source_company)
      company.update!(
        payroll_environment: "migration_rehearsal",
        test_workspace_purpose: "training_replay",
        migration_source_company: source_company,
        migration_rehearsal_status: "pending"
      )
      pay_period.update_columns(
        status: "approved",
        parallel_run: true,
        test_workspace_source_pay_period_id: source_period.id,
        test_workspace_role: "baseline"
      )
      company.update!(migration_rehearsal_status: "ready")

      patch "/api/v1/admin/pay_periods/#{pay_period.id}", params: {
        pay_period: { notes: "Try to update" }
      }

      expect(response).to have_http_status(:unprocessable_content)
      expect(response.parsed_body.fetch("error")).to eq("Copied payroll history is locked reference evidence")
    end

    it "rolls back date changes if reverting a non-draft period to draft fails" do
      original_pay_date = pay_period.pay_date
      pay_period.update!(status: "approved", approved_at: 1.hour.ago, approved_by_id: admin_user.id)

      allow_any_instance_of(PayPeriod).to receive(:update!).and_wrap_original do |method, *args|
        attrs = args.first || {}
        raise ActiveRecord::RecordInvalid.new(method.receiver) if attrs[:status] == "draft"

        method.call(*args)
      end

      patch "/api/v1/admin/pay_periods/#{pay_period.id}", params: {
        pay_period: { pay_date: original_pay_date + 1.day }
      }

      expect(response).to have_http_status(:unprocessable_content)
      expect(pay_period.reload).to have_attributes(
        pay_date: original_pay_date,
        status: "approved"
      )
    end
  end

  describe "PATCH /api/v1/admin/pay_periods/:id/correct_pay_date" do
    it "corrects a committed pay date and related date-bearing records without changing dollars" do
      old_pay_date = Date.new(2026, 4, 15)
      new_pay_date = Date.new(2026, 4, 30)
      pay_period.update!(
        start_date: Date.new(2026, 4, 1),
        end_date: Date.new(2026, 4, 15),
        pay_date: old_pay_date,
        status: "committed",
        committed_at: Time.current,
        tax_sync_status: "synced",
        tax_synced_at: Time.current
      )
      prior_period = create(
        :pay_period,
        :committed,
        company: company,
        start_date: Date.new(2026, 3, 16),
        end_date: Date.new(2026, 3, 31),
        pay_date: Date.new(2026, 4, 16)
      )
      create(
        :payroll_item,
        :with_check,
        company: company,
        employee: employee,
        pay_period: prior_period,
        gross_pay: 50,
        net_pay: 45,
        withholding_tax: 3,
        social_security_tax: 1,
        medicare_tax: 1,
        ytd_gross: 150,
        ytd_net: 135,
        ytd_withholding_tax: 9,
        ytd_social_security_tax: 3,
        ytd_medicare_tax: 3
      )
      payroll_item = create(
        :payroll_item,
        :with_check,
        company: company,
        employee: employee,
        pay_period: pay_period,
        check_date: old_pay_date,
        gross_pay: 100,
        net_pay: 90,
        withholding_tax: 6,
        social_security_tax: 2,
        medicare_tax: 2,
        ytd_gross: 100,
        ytd_net: 90,
        ytd_withholding_tax: 6,
        ytd_social_security_tax: 2,
        ytd_medicare_tax: 2
      )
      non_employee_check = create(
        :non_employee_check,
        company: company,
        pay_period: pay_period,
        payment_period_type: "pay_period",
        payment_date: old_pay_date
      )

      patch "/api/v1/admin/pay_periods/#{pay_period.id}/correct_pay_date",
        params: {
          pay_date: new_pay_date.iso8601,
          reason: "Pay date was entered with the wrong date"
        }

      expect(response).to have_http_status(:ok)
      # Retired tax sync columns on older rows are left as they were.
      expect(pay_period.reload).to have_attributes(
        pay_date: new_pay_date,
        tax_sync_status: "synced"
      )
      expect(payroll_item.reload).to have_attributes(
        check_date: new_pay_date,
        gross_pay: 100,
        net_pay: 90,
        ytd_gross: 150,
        ytd_net: 135
      )
      expect(prior_period.payroll_items.first.reload).to have_attributes(
        ytd_gross: 50,
        ytd_net: 45
      )
      expect(non_employee_check.reload.payment_date).to eq(new_pay_date)
      expect(AuditLog.last).to have_attributes(
        action: "correct_committed_pay_date",
        record_type: "PayPeriod",
        record_id: pay_period.id
      )
      expect(AuditLog.last.metadata).to include(
        "old_pay_date" => old_pay_date.to_s,
        "new_pay_date" => new_pay_date.to_s,
        "reason" => "Pay date was entered with the wrong date"
      )
      correction = response.parsed_body.dig("pay_period", "pay_date_corrections").last
      expect(correction).to include(
        "old_pay_date" => old_pay_date.to_s,
        "new_pay_date" => new_pay_date.to_s,
        "reason" => "Pay date was entered with the wrong date",
        "corrected_by_name" => admin_user.name
      )
    end

    it "keeps the original pay date when the audit fails" do
      old_pay_date = Date.new(2026, 4, 15)
      new_pay_date = Date.new(2026, 4, 30)
      pay_period.update!(
        start_date: Date.new(2026, 4, 1),
        end_date: Date.new(2026, 4, 15),
        pay_date: old_pay_date,
        status: "committed",
        committed_at: Time.current
      )

      allow(AuditLog).to receive(:record!).and_raise(ActiveRecord::RecordInvalid.new(AuditLog.new))

      patch "/api/v1/admin/pay_periods/#{pay_period.id}/correct_pay_date",
        params: {
          pay_date: new_pay_date.iso8601,
          reason: "Pay date was entered with the wrong date"
        }

      expect(response).to have_http_status(:unprocessable_content)
      expect(pay_period.reload.pay_date).to eq(old_pay_date)
    end

    it "treats same-date submissions as no-ops without writing a correction audit log" do
      pay_date = Date.new(2026, 4, 15)
      pay_period.update!(
        start_date: Date.new(2026, 4, 1),
        end_date: Date.new(2026, 4, 15),
        pay_date: pay_date,
        status: "committed",
        committed_at: Time.current
      )

      expect {
        patch "/api/v1/admin/pay_periods/#{pay_period.id}/correct_pay_date",
          params: {
            pay_date: pay_date.iso8601,
            reason: "No change needed"
          }
      }.not_to change { AuditLog.where(action: "correct_committed_pay_date").count }

      expect(response).to have_http_status(:ok)
      expect(response.parsed_body.dig("correction", "noop")).to eq(true)
    end

    it "rejects pay date corrections outside the original tax year" do
      pay_period.update!(pay_date: Date.new(2026, 12, 31), status: "committed", committed_at: Time.current)

      patch "/api/v1/admin/pay_periods/#{pay_period.id}/correct_pay_date",
        params: { pay_date: "2027-01-02", reason: "Wrong date" }

      expect(response).to have_http_status(:unprocessable_content)
      expect(response.parsed_body["error"]).to match(/same tax year/)
    end

    it "requires a reason" do
      pay_period.update!(
        start_date: Date.new(2026, 4, 1),
        end_date: Date.new(2026, 4, 15),
        pay_date: Date.new(2026, 4, 15),
        status: "committed",
        committed_at: Time.current
      )

      patch "/api/v1/admin/pay_periods/#{pay_period.id}/correct_pay_date",
        params: { pay_date: "2026-04-30", reason: "" }

      expect(response).to have_http_status(:unprocessable_content)
      expect(response.parsed_body["error"]).to match(/reason is required/)
    end
  end

  describe "DELETE /api/v1/admin/pay_periods/:id" do
    it "deletes an auto-linked mistaken draft without deleting client submissions" do
      period = PayrollSubmissionPeriod.create!(company: company, source: "schedule",
        start_date: pay_period.start_date + 14, end_date: pay_period.end_date + 14)
      source = period.submissions.create!(company: company, revision: 1, submitted_by: admin_user, submitted_at: Time.current,
        content_fingerprint: "delete-client-source", request_fingerprint: "delete-client-source")
      mistaken = create(:pay_period, company: company, start_date: period.start_date, end_date: period.end_date, pay_date: period.end_date + 5)
      expect(period.reload.pay_period_id).to eq(mistaken.id)
      delete "/api/v1/admin/pay_periods/#{mistaken.id}"
      expect(response).to have_http_status(:no_content), response.body
      expect(period.reload.pay_period_id).to be_nil
      expect(source.reload.payroll_submission_period_id).to eq(period.id)
    end

    it "keeps every saved input when review evidence refuses deletion" do
      pay_period.update!(status: "calculated")
      item = create(:payroll_item, pay_period: pay_period, employee: employee, company: company, hours_worked: 10)
      earning = item.payroll_item_earnings.create!(category: "other", label: "Saved bonus", amount: 20)
      entry = create(:payroll_item_field_entry, payroll_item: item)
      package = pay_period.payroll_review_packages.create!(client_review_history_unknown: false, company: company, revision: 1, schema_version: "1", calculation_checksum: "a" * 64, generated_at: Time.current, approval_notes: "Client asked to review these hours")
      records = [ pay_period, item, earning, entry, package ]
      before = records.map { |record| record.reload.attributes }

      delete "/api/v1/admin/pay_periods/#{pay_period.id}"

      expect(response).to have_http_status(:unprocessable_entity)
      expect(records.map { |record| record.class.find_by(id: record.id)&.attributes }).to eq(before)
    end

    it "deletes a calculated run and its applied source package, document, row and paycheck dependents" do
      pay_period.update!(status: "calculated")
      item = create(:payroll_item, pay_period: pay_period, employee: employee, company: company)
      session = pay_period.payroll_intake_sessions.create!(company: company, source_type: "spike_email", import_hash: "ux-fixture", parser_version: "1", package_id: SecureRandom.uuid, package_revision: 1, status: "draft")
      document = session.documents.create!(document_type: "pasted_text", text_content: "Synthetic payroll hours", verification_status: "legacy_unverified")
      row = session.rows.create!(source_employee_name: employee.full_name, employee: employee, applied_payroll_item: item)
      session.update!(status: "applied")
      item.payroll_item_earnings.create!(category: "other", label: "Synthetic earning", amount: 20)

      delete "/api/v1/admin/pay_periods/#{pay_period.id}"

      expect(response).to have_http_status(:no_content)
      [ pay_period, item, session, document, row ].each { |record| expect(record.class.exists?(record.id)).to be(false) }
      expect(PayrollItemEarning.where(payroll_item_id: item.id)).to be_empty
    end

    it "preserves an approved run and explains that it must be corrected instead" do
      pay_period.update_columns(status: "approved", approved_at: Time.current)
      delete "/api/v1/admin/pay_periods/#{pay_period.id}"
      expect(response).to have_http_status(:unprocessable_entity)
      expect(response.parsed_body.fetch("error")).to include("This run was approved before. Keep it and correct it instead, or ask an admin.")
      expect(pay_period.reload.status).to eq("approved")
    end

    it "preserves a never-finalized run with a shared review package and explains the blocker" do
      item = create(:payroll_item, pay_period: pay_period, employee: employee, company: company, hours_worked: 10)
      earning = item.payroll_item_earnings.create!(category: "other", label: "Saved bonus", amount: 20)
      entry = create(:payroll_item_field_entry, payroll_item: item)
      before = [ item, earning, entry ].map { |record| record.reload.attributes }
      pay_period.payroll_review_packages.create!(client_review_history_unknown: false, company: company, revision: 1, schema_version: "1", calculation_checksum: "a" * 64, generated_at: Time.current, sent_for_client_approval_at: Time.current)
      delete "/api/v1/admin/pay_periods/#{pay_period.id}"
      expect(response).to have_http_status(:unprocessable_entity)
      expect(response.parsed_body.fetch("error")).to include("client review history")
      expect(PayPeriod.exists?(pay_period.id)).to be(true)
      expect([ item, earning, entry ].map { |record| record.reload.attributes }).to eq(before)
    end

    it "deletes an actually calculated never-approved run and its automatic review revisions" do
      post "/api/v1/admin/pay_periods/#{pay_period.id}/run_payroll", params: { hours: { employee.id.to_s => { regular: 10 } } }
      expect(response).to have_http_status(:ok)
      expect(pay_period.reload.payroll_items).not_to be_empty
      expect(pay_period.payroll_review_packages).not_to be_empty

      delete "/api/v1/admin/pay_periods/#{pay_period.id}"

      expect(response).to have_http_status(:no_content)
      expect(PayPeriod.exists?(pay_period.id)).to be(false)
      expect(PayrollReviewPackage.where(pay_period_id: pay_period.id)).to be_empty
    end

    it "rolls back child writes even when a late destroy callback refuses inside the financial lock" do
      item = create(:payroll_item, pay_period: pay_period, employee: employee, company: company, hours_worked: 10)
      earning = item.payroll_item_earnings.create!(category: "other", label: "Saved bonus", amount: 20)
      entry = create(:payroll_item_field_entry, payroll_item: item)
      import = PayrollImportRecord.create!(pay_period: pay_period, status: "applied")
      records = [ pay_period, item, earning, entry, import ]
      before = records.map { |record| record.reload.attributes }
      # Simulates a new or nested retention restriction after the pre-check.
      allow_any_instance_of(PayPeriod).to receive(:destroy_row) { raise ActiveRecord::RecordNotDestroyed.new("Retain evidence", pay_period) }

      delete "/api/v1/admin/pay_periods/#{pay_period.id}"

      expect(response).to have_http_status(:unprocessable_entity)
      expect(records.map { |record| record.class.find_by(id: record.id)&.attributes }).to eq(before)
    end

    it "preserves all inputs and the review when a client approved a revision" do
      item = create(:payroll_item, pay_period: pay_period, employee: employee, company: company, hours_worked: 10)
      package = pay_period.payroll_review_packages.create!(client_review_history_unknown: false, company: company, revision: 1, schema_version: "1", calculation_checksum: "a" * 64, generated_at: Time.current,
        status: "approved", approved_at: Time.current, approved_by: admin_user, approval_recorded_by: admin_user, approval_method: "client_portal", approval_acknowledgement: PayrollReviewPackage::APPROVAL_ACKNOWLEDGEMENT)
      before = [ pay_period, item, package ].map { |record| record.reload.attributes }
      delete "/api/v1/admin/pay_periods/#{pay_period.id}"
      expect(response).to have_http_status(:unprocessable_entity)
      expect([ pay_period, item, package ].map { |record| record.reload.attributes }).to eq(before)
    end

    it "retains portal publication after client approval is disabled again" do
      pay_period.update!(status: "calculated")
      item = create(:payroll_item, pay_period: pay_period, employee: employee, company: company, hours_worked: 10)
      package = pay_period.payroll_review_packages.create!(client_review_history_unknown: false, company: company, revision: 1, schema_version: "1", calculation_checksum: "a" * 64, generated_at: Time.current)
      company.update!(client_payroll_approval_required: true)
      expect(package.reload.sent_for_client_approval_at).to be_present
      company.update!(client_payroll_approval_required: false)
      before = [ pay_period, item, package ].map { |record| record.reload.attributes }
      delete "/api/v1/admin/pay_periods/#{pay_period.id}"
      expect(response).to have_http_status(:unprocessable_entity)
      expect([ pay_period, item, package ].map { |record| record.reload.attributes }).to eq(before)
    end

    it "preserves a historical review whose prior sharing cannot be verified" do
      package = pay_period.payroll_review_packages.create!(company: company, revision: 1, schema_version: "1", calculation_checksum: "a" * 64, generated_at: Time.current, client_review_history_unknown: true)
      item = create(:payroll_item, pay_period: pay_period, employee: employee, company: company, hours_worked: 10)
      before = [ pay_period, package, item ].map { |record| record.reload.attributes }
      delete "/api/v1/admin/pay_periods/#{pay_period.id}"
      expect(response).to have_http_status(:unprocessable_entity)
      expect(response.parsed_body.fetch("error")).to include("unverified sharing history")
      expect([ pay_period, package, item ].map { |record| record.reload.attributes }).to eq(before)
    end

    %i[paid_at printed_at prepared_at].each do |evidence|
      it "preserves the run and its non-employee payment with #{evidence}" do
        check = create(:non_employee_check, company: company, pay_period: pay_period)
        attributes = { evidence => Time.current }
        attributes.merge!(paid_by: admin_user, payment_method: "ach", confirmation_number: "Synthetic paid-payment evidence") if evidence == :paid_at
        check.update!(attributes)
        item = create(:payroll_item, pay_period: pay_period, employee: employee, company: company, hours_worked: 10)
        before = [ pay_period, check, item ].map { |record| record.reload.attributes }
        delete "/api/v1/admin/pay_periods/#{pay_period.id}"
        expect(response).to have_http_status(:unprocessable_entity)
        expect(response.parsed_body.fetch("error")).to include("payment checks")
        expect([ pay_period, check, item ].map { |record| record.reload.attributes }).to eq(before)
      end
    end

    it "deletes a draft pay period" do
      expect {
        delete "/api/v1/admin/pay_periods/#{pay_period.id}"
      }.to change(PayPeriod, :count).by(-1)

      expect(response).to have_http_status(:no_content)
    end

    it "cannot delete a committed pay period" do
      pay_period.update!(status: "committed")

      delete "/api/v1/admin/pay_periods/#{pay_period.id}"

      expect(response).to have_http_status(:unprocessable_content)
    end

    it "deletes a draft correction-run pay period and clears source superseded link" do
      source = PayPeriod.create!(
        company: company,
        start_date: anchor_date - 28.days,
        end_date: anchor_date - 14.days,
        pay_date: anchor_date - 11.days,
        status: "committed",
        correction_status: "voided"
      )
      pay_period.update!(
        correction_status: "correction",
        source_pay_period_id: source.id,
        status: "draft"
      )
      source.update!(superseded_by_id: pay_period.id)

      delete "/api/v1/admin/pay_periods/#{pay_period.id}"

      expect(response).to have_http_status(:ok)
      body = JSON.parse(response.body)

      expect(PayPeriod.exists?(pay_period.id)).to eq(false)
      expect(source.reload.superseded_by_id).to be_nil
      expect(body["deleted_correction_run_id"]).to eq(pay_period.id)
      expect(body["source_pay_period"]["id"]).to eq(source.id)

      deletion_event = PayPeriodCorrectionEvent.where(action_type: "correction_run_deleted")
                                               .order(:id)
                                               .last
      expect(deletion_event).to be_present
      expect(deletion_event.pay_period_id).to eq(source.id)
      expect(deletion_event.reason).to eq("Draft correction run deleted by operator")
      expect(deletion_event.metadata["deleted_correction_run_id"]).to eq(pay_period.id)
    end

    it "blocks deleting non-draft correction runs" do
      source = PayPeriod.create!(
        company: company,
        start_date: anchor_date - 28.days,
        end_date: anchor_date - 14.days,
        pay_date: anchor_date - 11.days,
        status: "committed",
        correction_status: "voided"
      )
      pay_period.update!(
        correction_status: "correction",
        source_pay_period_id: source.id,
        status: "committed"
      )

      delete "/api/v1/admin/pay_periods/#{pay_period.id}"

      expect(response).to have_http_status(:unprocessable_content)
      expect(JSON.parse(response.body)["error"]).to match(/only delete draft correction run/i)
    end

    it "returns 422 for orphaned draft correction run delete" do
      source = PayPeriod.create!(
        company: company,
        start_date: anchor_date - 28.days,
        end_date: anchor_date - 14.days,
        pay_date: anchor_date - 11.days,
        status: "committed",
        correction_status: "voided"
      )
      pay_period.update!(
        correction_status: "correction",
        source_pay_period_id: source.id,
        status: "draft"
      )
      pay_period.update_column(:source_pay_period_id, nil)

      delete "/api/v1/admin/pay_periods/#{pay_period.id}"

      expect(response).to have_http_status(:unprocessable_content)
      expect(JSON.parse(response.body)["error"]).to match(/orphaned correction run/i)
    end
  end

  describe "GET /api/v1/admin/pay_periods/:id/comparison" do
    it "returns an ok no-comparison status when no previous committed period exists" do
      PayrollItem.create!(
        company: company,
        pay_period: pay_period,
        employee: employee,
        employment_type: "hourly",
        pay_rate: 15.00,
        hours_worked: 80,
        gross_pay: 1200.00,
        net_pay: 950.00,
        withholding_tax: 100.00,
        social_security_tax: 74.40,
        medicare_tax: 17.40,
        total_deductions: 250.00
      )

      get "/api/v1/admin/pay_periods/#{pay_period.id}/comparison"

      expect(response).to have_http_status(:ok)
      json = response.parsed_body
      expect(json["previous_pay_period"]).to be_nil
      expect(json["employee_changes"]).to eq([])
      expect(json.dig("review_flags", "status")).to eq("ok")
      expect(json.dig("review_flags", "review_count")).to eq(0)
      expect(json.dig("review_flags", "message")).to eq("No previous committed pay period found for comparison.")
    end

    it "compares the period against the previous committed period and returns employee review flags" do
      previous_period = PayPeriod.create!(
        company: company,
        start_date: pay_period.start_date - 14.days,
        end_date: pay_period.end_date - 14.days,
        pay_date: pay_period.pay_date - 14.days,
        status: "committed",
        committed_at: 1.week.ago
      )
      PayrollItem.create!(
        company: company,
        pay_period: previous_period,
        employee: employee,
        employment_type: "hourly",
        pay_rate: 15.00,
        hours_worked: 80,
        gross_pay: 1200.00,
        net_pay: 950.00,
        withholding_tax: 100.00,
        social_security_tax: 74.40,
        medicare_tax: 17.40,
        total_deductions: 250.00,
        reported_tips: 0,
        loan_deduction: 0
      )
      PayrollItem.create!(
        company: company,
        pay_period: pay_period,
        employee: employee,
        employment_type: "hourly",
        pay_rate: 15.00,
        hours_worked: 80,
        gross_pay: 1500.00,
        net_pay: 1100.00,
        withholding_tax: 125.00,
        social_security_tax: 93.00,
        medicare_tax: 21.75,
        total_deductions: 400.00,
        reported_tips: 250.00,
        loan_deduction: 50.00
      )

      get "/api/v1/admin/pay_periods/#{pay_period.id}/comparison"

      expect(response).to have_http_status(:ok)
      json = response.parsed_body
      expect(json.dig("previous_pay_period", "id")).to eq(previous_period.id)
      expect(json.dig("summary", "gross_pay", "delta")).to eq(300.0)
      expect(json.dig("summary", "reported_tips", "delta")).to eq(250.0)
      expect(json.dig("review_flags", "status")).to eq("review")
      expect(json.dig("review_flags", "warning_count")).to eq(0)
      expect(json.dig("review_flags", "review_count")).to be >= 1
      expect(json.dig("review_flags", "message")).to eq("Review recommended before approval.")
      expect(json["employee_changes"].first["employee_name"]).to eq(employee.full_name)
      expect(json["employee_changes"].first["flags"].map { |flag| flag["key"] }).to include("gross_pay", "reported_tips")
    end
  end

  describe "POST /api/v1/admin/pay_periods/:id/run_payroll" do
    before do
      # Create tax tables for calculations (use find_or_create to avoid uniqueness conflicts)
      TaxTable.find_or_create_by!(
        tax_year: pay_period.pay_date.year,
        filing_status: "single",
        pay_frequency: "biweekly"
      ) do |t|
        t.ss_rate = 0.062
        t.ss_wage_base = 184500.00
        t.medicare_rate = 0.0145
        t.allowance_amount = 192.31
        t.bracket_data = [
          { min_income: 0, max_income: 476.92, rate: 0.10, base_tax: 0, threshold: 0 },
          { min_income: 476.93, max_income: 1938.46, rate: 0.12, base_tax: 47.69, threshold: 476.93 },
          { min_income: 1938.47, max_income: 999999999, rate: 0.22, base_tax: 223.07, threshold: 1938.47 }
        ]
      end
    end

    # 2027 is supported but its manually marked rules are not a verified final Worksheet 1A; 2028 is unsupported.
    { 2027 => "2027 tax tables have not been verified", 2028 => "2028 withholding can't be verified yet" }.each do |year, hold|
      it "returns the withholding hold and saves no paycheck when #{year} was manually marked verified" do
        config = create(:annual_tax_config, tax_year: year)
        config.update_columns(verification_status: "verified", verified_at: Time.current, verified_by: "manual update")
        pay_period.update!(start_date: "#{year - 1}-12-14", end_date: "#{year - 1}-12-27", pay_date: "#{year}-01-01")

        post "/api/v1/admin/pay_periods/#{pay_period.id}/run_payroll", params: {
          employee_ids: [ employee.id ], hours: { employee.id.to_s => { regular: 8 } }
        }

        expect(response).to have_http_status(:ok)
        expect(response.parsed_body.dig("results", "errors")).to contain_exactly(
          hash_including("employee_id" => employee.id, "error" => a_string_including(hold))
        )
        expect(pay_period.reload).to be_draft
        expect(pay_period.payroll_items).to be_empty
      end
    end

    it "retains the operator's reason for calculating without imported source hours in the audit trail" do
      post "/api/v1/admin/pay_periods/#{pay_period.id}/run_payroll", params: {
        hours: { employee.id.to_s => { regular: 8 } }, source_coverage_reason: "  Manual hours verified against approved timecards.  "
      }
      expect(response).to have_http_status(:ok)
      audit = AuditLog.where(action: "pay_periods#run_payroll", record_id: pay_period.id).last
      expect(audit.metadata.fetch("source_coverage_reason")).to eq("Manual hours verified against approved timecards.")
    end

    it "records whose hours a calculation changed, and nothing when they are unchanged" do
      post "/api/v1/admin/pay_periods/#{pay_period.id}/run_payroll", params: { hours: { employee.id.to_s => { regular: 8 } } }
      expect(response).to have_http_status(:ok)
      first = AuditLog.where(action: "pay_periods#run_payroll", record_id: pay_period.id).last
      expect(first.metadata.fetch("input_changes")).to eq([ {
        "employee_id" => employee.id, "employee_name" => "John Doe",
        "before_values" => {}, "after_values" => { "hours_worked" => "8.0" }
      } ])

      post "/api/v1/admin/pay_periods/#{pay_period.id}/run_payroll", params: { hours: { employee.id.to_s => { regular: 12 } } }
      second = AuditLog.where(action: "pay_periods#run_payroll", record_id: pay_period.id).last
      expect(second.metadata.fetch("input_changes").sole).to include(
        "before_values" => { "hours_worked" => "8.0" }, "after_values" => { "hours_worked" => "12.0" }
      )
      expect(AuditLogPresenter.new(second, run_context_id: pay_period.id).headline)
        .to eq("Pay Period Admin calculated payroll with new entries for John Doe: 12 regular")

      post "/api/v1/admin/pay_periods/#{pay_period.id}/run_payroll", params: { hours: { employee.id.to_s => { regular: 12 } } }
      unchanged = AuditLog.where(action: "pay_periods#run_payroll", record_id: pay_period.id).last
      expect(unchanged.metadata).not_to have_key("input_changes")
    end

    it "records hours cleared to zero even though the empty row is removed" do
      post "/api/v1/admin/pay_periods/#{pay_period.id}/run_payroll", params: { hours: { employee.id.to_s => { regular: 8 } } }
      expect(response).to have_http_status(:ok)

      post "/api/v1/admin/pay_periods/#{pay_period.id}/run_payroll", params: { hours: { employee.id.to_s => { regular: 0 } } }

      expect(pay_period.payroll_items.where(employee: employee)).to be_empty
      audit = AuditLog.where(action: "pay_periods#run_payroll", record_id: pay_period.id).last
      expect(audit.metadata.fetch("input_changes").sole).to include(
        "before_values" => { "hours_worked" => "8.0" }, "after_values" => { "hours_worked" => "0.0" }
      )
    end

    it "does not report a loan payment the calculator took as a staff entry" do
      deduction_type = DeductionType.create!(company: company, name: "Employee Loan", category: "post_tax", sub_category: "loan", active: true)
      EmployeeDeduction.create!(employee: employee, deduction_type: deduction_type, amount: 50.0, is_percentage: false, active: true)
      EmployeeLoan.create!(employee: employee, company: company, deduction_type: deduction_type, name: "Tool Advance",
        original_amount: 200.0, current_balance: 200.0, payment_amount: 50.0, balance_as_of: pay_period.start_date, status: "active")
      PayrollItem.create!(pay_period: pay_period, employee: employee, company: company, employment_type: "hourly",
        pay_rate: 15.00, hours_worked: 80)

      post "/api/v1/admin/pay_periods/#{pay_period.id}/run_payroll", params: { hours: { employee.id.to_s => { regular: 80 } } }

      expect(response).to have_http_status(:ok)
      expect(pay_period.payroll_items.sole.loan_payment).to eq(50)
      audit = AuditLog.where(action: "pay_periods#run_payroll", record_id: pay_period.id).last
      expect(audit.metadata).not_to have_key("input_changes")
    end

    it "calculates, approves, and commits with explicit company ownership on saved children" do
      %w[check_events payroll_item_earnings employee_ytd_totals].each do |table|
        ApplicationRecord.connection.execute("ALTER TABLE #{table} DISABLE TRIGGER fill_#{table}_company_id")
      end

      post "/api/v1/admin/pay_periods/#{pay_period.id}/run_payroll", params: {
        hours: { employee.id.to_s => { regular: 80, overtime: 0 } }
      }
      expect(response).to have_http_status(:ok)
      expect(pay_period.reload).to be_calculated
      item = pay_period.payroll_items.sole
      expect(item.payroll_item_earnings.pluck(:company_id)).to eq([ company.id ])

      post "/api/v1/admin/pay_periods/#{pay_period.id}/approve"
      expect(response).to have_http_status(:ok)
      expect(pay_period.reload).to be_approved

      post "/api/v1/admin/pay_periods/#{pay_period.id}/commit"
      expect(response).to have_http_status(:ok)
      expect(pay_period.reload).to be_committed
      expect(item.check_events.assignments.sole.company_id).to eq(company.id)
      expect(EmployeeYtdTotal.find_by!(employee: employee, year: pay_period.pay_date.year).company_id).to eq(company.id)
    end

    it "calculates payroll for employees with pay activity" do
      post "/api/v1/admin/pay_periods/#{pay_period.id}/run_payroll", params: {
        hours: { employee.id.to_s => { regular: 80, overtime: 0 } }
      }

      expect(response).to have_http_status(:ok)
      json = JSON.parse(response.body)
      expect(json["results"]["success"].length).to eq(1)
      expect(json["pay_period"]["status"]).to eq("calculated")
      expect(pay_period.reload.payroll_items.count).to eq(1)

      audit = AuditLog.where(action: "pay_periods#run_payroll", record_id: pay_period.id).last
      expect(audit.subject_name).to eq(AuditRecordSnapshot.subject_name(pay_period))
      expect(audit.metadata.fetch("changed_fields")).to include("status")
      expect(audit.metadata.fetch("changed_fields")).not_to include(a_string_matching(/\Ahours\./))
      expect(audit.metadata.fetch("before_values")).to include("status" => "draft")
      expect(audit.metadata.fetch("after_values")).to include("status" => "calculated")
      expect(audit.metadata.fetch("business_summary")).to include(
        "outcome" => "completed",
        "employees_processed" => 1,
        "employees_failed" => 0,
        "employee_count" => 1,
        "status" => "calculated"
      )
      expect(audit.metadata.fetch("review_revision")).to include(
        "revision" => 1,
        "calculation_checksum" => a_string_matching(/\A[0-9a-f]{64}\z/)
      )
    end

    it "omits an unpaid active employee, removes an emptied draft item, and can add pay later" do
      unpaid = create(:employee, company: company, department: department, employment_type: "hourly", pay_rate: 15)

      post "/api/v1/admin/pay_periods/#{pay_period.id}/run_payroll", params: {
        hours: { employee.id.to_s => { regular: 8 }, unpaid.id.to_s => { regular: 0 } }
      }

      expect(response).to have_http_status(:ok)
      expect(response.parsed_body.dig("results", "success").pluck("employee_id")).to eq([ employee.id ])
      expect(response.parsed_body.dig("results", "skipped").pluck("employee_id")).to eq([ unpaid.id ])
      expect(pay_period.payroll_items.pluck(:employee_id)).to eq([ employee.id ])

      post "/api/v1/admin/pay_periods/#{pay_period.id}/run_payroll", params: {
        hours: { employee.id.to_s => { regular: 0 }, unpaid.id.to_s => { regular: 0 } }
      }

      expect(response).to have_http_status(:ok)
      expect(pay_period.reload.payroll_items).to be_empty
      post "/api/v1/admin/pay_periods/#{pay_period.id}/approve"
      expect(response).to have_http_status(:unprocessable_content)
      expect(response.parsed_body.fetch("error")).to include("no payroll items")

      post "/api/v1/admin/pay_periods/#{pay_period.id}/run_payroll", params: {
        hours: { unpaid.id.to_s => { regular: 6 } }
      }

      expect(response).to have_http_status(:ok)
      expect(pay_period.reload.payroll_items.pluck(:employee_id)).to eq([ unpaid.id ])
    end

    it "keeps earned wages when deductions reduce net pay to zero" do
      post "/api/v1/admin/pay_periods/#{pay_period.id}/run_payroll", params: {
        hours: { employee.id.to_s => { regular: 8 } },
        custom_deductions: { employee.id.to_s => [ { label: "Full offset", amount: 1000 } ] }
      }

      expect(response).to have_http_status(:ok)
      item = pay_period.reload.payroll_items.sole
      expect(item.gross_pay).to be_positive
      expect(item.net_pay).to eq(0)
      expect(response.parsed_body.dig("results", "success").pluck("employee_id")).to eq([ employee.id ])
    end

    it "skips an unpaid variable-salary employee without blocking another employee's pay" do
      variable = create(:employee, company: company, department: department,
        employment_type: "salary", salary_type: "variable", pay_rate: 0)

      post "/api/v1/admin/pay_periods/#{pay_period.id}/run_payroll", params: {
        hours: { employee.id.to_s => { regular: 8 } }
      }

      expect(response).to have_http_status(:ok)
      expect(response.parsed_body.dig("results", "success").pluck("employee_id")).to eq([ employee.id ])
      expect(response.parsed_body.dig("results", "skipped").pluck("employee_id")).to include(variable.id)
      expect(pay_period.reload.payroll_items.pluck(:employee_id)).to eq([ employee.id ])

      post "/api/v1/admin/pay_periods/#{pay_period.id}/run_payroll", params: { employee_ids: [ variable.id ] }
      expect(response.parsed_body.dig("results", "errors").pluck("employee_id")).to eq([ variable.id ])
      expect(response.parsed_body.dig("results", "errors", 0, "name")).to eq(variable.full_name)
    end

    it "reports a saved paycheck whose employee is no longer eligible instead of keeping it silently" do
      pay_period.payroll_items.create!(company: company, employee: employee, employment_type: employee.employment_type,
        pay_rate: employee.pay_rate, hours_worked: 7, gross_pay: 105, net_pay: 100)
      employee.update_columns(intake_exception: { "reason" => "Missing I-9" }, intake_payroll_confirmed_at: nil)

      post "/api/v1/admin/pay_periods/#{pay_period.id}/run_payroll", params: { employee_ids: [ employee.id ], hours: { employee.id.to_s => { regular: 8 } } }

      expect(response.parsed_body.dig("results", "errors").pluck("employee_id")).to eq([ employee.id ])
      expect(response.parsed_body.dig("results", "errors", 0, "error")).to include("no longer eligible")
    end

    it "reports an explicitly chosen employee who is not eligible instead of dropping their hours" do
      employee.update_columns(intake_exception: { "reason" => "Missing I-9" }, intake_payroll_confirmed_at: nil)

      post "/api/v1/admin/pay_periods/#{pay_period.id}/run_payroll", params: { employee_ids: [ employee.id ], hours: { employee.id.to_s => { regular: 8 } } }

      expect(response.parsed_body.dig("results", "errors").pluck("employee_id")).to eq([ employee.id ])
      expect(pay_period.reload.payroll_items).to be_empty
    end

    it "rejects a post-cutover live calculation without changing payroll state" do
      existing_item = pay_period.payroll_items.create!(
        company: company,
        employee: employee,
        employment_type: employee.employment_type,
        pay_rate: employee.pay_rate,
        hours_worked: 7,
        gross_pay: 105,
        net_pay: 90
      )
      source_company = create(:company, organization: organization)
      batch = create(:historical_import_batch, company: company, status: "locked")
      PayrollGoLiveReview.create!(
        company: company,
        source_company: source_company,
        historical_import_batch: batch,
        effective_on: pay_period.pay_date,
        plan_digest: "d" * 64,
        status: "setup_applied"
      )
      original_attributes = existing_item.attributes

      post "/api/v1/admin/pay_periods/#{pay_period.id}/run_payroll", params: {
        hours: { employee.id.to_s => { regular: 80, overtime: 4 } }
      }

      expect(response).to have_http_status(:unprocessable_content)
      expect(response.parsed_body.fetch("error")).to include("Live payroll is blocked")
      expect(pay_period.reload.status).to eq("draft")
      expect(pay_period.payroll_items.pluck(:id)).to eq([ existing_item.id ])
      expect(existing_item.reload.attributes).to eq(original_attributes)
    end

    it "invalidates an earlier complete calculation and review when recalculation fails, including after reload" do
      employee.update!(retirement_rate: 0.03)
      post "/api/v1/admin/pay_periods/#{pay_period.id}/run_payroll", params: {
        hours: { employee.id.to_s => { regular: 80, overtime: 0 } }
      }
      expect(response.parsed_body.dig("results", "errors")).to be_empty
      expect(pay_period.reload).to be_calculated
      review = pay_period.payroll_review_packages.current.first!
      item = pay_period.payroll_items.find_by!(employee: employee)
      original_amounts = item.attributes.slice("gross_pay", "net_pay", "retirement_payment", "roth_retirement_payment")
      AnnualRetirementLimit.find_by!(tax_year: pay_period.pay_date.year).destroy!

      post "/api/v1/admin/pay_periods/#{pay_period.id}/run_payroll"

      expect(response).to have_http_status(:ok)
      expect(response.parsed_body.dig("results", "errors", 0, "name")).to eq(employee.full_name)
      expect(response.parsed_body.dig("pay_period", "status")).to eq("draft")
      expect(pay_period.reload).to have_attributes(status: "draft", calculated_at: nil, calculated_by_id: nil)
      expect(review.reload.status).to eq("superseded")
      expect(item.reload.attributes.slice(*original_amounts.keys)).to eq(original_amounts)

      post "/api/v1/admin/pay_periods/#{pay_period.id}/approve"
      expect(response).to have_http_status(:unprocessable_content)
      expect(response.parsed_body.fetch("error")).to include("Can only approve a calculated pay period")
      expect(pay_period.reload).to be_draft
    end

    it "preserves unapproval history when payroll is recalculated" do
      pay_period.update!(
        status: "calculated",
        unapproved_at: 1.day.ago,
        unapproved_by_id: admin_user.id
      )

      post "/api/v1/admin/pay_periods/#{pay_period.id}/run_payroll"

      expect(response).to have_http_status(:ok)
      expect(pay_period.reload).to have_attributes(
        status: "calculated",
        unapproved_at: be_present,
        unapproved_by_id: admin_user.id
      )
    end

    it "calculates with custom hours" do
      post "/api/v1/admin/pay_periods/#{pay_period.id}/run_payroll", params: {
        hours: {
          employee.id.to_s => { regular: 80, overtime: 10 }
        }
      }

      expect(response).to have_http_status(:ok)
      item = pay_period.reload.payroll_items.first
      expect(item.hours_worked).to eq(80)
      expect(item.overtime_hours).to eq(10)
    end

    it "treats a submitted salary override as manual period-pay evidence" do
      change_compensation!(employee, employment_type: "salary", salary_type: "variable", pay_rate: 0)
      item = pay_period.payroll_items.create!(
        company: company,
        employee: employee,
        employment_type: "salary",
        pay_rate: 0,
        salary_override: 9_000,
        import_source: "mosa_revel",
        custom_columns_data: {
          "period_pay_evidence" => {
            "amount" => "9000.0",
            "source_type" => "mosa_change_workbook"
          }
        }
      )

      post "/api/v1/admin/pay_periods/#{pay_period.id}/run_payroll", params: {
        salary_overrides: { employee.id.to_s => 9_500 }
      }

      expect(response).to have_http_status(:ok)
      expect(item.reload.salary_override).to eq(9_500.to_d)
      expect(item.custom_columns_data).not_to have_key("period_pay_evidence")
    end

    it "keeps imported period-pay evidence during a routine recalculation with the same amount" do
      change_compensation!(employee, employment_type: "salary", salary_type: "variable", pay_rate: 0)
      evidence = {
        "amount" => "9000.0",
        "source_type" => "mosa_change_workbook",
        "source" => "Owner instruction"
      }
      item = pay_period.payroll_items.create!(
        company: company,
        employee: employee,
        employment_type: "salary",
        pay_rate: 0,
        salary_override: 9_000,
        import_source: "mosa_revel",
        custom_columns_data: { "period_pay_evidence" => evidence }
      )

      post "/api/v1/admin/pay_periods/#{pay_period.id}/run_payroll", params: {
        salary_overrides: { employee.id.to_s => 9_000 }
      }

      expect(response).to have_http_status(:ok)
      expect(item.reload.custom_columns_data.fetch("period_pay_evidence")).to eq(evidence)
    end

    it "clears an imported period-pay amount and evidence for an explicit zero override" do
      change_compensation!(employee, employment_type: "salary", salary_type: "per_period", pay_rate: BigDecimal("9000.00"))
      item = pay_period.payroll_items.create!(
        company: company,
        employee: employee,
        employment_type: "salary",
        pay_rate: 0,
        salary_override: BigDecimal("9000.00"),
        import_source: "mosa_revel",
        custom_columns_data: {
          "period_pay_evidence" => {
            "amount" => "9000.0",
            "source_type" => "mosa_change_workbook"
          }
        }
      )

      post "/api/v1/admin/pay_periods/#{pay_period.id}/run_payroll", params: {
        salary_overrides: { employee.id.to_s => 0 }
      }

      expect(response).to have_http_status(:ok)
      expect(item.reload.salary_override).to be_nil
      expect(item.custom_columns_data).not_to have_key("period_pay_evidence")
    end

    it "resynchronizes a stale contractor snapshot before recalculating a W-2 employee" do
      employee.allow_tax_classification_change = true
      change_compensation!(employee,
        employment_type: "contractor",
        contractor_type: "individual",
        contractor_pay_type: "flat_fee"
      )
      stale_item = pay_period.payroll_items.create!(
        company: company,
        employee: employee,
        employment_type: "contractor",
        pay_rate: 175,
        hours_worked: 0,
        gross_pay: 175,
        net_pay: 175
      )
      employee.allow_tax_classification_change = true
      change_compensation!(employee, employment_type: "hourly", pay_rate: 15)

      post "/api/v1/admin/pay_periods/#{pay_period.id}/run_payroll", params: {
        hours: {
          employee.id.to_s => { regular: 8, overtime: 0 }
        }
      }

      expect(response).to have_http_status(:ok)
      expect(stale_item.reload.employment_type).to eq("hourly")
      expect(stale_item.gross_pay).to eq(120.to_d)
      expect(stale_item.social_security_tax).to be_positive
      expect(stale_item.medicare_tax).to be_positive
    end

    it "applies a worksheet payroll-field override on the first calculation" do
      field = PayrollFieldDefinition.create!(
        company: company,
        name: "MoSa Incentive",
        kind: "addition",
        tax_treatment: "taxable_addition",
        category: "other",
        amount_type: "fixed",
        default_amount: 25,
        show_in_payroll_grid: true
      )
      EmployeePayrollField.create!(employee: employee, payroll_field_definition: field, amount: 25)

      post "/api/v1/admin/pay_periods/#{pay_period.id}/run_payroll", params: {
        hours: { employee.id.to_s => { regular: 10, overtime: 0 } },
        payroll_field_inputs: {
          employee.id.to_s => { field.id.to_s => { mode: "override", amount: 40 } }
        }
      }

      expect(response).to have_http_status(:ok)
      expect(response.parsed_body.dig("results", "errors")).to be_empty
      item = pay_period.reload.payroll_items.find_by!(employee: employee)
      entry = item.payroll_item_field_entries.find_by!(payroll_field_definition: field)
      expect(entry).to have_attributes(source: "manual", amount: 40.to_d)
      expect(item.gross_pay.to_f).to eq(190.0)
    end

    it "accepts an explicit JSON request replacement when a manual deduction was capped to zero" do
      field = create(:payroll_field_definition, company: company, name: "Synthetic request replacement", kind: "deduction",
        tax_treatment: "post_tax_deduction", category: "rent", default_amount: 500)
      employee.employee_payroll_fields.create!(payroll_field_definition: field, amount: 500)
      item = create(:payroll_item, company: company, employee: employee, pay_period: pay_period, pay_rate: 15, hours_worked: 10)
      entry = create(:payroll_item_field_entry, payroll_item: item, payroll_field_definition: field,
        source: "manual", amount: 0, metadata: { "uncapped_amount" => "500" })
      post "/api/v1/admin/pay_periods/#{pay_period.id}/run_payroll", params: {
        hours: { employee.id.to_s => { regular: 10, overtime: 0 } },
        payroll_field_inputs: { employee.id.to_s => { field.id.to_s => { mode: "override", amount: 0, replace_request: true } } }
      }, as: :json
      expect(response).to have_http_status(:ok)
      expect(response.parsed_body.dig("results", "errors")).to be_empty
      expect(entry.reload.amount).to eq(0)
      expect(entry.metadata).not_to have_key("uncapped_amount")
    end

    it "rejects a string request-replacement flag and leaves the saved request intact" do
      field = create(:payroll_field_definition, company: company, name: "Synthetic boolean check", kind: "deduction",
        tax_treatment: "post_tax_deduction", category: "rent", default_amount: 500)
      employee.employee_payroll_fields.create!(payroll_field_definition: field, amount: 500)
      item = create(:payroll_item, company: company, employee: employee, pay_period: pay_period, pay_rate: 15, hours_worked: 10)
      entry = create(:payroll_item_field_entry, payroll_item: item, payroll_field_definition: field,
        source: "manual", amount: 0, metadata: { "uncapped_amount" => "500" })
      post "/api/v1/admin/pay_periods/#{pay_period.id}/run_payroll", params: {
        hours: { employee.id.to_s => { regular: 10, overtime: 0 } },
        payroll_field_inputs: { employee.id.to_s => { field.id.to_s => { mode: "override", amount: 0, replace_request: "false" } } }
      }, as: :json
      expect(response).to have_http_status(:ok)
      expect(response.parsed_body.dig("results", "errors").map { |error| error["error"] }.join(" ")).to match(/must be a JSON boolean/)
      expect(entry.reload).to have_attributes(amount: 0.to_d, metadata: { "uncapped_amount" => "500" })
    end

    it "calculates a default percentage payroll field from first-run base gross" do
      field = PayrollFieldDefinition.create!(
        company: company,
        name: "First Run Commission",
        kind: "addition",
        tax_treatment: "taxable_addition",
        category: "other",
        amount_type: "percentage",
        default_percentage: 10,
        show_in_payroll_grid: true
      )
      EmployeePayrollField.create!(employee: employee, payroll_field_definition: field, percentage: 10)

      expect(pay_period.payroll_items.where(employee: employee)).not_to exist

      post "/api/v1/admin/pay_periods/#{pay_period.id}/run_payroll", params: {
        hours: { employee.id.to_s => { regular: 10, overtime: 0 } },
        payroll_field_inputs: {
          employee.id.to_s => { field.id.to_s => { mode: "default" } }
        }
      }

      expect(response).to have_http_status(:ok)
      expect(response.parsed_body.dig("results", "errors")).to be_empty
      item = pay_period.reload.payroll_items.find_by!(employee: employee)
      entry = item.payroll_item_field_entries.find_by!(payroll_field_definition: field)
      expect(entry).to have_attributes(source: "employee_default", amount: 15.to_d)
      expect(item.gross_pay).to eq(165.to_d)
    end

    it "does not add an omitted hourly employee to an imported payroll just because worksheet defaults were submitted" do
      omitted_employee = Employee.create!(
        company: company,
        department: department,
        first_name: "Import",
        last_name: "Omitted",
        email: "import-omitted@example.com",
        employment_type: "hourly",
        ssn_encrypted: "900-70-0011",
        pay_rate: 15,
        pay_frequency: "biweekly",
        filing_status: "single",
        allowances: 0,
        status: "active",
        hire_date: 1.year.ago,
        address_line1: "456 Payroll Way",
        city: "Hagatna",
        state: "GU",
        zip: "96910"
      )
      field = PayrollFieldDefinition.create!(
        company: company,
        name: "Company Allowance",
        kind: "addition",
        tax_treatment: "taxable_addition",
        category: "other",
        amount_type: "fixed",
        default_amount: 25,
        show_in_payroll_grid: true
      )
      EmployeePayrollField.create!(employee: omitted_employee, payroll_field_definition: field, amount: 25)
      pay_period.payroll_items.create!(
        employee: employee,
        company: company,
        employment_type: "hourly",
        pay_rate: 15,
        hours_worked: 10,
        import_source: "mosa_revel"
      )

      post "/api/v1/admin/pay_periods/#{pay_period.id}/run_payroll", params: {
        hours: { omitted_employee.id.to_s => { regular: 0, overtime: 0 } },
        payroll_field_inputs: {
          omitted_employee.id.to_s => { field.id.to_s => { mode: "default" } }
        }
      }

      expect(response).to have_http_status(:ok)
      expect(response.parsed_body.dig("results", "errors")).to be_empty
      expect(pay_period.reload.payroll_items.where(employee: omitted_employee)).not_to exist
    end

    it "can return a prior override to the employee default" do
      field = PayrollFieldDefinition.create!(
        company: company,
        name: "Phone Allowance",
        kind: "addition",
        tax_treatment: "non_taxable_addition",
        category: "phone",
        amount_type: "fixed",
        default_amount: 25,
        show_in_payroll_grid: true
      )
      EmployeePayrollField.create!(employee: employee, payroll_field_definition: field, amount: 25)
      item = pay_period.payroll_items.create!(
        employee: employee,
        company: company,
        employment_type: "hourly",
        pay_rate: 15,
        hours_worked: 10
      )
      item.payroll_item_field_entries.create!(
        payroll_field_definition: field,
        label: field.name,
        kind: field.kind,
        tax_treatment: field.tax_treatment,
        category: field.category,
        amount: 40,
        source: "manual",
        employee_paid: false,
        employer_paid: false,
        active: true
      )

      post "/api/v1/admin/pay_periods/#{pay_period.id}/run_payroll", params: {
        payroll_field_inputs: {
          employee.id.to_s => { field.id.to_s => { mode: "default" } }
        }
      }

      expect(response.parsed_body.dig("results", "errors")).to be_empty
      entry = item.reload.payroll_item_field_entries.find_by!(payroll_field_definition: field)
      expect(entry).to have_attributes(source: "employee_default", amount: 25.to_d)
      expect(item.gross_pay).to eq(150.to_d)
      expect(item.net_pay).to eq((item.gross_pay - item.total_deductions + 25).round(2))
    end

    it "rejects a payroll field that is not assigned to the employee" do
      field = PayrollFieldDefinition.create!(
        company: company,
        name: "Unassigned Field",
        kind: "deduction",
        tax_treatment: "post_tax_deduction",
        category: "other",
        amount_type: "manual",
        show_in_payroll_grid: true
      )

      post "/api/v1/admin/pay_periods/#{pay_period.id}/run_payroll", params: {
        payroll_field_inputs: {
          employee.id.to_s => { field.id.to_s => { mode: "override", amount: 20 } }
        }
      }

      expect(response).to have_http_status(:ok)
      expect(response.parsed_body.dig("results", "errors", 0, "error")).to eq(
        "Payroll field is not assigned to this employee for this pay date"
      )
      expect(pay_period.reload).to be_draft
    end

    it "returns a stable validation error for an invalid payroll field ID" do
      post "/api/v1/admin/pay_periods/#{pay_period.id}/run_payroll", params: {
        payroll_field_inputs: {
          employee.id.to_s => { "not-an-id" => { mode: "override", amount: 20 } }
        }
      }

      expect(response).to have_http_status(:ok)
      expect(response.parsed_body.dig("results", "errors", 0, "error")).to eq("Payroll field ID is invalid")
      expect(response.parsed_body.dig("results", "errors", 0, "name")).to eq(employee.full_name)
      expect(pay_period.reload).to be_draft
    end

    it "rejects a cleared override instead of silently retaining an earlier amount" do
      field = PayrollFieldDefinition.create!(
        company: company,
        name: "Manual Uniform Deduction",
        kind: "deduction",
        tax_treatment: "post_tax_deduction",
        category: "other",
        amount_type: "manual",
        show_in_payroll_grid: true
      )
      EmployeePayrollField.create!(employee: employee, payroll_field_definition: field)

      post "/api/v1/admin/pay_periods/#{pay_period.id}/run_payroll", params: {
        payroll_field_inputs: {
          employee.id.to_s => { field.id.to_s => { mode: "override", amount: nil } }
        }
      }

      expect(response).to have_http_status(:ok)
      expect(response.parsed_body.dig("results", "errors", 0, "error")).to eq(
        "Manual Uniform Deduction must be a valid amount"
      )
      expect(pay_period.reload).to be_draft
    end

    it "does not recreate employees excluded from this pay period during recalculation" do
      contractor = Employee.create!(
        company: company,
        first_name: "Asia",
        last_name: "Taylor",
        email: "asia@example.com",
        employment_type: "contractor",
        contractor_type: "individual",
        contractor_pay_type: "flat_fee",
        pay_rate: 175.00,
        pay_frequency: "biweekly",
        status: "active",
        hire_date: anchor_date - 1.year,
        ssn_encrypted: "123-45-6789",
        address_line1: "123 Marine Corps Dr",
        city: "Hagatna",
        state: "GU",
        zip: "96910"
      )
      pay_period.payroll_items.create!(
        employee: employee,
        company: company,
        employment_type: "hourly",
        pay_rate: 15.00,
        hours_worked: 8,
        import_source: "mosa_revel"
      )
      PayPeriodExcludedEmployee.create!(
        pay_period: pay_period,
        employee: contractor,
        excluded_by: admin_user,
        reason: "Removed from pay period"
      )

      post "/api/v1/admin/pay_periods/#{pay_period.id}/run_payroll"

      expect(response).to have_http_status(:ok)
      pay_period.reload
      expect(pay_period.payroll_items.where(employee_id: contractor.id)).not_to exist
      expect(response.parsed_body.dig("pay_period", "excluded_employee_ids")).to include(contractor.id)
    end

    it "stores YTD values as of the pay date and excludes later committed payroll" do
      pay_period.update!(
        start_date: Date.new(2026, 1, 1),
        end_date: Date.new(2026, 1, 14),
        pay_date: Date.new(2026, 1, 17)
      )

      later_period = PayPeriod.create!(
        company: company,
        start_date: Date.new(2026, 2, 1),
        end_date: Date.new(2026, 2, 14),
        pay_date: Date.new(2026, 2, 17),
        status: "committed",
        committed_at: Time.current
      )

      PayrollItem.create!(
        pay_period: later_period,
        employee: employee,
        company: company,
        employment_type: "hourly",
        pay_rate: 15.00,
        hours_worked: 10,
        gross_pay: 150.00,
        net_pay: 120.00,
        withholding_tax: 10.00,
        social_security_tax: 9.30, employer_social_security_tax: 9.30,
        medicare_tax: 2.18, employer_medicare_tax: 2.18, additional_medicare_tax: 0,
        social_security_taxable_wages: 150, social_security_taxable_tips: 0,
        medicare_taxable_wages: 150, additional_medicare_taxable_wages: 0
      )

      post "/api/v1/admin/pay_periods/#{pay_period.id}/run_payroll", params: {
        hours: {
          employee.id.to_s => { regular: 80, overtime: 0 }
        }
      }

      expect(response).to have_http_status(:ok)

      item = pay_period.reload.payroll_items.first
      expect(item.gross_pay.to_f).to eq(1200.0)
      expect(item.ytd_gross.to_f).to eq(1200.0)
      expect(item.ytd_withholding_tax.to_f).to eq(item.withholding_tax.to_f)
      expect(item.ytd_social_security_tax.to_f).to eq(item.social_security_tax.to_f)
      expect(item.ytd_medicare_tax.to_f).to eq(item.medicare_tax.to_f)
    end
  end

  describe "GET /api/v1/admin/pay_periods/:id/payroll_field_inputs" do
    it "returns only active, effective, visible employee assignments for the pay date" do
      visible = PayrollFieldDefinition.create!(
        company: company,
        name: "Company Rent",
        kind: "deduction",
        tax_treatment: "post_tax_deduction",
        category: "rent",
        amount_type: "fixed",
        default_amount: 80,
        show_in_payroll_grid: true,
        sort_order: 2
      )
      hidden = PayrollFieldDefinition.create!(
        company: company,
        name: "Hidden Field",
        kind: "addition",
        tax_treatment: "non_taxable_addition",
        category: "other",
        amount_type: "fixed",
        default_amount: 10,
        show_in_payroll_grid: false
      )
      EmployeePayrollField.create!(employee: employee, payroll_field_definition: visible, amount: 95)
      EmployeePayrollField.create!(employee: employee, payroll_field_definition: hidden, amount: 10)

      get "/api/v1/admin/pay_periods/#{pay_period.id}/payroll_field_inputs"

      expect(response).to have_http_status(:ok)
      worksheet = response.parsed_body.fetch("payroll_field_inputs")
      expect(worksheet.fetch("fields").pluck("name")).to eq([ "Company Rent" ])
      expect(worksheet.fetch("assignments").first).to include(
        "employee_id" => employee.id,
        "payroll_field_definition_id" => visible.id,
        "suggested_amount" => 95.0,
        "editable" => true,
        "overridden" => false
      )
    end

    it "keeps a separate loan field editable when a direct loan is entered" do
      loan_field = PayrollFieldDefinition.create!(
        company: company,
        name: "MoSa Loan",
        kind: "deduction",
        tax_treatment: "post_tax_deduction",
        category: "loan",
        amount_type: "manual",
        show_in_payroll_grid: true
      )
      EmployeePayrollField.create!(employee: employee, payroll_field_definition: loan_field)
      pay_period.payroll_items.create!(
        employee: employee,
        company: company,
        employment_type: "hourly",
        pay_rate: 15,
        loan_deduction: 50,
        import_source: "mosa_revel"
      )

      get "/api/v1/admin/pay_periods/#{pay_period.id}/payroll_field_inputs"

      assignment = response.parsed_body.dig("payroll_field_inputs", "assignments", 0)
      expect(assignment).to include("editable" => true)
      expect(assignment.fetch("skipped_reason")).to be_nil
    end
  end

  describe "POST /api/v1/admin/pay_periods/:id/approve" do
    it "approves a calculated pay period" do
      pay_period.update!(status: "calculated")
      create(:payroll_item, pay_period: pay_period, company: company, employee: employee, gross_pay: 100, net_pay: 90)

      post "/api/v1/admin/pay_periods/#{pay_period.id}/approve"

      expect(response).to have_http_status(:ok)
      expect(pay_period.reload.status).to eq("approved")
      audit = AuditLog.where(action: "pay_periods#approve", record_id: pay_period.id).last
      expect(audit.metadata.fetch("before_values")).to include("status" => "calculated")
      expect(audit.metadata.fetch("after_values")).to include("status" => "approved")
      expect(audit.metadata.fetch("business_summary")).to include(
        "status" => "approved",
        "employee_count" => 1
      )
    end

    it "cannot approve a draft pay period" do
      post "/api/v1/admin/pay_periods/#{pay_period.id}/approve"

      expect(response).to have_http_status(:unprocessable_content)
    end

    { 2027 => "2027 tax tables have not been verified", 2028 => "2028 withholding can't be verified yet" }.each do |year, hold|
      it "returns the withholding hold when approving a #{year} paycheck with a manually verified year" do
        config = create(:annual_tax_config, tax_year: year)
        config.update_columns(verification_status: "verified", verified_at: Time.current, verified_by: "manual update")
        pay_period.update!(start_date: "#{year - 1}-12-14", end_date: "#{year - 1}-12-27", pay_date: "#{year}-01-01", status: "calculated")
        create(:payroll_item, pay_period: pay_period, company: company, employee: employee, gross_pay: 100, net_pay: 90)

        post "/api/v1/admin/pay_periods/#{pay_period.id}/approve"

        expect(response).to have_http_status(:unprocessable_content)
        expect(response.parsed_body.fetch("error")).to include(hold)
        expect(pay_period.reload).to be_calculated
      end
    end

    it "blocks approval while an included employee has unresolved required documents" do
      pay_period.update!(status: "calculated")
      create(:payroll_item, pay_period: pay_period, company: company, employee: employee, gross_pay: 100, net_pay: 90)
      employee.update!(document_readiness_required: true)
      create(:employee_document_requirement, company: company, employee: employee)

      post "/api/v1/admin/pay_periods/#{pay_period.id}/approve"

      expect(response).to have_http_status(:unprocessable_content)
      expect(response.parsed_body.fetch("error")).to include("Resolve required new-hire documents")
      expect(response.parsed_body).to include("code" => "new_hire_documents_required")
      # Only IDs, names, and requirement labels; no document statuses or file details.
      expected_gap = {
        "employee_id" => employee.id,
        "employee_name" => employee.full_name,
        "missing" => [ "Signed withholding election", "Identity and work authorization" ]
      }
      expect(response.parsed_body.fetch("blocked_employees")).to eq([ expected_gap ])
      expect(pay_period.reload).to be_calculated

      get "/api/v1/admin/pay_periods/#{pay_period.id}"
      expect(response.parsed_body.dig("pay_period", "new_hire_document_gaps")).to eq([ expected_gap ])
    end

    it "lists only this company's new hires in document gaps and approval blocks" do
      other_company = Company.create!(name: "Other Company", organization: organization)
      other_employee = Employee.create!(
        company: other_company, first_name: "Rowan", last_name: "Elsewhere", employment_type: "hourly",
        ssn_encrypted: "900-70-0011", pay_rate: 15, pay_frequency: "biweekly", filing_status: "single",
        address_line1: "9 Other Way", city: "Hagatna", state: "GU", zip: "96910", status: "active",
        hire_date: anchor_date - 1.week, document_readiness_required: true
      )
      create(:employee_document_requirement, company: other_company, employee: other_employee)
      other_period = PayPeriod.create!(company: other_company, start_date: anchor_date - 14.days, end_date: anchor_date,
        pay_date: anchor_date + 3.days, status: "calculated")
      create(:payroll_item, pay_period: other_period, company: other_company, employee: other_employee, gross_pay: 100, net_pay: 90)
      pay_period.update!(status: "calculated")
      create(:payroll_item, pay_period: pay_period, company: company, employee: employee, gross_pay: 100, net_pay: 90)
      employee.update!(document_readiness_required: true)
      create(:employee_document_requirement, company: company, employee: employee)

      post "/api/v1/admin/pay_periods/#{pay_period.id}/approve"
      expect(response.parsed_body.fetch("blocked_employees").pluck("employee_id")).to eq([ employee.id ])

      get "/api/v1/admin/pay_periods/#{pay_period.id}"
      gaps = response.parsed_body.dig("pay_period", "new_hire_document_gaps")
      expect(gaps.pluck("employee_id")).to eq([ employee.id ])
      expect(response.body).not_to include("Elsewhere")

      get "/api/v1/admin/pay_periods/#{other_period.id}"
      expect(response).to have_http_status(:not_found)
      post "/api/v1/admin/pay_periods/#{other_period.id}/approve"
      expect(response).to have_http_status(:not_found)
      expect(other_period.reload).to be_calculated
    end

    it "publishes the current revision at staff approval and gates commit instead" do
      company.update!(client_payroll_approval_required: true)
      payroll_item = create(:payroll_item, pay_period: pay_period, company: company, employee: employee, gross_pay: 100, net_pay: 90)
      pay_period.update!(status: "calculated", calculated_at: Time.current)
      payroll_item.update!(tax_rule_snapshot: { "annual_fica_context" => EmployeeYearFicaContext.new(
        employee: employee, year: pay_period.pay_date.year, excluding_pay_period_id: pay_period.id).snapshot })
      review_package = PayrollReview::RevisionService.new(pay_period: pay_period, actor: admin_user).issue!

      post "/api/v1/admin/pay_periods/#{pay_period.id}/approve"
      expect(response).to have_http_status(:ok)
      post "/api/v1/admin/pay_periods/#{pay_period.id}/commit"
      expect(response).to have_http_status(:unprocessable_content)
      expect(response.parsed_body.fetch("error")).to include("Client approval is still required")

      client_approver = create(:user, company: company, organization: organization, role: "client", active: true)
      CompanyAssignment.create!(user: client_approver, company: company)
      PayrollReview::RevisionService.new(pay_period: pay_period, actor: admin_user).approve!(
        approver: client_approver,
        recorded_by: client_approver,
        method: "client_portal",
        revision_id: review_package.id,
        acknowledgement: PayrollReviewPackage::APPROVAL_ACKNOWLEDGEMENT
      )
      post "/api/v1/admin/pay_periods/#{pay_period.id}/commit"
      expect(response).to have_http_status(:ok)
      expect(review_package.reload).to be_approved
      expect(pay_period.reload).to be_committed
    end
  end

  describe "POST /api/v1/admin/pay_periods/:id/record_client_approval" do
    before { allow_any_instance_of(Api::V1::Admin::PayPeriodsController).to receive(:require_recent_verification!) }

    it "records a retained email approval against an assigned client user and exact revision" do
      company.update!(client_payroll_approval_required: true)
      create(:payroll_item, pay_period: pay_period, company: company, employee: employee)
      pay_period.update!(status: "calculated", calculated_at: Time.current)
      review_package = PayrollReview::RevisionService.new(pay_period: pay_period, actor: admin_user).issue!
      pay_period.update!(status: "approved")
      PayrollReview::RevisionService.new(pay_period: pay_period, actor: admin_user).publish!
      client_approver = create(:user, company: company, organization: organization, role: "client", active: true)
      CompanyAssignment.create!(user: client_approver, company: company)

      post "/api/v1/admin/pay_periods/#{pay_period.id}/record_client_approval", params: {
        revision_id: review_package.id,
        client_approver_id: client_approver.id,
        acknowledgement: PayrollReviewPackage::APPROVAL_ACKNOWLEDGEMENT,
        evidence_reference: "gmail-message-456",
        notes: "Client approved by email."
      }

      expect(response).to have_http_status(:ok)
      expect(response.parsed_body.fetch("payroll_review")).to include(
        "status" => "approved",
        "approval_method" => "email_attestation",
        "approved_by_name" => client_approver.name,
        "approval_evidence_reference" => "gmail-message-456"
      )
      expect(review_package.reload.approval_recorded_by).to eq(admin_user)
    end
  end

  describe "POST /api/v1/admin/pay_periods/:id/unapprove" do
    it "rejects unapproval without an adequate reason" do
      pay_period.update!(status: "approved", approved_by_id: admin_user.id, approved_at: 1.hour.ago)
      [ nil, "short" ].each do |reason|
        post "/api/v1/admin/pay_periods/#{pay_period.id}/unapprove", params: { reason: reason }, as: :json

        expect(response).to have_http_status(:unprocessable_content)
        expect(pay_period.reload).to be_approved
      end
    end

    it "returns an approved pay period to calculated with an audit timestamp" do
      pay_period.update!(status: "approved", approved_by_id: admin_user.id, approved_at: 1.hour.ago)

      post "/api/v1/admin/pay_periods/#{pay_period.id}/unapprove", params: { reason: "Correct fixture approval" }, as: :json

      expect(response).to have_http_status(:ok)
      expect(pay_period.reload).to have_attributes(
        status: "calculated",
        approved_by_id: nil,
        approved_at: nil,
        unapproved_by_id: admin_user.id
      )
      expect(pay_period.unapproved_at).to be_present
      expect(AuditLog.find_by!(action: "pay_periods#unapprove", record_id: pay_period.id).metadata.fetch("reason"))
        .to eq("Correct fixture approval")
    end

    it "cannot unapprove a committed pay period" do
      pay_period.update!(status: "committed", committed_at: Time.current, committed_by_id: admin_user.id)

      post "/api/v1/admin/pay_periods/#{pay_period.id}/unapprove", params: { reason: "Correct fixture approval" }, as: :json

      expect(response).to have_http_status(:unprocessable_content)
      expect(response.parsed_body["error"]).to eq("Can only unapprove an approved pay period")
      expect(pay_period.reload.status).to eq("committed")
    end
  end

  describe "POST /api/v1/admin/pay_periods/:id/commit" do
    before do
      pay_period.update!(status: "approved")
      PayrollItem.create!(
        pay_period: pay_period,
        employee: employee,
        employment_type: "hourly",
        pay_rate: 15.00,
        hours_worked: 80,
        gross_pay: 1200.00,
        withholding_tax: 100.00,
        social_security_tax: 74.40,
        medicare_tax: 17.40,
        net_pay: 1008.20,
        tax_rule_snapshot: { "annual_fica_context" => EmployeeYearFicaContext.new(employee: employee,
          year: pay_period.pay_date.year, excluding_pay_period_id: pay_period.id).snapshot }
      )
    end

    it "approves and commits with an unreviewed wage warning" do
      pay_period.update!(status: "calculated", pay_date: pay_period.end_date + 8.days)
      url = "/api/v1/admin/pay_periods/#{pay_period.id}"
      get url
      expect(response.parsed_body.dig("pay_period", "wage_warnings")).to include(
        include("code" => "late_payday", "review" => nil)
      )

      post "#{url}/approve"
      expect(response).to have_http_status(:ok)
      post "#{url}/commit"
      expect(response).to have_http_status(:ok)
      expect(pay_period.reload).to be_committed
    end

    it "commits an approved pay period and updates YTD" do
      post "/api/v1/admin/pay_periods/#{pay_period.id}/commit"

      expect(response).to have_http_status(:ok)
      expect(pay_period.reload.status).to eq("committed")
      expect(pay_period.committed_at).to be_present

      # Check YTD was updated
      ytd = EmployeeYtdTotal.find_by(employee: employee, year: pay_period.pay_date.year)
      expect(ytd).to be_present
      expect(ytd.gross_pay).to eq(1200.00)

      company_ytd = CompanyYtdTotal.find_by(company: company, year: pay_period.pay_date.year)
      expect(company_ytd).to be_present
      expect(company_ytd.gross_pay).to eq(1200.00)

      item = pay_period.payroll_items.first
      assigned_event = item.check_events.find_by(event_type: "assigned")
      expect(assigned_event).to be_present
      expect(assigned_event.check_number).to eq(item.reload.check_number)
      expect(assigned_event.reason).to eq("Assigned when pay period was committed")
      expect(item.payment_delivery_method).to eq("paper_check")

      audit = AuditLog.where(action: "pay_periods#commit", record_id: pay_period.id).last
      expect(audit.metadata.fetch("before_values")).to include("status" => "approved")
      expect(audit.metadata.fetch("after_values")).to include("status" => "committed")
      expect(audit.metadata.fetch("business_summary")).to include(
        "status" => "committed",
        "employee_count" => 1,
        "total_gross" => "1200.0",
        "total_net" => "1008.2"
      )
    end

    it "returns the withholding hold when committing a 2027 period with a manually verified year" do
      config = create(:annual_tax_config, tax_year: 2027)
      config.update_columns(verification_status: "verified", verified_at: Time.current, verified_by: "manual update")
      pay_period.update!(start_date: "2026-12-14", end_date: "2026-12-27", pay_date: "2027-01-01")
      item = pay_period.payroll_items.first
      item.update!(tax_rule_snapshot: { "annual_fica_context" => EmployeeYearFicaContext.new(employee: employee,
        year: 2027, excluding_pay_period_id: pay_period.id).snapshot })

      post "/api/v1/admin/pay_periods/#{pay_period.id}/commit"

      expect(response).to have_http_status(:unprocessable_entity)
      expect(response.parsed_body.fetch("error")).to eq(AnnualTaxConfig.unverified_message(2027))
      expect(pay_period.reload).to have_attributes(status: "approved", committed_at: nil)
      expect(item.reload.check_number).to be_nil
      expect(EmployeeYtdTotal.find_by(employee: employee, year: 2027)).to be_nil
    end

    it "defaults an unreviewed employee to paper check without blocking payroll" do
      post "/api/v1/admin/pay_periods/#{pay_period.id}/commit"

      expect(response).to have_http_status(:ok)
      expect(pay_period.reload).to be_committed
      expect(pay_period.payroll_items.first.reload.payment_delivery_method).to eq("paper_check")
      expect(pay_period.payroll_items.first.check_number).to be_present
    end

    it "snapshots direct deposit without assigning a paper check number" do
      employee.update!(payment_delivery_method: "direct_deposit")

      post "/api/v1/admin/pay_periods/#{pay_period.id}/commit"

      expect(response).to have_http_status(:ok)
      item = pay_period.payroll_items.first.reload
      expect(item.payment_delivery_method).to eq("direct_deposit")
      expect(item.check_number).to be_nil
      expect(item.check_events.where(event_type: "assigned")).to be_empty

      get "/api/v1/admin/pay_periods/#{pay_period.id}"
      expect(response).to have_http_status(:ok)
      expect(response.parsed_body.dig("pay_period", "payroll_items", 0, "payment_delivery_method")).to eq("direct_deposit")
      expect(response.parsed_body.dig("pay_period", "payroll_items", 0, "employee_payment_delivery_method")).to eq("direct_deposit")

      employee.update!(payment_delivery_method: "paper_check")
      expect(item.reload.payment_delivery_method).to eq("direct_deposit")
      expect(item.check_number).to be_nil
    end

    it "blocks commit while an included new hire has unresolved required documents" do
      employee.update!(document_readiness_required: true)
      create(:employee_document_requirement, company: company, employee: employee)

      post "/api/v1/admin/pay_periods/#{pay_period.id}/commit"

      expect(response).to have_http_status(:unprocessable_content)
      expect(response.parsed_body.fetch("error")).to include("Resolve required new-hire documents")
      expect(response.parsed_body).to include("code" => "new_hire_documents_required")
      expect(response.parsed_body.fetch("blocked_employees")).to eq([
        {
          "employee_id" => employee.id,
          "employee_name" => employee.full_name,
          "missing" => [ "Signed withholding election", "Identity and work authorization" ]
        }
      ])
      expect(pay_period.reload).to be_approved
    end

    it "queues a committed acknowledgement for each applied finalized AIRE batch" do
      source = create(
        :time_tracking_source,
        company: company,
        name: "AIRE",
        source_type: "aire_services",
        base_url: "https://aire.example.com",
        shared_secret: "secret"
      )
      import = create(
        :time_tracking_import,
        :finalized_aire_batch,
        pay_period: pay_period,
        time_tracking_source: source,
        status: "applied",
        external_batch_id: "AIRE-PAY-COMMIT-1",
        applied_at: Time.current
      )

      post "/api/v1/admin/pay_periods/#{pay_period.id}/commit"

      expect(response).to have_http_status(:ok)
      acknowledgement = import.aire_payroll_acknowledgements.find_by!(status: "committed")
      expect(AirePayrollStatusSyncJob).to have_been_enqueued.with(acknowledgement.id)
    end

    it "commits payroll and preserves a recoverable acknowledgement when enqueueing fails" do
      source = create(:time_tracking_source, company: company, source_type: "aire_services")
      import = create(
        :time_tracking_import,
        :finalized_aire_batch,
        pay_period: pay_period,
        time_tracking_source: source,
        status: "applied",
        applied_at: Time.current
      )
      allow(AirePayrollStatusSyncJob).to receive(:perform_later).and_raise(StandardError, "queue unavailable")

      post "/api/v1/admin/pay_periods/#{pay_period.id}/commit"

      expect(response).to have_http_status(:ok)
      expect(pay_period.reload).to be_committed
      acknowledgement = import.aire_payroll_acknowledgements.find_by!(status: "committed")
      expect(acknowledgement).to have_attributes(enqueued_at: nil, delivered_at: nil, last_error: "queue unavailable")
      expect(import.reload.source_processing_sync_error).to eq("queue unavailable")

      allow(AirePayrollStatusSyncJob).to receive(:perform_later).and_return(true)
      AirePayrollAcknowledgement.dispatch_pending!(ids: [ acknowledgement.id ])
      expect(acknowledgement.reload).to have_attributes(last_error: nil)
      expect(acknowledgement.enqueued_at).to be_present
    end

    it "atomically records immutable payroll liabilities from stored item values" do
      post "/api/v1/admin/pay_periods/#{pay_period.id}/commit"

      expect(response).to have_http_status(:ok)
      posting = pay_period.payroll_liability_postings.find_by!(posting_type: "commit")
      expect(posting.entries.sum(:amount)).to eq(191.80)
      expect(posting.entries.pluck(:component_key, :amount).to_h).to include(
        "guam_income_tax_withheld" => 100.00,
        "social_security_employee" => 74.40,
        "medicare_employee" => 17.40
      )
    end

    it "includes W-4 Step 4(c) extra withholding in the automatic Guam FIT deposit check" do
      company.update!(auto_create_fit_check: true)
      pay_period.payroll_items.first.update!(additional_withholding: 25)
      counter_before_commit = company.reload.next_check_number

      post "/api/v1/admin/pay_periods/#{pay_period.id}/commit"

      expect(response).to have_http_status(:ok)
      fit_check = pay_period.non_employee_checks.find_by!(auto_generated_type: "fit_deposit")
      expect(fit_check.amount).to eq(125.00)
      expect(fit_check.payroll_liability_check_allocations.sum(:amount)).to eq(125.00)
      # Commit saves the FIT check as a draft: its number is confirmed
      # later, so the counter moves only for the paychecks commit numbered.
      expect(fit_check.check_number).to be_nil
      paycheck_numbers = pay_period.payroll_items.where.not(check_number: nil).pluck(:check_number).map(&:to_i)
      expect(company.reload.next_check_number).to eq(paycheck_numbers.any? ? paycheck_numbers.max + 1 : counter_before_commit)

      retained_check = fit_check.attributes
      retained_allocations = fit_check.payroll_liability_check_allocations.map(&:attributes)
      next_number = company.reload.next_check_number
      posting_ids = pay_period.payroll_liability_postings.pluck(:id)

      # A repeated commit is refused; a subsequent explicit Generate FIT retry
      # reuses the existing automatic check and its liability reservations.
      post "/api/v1/admin/pay_periods/#{pay_period.id}/commit"
      expect(response).to have_http_status(:unprocessable_content)
      post "/api/v1/admin/pay_periods/#{pay_period.id}/generate_fit_check"
      expect(response).to have_http_status(:ok)
      expect(pay_period.non_employee_checks.where(auto_generated_type: "fit_deposit").count).to eq(1)
      expect(fit_check.reload.attributes).to eq(retained_check)
      expect(fit_check.payroll_liability_check_allocations.map(&:attributes)).to eq(retained_allocations)
      expect(company.reload.next_check_number).to eq(next_number)
      expect(pay_period.payroll_liability_postings.pluck(:id)).to eq(posting_ids)
    end

    it "rolls back a failed automatic FIT reservation and creates one complete payment on commit retry" do
      company.update!(auto_create_fit_check: true)
      item = pay_period.payroll_items.first
      item.update!(additional_withholding: 25)
      next_number = company.reload.next_check_number
      retained_ytd = EmployeeYtdTotal.where(employee: employee).map(&:attributes)
      allow(PayrollLiabilityFitPaymentConnector).to receive(:connect!)
        .and_raise(PayrollLiabilityCheckAllocationService::Error, "Synthetic reservation failure")

      post "/api/v1/admin/pay_periods/#{pay_period.id}/commit"

      expect(response).to have_http_status(:unprocessable_content)
      expect(response.parsed_body.fetch("error")).to include("Synthetic reservation failure")
      expect(pay_period.reload).to be_approved
      expect(pay_period.non_employee_checks).to be_empty
      expect(pay_period.payroll_liability_postings).to be_empty
      expect(company.reload.next_check_number).to eq(next_number)
      expect(item.reload.check_number).to be_nil
      expect(EmployeeYtdTotal.where(employee: employee).map(&:attributes)).to eq(retained_ytd)

      allow(PayrollLiabilityFitPaymentConnector).to receive(:connect!).and_call_original
      post "/api/v1/admin/pay_periods/#{pay_period.id}/commit"

      expect(response).to have_http_status(:ok)
      expect(pay_period.reload).to be_committed
      fit_check = pay_period.non_employee_checks.find_by!(auto_generated_type: "fit_deposit")
      expect(pay_period.non_employee_checks.count).to eq(1)
      expect(fit_check.amount).to eq(125.to_d)
      expect(fit_check.payroll_liability_check_allocations.sum(:amount)).to eq(125.to_d)
      expect(pay_period.payroll_liability_postings.where(posting_type: "commit").count).to eq(1)
    end

    it "rolls back the payroll commit when liability posting fails" do
      allow(PayrollLiabilityPostingService).to receive(:post!)
        .and_raise(PayrollLiabilityPostingService::InvalidStateError, "posting rejected")

      post "/api/v1/admin/pay_periods/#{pay_period.id}/commit"

      expect(response).to have_http_status(:unprocessable_content)
      expect(response.parsed_body["error"]).to include("posting rejected")
      expect(pay_period.reload.status).to eq("approved")
      expect(EmployeeYtdTotal.find_by(employee: employee, year: pay_period.pay_date.year)).to be_nil
      expect(CompanyYtdTotal.find_by(company: company, year: pay_period.pay_date.year)).to be_nil
      expect(pay_period.payroll_liability_postings).to be_empty
    end

    it "skips previously issued intermediate check numbers when committing from a lower sequence" do
      company.update!(next_check_number: 999)
      prior_period = PayPeriod.create!(
        company: company,
        start_date: pay_period.start_date - 14.days,
        end_date: pay_period.end_date - 14.days,
        pay_date: pay_period.pay_date - 14.days,
        status: "committed",
        committed_at: Time.current
      )
      create(:payroll_item, :with_check,
        pay_period: prior_period,
        employee: employee,
        check_number: "1000")
      # This fixture is prepared after its prior committed check exists.
      item = pay_period.payroll_items.find_by!(employee: employee)
      item.update!(tax_rule_snapshot: { "annual_fica_context" => EmployeeYearFicaContext.new(employee: employee,
        year: pay_period.pay_date.year, excluding_pay_period_id: pay_period.id).snapshot })
      second_employee = create(:employee, company: company, department: department)
      create(:payroll_item,
        pay_period: pay_period,
        employee: second_employee,
        gross_pay: 1000.00,
        net_pay: 840.00,
        withholding_tax: 80.00,
        social_security_tax: 62.00,
        medicare_tax: 14.50)

      post "/api/v1/admin/pay_periods/#{pay_period.id}/commit"

      expect(response).to have_http_status(:ok)
      assigned_numbers = pay_period.payroll_items.not_voided.pluck(:check_number).sort_by(&:to_i)
      expect(assigned_numbers).to eq(%w[999 1001])
      expect(company.reload.next_check_number).to eq(1002)
    end

    it "commits without the retired tax sync fields" do
      post "/api/v1/admin/pay_periods/#{pay_period.id}/commit"

      expect(response).to have_http_status(:ok)
      expect(pay_period.reload.tax_sync_status).to be_nil
      expect(response.parsed_body["pay_period"].keys.grep(/tax_sync/)).to be_empty
      expect(response.parsed_body.dig("pay_period", "lifecycle")).not_to have_key("tax_synced")
    end

    it "cannot commit when no payroll items exist" do
      pay_period.payroll_items.destroy_all

      post "/api/v1/admin/pay_periods/#{pay_period.id}/commit"

      expect(response).to have_http_status(:unprocessable_content)
      expect(JSON.parse(response.body)["error"]).to include("no payroll items")
    end

    it "no longer offers a tax sync retry" do
      pay_period.update!(status: "committed", committed_at: Time.current)

      post "/api/v1/admin/pay_periods/#{pay_period.id}/retry_tax_sync"

      expect(response).to have_http_status(:not_found)
    end

    it "returns 422 when correction-commit audit validation fails" do
      source = PayPeriod.create!(
        company: company,
        start_date: anchor_date - 28.days,
        end_date: anchor_date - 14.days,
        pay_date: anchor_date - 11.days,
        status: "committed",
        correction_status: "voided"
      )
      pay_period.update!(correction_status: "correction", source_pay_period_id: source.id)

      allow(PayPeriodCorrectionService).to receive(:record_correction_committed!)
        .and_raise(PayPeriodCorrectionService::InvalidStateError, "missing source pay period linkage")

      post "/api/v1/admin/pay_periods/#{pay_period.id}/commit"

      expect(response).to have_http_status(:unprocessable_content)
      expect(JSON.parse(response.body)["error"]).to match(/missing source pay period linkage/)
    end
  end

  describe "POST /api/v1/admin/pay_periods/:id/commit" do
    before do
      pay_period.update!(status: "approved")
      TaxTable.find_or_create_by!(
        tax_year: pay_period.pay_date.year,
        filing_status: "single",
        pay_frequency: "biweekly"
      ) do |t|
        t.ss_rate = 0.062
        t.ss_wage_base = 184_500.00
        t.medicare_rate = 0.0145
        t.allowance_amount = 192.31
        t.bracket_data = [
          { min_income: 0, max_income: 476.92, rate: 0.10, base_tax: 0, threshold: 0 },
          { min_income: 476.93, max_income: 1938.46, rate: 0.12, base_tax: 47.69, threshold: 476.93 },
          { min_income: 1938.47, max_income: 999999999, rate: 0.22, base_tax: 223.07, threshold: 1938.47 }
        ]
      end
    end

    it "records loan payments when payroll is committed" do
      deduction_type = DeductionType.create!(
        company: company,
        name: "Employee Loan",
        category: "post_tax",
        sub_category: "loan",
        active: true
      )
      EmployeeDeduction.create!(
        employee: employee,
        deduction_type: deduction_type,
        amount: 50.0,
        is_percentage: false,
        active: true
      )
      loan = EmployeeLoan.create!(
        employee: employee,
        company: company,
        deduction_type: deduction_type,
        name: "Tool Advance",
        original_amount: 200.0,
        current_balance: 200.0,
        payment_amount: 50.0,
        balance_as_of: pay_period.start_date,
        status: "active"
      )

      payroll_item = PayrollItem.create!(
        pay_period: pay_period,
        employee: employee,
        company: company,
        employment_type: "hourly",
        pay_rate: 15.00,
        hours_worked: 80,
        overtime_hours: 0,
        reported_tips: 0,
        bonus: 0
      )
      payroll_item.calculate!

      expect {
        post "/api/v1/admin/pay_periods/#{pay_period.id}/commit"
      }.to change { loan.reload.current_balance }.from(200.0).to(150.0)
        .and change { loan.loan_transactions.payments.count }.by(1)

      expect(response).to have_http_status(:ok)
    end
  end

  describe "PATCH /api/v1/admin/pay_periods/:id with a published AIRE cutoff" do
    include ActiveSupport::Testing::TimeHelpers

    it "blocks date drift after the delivered cutoff" do
      pay_period.update!(
        start_date: Date.new(2026, 10, 1),
        end_date: Date.new(2026, 10, 15),
        pay_date: Date.new(2026, 10, 25)
      )
      original_pay_date = pay_period.pay_date
      source = create(:time_tracking_source, company: company, source_type: "aire_services")
      calendar = create(:aire_payroll_calendar_period, company: company, time_tracking_source: source, pay_period: pay_period)
      cutoff = Time.find_zone!("Pacific/Guam").local(2026, 10, 18, 17)
      create(
        :aire_payroll_calendar_publication,
        aire_payroll_calendar_period: calendar,
        delivery_status: "delivered",
        delivered_at: cutoff - 1.day,
        payload: {
          "schema_version" => "1.0",
          "start_date" => pay_period.start_date.iso8601,
          "end_date" => pay_period.end_date.iso8601,
          "pay_date" => pay_period.pay_date.iso8601,
          "cutoff_at" => cutoff.iso8601,
          "time_zone" => "Pacific/Guam",
          "cutoff_days_before" => 7,
          "schedule_version" => 1,
          "publication_id" => SecureRandom.uuid
        }
      )
      create(
        :aire_payroll_calendar_publication,
        aire_payroll_calendar_period: calendar,
        schedule_version: 2,
        delivery_status: "failed",
        payload: {
          "schema_version" => "1.0",
          "start_date" => pay_period.start_date.iso8601,
          "end_date" => pay_period.end_date.iso8601,
          "pay_date" => pay_period.pay_date.iso8601,
          "cutoff_at" => (cutoff + 1.day).iso8601,
          "time_zone" => "Pacific/Guam",
          "cutoff_days_before" => 7,
          "schedule_version" => 2,
          "publication_id" => SecureRandom.uuid
        }
      )

      travel_to(cutoff) do
        patch "/api/v1/admin/pay_periods/#{pay_period.id}", params: {
          pay_period: { pay_date: pay_period.pay_date + 1.day }
        }
      end

      expect(response).to have_http_status(:unprocessable_entity)
      expect(response.parsed_body.fetch("errors").join(" ")).to include("published AIRE cutoff has passed")
      expect(pay_period.reload.pay_date).to eq(original_pay_date)
    end

    it "also blocks the committed pay-date correction path after cutoff" do
      pay_period.update!(
        start_date: Date.new(2026, 10, 1),
        end_date: Date.new(2026, 10, 15),
        pay_date: Date.new(2026, 10, 25),
        status: "committed",
        committed_at: Time.current
      )
      source = create(:time_tracking_source, company: company, source_type: "aire_services")
      calendar = create(:aire_payroll_calendar_period, company: company, time_tracking_source: source, pay_period: pay_period)
      cutoff = Time.find_zone!("Pacific/Guam").local(2026, 10, 18, 17)
      create(
        :aire_payroll_calendar_publication,
        aire_payroll_calendar_period: calendar,
        delivery_status: "delivered",
        delivered_at: cutoff - 1.day
      )

      travel_to(cutoff) do
        patch "/api/v1/admin/pay_periods/#{pay_period.id}/correct_pay_date", params: {
          pay_date: "2026-10-26",
          reason: "Clerical correction"
        }
      end

      expect(response).to have_http_status(:unprocessable_entity)
      expect(response.parsed_body.fetch("error")).to include("published AIRE cutoff has passed")
      expect(pay_period.reload.pay_date).to eq(Date.new(2026, 10, 25))
    end
  end
end
