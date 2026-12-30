# frozen_string_literal: true

# p2.33: a corrective paycheck can be voided only while it is the last change
# to the person's year at this company, so voiding it puts every figure back
# exactly. Refused when a live paycheck of theirs was committed after it, or
# can't be shown to come before it (no commit time, or the same one), or when,
# since it was committed, something not after it was voided or reversed, a
# check was replaced, retirement year inputs or elections were saved, or the
# year's opening balance changed. Pay committed after it and voided since doesn't count, so
# corrections A then B void as B, then A. The void checks under its company
# lock, which every one of those writes also takes.
class CorrectionVoidLastChange
  # Before it: committed earlier, or, with no commit time or the same one,
  # created and paid before the correction was created.
  BEFORE = "(COALESCE(pay_periods.committed_at < :at, FALSE) OR (COALESCE(pay_periods.committed_at = :at, TRUE) " \
    "AND GREATEST(pay_periods.created_at, payroll_items.created_at) < :created AND pay_periods.pay_date < :created_on))"

  def initialize(pay_period:, items:, suggest_next_step: true)
    @period = pay_period
    @items = items.select { |item| item.correction_entry? && item.payroll_reversed_at.nil? }
    @suggest = suggest_next_step
    @order = { at: pay_period.committed_at || pay_period.created_at, created: pay_period.created_at,
      created_on: PayrollBusinessClock.date_for(pay_period.created_at) }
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
      .where.not(pay_periods: { id: @period.id })
    live = rows.merge(PayrollItem.financially_reportable).where.not(BEFORE, **@order)
    if (later = live.where("pay_periods.committed_at > :at", **@order).order("pay_periods.committed_at DESC, pay_periods.id DESC").first&.pay_period)
      return later_reason(later)
    end
    if (unknown = live.order("pay_periods.id DESC").first&.pay_period)
      return "it can't be shown whether #{describe(unknown)} came before or after this correction, so voiding this correction might not put the year back. #{change_it}"
    end

    changed = changed_since(rows, employee_id)
    "#{changed} after this correction was issued, so voiding this correction wouldn't put the year back. #{change_it}" if changed
  end

  def later_reason(later)
    return "#{describe(later)} came after this correction. This correction can't be voided because later pay already counted it. #{change_it}" unless correction?(later)
    return "#{describe(later)} was issued after this one." unless @suggest

    blocker = PayrollRevisionPaymentPreflight.new(pay_period: later, suggest_void_order: false).call[:blockers].first
    unless blocker
      return "#{describe(later)} was issued after this one. Void that one first, then preview again. If it can't be voided, the app will say why."
    end

    "#{describe(later)} was issued after this one and has to be voided first, but it can't be voided right now: " \
      "#{blocker.delete_suffix('.')}. #{change_it}"
  end

  def changed_since(rows, employee_id)
    at = "COALESCE(pay_periods.committed_at > :at, FALSE)"
    undone = rows.where.not(at, **@order)
      .where("pay_periods.voided_at >= :at OR payroll_items.payroll_reversed_at >= :at", **@order).first&.pay_period
    return "#{describe(undone)} was voided or reversed" if undone

    replaced = CheckEvent.joins(payroll_item: :pay_period).merge(PayPeriod.for_year(@year)).where(event_type: "replaced",
      payroll_items: { employee_id: employee_id }, pay_periods: { company_id: @period.company_id })
      .where("check_events.created_at >= ?", @order[:at]).order(:id).first&.payroll_item&.pay_period
    return "the check on #{describe(replaced)} was replaced" if replaced
    if EmployeeRetirementYearInput.where(employee_id: employee_id, company_id: @period.company_id, tax_year: @year)
        .where("created_at >= ?", @order[:at]).exists?
      return "their #{@year} outside retirement savings or verified limits were saved"
    end
    if EmployeeRetirementElection.where(employee_id: employee_id, company_id: @period.company_id)
        .where(effective_on: ..Date.new(@year, 12, 31)).where("created_at >= :at OR updated_at >= :at", **@order).exists?
      return "a retirement election that applies to their #{@year} pay was saved"
    end

    "their #{@year} opening balance changed" if opening_balance_changed?(employee_id)
  end

  def correction?(period) = period.supplemental? && period.corrects_pay_period_id.present?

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
      .where("historical_ytd_bridges.updated_at >= ?", @order[:at]).exists?
  end
end
