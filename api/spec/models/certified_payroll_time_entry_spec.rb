# frozen_string_literal: true

require "rails_helper"

# docs/certified-payroll/BUILD_PLAN.md CP-1.1: the database guard on certified
# hours. It reads the pay period's current status on every write, so approval
# locks the entries and unapproval reopens them; it keeps an entry's pay period
# and employee, keeps the work date inside the period, and refuses truncation.
RSpec.describe CertifiedPayrollTimeEntry, type: :model do
  let(:company) { create(:company) }
  let(:actor) { create(:user, company: company) }
  let!(:employee) { create(:employee, company: company) }
  let(:period) { create(:pay_period, company: company, start_date: Date.new(2026, 6, 7), end_date: Date.new(2026, 6, 13), pay_date: Date.new(2026, 6, 19)) }

  def entry_attrs(**overrides)
    { company: company, pay_period: period, employee: employee, work_date: Date.new(2026, 6, 8), workweek_started_on: Date.new(2026, 6, 7),
      sequence_in_day: 1, hours_worked: 8, source_type: "manual_entry", entered_by: actor }.merge(overrides)
  end

  def refused(message)
    raise_error(ActiveRecord::StatementInvalid, message)
  end

  def guarded
    expect { described_class.transaction(requires_new: true) { yield } }
  end

  it "accepts entries while the period is draft or calculated, and refuses every change once it is approved, committed or voided" do
    entry = described_class.create!(entry_attrs)
    period.update_columns(status: "calculated")
    entry.update!(hours_worked: 7)

    { "approved" => {}, "committed" => { committed_at: Time.current } }.each do |status, extra|
      period.update_columns(status: status, **extra)
      guarded { entry.update!(hours_worked: 6) }.to refused(/certified hours are locked/)
      guarded { entry.destroy! }.to refused(/certified hours are locked/)
      guarded { described_class.create!(entry_attrs(sequence_in_day: 2)) }.to refused(/certified hours are locked/)
    end

    # A voided period stays locked even if its status were ever reopened.
    period.update_columns(status: "draft", correction_status: "voided", voided_at: Time.current)
    guarded { entry.update!(hours_worked: 6) }.to refused(/certified hours are locked/)
    expect(entry.reload.hours_worked).to eq(7)
  end

  it "reopens the entries when the pay period is unapproved, because the trigger reads the current status" do
    entry = described_class.create!(entry_attrs)
    period.update_columns(status: "approved", approved_at: Time.current, approved_by_id: actor.id)
    guarded { entry.update!(hours_worked: 6) }.to refused(/certified hours are locked/)

    PayPeriodLifecycleService.new(pay_period: period, actor: actor).unapprove!(reason: "Fix the Wednesday split before commit")
    expect(period.reload.status).to eq("calculated")
    entry.update!(hours_worked: 6)
    described_class.create!(entry_attrs(sequence_in_day: 2, hours_worked: 2))
    expect(described_class.where(pay_period: period).sum(:hours_worked)).to eq(8)
  end

  it "keeps an entry's pay period and employee, and its work date inside the period" do
    entry = described_class.create!(entry_attrs)
    other_period = create(:pay_period, company: company, start_date: Date.new(2026, 6, 14), end_date: Date.new(2026, 6, 20), pay_date: Date.new(2026, 6, 26))
    guarded { entry.update_columns(pay_period_id: other_period.id) }.to refused(/keeps its pay period and employee/)
    guarded { entry.update_columns(employee_id: create(:employee, company: company).id) }.to refused(/keeps its pay period and employee/)
    guarded { entry.update_columns(work_date: Date.new(2026, 6, 14)) }.to refused(/work date must fall inside its pay period/)
    guarded { described_class.create!(entry_attrs(work_date: Date.new(2026, 6, 6), workweek_started_on: Date.new(2026, 5, 31))) }
      .to refused(/work date must fall inside its pay period/)
  end

  it "refuses a second line with the same pay period, employee, work date and sequence, and truncation" do
    described_class.create!(entry_attrs)
    guarded { described_class.create!(entry_attrs(hours_worked: 2)) }.to raise_error(ActiveRecord::RecordNotUnique)
    described_class.create!(entry_attrs(sequence_in_day: 2, hours_worked: 2))
    # The CP-1.3a lines' foreign key refuses it before the table's own guard can.
    guarded { described_class.connection.execute("TRUNCATE certified_payroll_time_entries") }
      .to refused(/cannot be truncated|cannot truncate a table referenced in a foreign key constraint/)
  end

  it "lets a correction run re-enter the days of the period it replaces" do
    described_class.create!(entry_attrs)
    period.update_columns(status: "committed", committed_at: Time.current, correction_status: "voided", voided_at: Time.current)
    correction = create(:pay_period, company: company, start_date: period.start_date, end_date: period.end_date, pay_date: period.pay_date,
      correction_status: "correction", source_pay_period: period)

    replacement = described_class.create!(entry_attrs(pay_period: correction))
    expect(replacement.slice(:employee_id, :work_date, :sequence_in_day)).to eq(described_class.where(pay_period: period).sole.slice(:employee_id, :work_date, :sequence_in_day))
  end

  it "refuses a pay period, employee or project of another company" do
    other = create(:company)
    other_period = create(:pay_period, company: other, start_date: period.start_date, end_date: period.end_date, pay_date: period.pay_date)
    other_project = CertifiedPayrollProject.create!(company: other, code: "THEIRS", name: "Theirs", contractor_role: "prime", created_by: actor)
    other_classification = CertifiedPayrollClassification.create!(company: other, code: "T", name: "Theirs", created_by: actor)

    guarded { described_class.create!(entry_attrs(pay_period: other_period)) }.to refused(/pay period of its own company|foreign key/)
    other_employee = create(:employee, company: other)
    guarded { described_class.create!(entry_attrs(employee: other_employee)) }.to raise_error(ActiveRecord::InvalidForeignKey)
    guarded { described_class.create!(entry_attrs(project: other_project, classification: other_classification)) }.to raise_error(ActiveRecord::InvalidForeignKey)
  end

  it "requires a classification on a covered line and keeps the pay period while it has entries" do
    project = CertifiedPayrollProject.create!(company: company, code: "P", name: "P", contractor_role: "prime", created_by: actor)
    expect(described_class.new(entry_attrs(project: project))).not_to be_valid
    guarded { described_class.new(entry_attrs(project: project)).save!(validate: false) }.to raise_error(ActiveRecord::CheckViolation)

    described_class.create!(entry_attrs)
    expect(period.destroy).to be(false)
    expect(PayPeriod.exists?(period.id)).to be(true)
  end
end
