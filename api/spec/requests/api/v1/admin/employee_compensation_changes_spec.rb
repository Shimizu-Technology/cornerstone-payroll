# frozen_string_literal: true

require "rails_helper"

RSpec.describe "Effective-dated pay changes through the admin employee API", type: :request do
  include ActiveSupport::Testing::TimeHelpers

  before { ensure_verified_test_tax_years(2024, 2025, 2026) }
  around { |example| travel_to(Time.zone.parse(test_time)) { example.run } }

  let(:test_time) { "2026-11-20 12:00:00 +10:00" }
  let!(:company) { create(:company) }
  let!(:admin_user) { User.create!(company: company, email: "admin-#{company.id}@example.com", name: "Admin User", role: "admin", active: true) }
  let!(:employee) { create(:employee, company: company, pay_rate: 15, hire_date: Date.new(2026, 1, 1)) }
  let!(:rate) { employee.employee_wage_rates.create!(label: "Regular", rate: 15, is_primary: true) }
  let!(:committed) do
    create(:pay_period, :committed, company: company, start_date: Date.new(2026, 11, 1), end_date: Date.new(2026, 11, 15), pay_date: Date.new(2026, 11, 20))
  end
  let!(:paid_item) { create(:payroll_item, company: company, pay_period: committed, employee: employee, pay_rate: 15, gross_pay: 1200, net_pay: 1000) }

  before do
    allow_any_instance_of(Api::V1::Admin::EmployeesController).to receive(:current_company_id).and_return(company.id)
    allow_any_instance_of(Api::V1::Admin::EmployeesController).to receive(:current_user).and_return(admin_user)
  end

  def update_pay(**employee_params)
    patch "/api/v1/admin/employees/#{employee.id}", params: { employee: { compensation_revision: EmployeeCompensationChangeService.revision(employee.reload) }.merge(employee_params) }, as: :json
  end

  it "shows the pay rate history and the effective dates the editor offers" do
    get "/api/v1/admin/employees/#{employee.id}"

    history = response.parsed_body.dig("data", "compensation_history")
    expect(history.fetch("effective_dates")).to eq(
      "next_uncommitted_period" => "2026-11-16", "today" => "2026-11-20", "locked_through" => "2026-11-15",
      "earliest_allowed" => "2026-11-16", "current_rate" => "15.0", "current_rate_unit" => "per hour",
      "open_payrolls" => [], "next_payroll" => nil
    )
    expect(history.fetch("pay_rate_changes").sole).to include("effective_on" => "2026-01-01", "status" => "current", "source" => "employee_creation")
    expect(history.fetch("wage_rate_versions").sole).to include("label" => "Regular", "employee_wage_rate_id" => rate.id, "status" => "current")
  end

  it "saves the pay rate and hourly rates together from the chosen effective date" do
    update_pay(
      pay_rate: 17, compensation_effective_on: "2026-12-01", compensation_change_reason: "Annual raise",
      wage_rates: [ { id: rate.id, label: "Regular", rate: 17, is_primary: true, active: true } ]
    )

    expect(response).to have_http_status(:ok), response.body
    expect(employee.reload.pay_rate).to eq(15)
    expect(employee.default_payroll_rate_on(Date.new(2026, 11, 30))).to eq(15)
    expect(employee.default_payroll_rate_on(Date.new(2026, 12, 15))).to eq(17)
    scheduled = response.parsed_body.dig("data", "compensation_history", "pay_rate_changes").first
    expect(scheduled).to include("effective_on" => "2026-12-01", "status" => "scheduled", "reason" => "Annual raise", "created_by_name" => "Admin User")
    expect(AuditLog.where(action: "employee#compensation_changed", record_id: employee.id).sole.metadata).to include("effective_on" => "2026-12-01")
  end


  it "saves a future below-floor rate and returns a warning for its effective date" do
    update_pay(
      pay_rate: 9.00, compensation_effective_on: "2026-12-01", compensation_change_reason: "Revised pay setup",
      wage_rates: [ { id: rate.id, label: "Regular", rate: 9.00, is_primary: true, active: true } ]
    )

    expect(response).to have_http_status(:ok), response.body
    expect(response.parsed_body.fetch("compensation_warnings")).to eq([ "Regular is below Guam's $9.25/hr minimum on 2026-12-01." ])
    expect(employee.reload.default_payroll_rate_on(Date.new(2026, 12, 1))).to eq(9)
  end

  it "returns 422 for a change dated inside committed payroll and leaves the paid check alone" do
    before_item = paid_item.reload.attributes
    update_pay(pay_rate: 18, compensation_effective_on: "2026-11-10", compensation_change_reason: "Backdated raise")

    expect(response).to have_http_status(:unprocessable_entity)
    expect(response.parsed_body).to include("code" => "compensation_locked_period")
    expect(response.parsed_body.dig("details", "compensation_effective_on").sole).to include("through 2026-11-15")
    expect(employee.reload.pay_rate).to eq(15)
    expect(paid_item.reload.attributes).to eq(before_item)
  end

  it "records an explicit historical correction without changing the committed stub" do
    before_item = paid_item.reload.attributes
    update_pay(pay_rate: 18, compensation_effective_on: "2026-11-10", compensation_change_reason: "Raise was agreed on Nov 10",
      compensation_historical_correction: true)

    expect(response).to have_http_status(:ok), response.body
    expect(paid_item.reload.attributes).to eq(before_item)
    expect(employee.reload.compensation_on(Date.new(2026, 11, 12))).to have_attributes(pay_rate: 18, historical_correction: true)
  end

  it "rejects an outdated compensation revision and permits a profile-only save" do
    stale = EmployeeCompensationChangeService.revision(employee.reload)
    update_pay(pay_rate: 17, compensation_effective_on: "2026-12-01")
    expect(response).to have_http_status(:ok)

    update_pay(pay_rate: 16, compensation_effective_on: "2026-11-22", compensation_revision: stale)
    expect(response).to have_http_status(:conflict)
    patch "/api/v1/admin/employees/#{employee.id}", params: { employee: { first_name: "Renamed" } }, as: :json
    expect(response).to have_http_status(:ok)
    expect(employee.reload.compensation_on(Date.new(2026, 12, 1)).pay_rate).to eq(17)
  end

  it "cancels a future change with its current revision and a reason" do
    update_pay(pay_rate: 17, compensation_effective_on: "2026-12-01")
    expect(response).to have_http_status(:ok)
    history = response.parsed_body.dig("data", "compensation_history")
    post "/api/v1/admin/employees/#{employee.id}/cancel_scheduled_compensation", as: :json, params: { employee: {
      compensation_effective_on: "2026-12-01", compensation_change_reason: "Raise withdrawn",
      compensation_revision: history.fetch("revision")
    } }
    expect(response).to have_http_status(:ok), response.body
    expect(employee.reload.payroll_rate_on(Date.new(2026, 12, 1))).to eq(15)
  end

  it "rejects a stale correction flag and exposes the locked-through date" do
    update_pay(pay_rate: 17, compensation_effective_on: "2026-11-20",
      compensation_change_reason: "Previously selected correction", compensation_historical_correction: true)
    expect(response).to have_http_status(:unprocessable_entity)
    expect(response.parsed_body).to include("locked_through" => "2026-11-15")
    expect(employee.reload.pay_rate).to eq(15)
  end

  it "reports a mid-period change against an open payroll" do
    create(:pay_period, company: company, start_date: Date.new(2026, 11, 16), end_date: Date.new(2026, 11, 30), pay_date: Date.new(2026, 12, 4))
    update_pay(pay_rate: 16, compensation_effective_on: "2026-11-20", compensation_change_reason: "Promotion")

    expect(response).to have_http_status(:ok)
    expect(response.parsed_body.fetch("compensation_warnings").sole).to include("mid-period on 2026-11-20")
  end

  it "ignores a wage-rate list sent without an effective date, as older editors did" do
    update_pay(wage_rates: [ { id: rate.id, label: "Regular", rate: 99, is_primary: true, active: true } ])

    expect(response).to have_http_status(:ok)
    expect(rate.reload.rate).to eq(15)
  end

  it "preserves the existing primary when a full rate list omits primary flags" do
    other = employee.employee_wage_rates.create!(label: "Other duties", rate: 16)

    update_pay(compensation_effective_on: "2026-11-20", wage_rates: [
      { id: other.id, label: other.label, rate: 16 },
      { id: rate.id, label: rate.label, rate: 16 }
    ])

    expect(response).to have_http_status(:ok), response.body
    expect(employee.reload.primary_wage_rate_on(Date.new(2026, 11, 20)).id).to eq(rate.id)
    expect(other.reload).not_to be_is_primary
  end

  it "offers the next scheduled payroll when no open run exists" do
    CompanyPaySchedule.create!(company: company, effective_on: Date.new(2026, 11, 16),
      frequency: "biweekly", period_rule: "biweekly", period_start_weekday: 1, period_anchor_date: Date.new(2026, 11, 16),
      pay_date_rule: "days_after_period_end", pay_date_offset_days: 4, timezone: "Pacific/Guam",
      source: "production_inferred", confirmation_status: "needs_confirmation")
    get "/api/v1/admin/employees/#{employee.id}"
    options = response.parsed_body.dig("data", "compensation_history", "effective_dates")
    expect(options.fetch("open_payrolls")).to be_empty
    expect(options.fetch("next_payroll")).to include("id" => nil, "status" => "scheduled", "effective_on" => "2026-11-16",
      "start_date" => "2026-11-16", "end_date" => "2026-11-29", "pay_date" => "2026-12-03")
    update_pay(pay_rate: 16, compensation_effective_on: "2026-11-20", compensation_acknowledged_payroll_ids: [])
    expect(response).to have_http_status(:ok), response.body
    expect(response.parsed_body.fetch("compensation_warnings")).to be_empty
  end

  it "does not require confirmation for an open payroll the locked date makes unreachable" do
    period = create(:pay_period, :calculated, company: company, cycle: "supplemental", corrects_pay_period: committed,
      start_date: Date.new(2026, 11, 5), end_date: Date.new(2026, 11, 12), pay_date: Date.new(2026, 11, 18))
    create(:payroll_item, company: company, pay_period: period, employee: employee, pay_rate: 15)
    update_pay(pay_rate: 16, compensation_effective_on: "2026-11-20", compensation_acknowledged_payroll_ids: [])
    expect(response).to have_http_status(:ok), response.body
  end

  it "offers a regular draft before the employee has a saved item" do
    draft = create(:pay_period, company: company, start_date: Date.new(2026, 11, 16),
      end_date: Date.new(2026, 11, 29), pay_date: Date.new(2026, 12, 3))
    get "/api/v1/admin/employees/#{employee.id}"
    dates = response.parsed_body.dig("data", "compensation_history", "effective_dates")
    expect(draft.payroll_items).to be_empty
    expect(dates.fetch("next_payroll")).to include("id" => draft.id, "status" => "draft", "saved_rate" => nil)
  end

  it "excludes live comparison, off-cycle tips and correction runs while including final payroll" do
    date = Date.new(2026, 11, 16)
    build_period = ->(**attrs) do
      create(:pay_period, :calculated, company: company, start_date: date, end_date: date + 13, pay_date: date + 17, corrects_pay_period: committed, **attrs)
    end
    comparison = build_period.call(parallel_run: true, cycle: "supplemental")
    tips = build_period.call(run_purpose: "off_cycle_tips", cycle: "supplemental", includes_base_salary: false)
    correction = build_period.call(run_purpose: "correction", cycle: "supplemental", correction_status: "correction", source_pay_period: committed)
    final = build_period.call(run_purpose: "final", cycle: "supplemental")
    [ comparison, tips, correction, final ].each do |run|
      create(:payroll_item, company: company, pay_period: run, employee: employee, pay_rate: 15)
    end
    get "/api/v1/admin/employees/#{employee.id}"
    dates = response.parsed_body.dig("data", "compensation_history", "effective_dates")
    expect(dates.fetch("open_payrolls").pluck("id")).to eq([ final.id ])
    update_pay(pay_rate: 16, compensation_effective_on: "2026-11-16", compensation_acknowledged_payroll_ids: [])
    expect(response).to have_http_status(:ok), response.body
    expect(PayrollCompensationImpact.recalculation_required?(final.payroll_items.sole)).to be(true)
    [ comparison, tips, correction ].each do |run|
      expect(PayrollCompensationImpact.recalculation_required?(run.payroll_items.sole)).to be(false)
    end
  end

  it "keeps comparison payroll in compensation impact on a practice copy" do
    source = create(:company, organization: company.organization)
    company.update!(payroll_environment: "migration_rehearsal", test_workspace_purpose: "sandbox",
      migration_source_company: source, migration_rehearsal_status: "ready")
    period = create(:pay_period, :calculated, company: company, start_date: Date.new(2026, 11, 16),
      end_date: Date.new(2026, 11, 29), pay_date: Date.new(2026, 12, 3))
    item = create(:payroll_item, company: company, pay_period: period, employee: employee, pay_rate: 15)
    expect(period).to be_parallel_run
    expect(PayrollCompensationImpact.open_periods(employee.reload)).to include(period)
    EmployeeCompensationChangeService.new(employee: employee, actor: admin_user, source: "staff",
      effective_on: "2026-11-16", pay_rate: 16).call!
    expect(PayrollCompensationImpact.recalculation_required?(item.reload)).to be(true)
  end

  it "omits the rate explanation when the paycheck has variable salary" do
    item = paid_item
    item.pay_rate = 0
    item.calculation_context_snapshot = { "employee" => { "salary_type" => "variable" } }
    expect(PayrollCompensationImpact.explanation(item)).to be_nil
  end

  context "with a calculated payroll ending the day before the raise" do
    let(:test_time) { "2026-11-30 18:22:00 +10:00" }
    let!(:paid_item) { nil }
    let!(:period) do
      create(:pay_period, company: company, start_date: Date.new(2026, 11, 16),
        end_date: Date.new(2026, 11, 29), pay_date: Date.new(2026, 12, 3))
    end
    let(:raise_fields) { { pay_rate: 16, compensation_change_reason: "Annual raise", compensation_wage_rate_edits: [ { id: rate.id, rate: 16 } ] } }

    before do
      [ Api::V1::Admin::PayPeriodsController, Api::V1::Admin::PayrollItemsController ].each do |controller|
        allow_any_instance_of(controller).to receive(:current_company_id).and_return(company.id)
        allow_any_instance_of(controller).to receive(:current_user).and_return(admin_user)
        allow_any_instance_of(controller).to receive(:current_user_id).and_return(admin_user.id)
      end
      calculate_run
    end

    def calculate_run
      post "/api/v1/admin/pay_periods/#{period.id}/run_payroll",
        params: { employee_ids: [ employee.id ], hours: { employee.id.to_s => { regular: 8 } } }, as: :json
      expect(response).to have_http_status(:ok), response.body
      expect(response.parsed_body.dig("results", "errors")).to be_empty, response.body
    end

    it "requires confirmation to keep today and explains the unchanged check on the run, item and profile" do
      options = { "id" => period.id, "start_date" => "2026-11-16", "end_date" => "2026-11-29",
        "pay_date" => "2026-12-03", "status" => "calculated", "effective_on" => "2026-11-16",
        "rate" => "15.0", "rate_unit" => "per hour", "saved_rate" => "15.0", "saved_rate_unit" => "per hour", "recalculation_required" => false }
      get "/api/v1/admin/employees/#{employee.id}"
      expect(response.parsed_body.dig("data", "compensation_history", "effective_dates", "next_payroll")).to eq(options)

      update_pay(**raise_fields, compensation_effective_on: "2026-11-30", compensation_acknowledged_payroll_ids: [])
      expect(response).to have_http_status(:conflict)
      expect(response.parsed_body).to include("code" => "payroll_timing_confirmation_required")
      expect(response.parsed_body.dig("effective_dates", "open_payrolls")).to eq([ options ])
      expect(employee.reload.pay_rate).to eq(15)

      update_pay(**raise_fields, compensation_effective_on: "2026-11-30", compensation_acknowledged_payroll_ids: [ period.id ])
      expect(response).to have_http_status(:ok), response.body
      dates = response.parsed_body.dig("data", "compensation_history", "effective_dates")
      expect(dates).to include("current_rate" => "16.0", "open_payrolls" => [ options ])
      original = period.payroll_items.sole.attributes.values_at("pay_rate", "gross_pay", "net_pay")
      calculate_run
      item = period.payroll_items.sole
      expect(item.attributes.values_at("pay_rate", "gross_pay", "net_pay")).to eq(original)
      expect(item.gross_pay).to eq(120)
      explanation = { "period_end" => "2026-11-29", "applied_rate" => "15.0", "basis" => "period_end",
        "recalculation_required" => false, "updated_rate" => nil, "updated_rate_unit" => nil, "rate_unit" => "per hour",
        "next_change" => { "effective_on" => "2026-11-30", "old_rate" => "15.0", "old_rate_unit" => "per hour", "rate" => "16.0", "rate_unit" => "per hour" } }
      payload = response.parsed_body.fetch("pay_period")
      expect(payload.fetch("stale_calculation_employees")).to be_empty
      expect(payload.fetch("payroll_items").sole.fetch("pay_rate_explanation")).to eq(explanation)
      expect(payload.fetch("pay_changes_after_period").sole).to eq(explanation.fetch("next_change").merge(
        "employee_id" => employee.id, "employee_name" => employee.full_name))

      get "/api/v1/admin/pay_periods/#{period.id}/payroll_items/#{item.id}"
      expect(response.parsed_body.dig("payroll_item", "pay_rate_explanation")).to eq(explanation)
    end

    it "flags a covered run and blocks approval until payroll is recalculated at the new rate" do
      update_pay(**raise_fields, compensation_effective_on: "2026-11-16", compensation_acknowledged_payroll_ids: [])
      expect(response).to have_http_status(:ok), response.body

      get "/api/v1/admin/pay_periods/#{period.id}"
      payload = response.parsed_body.fetch("pay_period")
      expect(payload.fetch("stale_calculation_employees").sole).to include("employee_id" => employee.id)
      expect(payload.fetch("payroll_items").sole.fetch("pay_rate_explanation")).to include("recalculation_required" => true, "applied_rate" => "15.0")
      expect(payload.fetch("pay_changes_after_period")).to be_empty

      post "/api/v1/admin/pay_periods/#{period.id}/approve", as: :json
      expect(response).to have_http_status(:unprocessable_content)
      expect(response.parsed_body.fetch("error")).to include("Recalculate")

      calculate_run
      expect(period.payroll_items.sole).to have_attributes(pay_rate: 16, gross_pay: 128)
      expect(response.parsed_body.dig("pay_period", "stale_calculation_employees")).to be_empty
    end
    [
      { description: "a switch to salary", legacy_hours: 2, salary: true, gross: 900 },
      { description: "an empty legacy job", legacy_hours: 0, salary: false, gross: 128 },
      { description: "a legacy job with paid hours", legacy_hours: 2, salary: false, gross: 272 },
      { description: "single-item recalculation with an empty legacy job", legacy_hours: 0, salary: false, gross: 128, single_item: true },
      { description: "single-item recalculation with a paid legacy job", legacy_hours: 2, salary: false, gross: 272, single_item: true }
    ].each do |scenario|
      it "recalculates and commits after #{scenario.fetch(:description)}" do
        if scenario[:single_item]
          employee.update!(readiness_gate_enforced: true, date_of_birth: Date.new(1994, 5, 14), payment_delivery_method: "paper_check")
          EmployeeW4Election.create!(
            EmployeeW4Election::DEFAULT_PROFILE_ATTRIBUTES.except(:w4_effective_on).merge(
              company: company, employee: employee, effective_on: employee.hire_date,
              w4_signed_on: employee.hire_date, w4_form_version: 2020, source: "client_direct", reason: "Test W-4"
            )
          )
        end

        item = period.payroll_items.sole
        legacy_hours = scenario.fetch(:legacy_hours)
        item.wage_rate_hours = [
          { label: "Regular", employee_wage_rate_id: rate.id, rate: 15, regular_hours: 8, is_primary: true },
          { label: "Old job", rate: 12, regular_hours: legacy_hours, overtime_hours: legacy_hours,
            holiday_hours: legacy_hours, pto_hours: legacy_hours, active: false }
        ]
        item.calculate!

        fields = scenario.fetch(:salary) ? { employment_type: "salary", salary_type: "per_period", pay_rate: 900 } : raise_fields
        update_pay(**fields, compensation_effective_on: "2026-11-16", compensation_acknowledged_payroll_ids: [])
        expect(response).to have_http_status(:ok), response.body
        expect(PayrollCompensationImpact.recalculation_required?(item.reload)).to be(true)

        post "/api/v1/admin/pay_periods/#{period.id}/approve", as: :json
        expect(response).to have_http_status(:unprocessable_content)
        expect(response.parsed_body.fetch("error")).to include("Recalculate")

        if scenario[:single_item]
          post "/api/v1/admin/pay_periods/#{period.id}/payroll_items/#{item.id}/recalculate", as: :json
          expect(response).to have_http_status(:ok), response.body
          expect(PayrollCompensationImpact.recalculation_required?(item.reload)).to be(false)
          expect(item.gross_pay).to eq(scenario.fetch(:gross))
        end

        params = { employee_ids: [ employee.id ] }
        if !scenario[:single_item] && !scenario.fetch(:salary) && legacy_hours.positive?
          params[:hours] = { employee.id.to_s => { wage_rates: item.wage_rate_hours } }
        end
        post "/api/v1/admin/pay_periods/#{period.id}/run_payroll", params: params, as: :json
        expect(response).to have_http_status(:ok), response.body
        expect(response.parsed_body.dig("results", "errors")).to be_empty, response.body
        expect(PayrollCompensationImpact.recalculation_required?(item.reload)).to be(false)
        if scenario.fetch(:salary)
          expect(item.wage_rate_hours).to be_empty
          expect(item).to have_attributes(employment_type: "salary", pay_rate: 900)
        else
          expect(item.wage_rate_hours).to contain_exactly(include("employee_wage_rate_id" => rate.id, "rate" => 16,
            "regular_hours" => 8 + legacy_hours, "overtime_hours" => legacy_hours,
            "holiday_hours" => legacy_hours, "pto_hours" => legacy_hours))
        end

        post "/api/v1/admin/pay_periods/#{period.id}/approve", as: :json
        expect(response).to have_http_status(:ok), response.body
        post "/api/v1/admin/pay_periods/#{period.id}/commit", as: :json
        expect(response).to have_http_status(:ok), response.body
        expect(period.reload.status).to eq("committed")
        expect(item.reload.gross_pay).to eq(scenario.fetch(:gross))
      end
    end

    %w[refresh_setup run_payroll].each do |action|
      it "blocks approval and commit after a draft raise and #{action} until that employee is recalculated" do
        period.update!(status: "draft")
        update_pay(**raise_fields, compensation_effective_on: "2026-11-16", compensation_acknowledged_payroll_ids: [])
        expect(response).to have_http_status(:ok), response.body
        item = period.payroll_items.sole
        expect(PayrollCompensationImpact.recalculation_required?(item)).to be(true)

        params = if action == "run_payroll"
          other = create(:employee, :hourly, company: company, pay_rate: 15)
          { employee_ids: [ other.id ], hours: { other.id.to_s => { regular: 8 } } }
        else
          {}
        end
        post "/api/v1/admin/pay_periods/#{period.id}/#{action}", params: params, as: :json
        expect(response).to have_http_status(:ok), response.body
        expect(response.parsed_body.dig("results", "errors")).to be_empty, response.body
        expect(item.reload.pay_rate).to eq(15)
        expect(PayrollCompensationImpact.recalculation_required?(item)).to be(true)

        post "/api/v1/admin/pay_periods/#{period.id}/approve", as: :json
        expect(response).to have_http_status(:unprocessable_content)
        expect(response.parsed_body.fetch("error")).to include("Recalculate")

        period.update_columns(status: "approved", approved_at: Time.current)
        post "/api/v1/admin/pay_periods/#{period.id}/commit", as: :json
        expect(response).to have_http_status(:unprocessable_content)
        expect(response.parsed_body.fetch("error")).to include("Recalculate")

        period.update_columns(status: "calculated", approved_at: nil)
        calculate_run
        expect(item.reload.pay_rate).to eq(16)
        expect(PayrollCompensationImpact.recalculation_required?(item)).to be(false)

        post "/api/v1/admin/pay_periods/#{period.id}/approve", as: :json
        expect(response).to have_http_status(:ok), response.body
        post "/api/v1/admin/pay_periods/#{period.id}/commit", as: :json
        expect(response).to have_http_status(:ok), response.body
        expect(period.reload.status).to eq("committed")
      end
    end
  end
end
