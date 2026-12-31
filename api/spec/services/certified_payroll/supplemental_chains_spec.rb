# frozen_string_literal: true

require "rails_helper"

# docs/certified-payroll/CALCULATION_DESIGN.md §5.2 (paycheck chains, orphan
# supplementals, no negative hours), §7.19 and §10 E5 and E7: supplemental
# corrections count with their original, orphans count netted, and negative
# hours never offset hours on another paycheck.
RSpec.describe "Certified payroll supplemental chains (CP-1.3a §10 E5, E7)" do
  include ActiveSupport::Testing::TimeHelpers

  let(:setup) { certified_setup! }
  let(:company) { setup.fetch(:company) }
  let(:admin) { setup.fetch(:admin) }
  let(:worker) { joaquin!(company) }
  let(:rollback) { AdminOverrideService.const_get(:ROLLBACK_AUTHORIZATION) }
  let(:gate_error) { PayPeriodLifecycleService::InvalidTransitionError }

  def ordinary_run!(hours, start_date = "2026-06-07", end_date = "2026-06-08")
    run = weekly_run!(company, start_date, end_date, "2026-06-12", run_purpose: "bonus")
    certified_calculate!(run, worker, hours_worked: hours)
    certified_commit!(run, admin)
  end

  def correct!(run, hours)
    IssueCorrectivePaycheckService.issue!(original_pay_period: run, employee: worker, corrected_inputs: { hours_worked: hours },
      pay_date: Date.new(2026, 6, 26), reason: "Corrected worked hours", actor: admin).first
  end

  def void!(run)
    PayPeriodCorrectionService.void!(authorization: rollback, pay_period: run.reload, actor: admin, reason: "Synthetic void",
      acknowledge_later_runs: true)
  end

  def certified_private_run!(hours_per_day, days)
    run = weekly_run!(company)
    certified_entries!(run, worker, admin, days.map { |day| [ format("2026-06-%02d", day), hours_per_day, nil, nil ] })
    certified_calculate!(run, worker)
    run
  end

  before { open_certified_switch!(company, admin) }

  # p2.33: later pay blocks a correction's void first. The certified gate is
  # checked with that rule lifted, as for a history from before it.
  def certified_void_refusal!(run, message)
    expect { void!(run) }.to raise_error(PayPeriodCorrectionService::InvalidStateError, /later pay already counted it|Void that one first/)
    allow_any_instance_of(CorrectionVoidLastChange).to receive(:messages).and_return([])
    expect { void!(run) }.to raise_error(PayPeriodCorrectionService::InvalidStateError, message)
  end

  # p2.33 round 4: the void preview uses the void's own holds, so it never
  # says to void a later correction that certified payroll being off holds.
  it "names the later correction's certified hold instead of saying to void it first" do
    original = ordinary_run!(10)
    first = correct!(original, 8)
    second = correct!(original, 6)
    certified_private_run!(1, 8..8)
    # As if the later correction carried certified pay.
    second.payroll_items.each do |item|
      item.update_columns(calculation_context_snapshot: item.calculation_context_snapshot.merge(CertifiedPayroll::PaycheckCalculation::CONTEXT_KEY => {}))
    end
    close_certified_switch!(company, admin)
    message = PayPeriodCorrectionService::CERTIFIED_SWITCH_MESSAGE
    expect { void!(second) }.to raise_error(PayPeriodCorrectionService::InvalidStateError, message)
    expect(PayrollRevisionPaymentPreflight.new(pay_period: second.reload).call).to include(eligible: false, blockers: include(message))
    blockers_at = lambda do |guam_time|
      travel_to(Time.find_zone("Pacific/Guam").parse(guam_time)) do
        PayrollRevisionPaymentPreflight.new(pay_period: first.reload).call[:blockers].join(" ")
      end
    end
    held = "run ##{second.id} paid Jun 26, 2026 was issued after this one and has to be voided first, " \
      "but it can't be voided right now: #{message.delete_suffix('.')}."
    # A new correction is only offered while the corrected year is open in Guam.
    open_year = blockers_at.call("2026-12-31 23:55")
    closed_year = blockers_at.call("2027-01-01 00:05")
    expect(open_year).to include("#{held} To change it, issue a new correction.")
    expect(closed_year).to include("#{held} To change it, ask your firm's admin, because the 2026 tax year has ended.")
    expect([ open_year, closed_year ].join).not_to include("Void that one first")
  end

  it "E5 counts an orphan supplemental as its own netted member (7.19): 35 + 8 = 43 blocks" do
    original = ordinary_run!(2)
    supplemental = correct!(original, 10)
    expect(supplemental.reload).to be_committed
    # Voiding an original with a committed supplemental is now refused; an
    # orphan exists only in history voided before that blocker, so rebuild
    # that state with the new blocker alone lifted.
    expect { void!(original) }.to raise_error(PayPeriodCorrectionService::InvalidStateError, /Void those supplemental paychecks first/)
    allow_any_instance_of(PayrollRevisionPaymentPreflight).to receive(:call).and_wrap_original do |method, **kwargs|
      result = method.call(**kwargs)
      blockers = result[:blockers] - [ PayrollRevisionPaymentPreflight::SUPPLEMENTAL_VOID_BLOCKER ]
      result.merge(blockers: blockers, eligible: blockers.empty?)
    end
    void!(original)
    allow_any_instance_of(PayrollRevisionPaymentPreflight).to receive(:call).and_call_original
    certified = certified_private_run!(7, 8..12)
    expect { certified_approve!(certified, admin) }.to raise_error(gate_error, /worked 43.00 hours in the week of June 7, 2026/)
  end

  it "E7 refuses voiding a -5 supplemental that would bring a certified week back over 40" do
    original = ordinary_run!(10)
    supplemental = correct!(original, 5)
    certified_commit!(certified_private_run!(7, 8..12), admin)
    certified_void_refusal!(supplemental, /worked 45.00 hours in the week of June 7, 2026/)
  end

  it "E7 refuses a correction that leaves a chain below zero in a week with certified evidence" do
    original = ordinary_run!(10)
    positive = correct!(original, 20)
    correct!(original, 1)
    certified_commit!(certified_private_run!(6, 8..12), admin)
    certified_void_refusal!(positive, /negative hours on the June 7–8 payroll/)
  end

  it "re-checks the parent's corrected paycheck when a supplemental is voided, and rolls the void back on a block (CP-1.4b review)" do
    original = ordinary_run!(10)
    supplemental = correct!(original, 12)
    parent = PayrollItem.find_by!(pay_period: original, employee: worker)
    checked = []
    allow_any_instance_of(CertifiedPayroll::FinalGate).to receive(:check_corrected_paycheck!) do |_gate, item|
      checked << item.id
      raise PayPeriodCorrectionService::InvalidStateError, "Joaquin Cruz: blocked for the spec"
    end
    expect { void!(supplemental) }.to raise_error(PayPeriodCorrectionService::InvalidStateError, "Joaquin Cruz: blocked for the spec")
    expect(checked).to eq([ parent.id ])
    expect(supplemental.reload.correction_status).not_to eq("voided")
  end
end
