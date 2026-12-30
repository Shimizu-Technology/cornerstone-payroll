# frozen_string_literal: true

# p2.33: a corrective paycheck can be voided only while it is the last change
# to the person's year at this company, so voiding it puts every figure back
# exactly. Refused when a live paycheck of theirs was committed after it, or
# something committed before it was voided or reversed (or the year's opening
# balance changed) since. Pay committed after it and voided since doesn't
# count, so corrections A then B void as B, then A. Commit order is
# committed_at, then the run id. The void checks under its company lock, which
# commits, corrections and reversals also take.
class CorrectionVoidLastChange
  ORDER = "(pay_periods.committed_at %<op>s :at OR ((pay_periods.committed_at = :at OR pay_periods.committed_at IS NULL) " \
    "AND pay_periods.id %<op>s :id))"

  def initialize(pay_period:, items:, suggest_next_step: true)
    @period = pay_period
    @items = items.select { |item| item.correction_entry? && item.payroll_reversed_at.nil? }
    @suggest = suggest_next_step
    @order = { at: pay_period.committed_at || pay_period.created_at, id: pay_period.id }
    @year = pay_period.pay_date.year
  end

  def messages
    @items.uniq(&:employee_id).filter_map do |item|
      reason = reason_for(item.employee_id)
      "#{item.employee_full_name}: #{reason}" if reason
    end
  end

  private

  def reason_for(employee_id)
    rows = PayrollItem.reportable.joins(:pay_period).includes(:pay_period).merge(PayPeriod.for_year(@year))
      .where(employee_id: employee_id, pay_periods: { company_id: @period.company_id, status: "committed" })
    later = rows.merge(PayrollItem.financially_reportable).where(format(ORDER, op: ">"), **@order)
      .order("pay_periods.committed_at DESC NULLS FIRST, pay_periods.id DESC").first&.pay_period
    return "#{describe(later)} was issued after this one. Void that one first, then preview again." if later && @suggest && voidable?(later)
    return "#{describe(later)} came after this correction. This correction can't be voided because later pay already counted it. #{change_it}" if later

    undone = rows.where(format(ORDER, op: "<"), **@order)
      .where("pay_periods.voided_at > :at OR payroll_items.payroll_reversed_at > :at", @order).first&.pay_period
    changed = undone ? "#{describe(undone)} was voided or reversed" : opening_balance_changed?(employee_id) && "their #{@year} opening balance changed"
    "#{changed} after this correction was issued, so voiding this correction wouldn't put the year back. #{change_it}" if changed
  end

  def correction?(period) = period.supplemental? && period.corrects_pay_period_id.present?

  def voidable?(period)
    correction?(period) && PayPeriodCorrectionService.void_hold(period).nil? &&
      PayrollRevisionPaymentPreflight.new(pay_period: period, suggest_void_order: false).call[:eligible]
  end

  def describe(period)
    "#{correction?(period) ? 'the corrective paycheck' : 'the payroll'} run ##{period.id} paid #{period.pay_date.strftime('%b %-d, %Y')}"
  end

  # A correction can't move pay into another tax year.
  def change_it
    return "To change it, issue a new correction." if PayrollBusinessClock.today.year <= @year

    "To change it, ask your firm's admin, because the #{@year} tax year has ended."
  end

  def opening_balance_changed?(employee_id)
    HistoricalEmployeeYtdBalance.joins(:historical_ytd_bridge).where(employee_id: employee_id, company_id: @period.company_id,
      tax_year: @year, historical_ytd_bridges: { status: %w[applied reversed] })
      .where("historical_ytd_bridges.updated_at > ?", @order[:at]).exists?
  end
end
