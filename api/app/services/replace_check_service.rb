# frozen_string_literal: true

# Replaces an employee's payroll check on a committed pay period when the
# original check is *not in the wild* — either it was never handed out, or
# the employee returned it uncashed.
#
# The service edits the payroll_item in place to the corrected values,
# fixes YTD by subtracting the original contribution and re-adding the
# corrected one, and (for prepared or printed checks) voids the old check
# number and assigns a new one. The result is a single clean replacement
# check at the corrected amount.
#
# Contrast with IssueCorrectivePaycheckService
# --------------------------------------------
# - IssueCorrectivePaycheckService is for the **already-cashed** case:
#   the original check stays untouched and a *second* supplemental check
#   is cut for just the difference. Two checks for the employee.
# - ReplaceCheckService is for the **uncashed** case: the original is
#   voided and replaced with a single corrected check. One check for
#   the employee.
#
# Modes
# -----
# - `:in_place` — used when the original check was committed but never
#   prepared or printed. The check number is reused.
# - `:void_and_reissue` — used when the original was prepared or printed.
#   The old check number is voided in the
#   audit trail, a fresh check number is assigned, and the new one
#   becomes the canonical check for the period.
#
# Auditing
# --------
# Every replacement records a `check_event` with `event_type: "replaced"`
# whose `reason` field carries a structured human-readable summary
# (`"Replace (uncashed): hours 60→80, gross $900.00→$1200.00, net $...→$...
# (operator reason: …)"`). For the void+reissue path a paired `"voided"`
# event captures the old check number's invalidation. Together they form
# a complete audit trail without requiring a new JSONB snapshot column.
class ReplaceCheckService
  class ReplaceError < StandardError; end
  class InvalidStateError       < ReplaceError; end
  class UnsupportedEmployeeError < ReplaceError; end
  class InvalidInputError       < ReplaceError; end
  class MissingHistoricalContextError < ReplaceError; end

  # Same set the corrective service accepts. Anything not provided falls
  # back to the existing payroll_item value.
  #
  # `wage_rate_hours` is the per-rate-bucket breakdown for multi-rate
  # employees (e.g., a pilot with separate Flight / Admin / Ground rates).
  # When present, the calculator overrides the aggregate `hours_worked`,
  # `overtime_hours`, etc. with sums computed from the per-bucket entries
  # — so editing just `hours_worked` for a multi-rate employee would be
  # silently ignored. This field lets the Replace flow correctly redistribute
  # hours across buckets (e.g., move 1 admin hour → 14.3 flight + 3.2 ground).
  # Setter on PayrollItem normalizes entries into custom_columns_data.
  REPLACEABLE_INPUT_FIELDS = %i[
    pay_rate
    hours_worked
    overtime_hours
    holiday_hours
    pto_hours
    bonus
    reported_tips
    tips_paid_out
    additional_withholding
    additional_withholding_override
    withholding_tax_adjustment
    custom_earnings
    custom_deductions
    non_taxable_pay
    wage_rate_hours
  ].freeze

  # Fields we snapshot for the audit summary. Compact subset — the full
  # before/after is recoverable from check_events.created_at + the audit
  # log of the replaced check.
  AUDIT_SNAPSHOT_FIELDS = %i[
    hours_worked
    overtime_hours
    pay_rate
    bonus
    reported_tips
    tips_paid_out
    custom_deductions_total
    gross_pay
    withholding_tax
    social_security_tax
    medicare_tax
    net_pay
  ].freeze

  def self.preview(payroll_item:, corrected_inputs:)
    new(payroll_item: payroll_item, corrected_inputs: corrected_inputs).preview
  end

  def self.replace!(payroll_item:, corrected_inputs:, reason:, actor:, ip_address: nil, expected_check_number: CheckActionReview::UNSPECIFIED, high_hours_confirmation: nil)
    new(
      payroll_item:     payroll_item,
      corrected_inputs: corrected_inputs,
      reason:           reason,
      actor:            actor,
      ip_address:       ip_address,
      expected_check_number:, high_hours_confirmation:
    ).replace!
  end

  def initialize(payroll_item:, corrected_inputs:, reason: nil, actor: nil, ip_address: nil, expected_check_number: CheckActionReview::UNSPECIFIED, high_hours_confirmation: nil)
    @payroll_item     = payroll_item
    @corrected_inputs = (corrected_inputs || {}).symbolize_keys
                                                .slice(*REPLACEABLE_INPUT_FIELDS)
    @reason           = reason
    @actor            = actor
    @ip_address       = ip_address
    @expected_check_number = expected_check_number
    @high_hours_confirmation = high_hours_confirmation
  end

  # Read-only delta computation for the modal — does not touch the DB.
  def preview
    validate_for_preview!
    {
      original:  snapshot(@payroll_item),
      corrected: snapshot(simulated_corrected_item),
      mode:      detect_mode,
      meta: {
        payroll_item_id: @payroll_item.id,
        employee_id:     @payroll_item.employee_id,
        employee_name:   @payroll_item.employee_full_name,
        will_assign_new_check_number: detect_mode == :void_and_reissue,
        original_check_number: @payroll_item.check_number,
        is_zero_change: zero_change?(simulated_corrected_item)
      }
    }
  end

  # Perform the replacement. Returns the reloaded payroll_item.
  def replace!
    validate_for_replace!

    PayrollItem.transaction do
      # The check write lock, so a correction can't deadlock with another
      # check writer.
      CheckWriteLock.lock!(company_id: @payroll_item.company_id, pay_period_ids: [ @payroll_item.pay_period_id ])
      @payroll_item.lock!
      begin
        CheckActionReview.verify!(@payroll_item, @expected_check_number)
      rescue ArgumentError => e
        raise InvalidStateError, e.message
      end
      assert_replaceable!
      entered, already = refuse_too_many_hours!
      PayrollHoursLimit.require_confirmation!(entered, already, period: @payroll_item.pay_period,
        employee: @payroll_item.employee, confirmation: @high_hours_confirmation, wage_rates: @corrected_inputs[:wage_rate_hours])

      mode = detect_mode

      original_snapshot      = snapshot(@payroll_item)
      original_check_number  = @payroll_item.check_number

      # Step 1 — pull the original's contribution out of YTD before we mutate
      # the item. We re-add the corrected contribution at the end so the YTD
      # ends up reflecting the new (corrected) values atomically.
      employee_ytd = @payroll_item.employee.ytd_totals_for(year)
      company_ytd  = CompanyYtdTotal.find_or_create_by(
        company_id: @payroll_item.company_id,
        year:       year
      )
      employee_ytd.subtract_payroll_item!(@payroll_item)
      company_ytd.subtract_payroll_item!(@payroll_item)

      # Step 2 — mode-specific handling for the old check number.
      new_check_number = nil
      if mode == :void_and_reissue
        @payroll_item.check_events.create!(
          user:         @actor,
          event_type:   "voided",
          check_number: original_check_number,
          reason:       "Replaced (uncashed) — superseded by new check (#{@reason})",
          ip_address:   @ip_address
        )
        new_check_number = @payroll_item.pay_period.company.next_check_number!
      end

      # Step 3 — apply corrected inputs to the item and recompute everything.
      apply_corrected_inputs_to(@payroll_item)
      recompute_with_ytd_excluding_self(@payroll_item, excluding_item_id: @payroll_item.id)

      # Step 4 — persist the replacement on the same row.
      update_attrs = {
        check_printed_at:  nil,
        check_print_count: 0,
        check_prepared_at: nil,
        check_prepared_source_updated_at: nil
      }
      if mode == :void_and_reissue
        update_attrs[:check_number]            = new_check_number
        update_attrs[:replaced_check_number]   = original_check_number
      end
      @payroll_item.assign_attributes(update_attrs)
      @payroll_item.save!
      # docs/certified-payroll/CALCULATION_DESIGN.md §5.4: G5 and G6 on the
      # corrected balance, then G7 lineage and minimum wage on this paycheck.
      gate = CertifiedPayroll::FinalGate.new(pay_period: @payroll_item.pay_period, error_class: InvalidStateError)
      gate.check_overtime!(employee_ids: [ @payroll_item.employee_id ])
      gate.check_corrected_paycheck!(@payroll_item)

      # Step 5 — re-add to YTD with the new (corrected) values.
      employee_ytd.add_payroll_item!(@payroll_item)
      company_ytd.add_payroll_item!(@payroll_item)
      # Later checks this year carry the corrected amounts in their YTD.
      PayrollYtdSnapshotRefresh.after(pay_period: @payroll_item.pay_period, employee_ids: [ @payroll_item.employee_id ])

      # Step 6 — audit-log the replacement.
      after_snapshot = snapshot(@payroll_item)
      @payroll_item.check_events.create!(
        user:         @actor,
        event_type:   "replaced",
        check_number: @payroll_item.check_number || original_check_number,
        reason:       audit_summary(
          mode:               mode,
          before:             original_snapshot,
          after:              after_snapshot,
          original_check_number: original_check_number,
          new_check_number:      new_check_number,
          operator_reason:    @reason
        ),
        ip_address:   @ip_address
      )

      @payroll_item.reload
    end
  end

  private

  # ---------------------------------------------------------------------
  # Validation
  # ---------------------------------------------------------------------
  def validate_for_preview!
    # Nil-check must precede any predicate calls — otherwise a nil
    # `@payroll_item` would `NoMethodError` on `.contractor?` before this
    # guard fires. The controller's `before_action :set_payroll_item`
    # makes nil unreachable in practice, but the service may also be
    # called directly (specs, jobs, console), so order matters.
    raise InvalidStateError, "Original payroll item is missing" if @payroll_item.nil?
    assert_no_source_accounting_correction!
    raise InvalidStateError, "This payroll check is linked to a duplicate software record and cannot be replaced" if @payroll_item.duplicate_check_linked?
    raise UnsupportedEmployeeError, "Replace flow doesn't support contractor checks" if @payroll_item.contractor?
    if @payroll_item.named_loan_payments.present?
      raise InvalidStateError, "This check has a named loan override. Reopen the unpaid payroll so the loan ledger is reversed and recalculated together."
    end
    if @payroll_item.correction_entry?
      raise InvalidStateError,
            "Cannot replace a corrective entry directly — replace the original payroll item instead"
    end
    unless PayrollCalculationContext.valid_for_correction?(@payroll_item.calculation_context_snapshot)
      raise MissingHistoricalContextError,
            "This payroll item predates immutable calculation snapshots and cannot be safely recomputed automatically"
    end
    if (message = PayrollHoursLimit.not_a_number_message(wage_rates: @corrected_inputs[:wage_rate_hours]))
      raise InvalidInputError, message
    end
    # The certified rules read everything that was sent, before the totals are
    # dropped: a changed total beside unchanged rate rows is refused, never lost.
    CertifiedPayroll::CorrectionInputs.refuse_changed!(@payroll_item, @corrected_inputs, InvalidInputError)
    @corrected_inputs = CertifiedPayroll::CorrectionInputs.without_bucket_echo(@payroll_item, @corrected_inputs)
    use_bucket_hours!
    if @corrected_inputs[:wage_rate_hours].present?
      buckets = @payroll_item.normalize_wage_rate_hours(@corrected_inputs[:wage_rate_hours])
      raise InvalidInputError, "Give at least one wage-rate row a label." if buckets.empty?
      @corrected_inputs[:wage_rate_hours] = buckets
    end
    refuse_too_many_hours!
    refuse_amount_text!
  end

  # "500abc" would pay 500.00 as a custom earning, and a deduction would be
  # dropped without a word (PayrollAmountText).
  def refuse_amount_text!
    message = PayrollAmountText.first_message(@corrected_inputs, %w[custom_earnings custom_deductions],
      person: @payroll_item.employee_full_name)
    raise InvalidInputError, message if message
  end

  def use_bucket_hours!
    buckets = @corrected_inputs[:wage_rate_hours]
    return if buckets.blank?

    if PayrollHoursLimit.unlabeled_rate_hours?(buckets)
      raise InvalidInputError, "Give each wage-rate row with hours a label."
    end

    @corrected_inputs.except!(*PayrollHoursLimit::FIELDS.map(&:to_sym))
  end

  # More hours than the pay period could hold (PayrollHoursLimit, the same
  # rule the Replace check window uses). Hours no higher than the check
  # already has are never refused.
  def refuse_too_many_hours!
    entered, already = hours_for_limit
    period = @payroll_item.pay_period
    message = PayrollHoursLimit.message(entered, already, period.start_date, period.end_date)
    raise InvalidInputError, message if message

    [ entered, already ]
  end

  def hours_for_limit
    recorded = PayrollHoursLimit.hours_of(@payroll_item)
    buckets = @corrected_inputs[:wage_rate_hours]
    typed = { regular: @corrected_inputs[:hours_worked], overtime: @corrected_inputs[:overtime_hours],
              holiday: @corrected_inputs[:holiday_hours], pto: @corrected_inputs[:pto_hours], wage_rates: buckets }
    text_problem = PayrollHoursLimit.not_a_number_message(typed)
    raise InvalidInputError, text_problem if text_problem

    entered = if buckets.present?
      PayrollHoursLimit.across_entries(buckets)
    else
      recorded.merge(@corrected_inputs.slice(*PayrollHoursLimit::FIELDS.map(&:to_sym)).stringify_keys)
    end
    already = buckets.present? && @payroll_item.wage_rate_hours.any? ? PayrollHoursLimit.across_entries(@payroll_item.wage_rate_hours) : recorded
    [ entered, already ]
  end

  def validate_for_replace!
    validate_for_preview!
    raise InvalidInputError, "Reason is required (minimum 10 characters)" if @reason.to_s.strip.length < 10
    raise InvalidInputError, "Actor (user) is required" if @actor.nil?
    raise InvalidInputError,
          "Replace requires a positive corrected gross — to fully cancel the check use the standard void flow" \
      if simulated_corrected_item.gross_pay.to_f <= 0
    raise InvalidStateError, "No change in financial values — nothing to replace" if zero_change?(simulated_corrected_item)
  end

  def assert_no_source_accounting_correction!
    return unless @payroll_item.source_accounting_correction_linked?
    raise InvalidStateError, "This check has an exact source accounting correction. Replacement is held until its disposition and source receipt can be reversed together; review the linked correction with payroll support."
  end

  def assert_replaceable!
    assert_no_source_accounting_correction!
    # p5.04: changing wages or hours on a detached AIRE paycheck needs a separate reviewed workflow.
    Timekeeping::Retirement::DetachedInstrumentRetirementPolicy.refuse!(@payroll_item, :replace, error_class: InvalidStateError)
    raise InvalidStateError, "This payroll check is linked to a duplicate software record and cannot be replaced" if @payroll_item.duplicate_check_linked?
    period = @payroll_item.pay_period
    unless period.committed?
      raise InvalidStateError, "Replace flow is only available for committed pay periods"
    end
    if period.respond_to?(:supplemental?) && period.supplemental?
      raise InvalidStateError,
            "Cannot replace a check on a supplemental period — supplementals are corrective entries themselves"
    end
    if @payroll_item.voided?
      raise InvalidStateError, "Cannot replace an already-voided check"
    end
    if CheckReconciliationStatus.for(@payroll_item) == "cleared"
      raise InvalidStateError, "Reverse the clearing evidence before replacing this check"
    end
    if @payroll_item.check_number.blank?
      raise InvalidStateError, "Payroll item has no check number — nothing to replace"
    end
    unless PayrollCalculationContext.valid_for_correction?(@payroll_item.calculation_context_snapshot)
      raise MissingHistoricalContextError,
            "This payroll item predates immutable calculation snapshots and cannot be safely recomputed automatically"
    end
  end

  # ---------------------------------------------------------------------
  # Mode + simulation
  # ---------------------------------------------------------------------
  def detect_mode
    @payroll_item.check_prepared_at.present? || @payroll_item.check_printed_at.present? ? :void_and_reissue : :in_place
  end

  # The duplicate starts with empty child associations and no primary key.
  # Keeping it unkeyed prevents the calculator from clearing the original's rows.
  def simulated_corrected_item
    @simulated_corrected_item ||= begin
      temp = @payroll_item.dup
      PayrollItem.transaction(requires_new: true) do
        clone_payroll_field_entries!(@payroll_item, temp)
        apply_corrected_inputs_to(temp)
        recompute_with_ytd_excluding_self(temp, excluding_item_id: @payroll_item.id)
        raise ActiveRecord::Rollback
      end
      temp
    end
  end

  def apply_corrected_inputs_to(item)
    REPLACEABLE_INPUT_FIELDS.each do |field|
      next unless @corrected_inputs.key?(field)
      item.public_send("#{field}=", @corrected_inputs[field])
    end
  end

  # Override the employee's cached pre-period YTD totals with figures that
  # exclude this item, so PayrollCalculator uses the corrected baseline
  # instead of re-reading aggregates that still include the old row.
  def recompute_with_ytd_excluding_self(item, excluding_item_id:)
    employee = item.employee
    previous_snapshot = employee.cached_ytd_snapshot

    employee.cache_ytd_values!(
      year: item.pay_period.pay_date.year,
      as_of_pay_date: item.pay_period.pay_date,
      before_pay_period_id: item.pay_period_id,
      totals: cached_ytd_totals_excluding_self(excluding_item_id: excluding_item_id)
    )

    PayrollCalculator.for(
      employee,
      item,
      employment_type: @payroll_item.employment_type,
      calculation_context: @payroll_item.calculation_context_snapshot
    ).calculate
  ensure
    employee.restore_cached_ytd_snapshot!(previous_snapshot)
  end

  def clone_payroll_field_entries!(source, target)
    source.ordered_payroll_item_field_entries.each do |entry|
      target.payroll_item_field_entries.build(
        payroll_field_definition_id: entry.payroll_field_definition_id,
        label: entry.label,
        kind: entry.kind,
        tax_treatment: entry.tax_treatment,
        category: entry.category,
        amount: entry.amount,
        employee_paid: entry.employee_paid,
        employer_paid: entry.employer_paid,
        reporting_group: entry.reporting_group,
        active: entry.active,
        source: entry.source,
        notes: entry.notes,
        metadata: entry.metadata.deep_dup
      )
    end
  end

  # YTD across all reportable_committed periods *prior to* this item's
  # pay_date in the same year (with same-pay-date deterministic ordering
  # by pay_period.id, mirroring IssueCorrectivePaycheckService). Excludes
  # the item itself.
  #
  # The pay_date cutoff is critical: PayrollCalculator uses this value
  # as the "pre-period YTD" baseline for SS-wage-base and FIT-bracket
  # calculations. Without the cutoff, items from *later* committed
  # periods in the same year leak in — which can falsely push the
  # employee past the SS wage base (zeroing SS on the replacement) or
  # bump them into a higher FIT bracket than was correct at the time
  # of the original period.
  def cached_ytd_totals_excluding_self(excluding_item_id:)
    pay_date = @payroll_item.pay_period.pay_date
    pay_period_id = @payroll_item.pay_period_id
    scope = @payroll_item.employee.payroll_items
      .joins(:pay_period)
      .financially_reportable
      .where(pay_periods: {
        id: PayPeriod.reportable_committed
                     .where(company_id: @payroll_item.company_id,
                            pay_date: Date.new(pay_date.year, 1, 1)..Date.new(pay_date.year, 12, 31))
                     .select(:id)
      })
      .where("(pay_periods.pay_date < ?) OR (pay_periods.pay_date = ? AND pay_periods.id < ?)",
             pay_date, pay_date, pay_period_id)
      .where.not(id: excluding_item_id)

    @payroll_item.employee.ytd_totals_for_scope(scope, tax_year: pay_date.year)
  end

  # ---------------------------------------------------------------------
  # Snapshots / audit summary
  # ---------------------------------------------------------------------
  def snapshot(item)
    AUDIT_SNAPSHOT_FIELDS.each_with_object({}) do |field, h|
      h[field] = if field == :custom_deductions_total
        item.custom_deductions_total.to_f.round(4)
      else
        item.public_send(field).to_f.round(4)
      end
    end
  end

  def zero_change?(corrected)
    AUDIT_SNAPSHOT_FIELDS.all? do |field|
      (corrected.public_send(field).to_f - @payroll_item.public_send(field).to_f).abs < 0.005
    end
  end

  def audit_summary(mode:, before:, after:, original_check_number:, new_check_number:, operator_reason:)
    parts = []
    parts << (mode == :void_and_reissue ? "Replace (uncashed, printed)" : "Replace (unprinted, in-place)")
    if mode == :void_and_reissue
      parts << "old check ##{original_check_number} voided → new check ##{new_check_number}"
    else
      parts << "check ##{original_check_number} (no #-change)"
    end
    parts << "hours #{before[:hours_worked]}→#{after[:hours_worked]}" \
      if (after[:hours_worked] - before[:hours_worked]).abs > 0.005
    parts << "gross $#{format('%.2f', before[:gross_pay])}→$#{format('%.2f', after[:gross_pay])}"
    parts << "FIT $#{format('%.2f', before[:withholding_tax])}→$#{format('%.2f', after[:withholding_tax])}"
    parts << "net $#{format('%.2f', before[:net_pay])}→$#{format('%.2f', after[:net_pay])}"
    parts << "(operator reason: #{operator_reason})"
    parts.join(" | ")
  end

  def year
    @payroll_item.pay_period.pay_date.year
  end
end
