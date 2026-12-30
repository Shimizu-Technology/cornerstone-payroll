# frozen_string_literal: true

require "rails_helper"

# The whole job staff do when a finished payroll has a wrong bonus and nothing
# has been sent: reopen, calculate, change the bonuses, approve, commit.
RSpec.describe "Redoing a direct-deposit payroll before it is sent", type: :request do
  include ActiveSupport::Testing::TimeHelpers

  let(:company) { create(:company, auto_create_fit_check: true) }
  let(:actor) { create(:user, company: company, role: "admin") }
  let(:period) do
    create(:pay_period, company: company, start_date: Date.new(2026, 9, 14), end_date: Date.new(2026, 9, 27), pay_date: Date.new(2026, 10, 1),
      includes_recurring_items: true, includes_base_salary: true)
  end
  let(:field) { create(:payroll_field_definition, company: company, name: "Bonus", kind: "addition", tax_treatment: "taxable_addition") }
  # Paid by deposit, with the bonus saved as a default adjustment.
  let!(:adjustment_person) do
    worker(payment_delivery_method: "direct_deposit",
      default_payroll_adjustments: [ { "label" => "Bonus", "amount" => 927.91, "treatment" => "taxable_addition", "active" => true } ])
  end
  # Paid by deposit, with the bonus saved as a payroll field.
  let!(:field_person) { worker(payment_delivery_method: "direct_deposit") }
  # Switched to a paper check for this payroll only.
  let!(:switched_person) { worker(payment_delivery_method: "direct_deposit") }

  around { |example| travel_to(Time.utc(2026, 9, 30, 2)) { example.run } }

  before do
    config = create(:annual_tax_config, tax_year: 2026, **AnnualTaxConfig::OFFICIAL_2026_PAYROLL_TAXES)
    data = AnnualTaxConfig::OFFICIAL_2026_WITHHOLDING.fetch("single")
    status = create(:filing_status_config, annual_tax_config: config, standard_deduction: data.fetch(:adjustment))
    data.fetch(:standard).each_with_index do |(minimum, maximum, rate), index|
      create(:tax_bracket, filing_status_config: status, bracket_order: index + 1, min_income: minimum, max_income: maximum, rate: rate)
    end
    EmployeePayrollField.create!(employee: field_person, payroll_field_definition: field, amount: 1216.35, active: true)
    allow(MfaPolicy).to receive(:recently_step_up_verified?).and_return(true)
    allow_any_instance_of(Api::V1::Admin::PayPeriodsController).to receive(:require_recent_verification!)
    [ Api::V1::Admin::PayPeriodsController, Api::V1::Admin::PayrollItemsController ].each do |controller|
      allow_any_instance_of(controller).to receive(:current_company_id).and_return(company.id)
      allow_any_instance_of(controller).to receive(:current_user).and_return(actor)
      allow_any_instance_of(controller).to receive(:current_user_id).and_return(actor.id)
    end
  end

  def worker(**attributes)
    employee = create(:employee, :hourly, company: company, date_of_birth: Date.new(1994, 5, 14), hire_date: Date.new(2026, 1, 1),
      pay_rate: 20, pay_frequency: "biweekly", readiness_gate_enforced: true, **attributes)
    EmployeeW4Election.create!(EmployeeW4Election::DEFAULT_PROFILE_ATTRIBUTES.except(:w4_effective_on).merge(
      company: company, employee: employee, effective_on: Date.new(2026, 1, 1), w4_signed_on: Date.new(2026, 1, 1),
      w4_form_version: 2020, source: "client_direct", reason: "Test W-4"
    ))
    employee
  end

  def act(run, action, **params)
    post "/api/v1/admin/pay_periods/#{run.id}/#{action}", params: params, as: :json
    expect(response.status).to be_in([ 200, 201 ]), "#{action}: #{response.body}"
    response.parsed_body
  end

  def calculate(run, **params)
    body = act(run, "run_payroll", **params)
    expect(body.dig("results", "errors")).to eq([])
  end

  def edit(run, person, payroll_item)
    patch "/api/v1/admin/pay_periods/#{run.id}/payroll_items/#{paycheck(run, person).id}",
      params: { payroll_item: payroll_item, auto_calculate: true }, as: :json
    expect(response).to have_http_status(:ok), response.body
  end

  def paycheck(run, person) = run.payroll_items.find_by!(employee: person)

  it "keeps everyone's hours and payment method, pays only the changed bonuses, and marks the old deposits voided" do
    people = [ adjustment_person, field_person, switched_person ]
    calculate(period, employee_ids: people.map(&:id), hours: people.to_h { |person| [ person.id.to_s, { regular: 80, overtime: 0, holiday: 0, pto: 0 } ] })
    PayrollPaymentMethodService.new(payroll_item: paycheck(period, switched_person), method: "paper_check", actor: actor,
      reason: "Bank account closed").call
    calculate(period)
    act(period, "approve")
    act(period, "commit")
    original = people.to_h { |person| [ person, paycheck(period, person).attributes ] }
    expect(original.values.map { |row| row["payment_delivery_method"] }).to eq(%w[direct_deposit direct_deposit paper_check])
    expect(original[adjustment_person]["gross_pay"]).to eq(2527.91.to_d)
    expect(original[field_person]["gross_pay"]).to eq(2816.35.to_d)

    reopened = act(period, "reopen_unpaid", confirmation: AdminOverrideService.payroll_confirmation(period),
      reason: "Two bonuses were wrong", unpaid_acknowledgement: true)
    redo_run = PayPeriod.find(reopened.dig("correction_run", "id"))
    calculate(redo_run)
    people.each do |person|
      expect(paycheck(redo_run, person)).to have_attributes(original[person].slice("gross_pay", "net_pay", "withholding_tax", "hours_worked", "payment_delivery_method"))
    end

    edit(redo_run, adjustment_person, payroll_adjustments: [ { label: "Bonus", amount: 374.34, treatment: "taxable_addition", active: true } ])
    entry = paycheck(redo_run, field_person).payroll_item_field_entries.sole
    edit(redo_run, field_person, payroll_field_entries: [ { id: entry.id, payroll_field_definition_id: field.id, label: "Bonus",
      kind: "addition", tax_treatment: "taxable_addition", category: entry.category, amount: 874.90, source: "manual", active: true } ])
    # Calculating again must not bring the saved bonuses back.
    calculate(redo_run)
    act(redo_run, "approve")
    act(redo_run, "commit")

    expect(paycheck(redo_run, adjustment_person)).to have_attributes(gross_pay: 1974.34.to_d, payment_delivery_method: "direct_deposit", check_number: nil)
    expect(paycheck(redo_run, field_person)).to have_attributes(gross_pay: 2474.90.to_d, payment_delivery_method: "direct_deposit", check_number: nil)
    unchanged = paycheck(redo_run, switched_person)
    expect(unchanged).to have_attributes(original[switched_person].slice("gross_pay", "net_pay", "payment_delivery_method"))
    expect(unchanged.check_number).to be_present
    expect(unchanged.check_number).not_to eq(original[switched_person]["check_number"])
    people.each do |person|
      expect(EmployeeYtdTotal.find_by!(employee: person, year: 2026).gross_pay).to eq(paycheck(redo_run, person).gross_pay)
    end

    [ [ period, true ], [ redo_run, false ] ].each do |run, voided|
      get "/api/v1/admin/pay_periods/#{run.id}"
      expect(response.parsed_body.dig("pay_period", "payroll_items").map { |row| row["voided"] }).to eq([ voided ] * 3)
    end
  end
end
