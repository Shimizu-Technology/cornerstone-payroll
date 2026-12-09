# frozen_string_literal: true

require "rails_helper"

# docs/payroll/LOAN_DEDUCTION_SCHEDULES.md §6: the admin API the scheduled
# loan screens call. Synthetic company, employees and users.
RSpec.describe "Scheduled loan deductions admin API", type: :request do
  before { ensure_verified_test_tax_years(2026) }

  let(:setup) { loan_schedule_company! }
  let(:company) { setup.first }
  let(:admin) { setup.last }
  let(:employee) { sample_employee!(company, "Sage") }
  let(:current) { { user: admin } }

  before do
    [ Api::V1::Admin::EmployeeLoansController, Api::V1::Admin::PayPeriods::LoanSchedulesController ].each do |controller|
      allow_any_instance_of(controller).to receive(:current_company_id).and_return(company.id)
      allow_any_instance_of(controller).to receive(:current_company).and_return(company)
      allow_any_instance_of(controller).to receive(:current_user) { current.fetch(:user) }
    end
  end

  def semimonthly(pay)
    pay = Date.iso8601(pay)
    start = pay.day == 15 ? pay.change(day: 1) : pay.change(day: 16)
    regular_run!(company, start.iso8601, pay.iso8601, pay.iso8601)
  end

  def user_with(role)
    create(:user, company: company, organization: company.organization, role: role, name: "Sample #{role}")
  end

  def create_loan(deduction_schedule)
    type = DeductionType.find_or_create_by!(company: company, name: "Truck loan", category: "post_tax", sub_category: "loan", active: true)
    post "/api/v1/admin/employee_loans", params: { employee_loan: {
      employee_id: employee.id, name: "Truck loan", original_amount: 1000, payment_amount: 100, first_deduction_date: (Date.current + 30).iso8601,
      deduction_type_id: type.id, deduction_schedule: deduction_schedule, schedule_kind: "new"
    }.compact }, as: :json
  end

  describe "loan create and update" do
    it "refuses a scheduled loan while the switch is off, and creates one when it is on" do
      get "/api/v1/admin/employee_loans"
      expect(response).to have_http_status(:ok)
      expect(response.parsed_body).to include("loan_schedules_enabled" => false, "can_manage_loan_schedule_exceptions" => true)

      create_loan("second_payday_of_month")
      expect(response).to have_http_status(:unprocessable_content)
      expect(response.parsed_body).to include("code" => "loan_schedules_off", "error" => LoanSchedules::OFF_MESSAGE)

      turn_on_loan_schedules!(company, admin)
      get "/api/v1/admin/employee_loans"
      expect(response).to have_http_status(:ok)
      expect(response.parsed_body).to include("loan_schedules_enabled" => true, "can_manage_loan_schedule_exceptions" => true)

      current[:user] = user_with("manager")
      allow(StaffRolePolicy).to receive(:client_management_allowed?).and_return(false)
      get "/api/v1/admin/employee_loans"
      expect(response).to have_http_status(:ok)
      expect(response.parsed_body).to include("loan_schedules_enabled" => true, "can_manage_loan_schedule_exceptions" => false)
      current[:user] = admin

      create_loan("second_payday_of_month")
      expect(response).to have_http_status(:created)
      expect(response.parsed_body.dig("loan", "deduction_schedule")).to eq("second_payday_of_month")
      expect(response.parsed_body.dig("loan", "carried_amount")).to eq("0.00")
    end

    it "creates an every-payday loan with the switch off, as today" do
      create_loan(nil)
      expect(response).to have_http_status(:created), response.body
      expect(response.parsed_body.dig("loan", "deduction_schedule")).to eq("every_payday")
    end

    it "audits a schedule change with the setting before and after" do
      turn_on_loan_schedules!(company, admin)
      loan = legacy_scheduled_loan!(employee, actor: admin, schedule: LoanSchedules::EVERY_PAYDAY)
      patch "/api/v1/admin/employee_loans/#{loan.id}", params: { employee_loan: { deduction_schedule: "second_payday_of_month" } }, as: :json
      expect(response).to have_http_status(:ok)
      log = AuditLog.where(action: "employee_loans#update", record_id: loan.id).last
      expect(log.metadata.fetch("deduction_schedule")).to eq("before" => "every_payday", "after" => "second_payday_of_month")
    end
  end

  describe "waiving a carried amount" do
    let!(:loan) do
      turn_on_loan_schedules!(company, admin)
      legacy_scheduled_loan!(employee, actor: admin)
    end

    before do
      commit_run!(calculate_run!(semimonthly("2026-10-15"), [ employee ]), admin)
      commit_run!(calculate_run!(semimonthly("2026-10-31"), [ employee ], named: { employee => { loan => 0 } }), admin)
    end

    it "waives with a reason and returns the loan detail" do
      post "/api/v1/admin/employee_loans/#{loan.id}/waive_scheduled_carry", params: { amount: "60.00", reason: "Synthetic hardship" }, as: :json
      expect(response).to have_http_status(:ok)
      body = response.parsed_body
      expect(body.dig("waiver", "amount")).to eq("60.00")
      expect(body.dig("loan_schedule", "carried_amount")).to eq("40.00")
      expect(body.dig("loan", "current_balance").to_d).to eq(1_000)
      expect(AuditLog.where(action: "employee_loans#waive_scheduled_carry").last.metadata)
        .to include("amount" => "60.00", "owed_before" => "100.00", "owed_after" => "40.00", "reason" => "Synthetic hardship")
    end

    it "requires a reason of 5 to 500 characters and at most the carried amount" do
      post "/api/v1/admin/employee_loans/#{loan.id}/waive_scheduled_carry", params: { reason: "no" }, as: :json
      expect(response.parsed_body["error"]).to eq("Enter a reason of 5 to 500 characters")
      post "/api/v1/admin/employee_loans/#{loan.id}/waive_scheduled_carry", params: { amount: "150", reason: "Synthetic hardship" }, as: :json
      expect(response.parsed_body["error"]).to eq("Waive at most $100.00, the carried amount")
    end

    it "shows the loan detail panel" do
      get "/api/v1/admin/employee_loans/#{loan.id}/loan_schedule"
      expect(response).to have_http_status(:ok)
      detail = response.parsed_body.fetch("loan_schedule")
      expect(detail).to include("deduction_schedule" => "second_payday_of_month", "carried_amount" => "100.00", "can_manage" => true,
        "carried_from" => [ { "pay_date" => "2026-10-31", "amount" => "100.00" } ])
      expect(detail.fetch("months")).to eq([ { "month" => "2026-10-01", "slot_pay_date" => "2026-10-31",
        "pay_period_id" => PayPeriod.find_by!(company: company, pay_date: Date.new(2026, 10, 31)).id,
        "scheduled" => "100.00", "paid" => "0.00", "waived" => "0.00", "open" => "100.00" } ])
    end

    it "bumps worksheet_revision on draft and calculated runs without touching committed runs (§6.5)" do
      committed = PayPeriod.find_by!(company: company, pay_date: Date.new(2026, 10, 31))
      draft_run = semimonthly("2026-11-15")
      calc_run = calculate_run!(semimonthly("2026-11-30"), [ employee ])
      committed_before = committed.worksheet_revision
      draft_before = draft_run.worksheet_revision
      calc_before = calc_run.worksheet_revision

      post "/api/v1/admin/employee_loans/#{loan.id}/waive_scheduled_carry",
        params: { amount: "40", reason: "Synthetic hardship" }, as: :json
      expect(response).to have_http_status(:ok)
      expect(draft_run.reload.worksheet_revision).to eq(draft_before + 1)
      expect(calc_run.reload.worksheet_revision).to eq(calc_before + 1)
      expect(committed.reload.worksheet_revision).to eq(committed_before)
    end

    it "applies manual payments to carried_amount when apply_to_carried_amount is true and leaves carry intact when false" do
      post "/api/v1/admin/employee_loans/#{loan.id}/record_payment",
        params: { amount: "40.00", apply_to_carried_amount: false }, as: :json
      expect(response).to have_http_status(:ok)
      expect(response.parsed_body.dig("loan", "carried_amount")).to eq("100.00")

      post "/api/v1/admin/employee_loans/#{loan.id}/record_payment",
        params: { amount: "40.00", apply_to_carried_amount: true }, as: :json
      expect(response).to have_http_status(:ok)
      expect(response.parsed_body.dig("loan", "carried_amount")).to eq("60.00")
    end

    {
      "super_admin" => true, "org_admin" => true, "admin" => true, "accountant" => true, "manager" => false
    }.each do |role, allowed|
      it "#{allowed ? 'lets' : 'refuses'} #{role} waive" do
        current[:user] = user_with(role)
        allow(StaffRolePolicy).to receive(:client_management_allowed?).and_return(false)
        post "/api/v1/admin/employee_loans/#{loan.id}/waive_scheduled_carry", params: { reason: "Synthetic hardship" }, as: :json
        expect(response).to have_http_status(allowed ? :ok : :forbidden)
      end
    end
  end

  describe "run decisions" do
    let!(:loan) do
      turn_on_loan_schedules!(company, admin)
      legacy_scheduled_loan!(employee, actor: admin)
    end

    it "shows the run board and records a collect decision on an off-cycle run, audited" do
      commit_run!(calculate_run!(semimonthly("2026-10-15"), [ employee ]), admin)
      commit_run!(calculate_run!(semimonthly("2026-10-31"), [ employee ], named: { employee => { loan => 0 } }), admin)
      bonus = calculate_run!(regular_run!(company, "2026-11-01", "2026-11-06", "2026-11-06", run_purpose: "bonus",
        includes_recurring_items: false, includes_base_salary: false), [ employee ])

      get "/api/v1/admin/pay_periods/#{bonus.id}/loan_schedule"
      board = response.parsed_body.fetch("loan_schedule")
      expect(board).to include("enabled" => true, "payday_run" => false, "can_manage" => true)
      expect(board.fetch("collect")).to include("available" => true, "applied" => false)

      revision_before = bonus.reload.worksheet_revision
      post "/api/v1/admin/pay_periods/#{bonus.id}/loan_schedule/decisions",
        params: { decision: "collect_carried_on_run", reason: "Collect on the bonus run" }, as: :json
      expect(response).to have_http_status(:created)
      body = response.parsed_body
      expect(body.dig("decision", "decision")).to eq("collect_carried_on_run")
      expect(body.dig("loan_schedule", "collect", "applied")).to be(true)
      expect(bonus.reload.status).to eq("draft")
      expect(bonus.worksheet_revision).to eq(revision_before + 1)
      expect(AuditLog.where(action: "pay_periods#loan_schedule_decision", record_id: bonus.id).count).to eq(1)

      post "/api/v1/admin/pay_periods/#{bonus.id}/loan_schedule/decisions",
        params: { decision: "collect_carried_on_run", reason: "Collect on the bonus run" }, as: :json
      expect(response).to have_http_status(:unprocessable_content)
      expect(response.parsed_body["error"]).to eq("This payroll already has an active scheduled loan decision. Revoke it first.")

      decision_id = body.dig("decision", "id")
      post "/api/v1/admin/pay_periods/#{bonus.id}/loan_schedule/decisions/#{decision_id}/revoke",
        params: { reason: "Not this run after all" }, as: :json
      expect(response).to have_http_status(:ok)
      expect(response.parsed_body.dig("decision", "revoke_reason")).to eq("Not this run after all")
      expect(bonus.reload.worksheet_revision).to eq(revision_before + 2)
      expect(AuditLog.where(action: "pay_periods#revoke_loan_schedule_decision", record_id: bonus.id).count).to eq(1)
    end

    it "refuses a decision whose condition isn't shown, and a regular run's collect override" do
      nov30 = calculate_run!(semimonthly("2026-11-30"), [ employee ])
      post "/api/v1/admin/pay_periods/#{nov30.id}/loan_schedule/decisions",
        params: { decision: "scheduled_payday", reason: "Synthetic answer" }, as: :json
      expect(response.parsed_body["error"]).to eq("This payroll's scheduled loan payday doesn't need an answer")
      post "/api/v1/admin/pay_periods/#{nov30.id}/loan_schedule/decisions",
        params: { decision: "collect_carried_on_run", reason: "Synthetic answer" }, as: :json
      expect(response.parsed_body["error"]).to eq("Carried loan amounts are collected on off-cycle and correction payrolls only")
    end

    it "takes only listed missed months, refuses another company's loan and a pair already covered (R3-S4)" do
      commit_run!(calculate_run!(semimonthly("2026-10-31"), [ employee ]), admin)
      commit_run!(calculate_run!(semimonthly("2026-11-15"), [ employee ]), admin)
      dec1 = calculate_run!(regular_run!(company, "2026-11-16", "2026-11-30", "2026-12-01"), [ employee ])
      board = LoanSchedules::RunBoard.new(dec1).payload
      covers = board[:cards].find { |card| card[:type] == "missed_month" }.fetch(:covers)

      other_company, other_admin = loan_schedule_company!
      foreign = legacy_scheduled_loan!(sample_employee!(other_company, "Tatum"), actor: other_admin)
      post "/api/v1/admin/pay_periods/#{dec1.id}/loan_schedule/decisions", params: { decision: "take_missed_month",
        reason: "Take November", covers: [ { employee_loan_id: foreign.id, month: "2026-11-01" } ] }, as: :json
      expect(response.parsed_body["error"]).to eq("Loan does not belong to this client")

      post "/api/v1/admin/pay_periods/#{dec1.id}/loan_schedule/decisions",
        params: { decision: "take_missed_month", reason: "Take November", covers: covers }, as: :json
      expect(response).to have_http_status(:created)
      expect(response.parsed_body.dig("decision", "covers")).to eq([ { "employee_loan_id" => loan.id, "month" => "2026-11-01" } ])
      post "/api/v1/admin/pay_periods/#{dec1.id}/loan_schedule/decisions",
        params: { decision: "take_missed_month", reason: "Take November", covers: covers }, as: :json
      expect(response.parsed_body["error"]).to eq("Truck loan's November installment is already covered on this payroll")
    end

    {
      "super_admin" => true, "org_admin" => true, "admin" => true, "accountant" => true, "manager" => false
    }.each do |role, allowed|
      it "#{allowed ? 'lets' : 'refuses'} #{role} make a run decision" do
        bonus = regular_run!(company, "2026-11-01", "2026-11-06", "2026-11-06", run_purpose: "bonus", includes_recurring_items: false,
          includes_base_salary: false)
        current[:user] = user_with(role)
        allow(StaffRolePolicy).to receive(:client_management_allowed?).and_return(false)
        post "/api/v1/admin/pay_periods/#{bonus.id}/loan_schedule/decisions",
          params: { decision: "collect_carried_on_run", reason: "Collect on the bonus run" }, as: :json
        expect(response).to have_http_status(allowed ? :created : :forbidden)
      end
    end
  end
end
