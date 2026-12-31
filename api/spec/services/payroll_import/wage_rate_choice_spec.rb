# frozen_string_literal: true

require "rails_helper"

RSpec.describe PayrollImport::WageRateChoice do
  let(:source) { create(:company) }
  let(:workspace) { create(:company, organization: source.organization, payroll_environment: "migration_rehearsal", test_workspace_purpose: "sandbox", migration_source_company: source, migration_rehearsal_status: "pending") }
  let(:employee) { create(:employee, company: workspace, pay_rate: 15.50) }
  let!(:primary) { create(:employee_wage_rate, employee: employee, label: "Hourly rate", rate: 15.50, is_primary: true) }
  let!(:joint) { create(:employee_wage_rate, employee: employee, label: "Joint Kitchen", rate: 16.50) }
  let!(:vacation) { create(:employee_wage_rate, employee: employee, label: "Vacation", rate: 16.50) }
  let(:period) { create(:pay_period, company: workspace, start_date: "2026-10-19", end_date: "2026-11-01", pay_date: "2026-11-05") }
  let!(:baseline) do
    original = create(:pay_period, :committed, company: source, start_date: "2026-10-05", end_date: "2026-10-18", pay_date: "2026-10-22")
    copied = create(:pay_period, company: workspace, start_date: original.start_date, end_date: original.end_date, pay_date: original.pay_date,
      status: "approved", test_workspace_role: "baseline", test_workspace_source_pay_period: original)
    create(:payroll_item, company: workspace, employee: employee, pay_period: copied, hours_worked: 61.09,
      custom_columns_data: { "wage_rate_hours" => [ { employee_wage_rate_id: 9_999_999, label: "Joint Kitchen", rate: 16.50, regular_hours: 61.09 } ] })
    workspace.update_columns(migration_rehearsal_status: "ready")
    copied
  end

  it "uses the copied locked job by label and rate without reusing the source job id" do
    expect(described_class.new(employee: employee, pay_period: period).preview).to include(
      selected_wage_rate_id: joint.id, wage_rate_default_pay_period_id: baseline.id,
      wage_rate_default_source: "Copied locked payroll, paid 2026-10-22")
  end

  it "does not treat a newer calculated practice run as authoritative history" do
    other = create(:pay_period, company: workspace, start_date: "2026-10-10", end_date: "2026-10-20", pay_date: "2026-10-25", status: "calculated")
    create(:payroll_item, company: workspace, employee: employee, pay_period: other,
      custom_columns_data: { "wage_rate_hours" => [ { employee_wage_rate_id: primary.id, label: primary.label, rate: 15.50, regular_hours: 30 } ] })
    expect(described_class.new(employee: employee, pay_period: period).preview[:selected_wage_rate_id]).to eq(joint.id)
  end

  it "requires a reviewed choice if the copied job rate changed" do
    change_wage_rate!(joint, rate: 18)
    expect(described_class.new(employee: employee, pay_period: period).preview[:selected_wage_rate_id]).to be_nil
  end

  # Worked hours in the files must never start on a time-off job.
  describe "after a paycheck with time off" do
    let(:employee) { create(:employee, company: source, pay_rate: 15) }
    let!(:primary) { create(:employee_wage_rate, employee: employee, label: "Host", rate: 15, is_primary: true) }
    let!(:joint) { create(:employee_wage_rate, employee: employee, label: "Kitchen", rate: 17) }
    let!(:vacation) { create(:employee_wage_rate, employee: employee, label: "Vacation", rate: 17) }
    let(:period) { create(:pay_period, company: source, start_date: "2026-10-19", end_date: "2026-11-01", pay_date: "2026-11-05") }
    let!(:baseline) { nil }

    def paid(pay_date, *buckets, **attributes)
      pay_day = Date.parse(pay_date)
      run = create(:pay_period, :committed, company: source, start_date: pay_day - 17, end_date: pay_day - 4, pay_date: pay_day)
      columns = buckets.any? ? { "wage_rate_hours" => buckets.map { |rate, hours| { employee_wage_rate_id: rate.id, label: rate.label, rate: rate.rate.to_f, **hours } } } : {}
      totals = { hours_worked: :regular_hours, overtime_hours: :overtime_hours, pto_hours: :pto_hours, holiday_hours: :holiday_hours }
        .transform_values { |key| buckets.sum { |_rate, hours| hours[key].to_f } }
      create(:payroll_item, company: source, employee: employee, pay_period: run, **totals, custom_columns_data: columns, **attributes)
      run
    end

    subject(:choice) { described_class.new(employee: employee, pay_period: period).preview }

    it "looks past a last check paid only on the vacation job" do
      worked = paid("2026-10-08", [ joint, { regular_hours: 70 } ])
      paid("2026-10-22", [ vacation, { regular_hours: 16 } ])
      expect(choice).to include(selected_wage_rate_id: joint.id, wage_rate_default_pay_period_id: worked.id,
        wage_rate_default_source: "Last committed payroll with worked hours, paid 2026-10-08", wage_rate_needs_review: false)
      expect(choice[:wage_rate_options].pluck(:id)).to contain_exactly(primary.id, joint.id, vacation.id)
    end

    it "looks past a last check with only paid time off hours on a work job" do
      worked = paid("2026-10-08", [ joint, { regular_hours: 70 } ])
      paid("2026-10-22", [ primary, { pto_hours: 16, holiday_hours: 8 } ])
      expect(choice).to include(selected_wage_rate_id: joint.id, wage_rate_default_pay_period_id: worked.id)
    end

    it "uses the worked job when the last check mixed work and vacation" do
      mixed = paid("2026-10-22", [ joint, { regular_hours: 54 } ], [ vacation, { regular_hours: 16 } ], [ primary, { holiday_hours: 8 } ])
      expect(choice).to include(selected_wage_rate_id: joint.id, wage_rate_default_pay_period_id: mixed.id,
        wage_rate_default_source: "Last committed payroll, paid 2026-10-22")
    end

    it "looks past vacation two payrolls in a row" do
      worked = paid("2026-09-24", [ joint, { regular_hours: 70 } ])
      paid("2026-10-08", [ vacation, { regular_hours: 40 } ])
      paid("2026-10-22", [ vacation, { regular_hours: 16 } ])
      expect(choice).to include(selected_wage_rate_id: joint.id, wage_rate_default_pay_period_id: worked.id)
    end

    it "still asks when the last worked check split hours across jobs" do
      paid("2026-10-08", [ joint, { regular_hours: 40 } ], [ primary, { regular_hours: 30 } ])
      paid("2026-10-22", [ vacation, { regular_hours: 16 } ])
      expect(choice[:selected_wage_rate_id]).to be_nil
    end

    it "looks past an older leave-only check that had no job split" do
      worked = paid("2026-10-08", pay_rate: 17, hours_worked: 70, overtime_hours: 0)
      paid("2026-10-22", pay_rate: 15, hours_worked: 0, overtime_hours: 0, pto_hours: 16)
      expect(choice).to include(selected_wage_rate_id: joint.id, wage_rate_default_pay_period_id: worked.id)
    end

    it "asks when nobody has ever worked a job" do
      paid("2026-10-22", [ vacation, { regular_hours: 16 } ])
      expect(choice).to include(selected_wage_rate_id: nil)
    end

    it "never falls back to a primary vacation job" do
      person = create(:employee, company: source, pay_rate: 17)
      create(:employee_wage_rate, employee: person, label: "Vacation", rate: 17, is_primary: true)
      kitchen = create(:employee_wage_rate, employee: person, label: "Kitchen", rate: 17)
      expect(described_class.new(employee: person, pay_period: period).preview)
        .to include(selected_wage_rate_id: kitchen.id, wage_rate_needs_review: true)
    end

    it "keeps today's behaviour when a vacation job is the only active one" do
      [ primary, joint ].each { |rate| change_wage_rate!(rate, active: false) }
      paid("2026-10-22", [ vacation, { regular_hours: 16 } ])
      expect(choice).to eq({})
    end
  end

  it "knows time-off jobs by name" do
    leave = [ "Vacation", "vacation pay", "Sick", "Sick leave", "PTO", " PTO hours ", "Paid leave", "Paid time off", "PAID  VACATION", "Sick days", "Holiday", "Holiday Pay" ]
    work = [ "Kitchen", "Hourly rate", "Holiday Kitchen", "Holidays - Kitchen", "Kitchen PTO", "Vacation Relief Cook", "Sick call cover", "Vacation rental cleaning", "Leave desk", "Optometry", "" ]
    expect(leave.reject { |label| described_class.leave_job?(label) }).to eq([])
    expect(work.select { |label| described_class.leave_job?(label) }).to eq([])
  end
end
