# frozen_string_literal: true

require "rails_helper"
require "csv"
require "pdf/reader"

# A worksheet amount for a loan linked to a differently named payroll field is
# withheld as the loan's own named deduction. The field entry keeps the
# overridden amount, but it is not withheld again, so every listing must show
# the repayment once, and a recalculation must not leave a stale field mirror.
RSpec.describe "Linked loan payroll field superseded by a named loan override", type: :request do
  let!(:tax_table) { create(:tax_table) }
  let(:company) { create(:company) }
  let(:employee) { create(:employee, company: company, first_name: "Riley", last_name: "Cruz") }
  let(:admin) { create(:user, company: company, role: "admin") }
  let(:period) { create(:pay_period, company: company) }
  let(:item) { create(:payroll_item, employee: employee, company: company, pay_period: period, hours_worked: 80) }
  let(:loan) { loan_named!("Truck loan") }
  let(:field) { field_named!("Company Advance") }
  let!(:assignment) { EmployeePayrollField.create!(employee: employee, payroll_field_definition: field, employee_loan: loan, amount: 100, active: true) }

  before do
    allow_any_instance_of(Api::V1::Admin::ReportsController).to receive(:current_company_id).and_return(company.id)
    allow_any_instance_of(Api::V1::Admin::ReportsController).to receive(:current_user).and_return(admin)
  end

  def loan_named!(name, payment: 100)
    EmployeeLoan.create!(employee: employee, company: company, name: name, original_amount: 1_000, current_balance: 1_000,
      opening_balance: 1_000, balance_as_of: period.pay_date, payment_amount: payment,
      first_deduction_date: period.pay_date, status: "active")
  end

  def field_named!(name, category: "loan", amount: 100)
    create(:payroll_field_definition, company: company, name: name, kind: "deduction", category: category,
      tax_treatment: "post_tax_deduction", amount_type: "fixed", default_amount: amount)
  end

  def override!(target_loan, amount)
    NamedPayrollLoanInput.apply!(payroll_item: item, inputs: { target_loan.id.to_s => { "mode" => "override", "amount" => amount } })
  end

  def calculate!
    item.calculate!
    item.reload
  end

  def commit!
    period.update!(status: "approved")
    PayPeriodLifecycleService.new(pay_period: period.reload, actor: admin).commit!
    item.reload
  end

  def pdf_text(bytes)
    PDF::Reader.new(StringIO.new(bytes)).pages.map(&:text).join("\n").gsub(/\s+/, " ")
  end

  def report_entries
    QuickbooksPayrollReportData.new(period.reload).deduction_contribution_entries_for_item(item)
      .select { |entry| entry.bucket == "post_tax" }
      .map { |entry| [ entry.description, entry.employee_amount ] }.sort
  end

  def disclosure_rows
    PayrollFieldDisclosure.new([ PayrollItem.find(item.id) ]).rows.map { |row| [ row[:label], row[:amount].to_f ] }.sort
  end

  def remittance_rows
    RemittanceEstimateCoverage.new(company: company, recent_since: period.pay_date - 1)
      .call.fetch(:uncovered_deductions).map { |row| [ row[:label], row[:amount] ] }.sort
  end

  def statement_rows
    PayStubGenerator.new(PayrollItem.find(item.id)).statement[:deductions]
      .map { |row| [ row[:label], row[:amount].to_f ] }.sort
  end

  def register_employee
    get "/api/v1/admin/reports/payroll_register", params: { pay_period_id: period.id }
    expect(response).to have_http_status(:ok)
    report = response.parsed_body.fetch("report")
    [ report, report.fetch("employees").find { |row| row["employee_id"] == employee.id } ]
  end

  def register_sheets
    get "/api/v1/admin/reports/payroll_register_xlsx", params: { pay_period_id: period.id }
    expect(response).to have_http_status(:ok)
    workbook = Roo::Excelx.new(StringIO.new(response.body))
    %w[Payroll\ Fields\ Detail Payroll\ Fields\ Totals].index_with { |name| workbook.sheet(name).to_a.drop(1) }
  end

  def register_csv
    get "/api/v1/admin/reports/payroll_register_csv", params: { pay_period_id: period.id }
    expect(response).to have_http_status(:ok)
    CSV.parse(response.body.sub(/\A﻿/, ""))
  end

  def expect_truck_loan_once!(amount)
    loan_rows = item.payroll_item_deductions.select { |row| row.employee_loan_id == loan.id }
    expect(loan_rows.map { |row| [ row.label, row.amount.to_d ] }).to eq([ [ "Truck loan", amount.to_d ] ])
    expect(item.loan_payment.to_d).to eq(amount.to_d)

    expect(report_entries).to eq([ [ "Truck loan", amount.to_f ] ])
    expect(statement_rows.select { |label, _| label.in?([ "Truck loan", "Company Advance" ]) }).to eq([ [ "Truck loan", amount.to_f ] ])
    stub_pdf = pdf_text(PayStubGenerator.new(PayrollItem.find(item.id)).generate)
    expect(stub_pdf).to include("Truck loan")
    expect(stub_pdf).not_to include("Company Advance")
    item.update_columns(check_number: "4101")
    check_pdf = pdf_text(CheckGenerator.new(PayrollItem.find(item.id)).generate)
    expect(check_pdf).to include("Truck loan")
    expect(check_pdf).not_to include("Company Advance")
    expect(disclosure_rows).to eq([])

    commit!
    expect(loan.reload.current_balance.to_d).to eq(1_000 - amount.to_d)

    report, row = register_employee
    expect(row.fetch("payroll_field_entries")).to eq([])
    expect(row.fetch("payroll_field_post_tax_deductions_total").to_d).to eq(0)
    expect(report.fetch("summary").fetch("total_payroll_field_post_tax_deductions").to_d).to eq(0)
    expect(row.fetch("deductions_breakdown").map { |entry| [ entry["label"], entry["amount"].to_d ] })
      .to include([ "Truck loan", amount.to_d ])
    expect(register_sheets.values).to all(eq([]))
    expect(register_csv.first.grep(/Company Advance/)).to eq([])

    expect(remittance_rows).to eq([ [ "Truck loan", amount.to_f ] ])
  end

  describe "a differently named field linked to the overridden loan" do
    it "withholds and lists the loan once when the override is set before the first calculation" do
      override!(loan, 60)
      calculate!

      expect_truck_loan_once!(60)
    end

    it "recalculates after a default calculation, clears the stale field mirror, and lists the loan once" do
      calculate!
      entry = item.payroll_item_field_entries.sole
      expect(entry.metadata).to include(PayrollComponentMirrors::IDENTITY_KEY)
      expect(report_entries).to eq([ [ "Company Advance", 100.0 ] ])

      override!(loan, 60)
      expect { calculate! }.not_to raise_error

      expect(item.payroll_item_field_entries.sole.metadata).not_to include(PayrollComponentMirrors::IDENTITY_KEY)
      expect(item.payroll_item_field_entries.sole.amount.to_d).to eq(60)
      expect_truck_loan_once!(60)
    end

    it "decides from preloaded rows without querying per paycheck" do
      override!(loan, 60)
      calculate!
      items = PayrollItem.includes(:payroll_item_field_entries, payroll_item_deductions: :deduction_type).where(id: item.id).to_a
      queries = []
      listener = ->(*, payload) { queries << payload[:sql] unless payload[:name] == "SCHEMA" }

      ActiveSupport::Notifications.subscribed(listener, "sql.active_record") do
        expect(items.first.payroll_item_field_entries.map { |entry| QuickbooksPayrollReportData.overridden_loan_field_entry?(items.first, entry) }).to eq([ true ])
      end
      expect(queries).to eq([])
    end

    it "returns to the field mirror when the override is removed" do
      override!(loan, 60)
      calculate!
      NamedPayrollLoanInput.apply!(payroll_item: item, inputs: { loan.id.to_s => { "mode" => "default" } })
      calculate!

      expect(item.payroll_item_field_entries.sole.metadata).to include(PayrollComponentMirrors::IDENTITY_KEY)
      expect(report_entries).to eq([ [ "Company Advance", 100.0 ] ])
      expect(disclosure_rows).to eq([ [ "Company Advance", 100.0 ] ])
    end
  end

  describe "listings that must stay unchanged" do
    it "keeps a mirrored loan field with no override" do
      calculate!

      expect(report_entries).to eq([ [ "Company Advance", 100.0 ] ])
      expect(disclosure_rows).to eq([ [ "Company Advance", 100.0 ] ])
      commit!
      expect(remittance_rows).to eq([ [ "Company Advance", 100.0 ] ])
      _report, row = register_employee
      expect(row.fetch("payroll_field_entries").map { |entry| entry["label"] }).to eq([ "Company Advance" ])
    end

    it "keeps a mirrored non-loan field with no override" do
      assignment.destroy!
      uniform = field_named!("Uniform", category: "other", amount: 25)
      EmployeePayrollField.create!(employee: employee, payroll_field_definition: uniform, amount: 25, active: true)
      calculate!

      expect(report_entries).to eq([ [ "Uniform", 25.0 ] ])
      expect(disclosure_rows).to eq([ [ "Uniform", 25.0 ] ])
      commit!
      expect(remittance_rows).to eq([ [ "Uniform", 25.0 ] ])
    end

    it "keeps a separate non-loan field next to an overridden loan" do
      uniform = field_named!("Uniform", category: "other", amount: 25)
      EmployeePayrollField.create!(employee: employee, payroll_field_definition: uniform, amount: 25, active: true)
      override!(loan, 60)
      calculate!

      expect(report_entries).to eq([ [ "Truck loan", 60.0 ], [ "Uniform", 25.0 ] ])
      expect(disclosure_rows).to eq([ [ "Uniform", 25.0 ] ])
      commit!
      expect(remittance_rows).to eq([ [ "Truck loan", 60.0 ], [ "Uniform", 25.0 ] ])
      _report, row = register_employee
      expect(row.fetch("payroll_field_entries").map { |entry| entry["label"] }).to eq([ "Uniform" ])
    end

    it "keeps another loan's field when a different loan is overridden" do
      second_loan = loan_named!("Boat loan", payment: 50)
      second_field = field_named!("Boat payment", amount: 50)
      EmployeePayrollField.create!(employee: employee, payroll_field_definition: second_field, employee_loan: second_loan, amount: 50, active: true)
      override!(loan, 60)
      calculate!

      expect(report_entries).to eq([ [ "Boat payment", 50.0 ], [ "Truck loan", 60.0 ] ])
      expect(disclosure_rows).to eq([ [ "Boat payment", 50.0 ] ])
      commit!
      expect(remittance_rows).to eq([ [ "Boat payment", 50.0 ], [ "Truck loan", 60.0 ] ])
    end

    it "keeps a field named like its loan, which the named deduction mirrors" do
      same_name = loan_named!("Car loan", payment: 80)
      car_field = field_named!("Car loan", amount: 80)
      EmployeePayrollField.create!(employee: employee, payroll_field_definition: car_field, employee_loan: same_name, amount: 80, active: true)
      override!(same_name, 40)
      calculate!

      expect(report_entries).to eq([ [ "Car loan", 40.0 ], [ "Company Advance", 100.0 ] ])
      expect(disclosure_rows).to eq([ [ "Car loan", 40.0 ], [ "Company Advance", 100.0 ] ])
      commit!
      expect(remittance_rows).to eq([ [ "Car loan", 40.0 ], [ "Company Advance", 100.0 ] ])
    end
  end
end
