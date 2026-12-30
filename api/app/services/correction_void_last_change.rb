# frozen_string_literal: true

# p2.33: a corrective paycheck can be voided only while it is the last thing
# that changed the person's year at this company. Voiding it then removes
# exactly its own rows, so every figure (gross, net, Social Security and
# Medicare wages and tips, Additional Medicare, 401(k), match) goes back to
# what it was before it, with nothing to recalculate. It is refused when
#   1. a live paycheck or correction of theirs was committed after it, or
#   2. something of theirs committed before it was voided or reversed since,
#      or their opening balance for the year changed since.
# Something committed after it and voided since doesn't count, so corrections
# A then B void as B, then A. Commit order is committed_at, with the pay
# period id breaking ties. The void runs this under its company lock, which
# commits, corrections and reversals also take, so nothing can change the
# answer before the void writes.
class CorrectionVoidLastChange
  AFTER = "(pay_periods.committed_at > :at OR ((pay_periods.committed_at = :at OR pay_periods.committed_at IS NULL) " \
    "AND pay_periods.id > :id))"
  BEFORE = "(pay_periods.committed_at < :at OR ((pay_periods.committed_at = :at OR pay_periods.committed_at IS NULL) " \
    "AND pay_periods.id < :id))"

  def initialize(pay_period:, items:, suggest_next_step: true)
    @pay_period = pay_period
    @items = items.select { |item| item.correction_entry? && item.payroll_reversed_at.nil? }
    @suggest_next_step = suggest_next_step
    @at = pay_period.committed_at || pay_period.created_at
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
    if (later = rows(employee_id).merge(PayrollItem.financially_reportable).where(AFTER, at: @at, id: @pay_period.id)
        .order("pay_periods.committed_at DESC NULLS FIRST, pay_periods.id DESC").first&.pay_period)
      if @suggest_next_step && voidable?(later)
        "#{describe(later)} was issued after this one. Void that one first, then preview again."
      else
        "#{describe(later)} came after this correction. This correction can't be voided because later pay already counted it. #{change_it}"
      end
    elsif (earlier = rows(employee_id).where(BEFORE, at: @at, id: @pay_period.id)
        .where("pay_periods.voided_at > :at OR payroll_items.payroll_reversed_at > :at", at: @at).first&.pay_period)
      "#{describe(earlier)} was voided or reversed after this correction was issued, so voiding this correction " \
        "wouldn't put the year back. #{change_it}"
    elsif opening_balance_changed?(employee_id)
      "their #{@year} opening balance changed after this correction was issued, so voiding this correction " \
        "wouldn't put the year back. #{change_it}"
    end
  end

  def rows(employee_id)
    PayrollItem.reportable.joins(:pay_period).includes(:pay_period)
      .where(employee_id: employee_id, pay_periods: { company_id: @pay_period.company_id, status: "committed" })
      .merge(PayPeriod.for_year(@year))
  end

  def voidable?(period)
    period.supplemental? && period.corrects_pay_period_id.present? && PayPeriodCorrectionService.void_hold(period).nil? &&
      PayrollRevisionPaymentPreflight.new(pay_period: period, suggest_void_order: false).call[:eligible]
  end

  def describe(period)
    kind = period.supplemental? && period.corrects_pay_period_id.present? ? "the corrective paycheck" : "the payroll"
    "#{kind} run ##{period.id} paid #{period.pay_date.strftime('%b %-d, %Y')}"
  end

  # A correction can't move pay into another tax year, so once the year is
  # over there's no date staff could give a new one.
  def change_it
    return "To change it, issue a new correction." if PayrollBusinessClock.today.year <= @year

    "To change it, ask your firm's admin, because the #{@year} tax year has ended."
  end

  def opening_balance_changed?(employee_id)
    HistoricalEmployeeYtdBalance.joins(:historical_ytd_bridge)
      .where(employee_id: employee_id, company_id: @pay_period.company_id, tax_year: @year,
        historical_ytd_bridges: { status: %w[applied reversed] })
      .where("historical_ytd_bridges.updated_at > ?", @at).exists?
  end
end
