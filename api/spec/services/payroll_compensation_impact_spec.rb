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

  def saved_item(employee, period)
    create(:payroll_item, company: company, employee: employee, pay_period: period,
      employment_type: employee.employment_type, pay_rate: employee.pay_rate, gross_pay: 144, net_pay: 125,
      calculation_context_snapshot: { "employee" => employee.attributes.slice("employment_type", "salary_type", "contractor_pay_type") })
  end
end
