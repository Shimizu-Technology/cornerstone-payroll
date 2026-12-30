# frozen_string_literal: true

require "openssl"

# Issues a corrective paycheck for a single employee against an
# already-committed pay period — without voiding the original.
#
# How it works
# ============
#
# 1. We *recompute* what the original payroll item should have been with
#    the corrected inputs. The recompute uses the original period's pay
#    date / tax year and frozen employee/FIT rules. FICA deltas are then
#    reconciled against the employee's real cumulative committed year,
#    including later runs and active signed corrections.
#
# 2. We compute deltas: corrected_value - already_recorded_value for gross,
#    FIT, SS, Medicare, employer SS, employer Medicare, retirement,
#    additional withholding, deductions, and net pay.
#
# 3. We create a new pay_period with `cycle: 'supplemental'`,
#    `corrects_pay_period_id: original.id`, the same start/end dates
#    as the original, and a pay_date the operator picks (typically
#    "today" or the next regular pay date).
#
# 4. We add a single PayrollItem to the supplemental period that
#    *stores those deltas verbatim*, plus the linkage and reason.
#
# 5. We run the supplemental through the standard commit pipeline
#    (status: committed, YTD update, check number assignment, FIT
#    auto-deposit if enabled, tax sync enqueue).
#
# Why deltas (not absolute values) on the supplemental
# ----------------------------------------------------
#
# Every aggregate in the system that matters (EmployeeYtdTotal,
# CompanyYtdTotal, W-2 boxes, tax sync line items, reports) sums
# `payroll_items.gross_pay` etc. across `reportable_committed`
# pay_periods. A delta-valued supplemental therefore *just works*:
# `original.gross + active supplementals.gross = corrected.gross`.
# The check the operator hands the employee is the supplemental's
# `net_pay` (the net delta), which is exactly what we owe them.
#
# Limits / future work
# --------------------
# - Only positive corrections (delta net_pay > 0) generate a check.
#   Negative corrections (overpayment / clawback) are stored but the
#   operator is responsible for arranging recovery (e.g. a deduction
#   in the next regular period).
# - Contractor corrections aren't supported by this service; their
#   tax surface is zero and the existing payroll edit flow on a
#   draft period is sufficient.
# - Loan payments tied to deductions aren't re-applied for corrective
#   items: the original period's loan transactions stand. A corrective
#   that changes a loan deduction would need a separate flow.
class IssueCorrectivePaycheckService
  class CorrectionError < StandardError; end
  class InvalidStateError       < CorrectionError; end
  class OriginalNotFoundError   < CorrectionError; end
  class UnsupportedEmployeeError < CorrectionError; end
  class MissingHistoricalContextError < CorrectionError; end
  class StalePreviewError < CorrectionError; end
  class InvalidInputError < CorrectionError; end
  # A pay cut dated outside the corrected paycheck's quarter. Carries the
  # date that works and, when that quarter's 941 is on file, the 941-X page.
  class PayDateQuarterError < InvalidInputError
    attr_reader :details

    def initialize(message, details)
      super(message)
      @details = details
    end
  end

  # Fields the operator can override when issuing a correction. Anything
  # not provided falls back to the original item's value.
  CORRECTABLE_INPUT_FIELDS = %i[
    pay_rate
    salary_override
    hours_worked
    overtime_hours
    holiday_hours
    pto_hours
    bonus
    reported_tips
    tips_paid_out
    tip_pool
    additional_withholding
    additional_withholding_override
    withholding_tax_adjustment
    custom_earnings
    custom_deductions
    custom_columns_data
    non_taxable_pay
    service_charge_wages
    qualified_overtime_compensation
  ].freeze
  NUMERIC_INPUT_FIELDS = (CORRECTABLE_INPUT_FIELDS - %i[tip_pool custom_earnings custom_deductions custom_columns_data]).freeze
  ZERO_BASELINE_INPUT_FIELDS = %i[service_charge_wages qualified_overtime_compensation].freeze
  SINGLE_RATE_HOUR_FIELDS = { "regular_hours" => :hours_worked, "overtime_hours" => :overtime_hours,
    "holiday_hours" => :holiday_hours, "pto_hours" => :pto_hours }.freeze
  # Extra pay the original paycheck saved as its own lines (a payroll
  # adjustment or a payroll field entry). Only their amounts can change, by
  # the key the preview lists; see #original_pay_lines.
  PAY_LINE_INPUT = "pay_lines"
  PAY_LINE_TREATMENTS = CorrectivePayLines::TREATMENTS

  # Fields whose deltas we transcribe onto the supplemental row. These
  # are the calculator's outputs; storing the deltas here is what makes
  # the YTD/W-2/report aggregates land on the corrected totals.
  DELTA_OUTPUT_FIELDS = %i[
    gross_pay
    bonus
    non_taxable_pay
    insurance_payment
    loan_payment
    withholding_tax
    social_security_tax
    medicare_tax
    employer_social_security_tax
    employer_medicare_tax
    additional_withholding
    retirement_payment
    roth_retirement_payment
    employer_retirement_match
    employer_roth_retirement_match
    total_additions
    total_deductions
    net_pay
  ].freeze

  REPORTING_DELTA_FIELDS = %i[
    fit_taxable_wages
    social_security_taxable_wages
    social_security_taxable_tips
    medicare_taxable_wages
    additional_medicare_taxable_wages
    additional_medicare_tax
    cash_tips_reported
    service_charge_wages
    qualified_overtime_compensation
  ].freeze

  # @param original_pay_period [PayPeriod]  must be committed, regular, non-voided
  # @param employee            [Employee]   must have an item in the original period
  # @param corrected_inputs    [Hash]       keys from CORRECTABLE_INPUT_FIELDS
  # @param pay_date            [Date]       when the corrective check will be issued
  # @param reason              [String]     mandatory explanation
  # @param actor               [User, nil]  user initiating the correction
  # @param notes               [String, nil] optional supplemental period notes
  def self.preview(original_pay_period:, employee:, corrected_inputs:, pay_date: nil)
    new(
      original_pay_period: original_pay_period,
      employee:            employee,
      corrected_inputs:    corrected_inputs,
      pay_date: pay_date
    ).preview
  end

  def self.issue!(original_pay_period:, employee:, corrected_inputs:,
                  pay_date:, reason:, actor: nil, notes: nil, expected_review_digest: nil, high_hours_confirmation: nil)
    new(
      original_pay_period: original_pay_period,
      employee:            employee,
      corrected_inputs:    corrected_inputs,
      pay_date:            pay_date,
      reason:              reason,
      actor:               actor,
      notes:               notes,
      expected_review_digest: expected_review_digest, high_hours_confirmation: high_hours_confirmation
    ).issue!
  end

  attr_reader :created_receipt

  def initialize(original_pay_period:, employee:, corrected_inputs:,
                 pay_date: nil, reason: nil, actor: nil, notes: nil, expected_review_digest: nil, source_accounting_target: nil,
                 defer_receipt_notification: false, high_hours_confirmation: nil)
    @original_pay_period = original_pay_period
    @employee            = employee
    raw_inputs           = (corrected_inputs || {}).to_h.symbolize_keys
    @corrected_inputs    = raw_inputs.slice(*CORRECTABLE_INPUT_FIELDS)
    @pay_line_input_given = raw_inputs.key?(PAY_LINE_INPUT.to_sym)
    @pay_line_input      = raw_inputs[PAY_LINE_INPUT.to_sym]
    @adjustment_list_input = raw_inputs.key?(:payroll_adjustments)
    @pay_date            = pay_date
    @reason              = reason
    @actor               = actor
    @notes               = notes
    @expected_review_digest = expected_review_digest
    @high_hours_confirmation = high_hours_confirmation
    @source_accounting_target = source_accounting_target
    @defer_receipt_notification = defer_receipt_notification
    @created_receipt     = nil
  end

  # Returns the original snapshot, the recomputed corrected snapshot, and
  # the deltas — without persisting anything. Used to drive the modal
  # preview before the operator commits.
  def preview
    result = nil
    PayrollItem.transaction(requires_new: true) do
      validate_for_preview!
      validate_not_before_original!
      hours_for_limit unless @source_accounting_target
      assert_source_accounting_negative! if @source_accounting_target
      validate_component_ledger!
      validate_pay_cut_quarter!
      result = {
        original:  snapshot(original_item),
        recorded: recorded_snapshot,
        corrected: snapshot(corrected_item),
        deltas:    delta_hash,
        meta: {
          original_pay_period_id: @original_pay_period.id,
          original_payroll_item_id: original_item.id,
          employee_id: @employee.id,
          employee_name: @employee.full_name,
          active_corrective_count: active_correctives.length,
          legacy_unposted_employer_component: @legacy_employer_omissions || [],
          legacy_employer_posting_compatibility: @legacy_employer_evidence || [],
          review_digest: review_digest,
          will_generate_check: net_delta.positive?,
          is_zero_change: zero_change?,
          earlier_pay_cut_note: earlier_pay_cut_note,
          pay_lines: pay_lines_meta,
          income_tax_change: income_tax_change.to_f,
          form_941_amendment: (form_941_amendment if lowers_941_wages?),
          **income_tax_deposit_meta
        }
      }
      raise ActiveRecord::Rollback
    end
    result
  rescue *PayrollCalculationHistory::ERRORS => e
    raise MissingHistoricalContextError, e.message
  ensure
    @corrected_item = @recalculated_original_item = nil
  end

  def issue!
    validate_for_issue!
    @created_receipt = nil
    result = ModuleSwitch.with_open_locks(
      @original_pay_period.company,
      ModuleSwitch::PAYROLL_LIFECYCLE_LOCK_KEYS,
      organization_lock: "FOR SHARE"
    ) do |locked|
      filing_corrections_enabled = locked.fetch(:activations).key?(ModuleSwitch::FILING_CORRECTIONS_AND_NOTICES_KEY)
      # Lock the original to prevent a concurrent void/correction on top
      # of us. We also re-read the latest state under lock.
      locked_original = PayPeriod.lock("FOR UPDATE").find(@original_pay_period.id)

      # Re-read the payroll item under a row-level lock so
      # `assert_correctable!` (and the corrected-item rebuild below) see the
      # latest voided?/check state, not the snapshot memoized during
      # `validate_for_issue!`. Without this, a concurrent void of the
      # original payroll item that commits in the window between
      # `validate_for_issue!` and this `FOR UPDATE` acquisition would slip
      # past the `original_item.voided?` guard — and a corrective delta
      # would then be applied against a YTD base the void has already
      # removed, corrupting the employee's year-end totals.
      refreshed = locked_original.payroll_items
                                 .lock("FOR UPDATE")
                                 .find_by(employee_id: @employee.id)
      if refreshed.nil?
        raise InvalidStateError,
              "Original payroll item no longer exists for this employee on the locked period"
      end
      @original_item = refreshed
      @original_pay_period = locked_original
      %i[payroll_item_earnings payroll_item_deductions payroll_item_field_entries].each do |association|
        original_item.public_send(association).order(:id).lock("FOR UPDATE").load
      end
      # A supplemental void takes its period lock before reversing YTD. Lock
      # those periods before reading the effective ledger or acquiring YTD.
      prior_ids = original_item.correction_payroll_items.distinct.pluck(:pay_period_id)
      PayPeriod.where(id: prior_ids).order(:id).lock("FOR UPDATE").load
      original_item.correction_payroll_items.order(:id).lock("FOR UPDATE").load
      # Force corrected_item to be rebuilt against the freshly-locked
      # original (its inputs are derived from `original_item.*`).
      @annual_fica_context = nil
      @annual_retirement_context = nil
      @corrected_item = nil
      @recalculated_original_item = nil
      @active_correctives = nil
      @effective_inputs = nil
      @original_pay_lines = @recorded_pay_line_amounts = @pay_line_targets = @saved_pay_line_amounts = nil

      assert_correctable!(locked_original)
      validate_for_issue!
      unless @source_accounting_target
        entered, already = hours_for_limit
        PayrollHoursLimit.require_confirmation!(entered, already, period: locked_original,
          employee: @employee, confirmation: @high_hours_confirmation)
      end
      assert_source_accounting_negative! if @source_accounting_target
      validate_component_ledger!
      validate_pay_cut_quarter!
      validate_review_digest!
      raise InvalidStateError, "The corrected target is already recorded; inputs do not change the remaining financial balance" if zero_change?

      supplemental = create_supplemental_period!(locked_original)
      corrective_item = create_corrective_item!(
        supplemental: supplemental,
        original_item: original_item
      )

      # docs/certified-payroll/CALCULATION_DESIGN.md §5.4: G5 and G6 on the
      # corrected balance, and G7 lineage and minimum wage on the corrected
      # paycheck, before the supplemental is committed.
      gate = CertifiedPayroll::FinalGate.new(pay_period: @original_pay_period, error_class: InvalidStateError)
      gate.check_overtime!(employee_ids: [ @employee.id ])
      gate.check_corrected_paycheck!(original_item)
      commit_supplemental!(supplemental)
      CloseoutChecklists::RunGenerator.generate!(pay_period: supplemental, company: locked.fetch(:company), actor: @actor || Current.user)
      FulfillmentSteps::Generator.generate!(pay_period: supplemental, company: locked.fetch(:company),
        activations: locked.fetch(:activations), actor: @actor || Current.user)
      if filing_corrections_enabled
        @created_receipt = PayrollRunReceipts::Generator.create!(
          pay_period: supplemental,
          run_kind: "corrective_paycheck",
          issued_at: supplemental.committed_at || Time.current,
          enqueue_staff_notification: !@original_pay_period.company.practice_copy?
        )
      end
      if @legacy_employer_evidence.present?
        user = @actor || Current.user
        audit_actor = Current.actor || AuditActor.operator("Corrective paycheck issuance")
        AuditLog.record!(user: user, actor: audit_actor, company_id: supplemental.company_id, action: "payroll#corrective_paycheck_issued",
          record_type: "PayrollItem", record_id: corrective_item.id,
          metadata: { legacy_unposted_employer_component: @legacy_employer_omissions, legacy_employer_posting_compatibility: @legacy_employer_evidence })
      end

      # Reload with associations so callers (and the API payload) see the
      # final committed state including check number assignment etc.
      supplemental.reload
      corrective_item.reload

      [ supplemental, corrective_item ]
    end
    if @created_receipt && !@defer_receipt_notification
      PortalNotifications.enqueue_commit_receipt_after_commit!(@created_receipt, actor: @actor || Current.user)
    end
    result
  rescue *PayrollCalculationHistory::ERRORS => e
    raise MissingHistoricalContextError, e.message
  end

  private

  # ---------------------------------------------------------------------
  # Validation
  # ---------------------------------------------------------------------
  def validate_for_preview!
    raise OriginalNotFoundError, "Original payroll item not found for employee in this pay period" if original_item.nil?
    # "500abc" would pay 500.00 as a custom earning (PayrollAmountText).
    if (amount_problem = PayrollAmountText.first_message(@corrected_inputs, %w[custom_earnings custom_deductions], person: @employee.full_name))
      raise InvalidInputError, amount_problem
    end
    assert_original_payroll_included!
    pending_resolution = TimeTracking::PaymentCancellationBridge.resolution_blocker_for(original_item)
    raise InvalidStateError, pending_resolution if pending_resolution
    validate_named_loan_replay!
    validate_same_tax_year!

    if original_item.employment_type == "contractor"
      raise UnsupportedEmployeeError,
            "Contractor payroll items don't have a tax surface to correct; edit the contractor item directly"
    end
    if original_item.salary? && original_item.timekeeping_context_snapshot["overtime_status"] == "nonexempt" &&
        @corrected_inputs.key?(:overtime_hours) && @corrected_inputs[:overtime_hours].to_d != original_item.overtime_hours.to_d
      raise UnsupportedEmployeeError, "Nonexempt salary overtime hour changes require a reviewed daily salary-coverage correction"
    end
    # docs/certified-payroll/CALCULATION_DESIGN.md §3.5: a certified
    # original's frozen lines are its verified evidence. Its certified inputs
    # can't change here, an unchanged bucket echo passes, and the
    # single-rate bucket checks and rewrites below don't apply to it.
    CertifiedPayroll::CorrectionInputs.refuse_changed!(original_item, @corrected_inputs, UnsupportedEmployeeError)
    columns = @corrected_inputs[:custom_columns_data]
    categorized_target = columns.is_a?(Hash) && (columns["wage_rate_hours"].present? || columns[:wage_rate_hours].present?)
    if categorized_target && !certified_original?
      raise UnsupportedEmployeeError, "Categorized or multi-rate payroll corrections require a category-level review; this corrective paycheck cannot safely recompute them"
    end
    verified_single_rate_row if original_item.wage_rate_hours.present? && !certified_original?
    accept_certified_bucket_echo! if certified_original?
    if @corrected_inputs.key?(:custom_columns_data) && @corrected_inputs[:custom_columns_data] != effective_inputs[:custom_columns_data]
      raise UnsupportedEmployeeError, "Custom column changes require a component-level review before issuing a corrective paycheck"
    end

    unless PayrollCalculationContext.valid_for_correction?(original_item.calculation_context_snapshot)
      raise MissingHistoricalContextError,
            "This payroll item predates immutable calculation snapshots and cannot be safely recomputed automatically"
    end
    pay_line_targets # Refuses an unknown, repeated or invalid pay line amount.
  end

  def hours_for_limit
    fields = PayrollHoursLimit::FIELDS.map(&:to_sym)
    saved = effective_inputs.slice(*fields).stringify_keys
    typed = @corrected_inputs.slice(*fields)
    if (field = typed.keys.find { |key| !PayrollHoursLimit.number?(typed[key]) })
      raise UnsupportedEmployeeError, PayrollHoursLimit.text_message(typed[field])
    end
    entered = saved.merge(typed.stringify_keys)
    message = PayrollHoursLimit.message(entered, saved, @original_pay_period.start_date, @original_pay_period.end_date)
    raise UnsupportedEmployeeError, message if message

    [ entered, saved ]
  end

  # Wages Form 941 counts by pay date (lines 2, 5a, 5b, 5c and 5d).
  WAGES_ON_941 = %i[fit_taxable_wages social_security_taxable_wages social_security_taxable_tips medicare_taxable_wages
    additional_medicare_taxable_wages].freeze

  def lowers_941_wages?
    deltas = delta_hash
    WAGES_ON_941.any? { |field| deltas.fetch(field).to_d < -0.005 }
  end

  # Form 941 counts wages by the date they're paid (PayrollItem#paid_on: the
  # check date when saved, else the pay date), so a correction that lowers
  # them is dated in the quarter the corrected paycheck was paid in, where
  # the wages were reported. Cases that would need the cut split between
  # quarters, which the app can't do yet, are refused: an earlier correction
  # to the paycheck paid in another quarter, a year whose Social Security
  # wages are over the wage base (the capped wages, and Additional Medicare
  # wages above a higher threshold, follow the year's running total, not one
  # quarter's), and, whatever the cause, a quarter where one of the person's
  # 941 wage figures would end below zero. A raise keeps the usual rule (same
  # year, on or after the original).
  SPLIT_QUARTERS_MESSAGE = "The app can't split this between quarters yet. Nothing was changed. Contact support before correcting this pay."

  WAGE_NAMES_ON_941 = {
    fit_taxable_wages: "wages subject to income tax",
    social_security_taxable_wages: "Social Security wages",
    social_security_taxable_tips: "Social Security tips",
    medicare_taxable_wages: "Medicare wages and tips",
    additional_medicare_taxable_wages: "wages subject to Additional Medicare"
  }.freeze

  def validate_pay_cut_quarter!
    return unless lowers_941_wages?

    paid = original_paid_on
    quarter = paid.beginning_of_quarter..paid.end_of_quarter
    elsewhere = active_correctives.map(&:paid_on).reject { |date| quarter.cover?(date) }.min
    if elsewhere
      raise InvalidInputError, "This correction lowers taxable wages, but an earlier correction to this paycheck is dated " \
        "#{correction_date_text(elsewhere)}, in another quarter. #{SPLIT_QUARTERS_MESSAGE}"
    end
    base = social_security_wage_base
    if base.nil?
      raise InvalidInputError, "The app can't find #{paid.year}'s Social Security limit in the tax settings. #{SPLIT_QUARTERS_MESSAGE}"
    end
    if over_wage_base_in_year?(base)
      raise InvalidInputError, "#{@employee.full_name}'s pay this year is over the Social Security limit (#{money_text(base)}), " \
        "so this change would move wages between quarters. #{SPLIT_QUARTERS_MESSAGE}"
    end

    # On or after both the date the paycheck was paid and its payroll's pay
    # date (the usual rule), whichever is later.
    first = [ paid, @original_pay_period.pay_date ].max
    if first > quarter.end
      raise InvalidInputError, "This correction lowers taxable wages, but the paycheck it corrects was paid on " \
        "#{correction_date_text(paid)}, before its payroll's pay date in the next quarter. #{SPLIT_QUARTERS_MESSAGE}"
    end
    date = parsed_pay_date_for_validation
    refuse_pay_date_outside!(quarter, first) unless date.nil? || date.between?(first, quarter.end)
    refuse_941_wages_below_zero!(date || paid)
  end

  def refuse_pay_date_outside!(quarter, first)
    today = PayrollBusinessClock.today
    works = today.between?(first, quarter.end) ? today : quarter.end
    message = "This correction lowers taxable wages, so its pay date must be in the same quarter as the paycheck it corrects " \
      "(#{correction_date_text(quarter.begin)} to #{correction_date_text(quarter.end)}), because Form 941 counts wages by the date " \
      "they're paid. Use a pay date from #{correction_date_text(first)} to #{correction_date_text(quarter.end)}."
    amendment = form_941_amendment
    message += " The app shows the #{amendment[:quarter]} Form 941 as filed, so it must be amended with a Form 941-X too." if amendment
    raise PayDateQuarterError.new(message, code: "pay_date_outside_quarter", suggested_pay_date: works.iso8601,
      form_941_amendment: amendment)
  end

  # The person's wages on Form 941 for the quarter this correction is paid
  # in, as the form counts them (imported history and older paychecks
  # included), can't end below zero.
  def refuse_941_wages_below_zero!(date)
    quarter = ((date.month - 1) / 3) + 1
    recorded = Form941GuAggregator.new(@original_pay_period.company, date.year, quarter).wages_for_employee(@employee.id)
    deltas = delta_hash
    field = WAGES_ON_941.find { |name| recorded.fetch(name) + deltas.fetch(name).to_d < -0.005 }
    return unless field

    raise InvalidInputError, "This correction would bring #{@employee.full_name}'s #{WAGE_NAMES_ON_941.fetch(field)} on the " \
      "Q#{quarter} #{date.year} Form 941 below zero. #{SPLIT_QUARTERS_MESSAGE}"
  rescue HistoricalPayrollFilingSource::BridgeValidationError
    raise InvalidInputError, "The app can't check this change against the Q#{quarter} #{date.year} Form 941, because the imported payroll " \
      "history isn't finished or has changed since it was applied. Nothing was changed. Contact support before correcting this pay."
  rescue Form941GuAggregator::MissingWageBase
    raise InvalidInputError, "The app can't check this change against the Q#{quarter} #{date.year} Form 941, because it doesn't have " \
      "#{date.year}'s Social Security limit. Nothing was changed. Contact support before correcting this pay."
  end

  def original_paid_on
    original_item.paid_on
  end

  # The year's Social Security-eligible wages and tips before the cap (the
  # app's uncapped FICA wages), before or after this correction, over the
  # wage base.
  def over_wage_base_in_year?(base)
    before = annual_fica_context.cumulative_wages
    after = before + delta_hash.fetch(:medicare_taxable_wages).to_d
    [ before, after ].max > base
  end

  # The year's wage base from its tax settings, or the one saved with the
  # paycheck when the year has none.
  def social_security_wage_base
    AnnualTaxConfig.for_year(original_paid_on.year)&.ss_wage_base&.to_d ||
      original_item.tax_rule_snapshot.to_h["social_security_wage_base"]&.to_d
  end

  def money_text(amount)
    ActiveSupport::NumberHelper.number_to_currency(amount, precision: amount.frac.zero? ? 0 : 2)
  end

  # The quarter the corrected paycheck was paid in, when the app shows its
  # 941 as filed.
  def form_941_amendment
    paid = original_paid_on
    quarter = ((paid.month - 1) / 3) + 1
    filed = PayrollFilingRecord.active_originals.where(company_id: @original_pay_period.company_id, filing_type: "federal_941",
      tax_year: paid.year, quarter: quarter).exists?
    { quarter: "Q#{quarter} #{paid.year}", path: "/app/form-941x?company_id=#{@original_pay_period.company_id}" } if filed
  end

  def correction_date_text(date)
    date.strftime("%b %-d, %Y")
  end

  def validate_same_tax_year!
    date = parsed_pay_date_for_validation
    return unless date && date.year != original_paid_on.year

    raise InvalidStateError,
      "Prior-year corrections require a separately reviewed prior-year process; this paycheck cannot move wages between tax years."
  end

  def validate_for_issue!
    validate_for_preview!
    raise ArgumentError, "reason is required" if @reason.blank?
    raise ArgumentError, "pay_date is required" if @pay_date.blank?

    # Temporal guard — the supplemental's `pay_date` must NOT predate the
    # original period's `pay_date`. `ytd_sum_excluding_original` (used to
    # build the pre-period YTD context for the corrected recompute) only
    # excludes items strictly *after* the original by `pay_date`. And
    # `reportable_committed` deliberately includes correction supplementals
    # (they're how YTD-aggregating reports stay correct).
    #
    # If a first correction is committed with a backdated `pay_date`
    # (older than the original) and then a second correction is issued
    # for the same original later, the first correction's delta would
    # land inside `ytd_sum_excluding_original`'s window — inflating the
    # second correction's pre-period YTD basis and corrupting its SS/FIT
    # math. The model-level `pay_date_after_end_date` validation only
    # enforces `pay_date >= end_date`, which (because there's typically
    # a gap between `end_date` and `pay_date`) leaves a window between
    # original's `end_date` and original's `pay_date` where this bug
    # is reachable through the API.
    raise ArgumentError, before_original_message if before_original?

    assert_correctable!(@original_pay_period)
  end

  # The preview refuses an early pay date the same way the issue does.
  def validate_not_before_original!
    raise InvalidInputError, before_original_message if before_original?
  end

  def before_original?
    date = parsed_pay_date_for_validation
    date.present? && date < @original_pay_period.pay_date
  end

  def before_original_message
    "pay_date must be on or after the original period's pay_date (#{@original_pay_period.pay_date})"
  end

  # Coerces `@pay_date` (which may arrive as a Date, Time, or ISO string
  # from controllers) to a Date for the temporal-guard comparison.
  # Returns nil if it can't be parsed; the presence check above already
  # raises on a blank value, and the Postgres column-type cast catches
  # truly-malformed strings later in the flow — so we don't need to
  # ourselves raise here.
  def parsed_pay_date_for_validation
    return @pay_date if @pay_date.is_a?(Date)
    return @pay_date.to_date if @pay_date.respond_to?(:to_date) && !@pay_date.is_a?(String)
    Date.parse(@pay_date.to_s) rescue nil
  end

  def assert_original_payroll_included!
    unless original_item.payroll_included?
      raise InvalidStateError, "Cannot issue a corrective paycheck for a financially reversed original"
    end
  end

  def assert_correctable!(period)
    assert_original_payroll_included!
    pending_resolution = TimeTracking::PaymentCancellationBridge.resolution_blocker_for(original_item)
    raise InvalidStateError, pending_resolution if pending_resolution
    validate_named_loan_replay!
    unless period.can_issue_corrective_paycheck? || verified_source_accounting_target?(period)
      raise InvalidStateError,
            "Pay period must be a regular committed (non-voided) period to issue a corrective paycheck"
    end
    if original_item.voided?
      raise InvalidStateError,
            "Cannot issue a corrective paycheck for an item whose original check is voided"
    end
  end

  def verified_source_accounting_target?(period)
    return false unless @source_accounting_target.is_a?(TimeTracking::PaidCorrectionTarget)
    context = @source_accounting_target.assert_for!(original_item, @corrected_inputs)
    context[:linked] && period.correction_run? && period.committed? && !period.voided?
  end

  def assert_source_accounting_negative!
    unless @source_accounting_target.is_a?(TimeTracking::PaidCorrectionTarget)
      raise InvalidStateError, "Source accounting requires a verified payment target"
    end
    @source_accounting_target.assert_for!(original_item, @corrected_inputs)
    unless delta_hash[:gross_pay].to_d.negative? && net_delta.negative?
      raise InvalidStateError, "Source accounting can only record a negative adjustment without a new payment"
    end
  end

  def validate_named_loan_replay!
    return if original_item.named_loan_payments.blank?

    raise InvalidStateError,
          "This paycheck has a named loan override that cannot be safely replayed for a supplemental correction. Use unpaid payroll reopening if all payments are unissued and unpaid; otherwise arrange a reviewed paid-payroll and loan-ledger correction"
  end

  # ---------------------------------------------------------------------
  # Item lookup
  # ---------------------------------------------------------------------
  # A certified original's buckets were already compared by value above
  # (refuse_changed!), so an echo of them is unchanged input however it is
  # formatted. Every other custom column has to match the original exactly,
  # omitted ones included (review round 2, Gemini); the temporary item then
  # keeps the original's columns, buckets included, as copied (§3.5 step 3).
  def accept_certified_bucket_echo!
    columns = @corrected_inputs[:custom_columns_data]
    return unless columns.is_a?(Hash)

    submitted = columns.stringify_keys.except("wage_rate_hours")
    original = original_item.custom_columns_data.to_h.stringify_keys.except("wage_rate_hours")
    return unless submitted == original

    @corrected_inputs = @corrected_inputs.except(:custom_columns_data)
  end

  def certified_original?
    return @certified_original if defined?(@certified_original)

    @certified_original = CertifiedPayroll::CorrectionInputs.certified?(original_item)
  end

  def original_item
    @original_item ||= @original_pay_period.payroll_items.find_by(employee_id: @employee.id)
  end

  # ---------------------------------------------------------------------
  # Recomputation: build a temporary "what it should have been" item and
  # run the calculator on it using the YTD context as it existed when the
  # original was processed.
  # ---------------------------------------------------------------------
  def corrected_item
    @corrected_item ||= begin
      item = build_and_calculate_item(effective_inputs.merge(@corrected_inputs))
      item.insurance_payment = PayrollInsuranceComponents.scalar_amount(item)
      reconcile_annual_fica!(item)
      refuse_negative_corrected_net!(item)
      item
    end
  end

  # The calculator fits deductions to the corrected pay before the year's
  # Social Security and Medicare are settled. If the year's FICA then takes
  # more than that, the corrected paycheck (not just its difference) would
  # pay below zero. Nothing on the correction form (hours, bonus, tips) can
  # cover that, so refuse and send it to the firm's admin.
  def refuse_negative_corrected_net!(item)
    return unless item.net_pay.to_d.negative?

    short = ActiveSupport::NumberHelper.number_to_currency(-item.net_pay.to_d)
    raise InvalidInputError, "#{@employee.full_name}'s corrected paycheck would come out #{short} below zero, because the year's " \
      "Social Security and Medicare don't go down by as much as the pay does. Nothing on this form can cover that, so the " \
      "correction needs a review by your firm's admin before it can be issued."
  end

  def annual_fica_context
    @annual_fica_context ||= EmployeeYearFicaContext.new(employee: @employee, year: @original_pay_period.pay_date.year)
  end

  def reconcile_annual_fica!(item)
    increments = annual_fica_context.increment(
      wages_delta: item.medicare_taxable_wages.to_d - recorded_value(:medicare_taxable_wages),
      tips_delta: item.cash_tips_reported.to_d - recorded_value(:cash_tips_reported),
      rules: original_item.tax_rule_snapshot,
      correcting_bases: { wages: recorded_value(:social_security_taxable_wages), tips: recorded_value(:social_security_taxable_tips) }
    )
    old_employee_tax = item.social_security_tax.to_d + item.medicare_tax.to_d
    increments.each { |field, amount| item.public_send("#{field}=", recorded_value(field) + amount) }
    tax_change = item.social_security_tax.to_d + item.medicare_tax.to_d - old_employee_tax
    item.total_deductions = (item.total_deductions.to_d + tax_change).round(2)
    item.net_pay = (item.net_pay.to_d - tax_change).round(2)
    item.tax_rule_snapshot = item.tax_rule_snapshot.merge("annual_fica_context" => annual_fica_context.snapshot)
  rescue EmployeeYearFicaContext::UnreconciledLedgerError => e
    raise MissingHistoricalContextError, e.message
  end

  def recalculated_original_item
    @recalculated_original_item ||= build_and_calculate_item(original_inputs, pay_lines: original_pay_lines.to_h { |line| [ line[:key], line[:amount] ] })
  end

  def original_inputs
    CORRECTABLE_INPUT_FIELDS.index_with { |field| original_item.public_send(field) }.deep_dup
  end

  def verified_single_rate_row
    rows = original_item.wage_rate_hours
    raw_rows = original_item.custom_columns_data["wage_rate_hours"] || original_item.custom_columns_data[:wage_rate_hours]
    error = "The categorized or multi-rate historical snapshot is ambiguous or incomplete; review the native rate and earning evidence before correcting this payroll"
    unless original_item.employment_type == "hourly" && rows.one? && raw_rows.is_a?(Array) && raw_rows.one? && raw_rows.first.is_a?(Hash)
      raise UnsupportedEmployeeError, error
    end
    raw = raw_rows.first.stringify_keys
    row = rows.first
    required = %w[employee_wage_rate_id label rate active] + SINGLE_RATE_HOUR_FIELDS.keys
    valid = required.all? { |key| raw.key?(key) } && raw["label"].is_a?(String) && raw["label"].strip.present? && raw["active"] == true &&
      row["employee_wage_rate_id"].to_s.match?(/\A[1-9]\d*\z/) &&
      EmployeeWageRate.exists?(id: row["employee_wage_rate_id"], employee_id: original_item.employee_id)
    rate = BigDecimal(raw.fetch("rate").to_s)
    valid &&= rate.finite? && rate.positive? && rate == original_item.pay_rate.to_d
    valid &&= SINGLE_RATE_HOUR_FIELDS.all? do |key, field|
      hours = BigDecimal(raw.fetch(key).to_s)
      hours.finite? && !hours.negative? && hours == original_item.public_send(field).to_d
    end
    earnings = original_item.payroll_item_earnings.select { |earning| earning.category.in?(%w[regular overtime holiday pto]) }
    valid &&= earnings.any? && SINGLE_RATE_HOUR_FIELDS.all? do |key, field|
      category = key.delete_suffix("_hours")
      expected_hours = original_item.public_send(field).to_d
      matches = earnings.select { |earning| earning.category == category }
      next matches.empty? if expected_hours.zero?

      expected_rate = rate * (category == "overtime" ? 1.5.to_d : 1.to_d)
      label = category == "regular" ? row["label"] : "#{row['label']} #{category == 'pto' ? 'PTO' : category == 'overtime' ? 'OT' : 'Holiday'}"
      matches.one? && matches.first.persisted? && matches.first.label == label && matches.first.hours.to_d == expected_hours &&
        matches.first.rate.to_d == expected_rate && matches.first.amount.to_d == (expected_hours * expected_rate).round(2)
    end
    raise UnsupportedEmployeeError, error unless valid

    row
  rescue ArgumentError, TypeError, KeyError
    raise UnsupportedEmployeeError, "The historical rate snapshot is invalid; review the native earning evidence before correcting this payroll"
  end

  def single_rate_columns(columns, inputs, recorded: false)
    row = verified_single_rate_row
    if inputs.fetch(:pay_rate).to_d != row.fetch("rate").to_d
      raise UnsupportedEmployeeError, "A categorized rate change needs a category-level review; keep the verified historical rate for this hourly correction"
    end
    SINGLE_RATE_HOUR_FIELDS.each do |key, field|
      hours = inputs.fetch(field).to_d
      raise UnsupportedEmployeeError, "The recorded hours must be finite" unless hours.finite?
      raise UnsupportedEmployeeError, "The corrected absolute hours must be nonnegative" if !recorded && hours.negative?
      row[key] = hours.to_f
    end
    (columns || {}).deep_dup.merge("wage_rate_hours" => [ row ])
  end

  def active_correctives
    @active_correctives ||= original_item.correction_payroll_items.financially_reportable
      .joins(:pay_period).merge(PayPeriod.reportable_committed).order(:id).to_a.tap do |items|
        items.each do |item|
          unless item.company_id == original_item.company_id && item.employee_id == original_item.employee_id &&
              item.pay_period.company_id == original_item.company_id && item.pay_period.supplemental? &&
              item.pay_period.corrects_pay_period_id == original_item.pay_period_id
            raise MissingHistoricalContextError, "A prior correction has inconsistent payroll ownership; review its history before issuing another correction"
          end
        end
      end
  end

  def effective_inputs
    @effective_inputs ||= active_correctives.each_with_object(original_inputs) do |item, inputs|
      context = item.calculation_context_snapshot["corrective_paycheck"]
      unless context.is_a?(Hash) && context["version"] == 1 && context["input_adjustments"].is_a?(Hash)
        raise MissingHistoricalContextError, "A prior correction is missing its verified input history; review the earlier corrective payroll before creating another correction"
      end
      context.fetch("input_adjustments").each do |key, operation|
        next if key == PAY_LINE_INPUT # Read by #recorded_pay_line_amounts.

        field = key.to_sym
        unless CORRECTABLE_INPUT_FIELDS.include?(field) && operation.is_a?(Hash)
          raise MissingHistoricalContextError, "A prior correction has invalid input history; review the earlier corrective payroll"
        end
        inputs[field] = case operation["mode"]
        when "delta"
          unless NUMERIC_INPUT_FIELDS.include?(field) && operation["value"].is_a?(String)
            raise MissingHistoricalContextError, "A prior correction has invalid input history; review the earlier corrective payroll"
          end
          raise MissingHistoricalContextError, "A prior correction's input baseline is no longer available; review its voided correction history" if inputs[field].nil? && !ZERO_BASELINE_INPUT_FIELDS.include?(field)
          inputs[field].to_d + BigDecimal(operation.fetch("value"))
        when "set"
          operation.fetch("value").deep_dup
        else
          raise MissingHistoricalContextError, "A prior correction has invalid input history; review the earlier corrective payroll"
        end
        if NUMERIC_INPUT_FIELDS.include?(field) && !inputs[field].nil?
          inputs[field] = BigDecimal(inputs[field].to_s)
          raise ArgumentError, "non-finite input" unless inputs[field].finite?
        end
      end
    end.tap do |inputs|
      if original_item.wage_rate_hours.present? && !certified_original?
        # A void can leave the remaining signed deltas below zero. This is
        # recorded accounting history, not the absolute target to calculate.
        inputs[:custom_columns_data] = single_rate_columns(inputs[:custom_columns_data], inputs, recorded: true)
      end
    end
  rescue ArgumentError, TypeError, KeyError
    raise MissingHistoricalContextError, "A prior correction has invalid input history; review the earlier corrective payroll"
  end

  def input_adjustments
    CORRECTABLE_INPUT_FIELDS.each_with_object({}) do |field, adjustments|
      before = effective_inputs[field]
      after = corrected_item.public_send(field)
      next if before == after

      adjustments[field.to_s] = if (before.is_a?(Numeric) || (before.nil? && ZERO_BASELINE_INPUT_FIELDS.include?(field))) && after.is_a?(Numeric)
        { "mode" => "delta", "value" => (after.to_d - before.to_d).to_s("F") }
      else
        { "mode" => "set", "value" => after.as_json }
      end
    end.tap do |adjustments|
      # Signed per-line changes, so a void of any correction leaves the sum of
      # the remaining ones, as the numeric inputs above do.
      changes = pay_line_targets.filter_map do |key, amount|
        change = amount - recorded_pay_line_amounts.fetch(key)
        [ key, change.to_s("F") ] unless change.zero?
      end.to_h
      adjustments[PAY_LINE_INPUT] = { "mode" => "delta", "value" => changes } if changes.any?
    end
  end

  # ---------------------------------------------------------------------
  # Saved extra-pay lines
  # ---------------------------------------------------------------------
  # The original paycheck's own taxable and non-taxable addition lines. Keys
  # point at the saved line: its place in payroll_adjustments, or the field
  # entry's id. Lines the component ledger couldn't tell apart are kept with
  # `ambiguous` so a change to them is refused rather than guessed.
  def original_pay_lines
    @original_pay_lines ||= begin
      lines = []
      Array(original_item.payroll_adjustments).each_with_index do |entry, index|
        data = entry.is_a?(Hash) ? entry.stringify_keys : {}
        normalized = PayrollItem.normalize_payroll_adjustments([ data ]).first
        next unless normalized && normalized["active"] != false && PAY_LINE_TREATMENTS.include?(normalized["treatment"])

        lines << { key: "adjustment:#{index}", label: normalized["label"], kind: normalized["treatment"], source: "payroll_adjustment",
          amount: BigDecimal(normalized["amount"].to_s), index: index, identity: normalized.slice("label", "treatment", "notes"),
          saved_identity: CorrectivePayLines.adjustment_identity(normalized), note: normalized["notes"],
          origin: CorrectivePayLines.adjustment_origin(original_item) }
      end
      entries = original_item.payroll_item_field_entries.sort_by(&:id)
      entries.each do |entry|
        next unless entry.active? && entry.kind == "addition" && PAY_LINE_TREATMENTS.include?(entry.tax_treatment)

        identity = entry.payroll_field_definition_id || entry.attributes.slice(*CorrectivePayrollComponents::FIELD_ATTRIBUTES.excluding("metadata", "notes", "active"))
        lines << { key: "field:#{entry.id}", label: entry.label, kind: entry.tax_treatment, source: "payroll_field",
          amount: entry.amount.to_d, entry_id: entry.id, identity: identity, saved_identity: CorrectivePayLines.field_identity(entry),
          follows_pay: CorrectivePayLines.follows_pay?(entry, saved_field_assignments), note: entry.notes.presence,
          origin: CorrectivePayLines.field_origin(entry) }
      end
      lines.group_by { |line| [ line[:source], line[:identity] ] }.each_value do |same|
        same.each { |line| line[:ambiguous] = true } if same.length > 1
      end
      lines
    end
  end

  # Original amount plus each active correction's saved change to that line.
  def recorded_pay_line_amounts
    effective_inputs # Refuses a correction history without verified inputs first.
    @recorded_pay_line_amounts ||= active_correctives.each_with_object(original_pay_lines.to_h { |line| [ line[:key], line[:amount] ] }) do |item, amounts|
      operation = item.calculation_context_snapshot.dig("corrective_paycheck", "input_adjustments", PAY_LINE_INPUT)
      next if operation.nil?

      unless operation.is_a?(Hash) && operation["mode"] == "delta" && operation["value"].is_a?(Hash) &&
          operation["value"].all? { |key, change| amounts.key?(key) && change.is_a?(String) }
        raise MissingHistoricalContextError, "A prior correction has invalid pay line history; review the earlier corrective payroll"
      end
      operation["value"].each do |key, change|
        value = BigDecimal(change)
        raise MissingHistoricalContextError, "A prior correction has invalid pay line history; review the earlier corrective payroll" unless value.finite?

        amounts[key] += value
      end
    rescue ArgumentError, TypeError
      raise MissingHistoricalContextError, "A prior correction has invalid pay line history; review the earlier corrective payroll"
    end
  end

  # What each line should be: the operator's amounts over the recorded ones.
  def pay_line_targets
    @pay_line_targets ||= begin
      if @adjustment_list_input
        raise InvalidInputError, "Pay lines can't be replaced with a new list. Change the amount on the saved line instead."
      end
      targets = recorded_pay_line_amounts.dup
      if @pay_line_input_given
        unless @pay_line_input.is_a?(Array)
          raise InvalidInputError, "Send the changed pay lines as a list of pay lines, each with its key and amount."
        end
        seen = Set.new
        @pay_line_input.each do |raw|
          data = raw.respond_to?(:to_unsafe_h) ? raw.to_unsafe_h : raw
          data = data.is_a?(Hash) ? data.stringify_keys : {}
          key = data["key"].to_s
          line = original_pay_lines.find { |candidate| candidate[:key] == key }
          raise InvalidInputError, "The pay line #{key.presence || '(blank)'} isn't on this paycheck. Refresh the correction and try again." unless line
          raise InvalidInputError, "The pay line #{line[:label]} is listed more than once. Send it once." unless seen.add?(key)
          unless (data.keys - %w[key amount]).empty?
            raise InvalidInputError, "Only the amount of #{line[:label]} can change here, not its name or how it's taxed."
          end
          if line[:ambiguous]
            raise InvalidInputError, "This paycheck has two lines called #{line[:label]} that are taxed the same way, so the app can't tell which one to change. Ask an admin to review it."
          end
          if line[:follows_pay]
            raise InvalidInputError, "#{line[:label]} is a percentage of pay, so it follows the pay and can't be set here. Change the pay instead."
          end
          targets[key] = pay_line_amount(data["amount"], line[:label])
        end
      end
      targets
    end
  end

  def pay_line_amount(value, label)
    text = case value
    when BigDecimal then value.finite? ? value.to_s("F") : ""
    when Numeric then value.to_s
    else value.to_s.strip
    end
    raise InvalidInputError, "#{label} can't be less than zero." if text.start_with?("-")
    raise InvalidInputError, "Enter #{label} as a number of dollars and cents, like 500.00." unless text.match?(/\A\d+(?:\.\d{1,2})?\z/)

    BigDecimal(text)
  end

  # Recorded is what was really paid on the line (the paycheck plus its
  # corrections); corrected is what the recalculation pays. A line that is a
  # percentage of pay moves with the pay, so both can differ from the amounts
  # staff set. Lines that can't be told apart show the amounts staff set.
  def pay_lines_meta
    calculated = CorrectivePayLines.totals([ corrected_item ])
    original_pay_lines.map do |line|
      recorded = line[:ambiguous] ? recorded_pay_line_amounts.fetch(line[:key]) : saved_pay_line_amounts[line[:saved_identity]]
      corrected = line[:ambiguous] ? pay_line_targets.fetch(line[:key]) : calculated[line[:saved_identity]]
      { key: line[:key], label: line[:label], kind: line[:kind], source: line[:source],
        recorded: recorded.round(2).to_f, corrected: corrected.round(2).to_f }.tap do |meta|
        meta[:ambiguous] = true if line[:ambiguous]
        meta[:follows_pay] = true if line[:follows_pay]
        meta[:note] = line[:note] if line[:note].present?
        meta[:origin] = line[:origin]
      end
    end
  end

  # The field assignments the correction's recalculation replays.
  def saved_field_assignments
    PayrollCalculationContext.payroll_field_assignments(original_item.calculation_context_snapshot)
  end

  def saved_pay_line_amounts
    @saved_pay_line_amounts ||= CorrectivePayLines.totals([ original_item, *active_correctives ])
  end

  # Guam income tax (table and extra) the correction adds or takes back. A
  # correction that takes tax back leaves the original payroll's deposit as
  # it was (#create_supplemental_fit_check! only adds), so the window says so.
  def income_tax_change
    (corrected_item.withholding_tax.to_d + corrected_item.additional_withholding.to_d -
      recorded_value(:withholding_tax) - recorded_value(:additional_withholding)).round(2)
  end

  def income_tax_deposit_meta
    new_check = income_tax_check_this_adds
    self.class.income_tax_deposit_figures(@original_pay_period, change: income_tax_change, new_check: new_check)
      .merge(income_tax_new_check: (new_check.to_f if new_check.positive?))
  end

  # The Guam income tax check issuing this makes (#create_supplemental_fit_check!):
  # the tax it adds, when the client makes tax checks automatically.
  def income_tax_check_this_adds
    return 0.to_d unless @original_pay_period.company.auto_create_fit_check? && !@original_pay_period.company.legacy_demo?
    return 0.to_d unless %w[hourly salary].include?(corrected_item.employment_type)

    [ income_tax_change, 0.to_d ].max
  end

  # Three plain figures for the original payroll (for everyone, every active
  # correction counted): the Guam income tax checks on record, made by the
  # app or recorded by hand (PayrollLiabilityOldFitCheckLink.fit_checks), plus
  # the one issuing this correction makes (new_check); the tax withheld once
  # this correction is in (change: what it adds or takes back; 0 once it is
  # issued); and the difference. Given whenever there is a tax check. Figures
  # only: what was really deposited, or credited, is outside the app.
  def self.income_tax_deposit_figures(original_pay_period, change: 0, new_check: 0)
    company = original_pay_period.company
    empty = { auto_income_tax_deposits: company.auto_create_fit_check?, income_tax_checks_on_record: nil,
      income_tax_after_correction: nil, income_tax_deposit_difference: nil }
    corrections = PayPeriod.where(company_id: company.id, corrects_pay_period_id: original_pay_period.id,
      cycle: "supplemental").merge(PayPeriod.reportable_committed).pluck(:id)
    pay_period_ids = [ original_pay_period.id, *corrections ]
    # A payment linked to taxes counts what it pays of these payrolls' income
    # tax, which may be part of it, whatever kind of payment it's saved as; a
    # Guam income tax check not linked to any tax counts in full for its
    # payroll. Never both for one check.
    allocated = PayrollLiabilityCheckAllocation.joins(payroll_liability_entry: :payroll_liability_posting)
      .where(company_id: company.id, non_employee_check_id: NonEmployeeCheck.active.where(company_id: company.id).select(:id))
      .where(payroll_liability_entries: { category: PayrollLiabilityOldFitCheckLink::CATEGORY },
        payroll_liability_postings: { pay_period_id: pay_period_ids })
      .group(:non_employee_check_id).sum(:amount)
    unlinked = PayrollLiabilityOldFitCheckLink.fit_checks(company_id: company.id, pay_period_ids: pay_period_ids)
      .where.not(id: PayrollLiabilityCheckAllocation.where(company_id: company.id).select(:non_employee_check_id)).pluck(:amount)
    return empty if allocated.empty? && unlinked.empty? && !new_check.to_d.positive?

    on_record = allocated.values.sum(0.to_d) + unlinked.sum(0.to_d) + new_check.to_d

    withheld = PayrollItem.where(company_id: company.id, pay_period_id: pay_period_ids)
      .financially_reportable.where.not(employment_type: "contractor").sum(Arel.sql("COALESCE(withholding_tax, 0) + COALESCE(additional_withholding, 0)")).to_d
    after = (withheld + change.to_d).round(2)
    empty.merge(income_tax_checks_on_record: on_record.round(2).to_f, income_tax_after_correction: after.to_f,
      income_tax_deposit_difference: (on_record - after).round(2).to_f)
  end

  def recorded_value(field)
    if field == :insurance_payment
      return [ original_item, *active_correctives ].sum { |item| PayrollInsuranceComponents.scalar_amount(item) }
    end
    original_value = REPORTING_DELTA_FIELDS.include?(field) ? original_reporting_value(field) : original_item.public_send(field).to_d
    original_value + active_correctives.sum { |item| item.public_send(field).to_d }
  end

  def recorded_snapshot
    snapshot(original_item).merge(
      (DELTA_OUTPUT_FIELDS + REPORTING_DELTA_FIELDS).index_with { |field| recorded_value(field).round(2).to_f },
      effective_inputs.slice(:hours_worked, :overtime_hours, :holiday_hours, :pto_hours, :bonus, :reported_tips, :tips_paid_out, :pay_rate)
        .transform_values { |value| value.to_f },
      effective_inputs.slice(:custom_earnings, :custom_deductions, :custom_columns_data)
    )
  end

  def review_digest
    item_fields = CORRECTABLE_INPUT_FIELDS.map(&:to_s) + DELTA_OUTPUT_FIELDS.map(&:to_s) + REPORTING_DELTA_FIELDS.map(&:to_s) +
      %w[id company_id employee_id pay_period_id updated_at voided voided_at calculation_context_snapshot tax_rule_snapshot retirement_rule_snapshot]
    period_fields = %w[id company_id pay_date status correction_status committed_at voided_at updated_at]
    state = {
      version: 2,
      annual_fica_context: annual_fica_context.snapshot,
      annual_retirement_context: annual_retirement_context.snapshot,
      original_period: @original_pay_period.attributes.slice(*period_fields),
      original_item: original_item.attributes.slice(*item_fields),
      component_deltas: component_ledger.review_snapshot,
      legacy_unposted_employer_component: @legacy_employer_omissions || [],
      legacy_employer_posting_compatibility: @legacy_employer_evidence || [],
      original_earnings: original_item.payroll_item_earnings.order(:id).map { |earning| earning.attributes.slice("id", "category", "label", "rate", "hours", "amount", "updated_at") },
      active_correctives: active_correctives.map do |item|
        { item: item.attributes.slice(*item_fields), period: item.pay_period.attributes.slice(*period_fields) }
      end,
      corrected_snapshot: snapshot(corrected_item),
      intended_inputs: CORRECTABLE_INPUT_FIELDS.index_with { |field| corrected_item.public_send(field) }
    }
    # The correction's pay date is part of what was reviewed. A preview without
    # one means the original's pay date, so that date stays out of the digest
    # and every digest made before this keeps its value.
    pay_date = parsed_pay_date_for_validation || @original_pay_period.pay_date
    state[:pay_date] = pay_date.iso8601 unless pay_date == @original_pay_period.pay_date
    # Saved pay lines join the digest only when the paycheck has some, so a
    # paycheck without them keeps the digest it always had.
    if original_pay_lines.any?
      state.merge!(pay_lines: original_pay_lines.map { |line| line.slice(:key, :label, :kind, :source, :amount) },
        recorded_pay_lines: recorded_pay_line_amounts, intended_pay_lines: pay_line_targets)
    end
    OpenSSL::HMAC.hexdigest("SHA256", Rails.application.secret_key_base, JSON.generate(canonical_review_state(state.as_json)))
  end

  def canonical_review_state(value)
    case value
    when Hash
      value.sort.to_h.transform_values { |entry| canonical_review_state(entry) }
    when Array
      value.map { |entry| canonical_review_state(entry) }
    else
      value
    end
  end

  def validate_review_digest!
    return if @expected_review_digest.nil?

    valid = @expected_review_digest.is_a?(String) && @expected_review_digest.match?(/\A[0-9a-f]{64}\z/) &&
      ActiveSupport::SecurityUtils.secure_compare(@expected_review_digest, review_digest)
    return if valid

    raise StalePreviewError, "The correction preview changed. Refresh and review the current remaining balance before issuing this correction"
  end

  def build_and_calculate_item(overrides, pay_lines: pay_line_targets)
    input_value = ->(key, fallback) { overrides.key?(key) ? overrides[key] : fallback }
    temp = PayrollItem.new(
      employee_id:              @employee.id,
      company_id:               @original_pay_period.company_id,
      pay_period_id:            @original_pay_period.id, # for pay_date / tax year context
      employment_type:          original_item.employment_type,

      # Inputs: original values overlaid with operator-supplied corrections.
      pay_rate:                 input_value.call(:pay_rate, original_item.pay_rate),
      salary_override:          input_value.call(:salary_override, original_item.salary_override),
      scheduled_hours:          original_item.scheduled_hours,
      hours_worked:             input_value.call(:hours_worked, original_item.hours_worked),
      overtime_hours:           input_value.call(:overtime_hours, original_item.overtime_hours),
      holiday_hours:            input_value.call(:holiday_hours, original_item.holiday_hours),
      pto_hours:                input_value.call(:pto_hours, original_item.pto_hours),
      bonus:                    input_value.call(:bonus, original_item.bonus),
      reported_tips:            input_value.call(:reported_tips, original_item.reported_tips),
      tips_paid_out:            input_value.call(:tips_paid_out, original_item.tips_paid_out),
      tip_pool:                 input_value.call(:tip_pool, original_item.tip_pool),
      non_taxable_pay:          input_value.call(:non_taxable_pay, original_item.non_taxable_pay),
      service_charge_wages:     input_value.call(:service_charge_wages, original_item.service_charge_wages),
      qualified_overtime_compensation: input_value.call(
        :qualified_overtime_compensation,
        original_item.qualified_overtime_compensation
      ),
      additional_withholding:   input_value.call(:additional_withholding, original_item.additional_withholding),
      additional_withholding_override: input_value.call(:additional_withholding_override, original_item.additional_withholding_override),
      withholding_tax_adjustment: input_value.call(:withholding_tax_adjustment, original_item.withholding_tax_adjustment),
      withholding_tax_override: original_item.withholding_tax_override, # not currently overridable
      custom_earnings:          input_value.call(:custom_earnings, original_item.custom_earnings),
      custom_deductions:        input_value.call(:custom_deductions, original_item.custom_deductions),
      custom_columns_data:      input_value.call(:custom_columns_data, original_item.custom_columns_data),
      loan_deduction:           original_item.loan_deduction,
      import_source:            original_item.import_source,
      timekeeping_source:       "correction_reference",
      timekeeping_context_snapshot: original_item.timekeeping_context_snapshot
    )
    temp.pay_period = @original_pay_period
    SINGLE_RATE_HOUR_FIELDS.each_value do |field|
      hours = temp.public_send(field).to_d
      raise UnsupportedEmployeeError, "The corrected absolute hours must be nonnegative" if hours.negative? || !hours.finite?
    end
    if original_item.wage_rate_hours.present? && !certified_original?
      target_inputs = SINGLE_RATE_HOUR_FIELDS.values.index_with { |field| temp.public_send(field) }.merge(pay_rate: temp.pay_rate)
      temp.custom_columns_data = single_rate_columns(temp.custom_columns_data, target_inputs)
    end
    changed_lines = original_pay_lines.select { |line| pay_lines.fetch(line[:key]) != line[:amount] }
    temp.payroll_adjustments = original_item.payroll_adjustments.deep_dup
    changed_lines.select { |line| line[:index] }.each do |line|
      temp.payroll_adjustments[line[:index]] = temp.payroll_adjustments[line[:index]].merge("amount" => pay_lines.fetch(line[:key]).round(2).to_f)
    end
    temp.tax_rule_snapshot = original_item.tax_rule_snapshot.deep_dup
    temp.retirement_rule_snapshot = original_item.retirement_rule_snapshot.deep_dup
    clone_original_payroll_field_entries!(temp, changed_lines.select { |line| line[:entry_id] }.to_h { |line| [ line[:entry_id], pay_lines.fetch(line[:key]) ] })

    # Stub YTD context to "as it was when the original was first calculated":
    # i.e. exclude the original item itself from the YTD aggregates. This
    # makes the recomputed taxes match what would have been withheld had
    # the corrected inputs been on the original run.
    with_ytd_excluding_original do
      # A correction recomputes the historical item, so its calculator must
      # follow the original payroll snapshot rather than the employee's current
      # classification. This also keeps the supplemental row and its tax
      # treatment on the same side of W-2/contractor reporting filters.
      PayrollCalculator.for(
        @employee,
        temp,
        employment_type: temp.employment_type,
        calculation_context: original_item.calculation_context_snapshot
      ).calculate
    end

    temp
  end

  def clone_original_payroll_field_entries!(temp, corrected_amounts = {})
    original_item.payroll_item_field_entries.each do |entry|
      copied = temp.payroll_item_field_entries.build(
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
      if corrected_amounts.key?(entry.id)
        copied.amount = corrected_amounts.fetch(entry.id)
        # The recalculation must not reset it from the saved field assignment.
        copied.correction_amount_locked = true
      end
      mirror = PayrollComponentMirrors.deduction_for(original_item, entry)
      PayrollComponentMirrors.record!(copied, mirror) if mirror
    end
  end

  # Override the employee's cached pre-period YTD totals with figures that
  # exclude the original payroll item, so PayrollCalculator uses the
  # corrected baseline while recomputing the supplemental delta.
  def with_ytd_excluding_original
    previous_snapshot = @employee.cached_ytd_snapshot

    @employee.cache_ytd_values!(
      year: @original_pay_period.pay_date.year,
      as_of_pay_date: @original_pay_period.pay_date,
      before_pay_period_id: @original_pay_period.id,
      totals: cached_ytd_totals_excluding_original
    )

    yield
  ensure
    @employee.restore_cached_ytd_snapshot!(previous_snapshot)
  end

  # YTD across all reportable_committed periods *prior to* the original
  # period's pay_date for the same year, plus same-pay-date periods with
  # an earlier id (deterministic ordering for same-day batches).
  # Excludes the original period itself.
  def ytd_gross_excluding_original
    ytd_sum_excluding_original(:gross_pay)
  end

  def ytd_ss_excluding_original
    ytd_sum_excluding_original(:social_security_tax)
  end

  def cached_ytd_totals_excluding_original
    pay_date = @original_pay_period.pay_date
    year = pay_date.year
    scope = @employee.payroll_items
      .joins(:pay_period)
      .financially_reportable
      .where(pay_periods: { id: PayPeriod.reportable_committed
                                          .where(company_id: @original_pay_period.company_id,
                                                 pay_date: Date.new(year, 1, 1)..Date.new(year, 12, 31))
                                          .select(:id) })
      .where("(pay_periods.pay_date < ?) OR (pay_periods.pay_date = ? AND pay_periods.id < ?)",
             pay_date, pay_date, @original_pay_period.id)

    @employee.ytd_totals_for_scope(scope, tax_year: year)
  end

  def ytd_sum_excluding_original(column)
    pay_date = @original_pay_period.pay_date
    year = pay_date.year
    @employee.payroll_items
      .joins(:pay_period)
      .financially_reportable
      .where(pay_periods: { id: PayPeriod.reportable_committed
                                          .where(company_id: @original_pay_period.company_id,
                                                 pay_date: Date.new(year, 1, 1)..Date.new(year, 12, 31))
                                          .select(:id) })
      .where("(pay_periods.pay_date < ?) OR (pay_periods.pay_date = ? AND pay_periods.id < ?)",
             pay_date, pay_date, @original_pay_period.id)
      .sum(column)
  end

  # ---------------------------------------------------------------------
  # Inputs / deltas
  # ---------------------------------------------------------------------
  def corrected_tip_pool
    source = @corrected_inputs.key?(:tip_pool) ? @corrected_inputs[:tip_pool] : corrected_item.tip_pool
    source.presence
  end

  def snapshot(item)
    (DELTA_OUTPUT_FIELDS + REPORTING_DELTA_FIELDS).each_with_object({}) do |field, h|
      h[field] = item.public_send(field).to_f.round(4)
    end.merge(
      hours_worked:   item.hours_worked.to_f,
      overtime_hours: item.overtime_hours.to_f,
      holiday_hours:  item.holiday_hours.to_f,
      pto_hours:      item.pto_hours.to_f,
      bonus:          item.bonus.to_f,
      reported_tips:  item.reported_tips.to_f,
      tips_paid_out:  item.tips_paid_out.to_f,
      pay_rate:       item.pay_rate.to_f,
      custom_earnings: Array(item.custom_earnings),
      custom_deductions: Array(item.custom_deductions),
      custom_columns_data: item.custom_columns_data || {}
    )
  end

  def delta_hash
    financial_deltas = DELTA_OUTPUT_FIELDS.each_with_object({}) do |field, h|
      h[field] = (corrected_item.public_send(field).to_d - recorded_value(field)).round(2).to_f
    end
    reporting_deltas = REPORTING_DELTA_FIELDS.each_with_object({}) do |field, deltas|
      deltas[field] = (corrected_item.public_send(field).to_d - recorded_value(field)).round(2)
    end

    financial_deltas.merge(reporting_deltas).merge(
      hours_worked_delta:   (corrected_item.hours_worked.to_d - effective_inputs[:hours_worked].to_d).round(2),
      overtime_hours_delta: (corrected_item.overtime_hours.to_d - effective_inputs[:overtime_hours].to_d).round(2),
      holiday_hours_delta:  (corrected_item.holiday_hours.to_d - effective_inputs[:holiday_hours].to_d).round(2),
      pto_hours_delta:      (corrected_item.pto_hours.to_d - effective_inputs[:pto_hours].to_d).round(2),
      reported_tips_delta:  (corrected_item.reported_tips.to_d - effective_inputs[:reported_tips].to_d).round(2),
      tips_paid_out_delta:  (corrected_item.tips_paid_out.to_d - effective_inputs[:tips_paid_out].to_d).round(2)
    )
  end

  def original_reporting_value(field)
    stored_value = original_item.public_send(field)
    return stored_value.to_d unless stored_value.nil?

    recalculated_original_item.public_send(field).to_d
  end

  # p2.33: a correction that lowered pay may only have been recorded, with
  # the money never handed back, so a new check putting the pay back could
  # pay them twice. A note only; the bookkeeping is the same either way.
  def earlier_pay_cut_note
    return unless net_delta.positive?

    cut = PayrollItem.financially_reportable.where(company_id: original_item.company_id, employee_id: original_item.employee_id)
      .where.not(correction_for_payroll_item_id: nil).where("payroll_items.net_pay < 0").joins(:pay_period)
      .merge(PayPeriod.reportable_committed).merge(PayPeriod.for_year(original_item.pay_period.pay_date.year)).exists?
    "An earlier correction lowered this person's recorded pay. If they never gave that money back, don't hand them " \
      "this check, or they're paid twice. Ask your firm's admin first." if cut
  end

  def net_delta
    (corrected_item.net_pay.to_d - recorded_value(:net_pay)).round(2)
  end

  # No meaningful change → nothing to do.
  def zero_change?
    delta_hash.slice(*(DELTA_OUTPUT_FIELDS + REPORTING_DELTA_FIELDS)).values.all? { |v| v.abs < 0.005 } &&
      component_ledger.snapshot.values.all?(&:empty?)
  end

  # ---------------------------------------------------------------------
  # Persistence
  # ---------------------------------------------------------------------
  def create_supplemental_period!(original)
    PayPeriod.create!(
      company_id:              original.company_id,
      created_by: @actor,
      start_date:              original.start_date,
      end_date:                original.end_date,
      pay_date:                @pay_date,
      status:                  "draft",
      cycle:                   "supplemental",
      run_purpose:             "correction",
      includes_base_salary:    false,
      includes_recurring_items: false,
      run_purpose_source:      "system_correction",
      corrects_pay_period_id:  original.id,
      notes:                   build_notes(original)
    )
  end

  def build_notes(original)
    base = "Corrective paycheck for #{@employee.full_name} against pay period " \
           "#{original.start_date} – #{original.end_date}: #{@reason}"
    @notes.present? ? "#{base}\n#{@notes}" : base
  end

  def component_ledger
    CorrectivePayrollComponents.new(original: original_item, corrected: corrected_item, active: active_correctives)
  end

  def annual_retirement_context
    @annual_retirement_context ||= CorrectiveRetirementContext.new(employee: @employee, original: original_item, active: active_correctives, pay_date: @pay_date)
  end

  def validate_component_ledger!
    component_ledger # Reject unsupported histories before any component/posting checks.
    annual_retirement_context.validate!(corrected_item)
    @legacy_employer_omissions = [ original_item, *active_correctives ].flat_map do |item|
      PayrollInsuranceComponents.verify_postings!(item)
      PayrollLiabilityPostingService.verify_employer_contributions!(item)
    end
    @legacy_employer_evidence = [ original_item, *active_correctives ].filter_map { |item| PayrollLegacyEmployerComponents.evidence(item) }
    supplemental = PayPeriod.new(company: @original_pay_period.company, cycle: "supplemental", run_purpose: "correction",
      corrects_pay_period_id: @original_pay_period.id, pay_date: @pay_date || @original_pay_period.pay_date)
    PayrollLiabilityPostingService.verify_correction_payees!(
      create_corrective_item!(supplemental: supplemental, original_item: original_item, persist: false)
    )
  rescue PayrollInsuranceComponents::AmbiguousHistoryError, PayrollLiabilityPostingService::InvalidStateError, PayrollComponentMirrors::AmbiguousHistoryError => e
    raise MissingHistoricalContextError, e.message
  end

  def create_corrective_item!(supplemental:, original_item:, persist: true)
    deltas = delta_hash

    item = supplemental.payroll_items.build(
      employee_id:                       @employee.id,
      company_id:                        supplemental.company_id,
      employment_type:                   original_item.employment_type,
      payment_delivery_method:          @employee.payment_delivery_method.presence || "paper_check",
      correction_for_payroll_item_id:    original_item.id,
      correction_reason:                 @reason,

      # Hours/inputs are stored as deltas (so summing across the
      # original + supplemental yields the corrected totals).
      pay_rate:        original_item.pay_rate, # rate isn't a delta — keep for reporting
      scheduled_hours: 0,
      hours_worked:    deltas[:hours_worked_delta],
      overtime_hours:  deltas[:overtime_hours_delta],
      holiday_hours:   deltas[:holiday_hours_delta],
      pto_hours:       deltas[:pto_hours_delta],
      timekeeping_source: "correction_reference",
      import_origin: "correction",
      timekeeping_context_snapshot: original_item.timekeeping_context_snapshot,
      calculation_context_snapshot: corrected_item.calculation_context_snapshot.deep_dup.merge(
        "corrective_paycheck" => { "version" => 1, "component_ledger_version" => 1, "input_adjustments" => input_adjustments,
          "catch_up_ledger_version" => 1, "catch_up_classification_delta" => annual_retirement_context.catch_up_delta(corrected_item).to_s("F") }.tap do |context|
          context["legacy_unposted_employer_component"] = @legacy_employer_omissions if @legacy_employer_omissions.present?
          context["legacy_employer_posting_compatibility"] = @legacy_employer_evidence if @legacy_employer_evidence.present?
          context["source_accounting_target"] = @source_accounting_target.resolve.fetch(:evidence) if @source_accounting_target
        end
      ),

      # Tip deltas are stored too because W-2GU / 941 / SWICA reporting derives
      # Social Security tips and YTD tip totals from these input columns, while
      # gross/tax/net deltas below make the corrective check amount right.
      reported_tips:                   deltas[:reported_tips_delta],
      tips_paid_out:                   deltas[:tips_paid_out_delta],
      tip_pool:                        corrected_tip_pool,

      # Financial deltas: assigned directly so the standard commit
      # pipeline (YTD update / check number assignment) treats them as
      # the supplemental's authoritative values without a recalculate.
      gross_pay:                       deltas[:gross_pay],
      bonus:                           deltas[:bonus],
      non_taxable_pay:                 deltas[:non_taxable_pay],
      withholding_tax:                 deltas[:withholding_tax],
      social_security_tax:             deltas[:social_security_tax],
      medicare_tax:                    deltas[:medicare_tax],
      employer_social_security_tax:    deltas[:employer_social_security_tax],
      employer_medicare_tax:           deltas[:employer_medicare_tax],
      additional_withholding:          deltas[:additional_withholding],
      retirement_payment:              deltas[:retirement_payment],
      roth_retirement_payment:         deltas[:roth_retirement_payment],
      employer_retirement_match:       deltas[:employer_retirement_match],
      employer_roth_retirement_match:  deltas[:employer_roth_retirement_match],
      total_additions:                 deltas[:total_additions],
      total_deductions:                deltas[:total_deductions],
      net_pay:                         deltas[:net_pay],
      fit_taxable_wages:               deltas[:fit_taxable_wages],
      social_security_taxable_wages:   deltas[:social_security_taxable_wages],
      social_security_taxable_tips:    deltas[:social_security_taxable_tips],
      medicare_taxable_wages:          deltas[:medicare_taxable_wages],
      additional_medicare_taxable_wages: deltas[:additional_medicare_taxable_wages],
      additional_medicare_tax:         deltas[:additional_medicare_tax],
      cash_tips_reported:              deltas[:cash_tips_reported],
      service_charge_wages:            deltas[:service_charge_wages],
      qualified_overtime_compensation: deltas[:qualified_overtime_compensation],
      annual_tax_config_id:            corrected_item.annual_tax_config_id,
      tax_rule_snapshot:               corrected_item.tax_rule_snapshot,
      retirement_rule_snapshot:        corrected_item.retirement_rule_snapshot,

      loan_payment:                    deltas[:loan_payment],
      insurance_payment:               deltas[:insurance_payment]
    )
    component_ledger.apply!(item)
    item.save! if persist
    item
  end

  # Mirrors PayPeriodsController#commit, scoped to the supplemental's
  # single item — without re-running the calculator (we already filled in
  # the delta values authoritatively).
  def commit_supplemental!(supplemental)
    supplemental.update!(status: "committed", committed_at: Time.current, committed_by_id: (@actor || Current.user)&.id)
    # Payment release compares native time with this commit seal (p2.10).
    # Runs under the issue! Organization -> Company -> period locks.
    PayrollSourceFreshness.new(supplemental).seal!(stage: "commit", actor: @actor || Current.user, at: supplemental.committed_at)
    PayrollYtdSnapshotRefresh.call(pay_period: supplemental, employee_ids: [ @employee.id ])

    # YTD and check number — same primitives the regular commit uses.
    supplemental.payroll_items.each do |item|
      employee_ytd = item.employee.ytd_totals_for(supplemental.pay_date.year)
      employee_ytd.add_payroll_item!(item)

      company_ytd = CompanyYtdTotal.find_or_create_by(company_id: item.company_id, year: supplemental.pay_date.year)
      company_ytd.add_payroll_item!(item)
    end

    PayrollLiabilityPostingService.post!(
      pay_period: supplemental,
      actor: @actor
    )

    supplemental.payroll_items.each do |item|
      PayrollInsuranceComponents.verify_postings!(item)
      PayrollLiabilityPostingService.verify_employer_contributions!(item)
    end

    # Only assign a check number if there's actually money to pay out.
    # Negative net (clawback) supplementals exist as accounting entries
    # but don't generate paper.
    items_needing_check = supplemental.payroll_items
      .where(check_number: nil)
      .select { |i| i.net_pay.to_f > 0 && i.payment_delivery_method == "paper_check" }
    supplemental.company.assign_check_numbers!(items_needing_check) if items_needing_check.any?

    # FIT auto-deposit: if there's a positive FIT delta and the company
    # has the auto-deposit setting on, generate the supplemental's own
    # FIT NonEmployeeCheck. Re-uses the existing controller method via
    # an inline implementation to avoid coupling. The unique-per-period
    # index on auto_generated_type guarantees no duplicates within the
    # supplemental period.
    create_supplemental_fit_check!(supplemental) if supplemental.company.auto_create_fit_check?
  end

  def create_supplemental_fit_check!(supplemental)
    # Legacy test-workspace demos still have a pre-migration DB trigger on non_employee_checks.
    return if supplemental.company.legacy_demo?

    fit_total = supplemental.payroll_items
      .where(employment_type: %w[hourly salary])
      .financially_reportable
      .sum { |item| item.total_income_tax_withheld }

    return if fit_total.to_f <= 0 # no positive FIT delta → no deposit needed

    # The check write lock for the supplemental run, as every check writer
    # takes it. Its organization and company are already held by this
    # issue's ModuleSwitch locks, so no stronger lock is requested.
    CheckWriteLock.lock!(company_id: supplemental.company_id, pay_period_ids: [ supplemental.id ])
    check = NonEmployeeCheck.create!(
      company_id:           supplemental.company_id,
      pay_period_id:        supplemental.id,
      created_by:           @actor,
      payable_to:           "Treasurer of Guam",
      amount:               fit_total,
      check_type:           "tax_deposit",
      auto_generated_type:  NonEmployeeCheck::AUTO_GENERATED_TYPES[:fit_deposit],
      payment_period_type:  "pay_period",
      payment_date:         supplemental.pay_date,
      memo:                 "FIT deposit for corrective paycheck (#{supplemental.start_date} – #{supplemental.end_date})",
      description:          "Federal Income Tax (FIT) — corrective deposit for #{@employee.full_name}"
    )
    PayrollLiabilityFitPaymentConnector.connect!(
      non_employee_check: check,
      pay_period: supplemental,
      actor: @actor
    )
  rescue PayrollLiabilityCheckAllocationService::Error => e
    raise CorrectionError, "FIT payment could not be connected to its payroll liabilities: #{e.message}"
  end
end
