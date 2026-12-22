# frozen_string_literal: true

require "rails_helper"

# The rollout checks each not-yet-invited person against the invite's rule,
# including the Ready-to-pay checklist for readiness-gated hires. Their pay
# rates, compensation history, W-4s and withholding letters load once for
# everyone, so the check doesn't make more queries as the company grows.
RSpec.describe EmployeeAppRollout, type: :model do
  let(:company) { create(:company) }

  def gated_hires(count)
    Array.new(count) do |index|
      create(:employee, company: company, email: "hire#{index}@example.test").tap do |employee|
        create(:employee_wage_rate, employee: employee) if index.even?
        employee.update_columns(readiness_gate_enforced: true)
      end
    end
  end

  def queries_for(employees)
    fresh = Employee.where(id: employees.map(&:id)).order(:id).to_a
    count = 0
    counter = lambda do |*, payload|
      count += 1 unless payload[:name].in?(%w[SCHEMA TRANSACTION]) || payload[:cached]
    end
    blockers = nil
    ActiveSupport::Notifications.subscribed(counter, "sql.active_record") do
      blockers = TenantScope.with_company(company.id) { described_class.new(company).send(:invite_blockers, fresh) }
    end
    [ count, blockers ]
  end

  it "checks 8 readiness-gated hires with no more queries than 2, and the same answers" do
    few = gated_hires(2)
    many = few + gated_hires(6)

    few_count, few_blockers = queries_for(few)
    many_count, many_blockers = queries_for(many)

    expect(many_count).to be <= few_count
    expect(many_blockers.slice(*few.map(&:id))).to eq(few_blockers)
    expected = many.to_h do |employee|
      [ employee.id, TenantScope.with_company(company.id) { EmployeeLinks::InviteEligibility.blocker(employee.reload) } ]
    end.compact
    expect(many_blockers).to eq(expected.compact)
  end
end
