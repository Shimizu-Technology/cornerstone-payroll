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
        filing_status: "married_filing_jointly", hire_date: "2026-01-05", clocked_in_at: "2026-01-04T22:00:00Z", rate: "12.3125", title: nil },
      after_values: { pay_rate: "16.0", tax_outcome_amount_cents: 250_050, worked_seconds: 27_000, start_time_minutes: 810, active: false,
        filing_status: "single", hire_date: "2026-02-10", clocked_in_at: "2026-01-04T23:30:00Z", rate: "12.5", title: "vendor_payment" }
    }
    expect(lines(metadata)).to eq([
      "Pay rate: $15.00 → $16.00", "Tax outcome amount: $10.00 → $2,500.50", "Hours worked: 8h 00m → 7h 30m",
      "Start time: 8:00 AM → 1:30 PM", "Active: Yes → No", "Filing status: Married filing jointly → Single",
      "Hire date: Jan 5, 2026 → Feb 10, 2026", "Clock in: Jan 5, 2026 8:00 AM → Jan 5, 2026 9:30 AM", "Rate: 12.3125 → 12.50",
      "Title: blank → vendor_payment"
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
    expect(changes.cell(:after)).to eq("Employee Robin Sample – Department: Front desk; Robin Sample · Pay rate Regular – Pay rate: $16.00")
  end

  it "says a private field changed without a value, and what was left out" do
    changes = list({ record_changes: [ { record_type: "Employee", record_id: 1, name: "Robin Sample", event: "updated", redacted_fields: [ "ssn_encrypted" ] } ],
      record_changes_left_out: 12, recalculated: { PayrollItem: 142 } })

    expect(changes.groups.first.changes.map(&:to_h)).to eq([ { label: "Social Security number", before: nil, after: nil, hidden: true } ])
    expect(changes.notes).to eq([ "12 more records changed. This entry was cut short.", "Recalculated: 142 paychecks" ])
    expect(changes.cell(:before)).to eq("Employee Robin Sample – Social Security number: changed, not shown")
  end

  it "gives an import, a source of hours and a feature their own names, never their keys" do
    expect(lines({ before_values: { payroll_intake_source_types: [] }, after_values: { payroll_intake_source_types: %w[mosa_revel cornerstone_workbook] } }))
      .to eq([ "Payroll file formats: none → Revel hours + change workbook, Cornerstone payroll workbook" ])
    expect(lines({ before_values: { primary_hours_source: "manual", import_source: "time_tracking:custom:4" }, after_values: { primary_hours_source: "mosa_revel", import_source: "timecard_ocr" } }))
      .to eq([ "Primary hours source: Manual entry → Revel hours + change workbook", "Import source: Connected time tracking → Timecard import" ])

    changes = list({ record_changes: [
      { record_type: "PayrollIntakeSession", record_id: 5, event: "created", after_values: { source_type: "mosa_revel" } },
      { record_type: "CompanyModuleSwitch", record_id: 12, event: "created", after_values: { key: ModuleSwitch::PHONE_CLOCK_KEY } }
    ] })
    expect(changes.groups.map(&:record)).to eq([ "Payroll import no. 5", "Feature switch #{ModuleSwitch::LABELS.fetch(ModuleSwitch::PHONE_CLOCK_KEY)}" ])
    expect(changes.groups.first.changes.map(&:to_h)).to eq([ { label: "Kind of import", before: nil, after: "Revel hours + change workbook", hidden: false } ])
  end

  it "keeps the recorded words of a key it doesn't know" do
    expect(lines({ before_values: { source_type: nil }, after_values: { source_type: "retired_format" } })).to eq([ "Source type: blank → Retired format" ])
  end

  it "says dollars only for a field that is always dollars" do
    metadata = { record_changes: [
      { record_type: "EmployeeDeduction", record_id: 1, event: "updated", before_values: { amount: "5.0" }, after_values: { amount: "6.0" } },
      { record_type: "EmployeePayrollField", record_id: 2, event: "updated", before_values: { amount: "1000.0", percentage: "5.0" }, after_values: { amount: "1250.5", percentage: "6.0" } }
    ] }
    expect(lines(metadata)).to eq([ "Amount: 5.00 → 6.00", "Amount: $1,000.00 → $1,250.50", "Percentage: 5.00 → 6.00" ])
  end

  it "doesn't repeat what the entry and its record both say" do
    metadata = { before_values: { pay_rate: "15.0" }, after_values: { pay_rate: "16.0" }, record_changes: [
      { record_type: "Employee", record_id: 1, name: "Robin Sample", event: "updated", before_values: { pay_rate: "15.0" }, after_values: { pay_rate: "16.0" } }
    ] }
    expect(lines(metadata)).to eq([ "Pay rate: $15.00 → $16.00" ])
  end

  it "reads older entries that call theirs before and after, showing only what differs" do
    metadata = { before: { settings: { a_setting: "on", other: "same" }, wage_rates: [ { label: "Regular", rate: "15.0" } ] },
      after: { settings: { a_setting: "off", other: "same" }, wage_rates: [ { label: "Regular", rate: "16.0" } ] } }
    expect(lines(metadata)).to eq([ "Settings: A setting: On → A setting: Off", "Pay rates: Regular $15.00 → Regular $16.00" ])
  end

  it "keeps a change between two people with one name, and between values that read the same" do
    people = create_list(:user, 2, organization: company.organization, company: company, name: "Robin Sample")
    expect(lines({ before_values: { assigned_to_id: people.first.id }, after_values: { assigned_to_id: people.last.id } }))
      .to eq([ "Assigned to: Robin Sample (no. #{people.first.id}) → Robin Sample (no. #{people.last.id})" ])
    changes = list({ before_values: { settings: { group_id: 1 }, amount: "15.0", title: nil }, after_values: { settings: { group_id: 2 }, amount: "15.00", title: "" } })
    expect(changes.groups.flat_map(&:changes).map(&:to_h)).to eq([ { label: "Settings", before: nil, after: nil, hidden: true } ])
  end

  it "shows a time it can't read as it was kept" do
    allow(Time.zone).to receive(:parse).and_return(nil)
    expect(lines({ before_values: { sent_at: nil }, after_values: { sent_at: "2026-01-04T22:00:00Z" } })).to eq([ "Sent: blank → 2026-01-04T22:00:00Z" ])
  end

  it "says large and negative cents exactly" do
    expect(lines({ before_values: { fee_cents: -5 }, after_values: { fee_cents: 9_007_199_254_740_993 } })).to eq([ "Fee: -$0.05 → $90,071,992,547,409.93" ])
  end

  it "says who started background work and when an operator ran it" do
    starter = create(:user, organization: company.organization, company: company, name: "Robin Sample")
    expect(list({ started_by: { type: "staff_user", id: starter.id.to_s } }).written_from).to eq("Background work started by Robin Sample")
    expect(list({ started_by: { type: "kiosk", id: starter.id.to_s } }).written_from).to eq("Background work started by a shared tablet")
    elsewhere = create(:user, name: "Other Firm Person")
    expect(elsewhere.organization_id).not_to eq(company.organization_id)
    expect(list({ started_by: { type: "staff_user", id: elsewhere.id.to_s } }).written_from).to eq("Background work started by a person")
    expect(list({ written_from: "operator" }).written_from).to eq("Run by an operator, not from the app")
    expect(described_class.new(build(:audit_log, metadata: {})).written_from).to be_nil
  end

  it "says limits kept in minutes, import formats and work types in plain words" do
    label = PayrollIntake::Registry.label_for("mosa_revel")
    expect(label).to be_present
    expect(lines({ before_values: { weekly_limit_minutes: 2400, adapter_key: nil }, after_values: { weekly_limit_minutes: 90, adapter_key: "mosa_revel" } }))
      .to contain_exactly(a_string_ending_with(": 40 hours → 1 hour 30 minutes"), a_string_ending_with(": blank → #{label}"))

    metadata = { record_changes: [ { record_type: "TimekeepingWorkCategory", record_id: 4, name: "Front desk", event: "created", before_values: {}, after_values: { active: true } } ] }
    expect(list(metadata).groups.map(&:record)).to eq([ "Work type Front desk" ])
    log = create(:audit_log, company: company, organization: company.organization, action: "timekeeping_work_categories#create",
      record_type: "TimekeepingWorkCategory", record_id: 4, subject_name: nil, metadata: metadata)
    expect(AuditLogPresenter.new(log).headline).to end_with("the work type Front desk")
  end
end
