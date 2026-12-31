# frozen_string_literal: true

require "rails_helper"

RSpec.describe AuditChangeList do
  let(:company) { create(:company) }

  def list(metadata, **attributes)
    log = create(:audit_log, company: company, organization: company.organization, metadata: metadata, **attributes)
    described_class.new(log, names: described_class.preload_names([ log ]))
  end

  def lines(metadata, **attributes)
    list(metadata, **attributes).groups.flat_map { |group| group.changes.map { |change| "#{change.label}: #{change.before} → #{change.after}" } }
  end

  it "says old and new values in plain words" do
    metadata = {
      before_values: { pay_rate: "15.0", tax_outcome_amount_cents: 1000, worked_seconds: 28_800, start_time_minutes: 480, active: true,
        filing_status: "married_filing_jointly", hire_date: "2026-01-05", clocked_in_at: "2026-01-04T22:00:00Z", rate: "12.3125", memo: nil },
      after_values: { pay_rate: "16.0", tax_outcome_amount_cents: 250_050, worked_seconds: 27_000, start_time_minutes: 810, active: false,
        filing_status: "single", hire_date: "2026-02-10", clocked_in_at: "2026-01-04T23:30:00Z", rate: "12.5", memo: "vendor_payment" }
    }
    expect(lines(metadata)).to eq([
      "Pay rate: 15.00 → 16.00", "Tax outcome amount: 10.00 → 2500.50", "Hours worked: 8h 00m → 7h 30m",
      "Start time: 8:00 AM → 1:30 PM", "Active: Yes → No", "Filing status: Married filing jointly → Single",
      "Hire date: Jan 5, 2026 → Feb 10, 2026", "Clock in: Jan 5, 2026 8:00 AM → Jan 5, 2026 9:30 AM", "Rate: 12.3125 → 12.50",
      "Memo: blank → vendor_payment"
    ])
  end

  it "names records and what they point at, only from the entry's own client" do
    employee = create(:employee, company: company, first_name: "Robin", last_name: "Sample", middle_name: nil)
    department = create(:department, company: company, name: "Front desk")
    foreign = create(:department, company: create(:company), name: "Another client's desk")
    changes = list({ record_changes: [
      { record_type: "Employee", record_id: employee.id, name: "Robin Sample", event: "updated",
        before_values: { department_id: foreign.id }, after_values: { department_id: department.id } },
      { record_type: "EmployeeWageRate", record_id: 7, name: "Regular", employee_id: employee.id, event: "updated",
        before_values: { rate: "15.0" }, after_values: { rate: "16.0" } }
    ] })

    expect(changes.groups.map(&:record)).to eq([ "Employee Robin Sample", "Robin Sample · Pay rate Regular" ])
    expect(changes.groups.first.changes.first.to_h).to include(label: "Department", before: "no. #{foreign.id}", after: "Front desk")
    expect(changes.cell(:after)).to eq("Employee Robin Sample – Department: Front desk; Robin Sample · Pay rate Regular – Pay rate: 16.00")
  end

  it "says a private field changed without a value, and what was left out" do
    changes = list({ record_changes: [ { record_type: "Employee", record_id: 1, name: "Robin Sample", event: "updated", redacted_fields: [ "ssn_encrypted" ] } ],
      record_changes_left_out: 12, recalculated: { PayrollItem: 142 } })

    expect(changes.groups.first.changes.map(&:to_h)).to eq([ { label: "Social Security number", before: nil, after: nil, hidden: true } ])
    expect(changes.notes).to eq([ "12 more records changed. This entry was cut short.", "Recalculated: 142 paychecks" ])
    expect(changes.cell(:before)).to eq("Employee Robin Sample – Social Security number: changed, not shown")
  end

  it "doesn't repeat what the entry and its record both say" do
    metadata = { before_values: { pay_rate: "15.0" }, after_values: { pay_rate: "16.0" }, record_changes: [
      { record_type: "Employee", record_id: 1, name: "Robin Sample", event: "updated", before_values: { pay_rate: "15.0" }, after_values: { pay_rate: "16.0" } }
    ] }
    expect(lines(metadata)).to eq([ "Pay rate: 15.00 → 16.00" ])
  end

  it "reads older entries that call theirs before and after, showing only what differs" do
    metadata = { before: { settings: { a_setting: "on", other: "same" }, wage_rates: [ { label: "Regular", rate: "15.0" } ] },
      after: { settings: { a_setting: "off", other: "same" }, wage_rates: [ { label: "Regular", rate: "16.0" } ] } }
    expect(lines(metadata)).to eq([ "Settings: A setting: On → A setting: Off", "Pay rates: Regular 15.00 → Regular 16.00" ])
  end

  it "says who started background work and when an operator ran it" do
    expect(list({ started_by: { name: "Robin Sample" } }).written_from).to eq("Background work started by Robin Sample")
    expect(list({ written_from: "operator" }).written_from).to eq("Run by an operator, not from the app")
    expect(described_class.new(build(:audit_log, metadata: {})).written_from).to be_nil
  end
end
