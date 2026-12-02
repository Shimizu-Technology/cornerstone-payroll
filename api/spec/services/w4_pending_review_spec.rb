# frozen_string_literal: true

require "rails_helper"

RSpec.describe "Pending W-4 payroll deadline" do
  include W4ReviewSpecHelpers

  let(:company) { create(:company, auto_create_fit_check: false) }
  let(:admin) { create(:user, company: company, organization: company.organization, role: :org_admin, clerk_id: "w43_lifecycle_admin") }
  let(:manager) { create(:user, :with_client_assignment, company: company, organization: company.organization, role: :client) }
  let(:employee) do
    create(:employee, company: company, first_name: "Taylor", last_name: "Synthetic", hire_date: Date.new(2026, 1, 1),
      payment_delivery_method: "paper_check", readiness_gate_enforced: false)
  end

  before do
    ensure_verified_test_tax_years(2026)
    enable_w4_review!(company, admin)
  end

  def calculated_run(extra: {})
    period = create(:pay_period, company: company, start_date: Date.new(2026, 2, 1), end_date: Date.new(2026, 2, 14),
      pay_date: Date.new(2026, 2, 20), **extra)
    item = period.payroll_items.create!(
      company: company, employee: employee, employment_type: employee.employment_type, pay_rate: employee.pay_rate,
      hours_worked: 40, bonus: extra[:run_purpose] == "bonus" ? 200 : 0, payment_delivery_method: "paper_check"
    )
    item.calculate!
    period.update!(status: "calculated", calculated_at: Time.current)
    period
  end

  def add_previous!(source:)
    employee.employee_w4_elections.create!(company: company, source: source, effective_on: Date.new(2026, 1, 1),
      filing_status: "single", w4_form_version: 2026, reason: "Synthetic baseline")
  end

  def submit(received)
    W4ReviewSubmission.call!(employee: employee, actor: manager, attributes: paper_w4(received_on: received))
  end

  it "blocks approve and commit when a worker with only default withholding furnishes their first W-4" do
    add_previous!(source: "default_withholding")
    period = calculated_run
    request = submit("2026-02-20")
    expect(request.w4_timing.due_on).to eq(period.pay_date)

    service = PayPeriodLifecycleService.new(pay_period: period, actor: admin)
    expect { service.approve! }.to raise_error(PayPeriodLifecycleService::InvalidTransitionError, /Review Taylor Synthetic's W-4 received Feb 20/)
    expect(period.reload).to be_calculated
    period.update!(status: "approved", approved_at: Time.current, approved_by_id: admin.id)
    expect { service.commit! }.to raise_error(PayPeriodLifecycleService::InvalidTransitionError, /By law it applies to this payroll/)
    expect(period.reload).to be_approved
  end

  it "leaves an earlier payroll approvable with a notice and gates an off-cycle payday on the replacement deadline" do
    add_previous!(source: "staff")
    request = submit("2026-02-01")
    expect(request.w4_timing.due_on).to eq(Date.new(2026, 3, 3))

    earlier = calculated_run
    expect(W4PendingReview.for_run(earlier).map(&:notice).first).to match(/waiting for review/)
    expect { PayPeriodLifecycleService.new(pay_period: earlier, actor: admin).approve! }.not_to raise_error

    off_cycle = calculated_run(extra: { run_purpose: "bonus", run_purpose_source: "operator_selected", pay_date: Date.new(2026, 3, 3) })
    expect { PayPeriodLifecycleService.new(pay_period: off_cycle, actor: admin).approve! }
      .to raise_error(PayPeriodLifecycleService::InvalidTransitionError, /Review Taylor Synthetic's W-4/)
  end

  it "keeps an existing run's approval behavior and snapshots with the switch off" do
    period = calculated_run
    request = submit("2026-02-01")
    item = period.payroll_items.first
    before = item.slice(:tax_rule_snapshot, :calculation_context_snapshot).to_json
    activation = CompanyModuleSwitch.open.find_by!(company: company, key: W4PaperEntryService::KEY)
    ModuleSwitch.turn_off!(company, W4PaperEntryService::KEY, actor: admin, expected_id: activation.id, reason: "Synthetic switch-off verification")

    expect(W4PendingReview.for_run(period)).to eq([])
    expect { PayPeriodLifecycleService.new(pay_period: period, actor: admin).approve! }.not_to raise_error
    expect(item.reload.slice(:tax_rule_snapshot, :calculation_context_snapshot).to_json).to eq(before)
    expect(request.reload).to be_pending
  end

  it "applies a late replacement after the latest committed payday and records why" do
    previous = add_previous!(source: "staff")
    committed = calculated_run(extra: { pay_date: Date.new(2026, 3, 13) })
    committed.update_columns(status: "committed", committed_at: Time.current, committed_by_id: admin.id)
    request = submit("2026-02-01")
    effective_on = Date.new(2026, 3, 14)
    expect(request.w4_timing.default_target.effective_on).to eq(effective_on)

    result = request.apply!(actor: admin, effective_on: effective_on)
    expect(result.effective_on).to eq(effective_on)
    expect(employee.w4_election_on(committed.pay_date)).to eq(previous)
    expect(AuditLog.find_by!(record_id: result.id, action: "employee_w4#applied").metadata).to include("late_application" => true)
  end

  it "skips comparison, training, and voided payrolls" do
    run = calculated_run
    submit("2026-02-01")
    expect(W4PendingReview.for_run(run).size).to eq(1)

    source = create(:pay_period, company: company)
    batch = create(:historical_import_batch, company: company)
    [
      { parallel_run: true },
      { test_workspace_role: "baseline", test_workspace_source_pay_period_id: source.id },
      { correction_status: "voided" },
      { status: "retired_history", retired_to_historical_import_batch_id: batch.id }
    ].each do |change|
      PayPeriod.transaction(requires_new: true) do
        run.update_columns(change)
        expect(W4PendingReview.for_run(run)).to be_empty
        raise ActiveRecord::Rollback
      end
      run.reload
    end
  end

  it "skips an old contractor paycheck after the worker converts to W-2" do
    run = calculated_run
    run.payroll_items.sole.update_columns(employment_type: "contractor")
    submit("2026-02-01")

    expect(W4PendingReview.for_run(run)).to be_empty
  end
end
