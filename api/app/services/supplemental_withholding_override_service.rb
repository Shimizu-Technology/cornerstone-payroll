# frozen_string_literal: true

# Sets or clears a bonus or commission run's own supplemental withholding
# method (issue #1057). Only before approval: a calculated run returns to
# draft so the change is recalculated. Every change is audited with its
# reason.
class SupplementalWithholdingOverrideService
  class Error < StandardError; end

  AUDIT_ACTION = "pay_periods#supplemental_withholding_method"

  def initialize(pay_period:, actor:)
    @pay_period = pay_period
    @actor = actor
  end

  # method: "flat_rate", "aggregate", or nil to inherit the company setting.
  def call(method:, reason:)
    method = method.presence
    reason = reason.is_a?(String) ? reason.strip : ""
    raise Error, "Enter a reason of 1 to 1,000 characters." unless reason.present? && reason.length <= 1_000
    unless method.nil? || SupplementalWithholding::METHODS.include?(method)
      raise Error, "Choose flat rate or aggregate, or inherit the company setting."
    end
    unless SupplementalWithholding.method_run?(pay_period)
      raise Error, "Only bonus and commission runs have a withholding method to choose."
    end
    unless pay_period.can_edit? && (pay_period.draft? || pay_period.calculated?)
      raise Error, "The withholding method can only change before approval. Unapprove the run first."
    end

    before = pay_period.supplemental_withholding_method
    return pay_period if before == method

    pay_period.transaction do
      pay_period.invalidate_calculation!(reason: "Bonus withholding method changed.") unless pay_period.draft?
      pay_period.update!(
        supplemental_withholding_method: method,
        supplemental_withholding_method_reason: method && reason,
        supplemental_withholding_method_set_by: method && actor,
        supplemental_withholding_method_set_at: method && Time.current
      )
      AuditLog.record!(
        user: actor, company_id: pay_period.company_id, action: AUDIT_ACTION,
        record_type: "PayPeriod", record_id: pay_period.id, subject_name: AuditRecordSnapshot.subject_name(pay_period),
        event_category: "payroll",
        metadata: {
          reason: reason, changed_fields: [ "supplemental_withholding_method" ],
          before_values: { supplemental_withholding_method: before },
          after_values: { supplemental_withholding_method: method }
        }
      )
    end
    pay_period
  end

  private

  attr_reader :pay_period, :actor
end
