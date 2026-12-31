# frozen_string_literal: true

require "rails_helper"

RSpec.describe EmployeeRaisePlan do
  include ActiveSupport::Testing::TimeHelpers

  let(:today) { Date.new(2026, 12, 28) }
  let(:company) { create(:company) }
  let(:staff) { create(:user, company: company, organization: company.organization) }
  let(:employee) { create(:employee, company: company, pay_rate: 15, hire_date: today - 60) }

  around do |example|
    travel_to(Time.zone.parse("2026-12-28 12:00:00 +10:00")) { example.run }
  end

  def plan(start, worker: Employee.find(employee.id))
    described_class.new(employee: worker, pay_rate: 18, effective_on: start)
  end

  def write_job(date, edits, source: "staff", reason: "Test job history")
    EmployeeCompensationChangeService.new(employee: Employee.find(employee.id), actor: staff,
      source: source, reason: reason, effective_on: date, wage_rate_edits: edits).call!
  end

  it "recognizes a client approval that added the job and blocks a separate raise on its first day" do
    primary = employee.employee_wage_rates.create!(label: "Hourly rate", rate: 15, is_primary: true)
    starts_on = today + 1
    original = create(:employee_change_request, company: company, employee: employee, request_kind: "update",
      proposed_changes: { wage_rates: [
        { id: primary.id, label: "Hourly rate", rate: 15, is_primary: true },
        { label: "Counter", rate: 15 }
      ] })
    original.apply!(actor: staff, effective_on: starts_on)
    job = employee.reload.wage_rates_on(starts_on).find { |rate| rate.label == "Counter" }
    expect(plan(starts_on).jobs).to include(a_hash_including(id: job.id, moves: true, refusal: nil))
    expect(plan(starts_on).wage_rate_edits).to include(id: job.id, rate: 18, starts_on: starts_on)

    prior_raise = create(:employee_change_request, company: company, employee: employee, request_kind: "update",
      requested_effective_on: starts_on, proposed_changes: { pay_rate: 16 }, status: "approved")
    write_job(starts_on, [ { id: job.id, rate: 16 } ], source: "client_approved",
      reason: "Approved client employee change request ##{prior_raise.id}")
    expect(plan(starts_on).jobs.find { |row| row[:id] == job.id }.fetch(:refusal))
      .to include("Counter already has a pay change scheduled")
  end

  it "explains why the raise cannot start before a job's imported pay history" do
    employee.employee_wage_rates.create!(label: "Hourly rate", rate: 15, is_primary: true)
    write_job(today - 4, [ { label: "Imported job", rate: 15 } ], source: "backfill")
    preview = plan(today - 6)
    expect(preview.jobs).to include(a_hash_including(label: "Imported job",
      refusal: "Imported pay for Imported job starts on Dec 24, 2026. Choose a later Raise starts date or leave this job's rate as it is."))
    expect { preview.wage_rate_edits }.to raise_error(EmployeeRaisePlan::JobConflict, /Imported pay/)
    same_rate = described_class.new(employee: employee.reload, pay_rate: 15, effective_on: today - 6)
    expect(same_rate.jobs).to include(a_hash_including(label: "Imported job", refusal: nil))
  end

  it "still refuses a separate pay change after a same-rate reopening" do
    employee.employee_wage_rates.create!(label: "Hourly rate", rate: 15, is_primary: true)
    job = employee.employee_wage_rates.create!(label: "Joint", rate: 15)
    write_job(today - 7, [ { id: job.id, remove: true } ])
    write_job(today - 1, [ { id: job.id, active: true } ])
    write_job(today + 1, [ { id: job.id, rate: 16 } ])

    expect(plan(today - 4).jobs).to include(a_hash_including(id: job.id,
      refusal: "Joint already has a pay change scheduled for Dec 29, 2026. Review or cancel it, or leave this job's rate as it is."))
  end

  it "plans raises for fifty employees without reads per employee after pay history is preloaded" do
    employees = create_list(:employee, 50, company: company, pay_rate: 15, hire_date: today - 60)
    employees.each do |worker|
      worker.employee_wage_rates.create!(label: "Hourly rate", rate: 15, is_primary: true)
      worker.employee_wage_rates.create!(label: "Joint", rate: 15)
    end
    preloaded = Employee.where(id: employees.map(&:id)).with_compensation_history.to_a
    payloads = []
    queries = compensation_read_queries("companies", "pay_periods", "payroll_items", "employee_change_requests") do
      payloads = preloaded.map { |worker| plan(today, worker: worker).review_payload }
    end
    expect(payloads.size).to eq(50)
    expect(payloads).to all(include(jobs: [ a_hash_including(label: "Joint", moves: true) ]))
    expect(queries).to be_empty
  end
end
