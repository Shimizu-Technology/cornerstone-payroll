# frozen_string_literal: true

# p2.33: a correction is voided only while it is the last change to the year,
# so a history with an earlier correction voided under later pay can only
# come from before that rule. Specs of how such a history is read check the
# refusal first, then make the history the way the old void did.
module CorrectionVoidOrderHelpers
  def void_before_last_change_rule!(pay_period, actor:, reason: "Voided before the last-change rule")
    void = lambda do
      PayPeriodCorrectionService.void!(authorization: AdminOverrideService.const_get(:ROLLBACK_AUTHORIZATION),
        pay_period: pay_period, actor: actor, reason: reason, acknowledge_later_runs: true)
    end
    expect(&void).to raise_error(PayPeriodCorrectionService::InvalidStateError, /Void that one first|later pay already counted it/)
    allow_any_instance_of(CorrectionVoidLastChange).to receive(:messages).and_return([])
    void.call
  ensure
    allow_any_instance_of(CorrectionVoidLastChange).to receive(:messages).and_call_original
  end
end
