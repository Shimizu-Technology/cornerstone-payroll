# frozen_string_literal: true

require "rails_helper"

# Who has a loan being taken out of their pay, for client logins.
# Made-up people and companies only.
RSpec.describe "Client employee loans", type: :request do
  let(:organization) { create(:organization) }
  let(:company) { create(:company, organization: organization, name: "Synthetic Grill Co") }
  let(:other_company) { create(:company, organization: organization, name: "Synthetic Bakery Co") }
  let(:client_user) { client_login(company) }
  let(:field) do
    PayrollFieldDefinition.create!(company: company, name: "Loan payment", kind: "deduction",
      category: "loan", tax_treatment: "post_tax_deduction", amount_type: "fixed")
  end
  let!(:rosa) { create(:employee, company: company, first_name: "Rosa", last_name: "Sample") }
  let!(:loan) do
    loan = EmployeeLoan.create!(employee: rosa, company: company, name: "Medical bill advance", original_amount: 400,
      current_balance: 400, opening_balance: 400, balance_as_of: Date.new(2026, 6, 1), payment_amount: 50,
      first_deduction_date: Date.new(2026, 6, 5), status: "active", notes: "Staff-only: hospital stay")
    EmployeePayrollField.create!(employee: rosa, payroll_field_definition: field, employee_loan: loan, amount: 50, active: true)
    loan
  end

  before { allow(PayrollBusinessClock).to receive(:today).and_return(Date.new(2026, 6, 28)) }

  def client_login(for_company, **attributes)
    user = create(:user, organization: organization, company: for_company, role: "client", **attributes)
    CompanyAssignment.create!(user: user, company: for_company)
    user
  end

  def get_loans(user, as_company = company, params: {})
    stub_portal_user(Api::V1::Client::EmployeeLoansController, user, as_company)
    get "/api/v1/client/employee_loans", params: params
  end

  it "shows the person, the installment, how often and what's left, never the loan's name or notes" do
    get_loans(client_user)
    expect(response).to have_http_status(:ok)
    expect(response.headers["Cache-Control"]).to include("no-store")
    expect(response.parsed_body["data"]).to eq([
      { "employee_id" => rosa.id, "employee_name" => "Rosa Sample", "amount" => "50.00", "schedule" => "every_payday", "left" => "400.00" }
    ])
    expect(response.body).not_to include("Medical", "hospital", "Loan payment")
  end

  it "counts only payrolls the firm has finished in what's left" do
    finished = create(:pay_period, :committed, company: company, start_date: Date.new(2026, 5, 24), end_date: Date.new(2026, 6, 6), pay_date: Date.new(2026, 6, 12))
    draft = create(:pay_period, company: company, start_date: Date.new(2026, 6, 7), end_date: Date.new(2026, 6, 20), pay_date: Date.new(2026, 6, 26), status: "draft")
    loan.record_payment!(amount: 50, pay_period: finished, date: finished.pay_date)
    loan.record_payment!(amount: 50, pay_period: draft, date: draft.pay_date)
    expect(loan.reload.current_balance).to eq(BigDecimal("300"))  # staff see both payments

    get_loans(client_user)
    expect(response.parsed_body["data"].sole["left"]).to eq("350.00")
  end

  it "leaves out loans not being taken out: paused, deduction ended, or someone who left" do
    loan.update_columns(status: "suspended")
    get_loans(client_user)
    expect(response.parsed_body["data"]).to eq([])
    loan.update_columns(status: "active")

    loan.employee_payroll_fields.first.update!(end_date: Date.new(2026, 6, 27))
    get_loans(client_user)
    expect(response.parsed_body["data"]).to eq([])

    loan.employee_payroll_fields.first.update!(end_date: nil)
    rosa.update_columns(status: "terminated")
    get_loans(client_user)
    expect(response.parsed_body["data"]).to eq([])
  end

  it "leaves out a loan with no balance kept, as the Installment Loans report does" do
    # A $20 uniform deduction that starts in August, with no history yet.
    loan_type = DeductionType.create!(company: company, name: "Loan", category: "post_tax", sub_category: "loan")
    EmployeeLoan.create!(employee: rosa, company: company, name: "Uniform", tracking_mode: "recurring_no_balance",
      payment_amount: 20, first_deduction_date: Date.new(2026, 8, 7), status: "active", deduction_type: loan_type)
    rosa.employee_deductions.create!(deduction_type: loan_type, amount: 20, active: true)
    get_loans(client_user)
    expect(response.parsed_body["data"].map { |row| row["amount"] }).to eq([ "50.00" ])
  end

  it "leaves out a loan that hasn't started yet" do
    loan.update_columns(first_deduction_date: Date.new(2026, 7, 10))
    get_loans(client_user)
    expect(response.parsed_body["data"]).to eq([])

    loan.update_columns(first_deduction_date: Date.new(2026, 6, 5))
    loan.employee_payroll_fields.first.update!(start_date: Date.new(2026, 7, 10))
    get_loans(client_user)
    expect(response.parsed_body["data"]).to eq([])
  end

  it "leaves out a loan whose opening balance is dated after today, since nothing is taken before it" do
    loan.update_columns(first_deduction_date: nil, balance_as_of: Date.new(2026, 7, 1))
    get_loans(client_user)
    expect(response.parsed_body["data"]).to eq([])

    loan.update_columns(balance_as_of: Date.new(2026, 6, 28))
    get_loans(client_user)
    expect(response.parsed_body["data"].map { |row| row["employee_id"] }).to eq([ rosa.id ])
  end

  it "shows a second-payday loan with its own installment and schedule, whatever the next payday is" do
    # A tab opened before this change still sends the period it is for (paid Jul 3, the first payday
    # of July). Nothing works out that payday: the loan is listed with how often it is taken.
    period = PayrollSubmissionPeriod.create!(company: company, source: "schedule", start_date: Date.new(2026, 6, 14),
      end_date: Date.new(2026, 6, 27), pay_date: Date.new(2026, 7, 3))
    # $10 is left: the list says the $25 installment and the $10 left, not what one payday would take.
    finished = create(:pay_period, :committed, company: company, start_date: Date.new(2026, 5, 24), end_date: Date.new(2026, 6, 6), pay_date: Date.new(2026, 6, 12))
    loan.record_payment!(amount: 390, pay_period: finished, date: finished.pay_date)
    loan.update_columns(deduction_schedule: "second_payday_of_month", payment_amount: 25)
    get_loans(client_user, params: { period: period.id })
    expect(response.parsed_body["data"]).to eq([
      { "employee_id" => rosa.id, "employee_name" => "Rosa Sample", "amount" => "25.00", "schedule" => "second_payday_of_month", "left" => "10.00" }
    ])
  end

  it "still shows a loan paid off only by a payroll staff haven't finished, with what the report says is left" do
    draft = create(:pay_period, company: company, start_date: Date.new(2026, 6, 7), end_date: Date.new(2026, 6, 20), pay_date: Date.new(2026, 6, 26), status: "draft")
    loan.record_payment!(amount: 400, pay_period: draft, date: draft.pay_date)
    expect(loan.reload).to be_paid_off # staff see it paid off

    report = InstallmentLoanReportBuilder.new(company, pay_period_scope: PayPeriod.client_finished).loans.sole
    expect(report).to include(status_as_of: "active", balance_as_of: BigDecimal("400"))
    get_loans(client_user)
    expect(response.parsed_body["data"]).to eq([
      { "employee_id" => rosa.id, "employee_name" => "Rosa Sample", "amount" => "50.00", "schedule" => "every_payday", "left" => "400.00" }
    ])
    expect(loan.reload).to be_paid_off # nothing was saved
  end

  it "shows the installment as set and what's left, as the report does" do
    finished = create(:pay_period, :committed, company: company, start_date: Date.new(2026, 5, 24), end_date: Date.new(2026, 6, 6), pay_date: Date.new(2026, 6, 12))
    loan.record_payment!(amount: 370, pay_period: finished, date: finished.pay_date)
    get_loans(client_user)
    expect(response.parsed_body["data"].sole).to include("amount" => "50.00", "left" => "30.00")
  end

  it "refuses a view-only login: the amount per payday and how often go beyond the client's loan report" do
    get_loans(client_login(company, client_access_level: "viewer"))
    expect(response).to have_http_status(:forbidden)
    expect(response.body).not_to include("Rosa")
  end

  it "never shows another company's loans" do
    sam = create(:employee, company: other_company, first_name: "Sam", last_name: "Other")
    EmployeeLoan.create!(employee: sam, company: other_company, name: "Car advance", original_amount: 100, current_balance: 100,
      opening_balance: 100, balance_as_of: Date.new(2026, 6, 1), payment_amount: 10, status: "active")
    other_field = PayrollFieldDefinition.create!(company: other_company, name: "Loan payment", kind: "deduction",
      category: "loan", tax_treatment: "post_tax_deduction", amount_type: "fixed")
    EmployeePayrollField.create!(employee: sam, payroll_field_definition: other_field, employee_loan: sam.employee_loans.first, amount: 10, active: true)

    get_loans(client_user)
    expect(response.parsed_body["data"].map { |row| row["employee_id"] }).to eq([ rosa.id ])

    # A login of one company asking as another is refused.
    get_loans(client_user, other_company)
    expect(response).to have_http_status(:forbidden)
    expect(response.body).not_to include("Sam")
  end

  it "refuses an employee login and staff" do
    get_loans(create(:user, organization: organization, company: company, role: "employee"))
    expect(response).to have_http_status(:forbidden)

    get_loans(create(:user, organization: organization, company: company, role: "admin"))
    expect(response).to have_http_status(:forbidden)
  end
end
