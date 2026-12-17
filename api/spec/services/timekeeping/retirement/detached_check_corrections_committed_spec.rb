# frozen_string_literal: true

require "rails_helper"

# p5.04 (#901): outside transactional fixtures, so every after_commit runs on a
# real commit. A detached reissue (CheckEvent), a whole-payroll void
# (PayPeriodCorrectionService) and a corrective commit (PayPeriodLifecycleService)
# while AIRE is detached enqueue no job and dispatch no AIRE acknowledgement,
# and the commit never hands dispatch_pending! an empty, unrestricted list.
RSpec.describe "Detached check corrections on real commits", :detached_check_corrections do
  self.use_transactional_tests = false

  include_context "detached AIRE correction fixtures"

  let(:enqueued) { [] }
  let(:dispatched) { [] }


  before do
    issue_original_check!
    source.update!(active: false)
    @detached_at = Time.current
    enable_detached_gate!
    allow(TimeTracking::Client).to receive(:new).and_raise("TimeTracking::Client must not be built while AIRE is detached")
    allow(AirePayrollEntryAcknowledgement).to receive(:dispatch_pending!).and_wrap_original do |original, **kwargs|
      dispatched << kwargs[:ids]
      original.call(**kwargs)
    end
  end

  prepend_before { @floor = committed_floor }
  after { purge_committed_rows!(@floor) }

  def watching_jobs(&)
    subscriber = ->(*, payload) { enqueued << payload[:job].class.name }
    ActiveSupport::Notifications.subscribed(subscriber, "enqueue.active_job", &)
  end

  def proof_params(**overrides)
    { proof_kind: "bank_stop_payment_confirmed", pending_presentment_disposition: "none_confirmed_by_bank",
      evidence_reference: "BANK-STOP-COMMITTED", confirmed_on: PayrollBusinessClock.today.iso8601,
      stop_payment_expires_on: (PayrollBusinessClock.today + 180).iso8601,
      external_workforce_snapshot_id: verified_snapshot!(company, actor).id.to_s, original_check_number: original_item.check_number,
      original_amount_cents: (original_item.net_pay.to_d * 100).to_i.to_s, reason: "Committed-transaction detached proof",
      idempotency_key: "committed-#{SecureRandom.hex(4)}" }.merge(overrides)
  end

  it "reissues on a real commit with no job enqueued and no acknowledgement dispatched" do
    watching_jobs do
      Timekeeping::Retirement::DetachedCheckReissueService.new(payroll_item: PayrollItem.find(original_item.id), actor: actor,
        params: proof_params).call
    end

    expect(ActiveRecord::Base.connection.transaction_open?).to be(false)
    expect(original_item.reload.reprint_of_check_number).to be_present
    expect(enqueued).to be_empty
    expect(dispatched).to all(be_present)
  end

  it "voids the whole payroll and commits the corrective run with no job and no unrestricted dispatch" do
    watching_jobs do
      Timekeeping::Retirement::DetachedFinancialCorrectionService.new(payroll_item: PayrollItem.find(original_item.id), actor: actor,
        params: proof_params).record_void_proof!
      PayPeriodCorrectionService.void!(authorization: AdminOverrideService.const_get(:ROLLBACK_AUTHORIZATION),
        pay_period: original_period, actor: actor, reason: "Correct the mistaken deduction")
      correction = PayPeriodCorrectionService.create_correction_run!(source_pay_period: original_period.reload, actor: actor,
        reason: "Correct the mistaken deduction")
      item = correction.payroll_items.find_by!(employee: employee)
      PayrollCalculator.for(employee, item).calculate
      item.save!
      correction.update!(status: "calculated")
      lifecycle = PayPeriodLifecycleService.new(pay_period: correction, actor: actor)
      lifecycle.approve!
      lifecycle.commit!
      expect(item.reload.time_tracking_financial_correction_links.sole).to be_accepted
    end

    expect(enqueued.grep(/Aire|TimeTracking/)).to be_empty
    # Every dispatch names its rows; an empty list would sweep everything pending.
    expect(dispatched).to all(be_present)
    # Nothing was sent toward AIRE after it was detached.
    expect(AirePayrollEntryAcknowledgement.where(company_id: company.id).where("enqueued_at > ?", @detached_at)).to be_empty
  end
end
