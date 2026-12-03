# frozen_string_literal: true

require "rails_helper"

RSpec.describe PayrollCompensationImpact do
  include ActiveSupport::Testing::TimeHelpers

  let(:company) { create(:company) }
  let(:actor) { create(:user, company: company, role: "admin") }
  let(:hourly) { { employment_type: "hourly", pay_rate: 18 } }
  let(:salary) { { employment_type: "salary", salary_type: "annual", pay_rate: 52_000 } }
  let(:previous_period) do
    create(:pay_period, company: company, start_date: Date.new(2026, 10, 19),
      end_date: Date.new(2026, 11, 1), pay_date: Date.new(2026, 11, 5))
  end
  let(:covered_period) do
    create(:pay_period, company: company, start_date: Date.new(2026, 11, 2),
      end_date: Date.new(2026, 11, 15), pay_date: Date.new(2026, 11, 19))
  end

  around { |example| travel_to(Time.zone.parse("2026-11-02 12:00:00 +10:00")) { example.run } }

  [
    [ { employment_type: "salary", salary_type: "annual", pay_rate: 52_000 }, "annual salary" ],
    [ { employment_type: "contractor", contractor_pay_type: "hourly", pay_rate: 25 }, "per hour" ]
  ].each do |setup, unit|
    it "uses #{unit} for an uncalculated #{setup.fetch(:employment_type)} draft" do
      employee = create(:employee, company: company, **setup)
      item = create(:payroll_item, company: company, employee: employee, pay_period: covered_period,
        employment_type: employee.employment_type, pay_rate: employee.pay_rate)
      expect(item.calculation_context_snapshot).to be_blank
      expect(item.timekeeping_context_snapshot).to be_blank

      options = EmployeeCompensationChangeService.effective_date_options(employee)
      expect(options.fetch(:open_payrolls).sole).to include(
        saved_rate: employee.pay_rate, saved_rate_unit: unit,
        rate: employee.pay_rate, rate_unit: unit, recalculation_required: false
      )
    end
  end

  [
    [ "annual to per-period salary", { employment_type: "salary", salary_type: "annual", pay_rate: 52_000 },
      "annual salary", { salary_type: "per_period", pay_rate: 2_000 }, "per pay period" ],
    [ "annual to variable salary", { employment_type: "salary", salary_type: "annual", pay_rate: 52_000 },
      "annual salary", { salary_type: "variable", pay_rate: 0 }, nil ],
    [ "hourly to flat-fee contractor", { employment_type: "contractor", contractor_pay_type: "hourly", pay_rate: 25 },
      "per hour", { contractor_pay_type: "flat_fee", pay_rate: 1_500 }, "per pay period" ],
    [ "annual salary to hourly", { employment_type: "salary", salary_type: "annual", pay_rate: 52_000 },
      "annual salary", { employment_type: "hourly", pay_rate: 18 }, "per hour" ]
  ].each do |name, before, saved_unit, after, updated_unit|
    it "preserves the uncalculated draft's saved rate and unit after changing from #{name}", :aggregate_failures do
      employee = create(:employee, company: company, **before)
      item = create(:payroll_item, company: company, employee: employee, pay_period: covered_period,
        employment_type: employee.employment_type, pay_rate: employee.pay_rate)
      expect(item.calculation_context_snapshot).to be_blank
      expect(item.timekeeping_context_snapshot).to be_blank

      EmployeeCompensationChangeService.new(employee: employee, actor: actor, source: "staff",
        effective_on: covered_period.start_date, pay_rate: after.fetch(:pay_rate),
        basis: after.except(:pay_rate)).call!

      explanation = described_class.explanation(item.reload)
      expect(explanation).to include(applied_rate: before.fetch(:pay_rate), rate_unit: saved_unit,
        basis: "saved", recalculation_required: true)
      option = EmployeeCompensationChangeService.effective_date_options(employee.reload).fetch(:open_payrolls).sole
      expect(option).to include(saved_rate: before.fetch(:pay_rate), saved_rate_unit: saved_unit, recalculation_required: true)
      if updated_unit
        expect(explanation).to include(updated_rate: after.fetch(:pay_rate), updated_rate_unit: updated_unit)
        expect(option).to include(rate: after.fetch(:pay_rate), rate_unit: updated_unit)
      else
        expect(explanation).to include(updated_variable_salary: true)
        expect(explanation.keys).not_to include(:updated_rate, :updated_rate_unit)
        expect(option).to include(variable_salary: true)
        expect(option.keys).not_to include(:rate, :rate_unit)
      end
      expect(item).to have_attributes(pay_rate: before.fetch(:pay_rate), gross_pay: 0, net_pay: 0)
    end
  end

  [
    { from: :hourly, to: :salary, from_unit: "per hour", to_unit: "annual salary" },
    { from: :salary, to: :hourly, from_unit: "annual salary", to_unit: "per hour" }
  ].each do |transition|
    it "uses the saved, updated and upcoming units for #{transition.fetch(:from)} to #{transition.fetch(:to)}" do
      initial = public_send(transition.fetch(:from))
      updated = public_send(transition.fetch(:to))
      from_unit, to_unit = transition.values_at(:from_unit, :to_unit)
      employee = create(:employee, company: company, **initial)
      earlier_item = saved_item(employee, previous_period)
      covered_item = saved_item(employee, covered_period)

      EmployeeCompensationChangeService.new(employee: employee, actor: actor, source: "staff",
        effective_on: covered_period.start_date, pay_rate: updated.fetch(:pay_rate),
        basis: updated.except(:pay_rate)).call!

      expect(described_class.explanation(earlier_item.reload)).to include(
        applied_rate: initial.fetch(:pay_rate), rate_unit: from_unit, recalculation_required: false,
        next_change: { effective_on: covered_period.start_date, old_rate: initial.fetch(:pay_rate),
          old_rate_unit: from_unit, rate: updated.fetch(:pay_rate), rate_unit: to_unit }
      )
      expect(described_class.explanation(covered_item.reload)).to include(
        applied_rate: initial.fetch(:pay_rate), rate_unit: from_unit, basis: "saved", recalculation_required: true,
        updated_rate: updated.fetch(:pay_rate), updated_rate_unit: to_unit
      )
      options = EmployeeCompensationChangeService.effective_date_options(employee.reload)
      expect(options.fetch(:open_payrolls).find { |payroll| payroll[:id] == covered_period.id }).to include(
        saved_rate: initial.fetch(:pay_rate), saved_rate_unit: from_unit,
        rate: updated.fetch(:pay_rate), rate_unit: to_unit, recalculation_required: true
      )
      expect(covered_item).to have_attributes(gross_pay: 144, net_pay: 125)
    end
  end

  it "describes a change to variable salary without quoting a fixed updated rate" do
    employee = create(:employee, company: company, **salary)
    earlier_item = saved_item(employee, previous_period)
    covered_item = saved_item(employee, covered_period)

    EmployeeCompensationChangeService.new(employee: employee, actor: actor, source: "staff",
      effective_on: covered_period.start_date, pay_rate: 0,
      basis: { employment_type: "salary", salary_type: "variable" }).call!

    explanation = described_class.explanation(covered_item.reload)
    expect(explanation).to include(applied_rate: 52_000, rate_unit: "annual salary",
      recalculation_required: true, updated_variable_salary: true)
    expect(explanation.keys).not_to include(:updated_rate, :updated_rate_unit)
    expect(described_class.explanation(earlier_item.reload).fetch(:next_change))
      .to include(effective_on: covered_period.start_date, rate: nil, variable_salary: true)
    options = EmployeeCompensationChangeService.effective_date_options(employee.reload)
    option = options.fetch(:open_payrolls).find { |payroll| payroll[:id] == covered_period.id }
    expect(option).to include(saved_rate: 52_000, saved_rate_unit: "annual salary", variable_salary: true)
    expect(option.keys).not_to include(:rate, :rate_unit)
    expect(covered_item).to have_attributes(gross_pay: 144, net_pay: 125)
  end

  it "resolves compensation once per date when explaining a fixed rate change" do
    employee = create(:employee, company: company, **hourly)
    earlier_item = saved_item(employee, previous_period)
    EmployeeCompensationChangeService.new(employee: employee, actor: actor, source: "staff",
      effective_on: covered_period.start_date, pay_rate: 20).call!
    allow(employee).to receive(:payroll_compensation_on).and_call_original

    described_class.explanation(earlier_item)

    expect(employee).to have_received(:payroll_compensation_on).with(previous_period.end_date).once
    expect(employee).to have_received(:payroll_compensation_on).with(covered_period.start_date).once
  end

  def saved_item(employee, period)
    create(:payroll_item, company: company, employee: employee, pay_period: period,
      employment_type: employee.employment_type, pay_rate: employee.pay_rate, gross_pay: 144, net_pay: 125,
      calculation_context_snapshot: { "employee" => employee.attributes.slice("employment_type", "salary_type", "contractor_pay_type") })
  end
end
