# frozen_string_literal: true

# CPR-71: Orchestrates the payroll-level correction lifecycle.
#
# Three operations are supported:
#
#   1. void!               – Void a committed pay period.
#      - Marks the period as voided (correction_status = 'voided').
#      - Reverses YTD totals for every employee and the company.
#      - Records a PayPeriodCorrectionEvent for the audit trail.
#      - Idempotency guard: raises if the period is already voided or has a correction run.
#
#   2. create_correction_run! – Create a new draft pay period that corrects a voided one.
#      - Validates the source period is voided and not already superseded.
#      - Creates a new 'draft' pay period with correction_status = 'correction'.
#      - Links the voided period ← superseded_by_id → new period.
#      - Copies payroll items from the source (so operators can adjust before re-running).
#      - Records a PayPeriodCorrectionEvent.
#
#   3. audit_trail         – Returns correction events for a given pay period,
#      including events where this period is the resulting period.
#
# All mutating operations run inside a transaction with explicit row-level
# locking (SELECT ... FOR UPDATE) on the pay period to prevent concurrent
# double-voids / duplicate correction-run creation.
class PayPeriodCorrectionService
  SUPPLEMENTAL_WITHHOLDING_METHOD_FIELDS = %w[supplemental_withholding_method supplemental_withholding_method_reason
    supplemental_withholding_method_set_by_id supplemental_withholding_method_set_at].freeze
  # Errors specific to correction workflow
  class CorrectionError < StandardError; end
  class AlreadyVoidedError       < CorrectionError; end
  class AlreadySupersededError   < CorrectionError; end
  class NotVoidedError           < CorrectionError; end
  class NativeTimeClaimedError   < CorrectionError; end
  class InvalidStateError        < CorrectionError; end

  # ----------------------------------------------------------------
  # void!
  # ----------------------------------------------------------------
  # @param pay_period [PayPeriod]   – must be committed and not already voided
  # @param actor      [User]        – user initiating the void
  # @param reason     [String]      – mandatory explanation
  # @return [PayPeriodCorrectionEvent]
  def self.void!(authorization:, pay_period:, actor:, reason:, acknowledge_later_runs: false, check_number_releases: nil)
    require_override_authorization!(authorization)
    raise ArgumentError, "reason is required" if reason.blank?

    PayPeriod.transaction do
      lock_company!(pay_period.company_id)
      # Acquire row lock to prevent concurrent void attempts
      locked = PayPeriod.lock("FOR UPDATE").find(pay_period.id)
      # docs/certified-payroll/CALCULATION_DESIGN.md §3.6 step 0: certified
      # pay is voided only when its replacement can be built.
      CertifiedPayroll::FinalGate.new(pay_period: locked, error_class: InvalidStateError)
        .require_switch_for_certified_pay!(message: CERTIFIED_SWITCH_MESSAGE)

      raise InvalidStateError, "Only committed pay periods can be voided" unless locked.committed?
      raise AlreadyVoidedError, "This pay period has already been voided" if locked.voided?
      raise AlreadySupersededError, "This pay period already has a correction run" if locked.superseded_by_id.present?
      hold = void_hold(locked)
      raise InvalidStateError, hold if hold
      payments = PayrollRevisionPaymentPreflight.new(pay_period: locked, lock: true).ensure_eligible!
      later_ids = payments.result.fetch(:later_committed_run_ids)
      if later_ids.any? && acknowledge_later_runs != true
        raise InvalidStateError, "Acknowledge that later committed payrolls must be reviewed before voiding"
      end
      PayPeriod.where(company_id: locked.company_id, id: later_ids).update_all(rollback_review_required: true) if later_ids.any?

      PayrollLiabilityPaymentGuard.ensure_clear!(
        pay_period: locked,
        error_class: InvalidStateError,
        action: "voiding this payroll",
        retirement_preflight: payments
      )

      was_correction_run = locked.correction_run?
      source_pay_period_id = locked.source_pay_period_id
      source_period = source_pay_period_id.present? ? PayPeriod.lock("FOR UPDATE").find(source_pay_period_id) : nil
      if was_correction_run && source_period.nil?
        raise InvalidStateError, "Correction run is missing source pay period linkage"
      end

      # Snapshot financials before mutation.
      # For a correction-run void, link the event to the source period while
      # snapshotting financials from the correction run being voided.
      event = PayPeriodCorrectionEvent.record!(
        action_type:    "void_initiated",
        pay_period:     source_period || locked,
        resulting_pay_period: (was_correction_run ? locked : nil),
        actor:          actor,
        reason:         reason,
        financial_snapshot_from: (was_correction_run ? :resulting_pay_period : :pay_period)
      )

      number_reviews = CheckNumberRelease.prepare_run!(locked, check_number_releases)
      # Retire check identities before reversing accounting, inside this same transaction.
      payments.retire!(actor: actor, reason: reason)

      # Reverse all payroll items; paper-check void state must not affect payroll correction math.
      # Preload YTD records to avoid 2×N queries in the loop.
      year = locked.pay_date.year
      # Commit and void both lock employee YTD rows. Keep a deterministic
      # employee order across pay periods so concurrent financial operations
      # cannot acquire the same YTD rows in opposite orders.
      all_items = locked.payroll_items.financially_reportable.order(:employee_id, :id).to_a
      employee_ids = all_items.map(&:employee_id).uniq

      emp_ytds = EmployeeYtdTotal.where(employee_id: employee_ids, year: year).index_by(&:employee_id)
      co_ytd = CompanyYtdTotal.find_by(company_id: locked.company_id, year: year)

      emp_ytds.values.sort_by(&:employee_id).each(&:lock!)
      co_ytd&.lock!

      EmployeeLoan.where(employee_id: employee_ids).order(:employee_id, :id).lock.load
      LoanTransaction.payments.where(payroll_item_id: all_items.map(&:id), source: "payroll").order(:employee_loan_id, :id).each do |payment|
        payment.employee_loan.reverse_payroll_payment!(payment, actor: actor, reason: reason)
      end

      all_items.each do |item|
        emp_ytds[item.employee_id]&.subtract_payroll_item!(item)
        co_ytd&.subtract_payroll_item!(item)
      end

      PayrollLiabilityPostingService.reverse!(
        pay_period: locked,
        actor: actor,
        reason: reason,
        idempotency_key: "pay-period:#{locked.id}:void"
      )

      void_time = Time.current

      # Mark the pay period voided
      locked.update!(
        correction_status: "voided",
        voided_at:         void_time,
        voided_by_id:      actor&.id,
        void_reason:       reason
      )
      number_reviews.each { |review| review.record!(actor) }
      # Unfinished fulfillment steps never outlive the run, whatever the
      # payroll.firm_ops switch says now.
      FulfillmentSteps::Canceller.cancel_open!(pay_period: locked, actor: actor, reason: :void)
      # Runs whether or not payroll.firm_ops is on, so no stale worksheet draft
      # can replay against a voided run.
      PayPeriodWorksheetDrafts.new(pay_period: locked, firm_ops_on: false, actor: actor).authoritative_change!

      EmployeeDocument.posted.where(company_id: locked.company_id, payroll_item_id: locked.payroll_items.select(:id))
        .update_all(status: "withdrawn", withdrawal_reason: "rollback", updated_at: void_time)
      Form500Filing.where(company_id: locked.company_id, pay_period_id: locked.id, status: "prepared")
        .update_all(status: "cancelled", updated_by_id: actor.id, updated_at: void_time)

      PayrollYtdSnapshotRefresh.call(pay_period: locked, employee_ids: employee_ids)
      manual_ids = locked.time_tracking_manual_allocations.where.not(status: "voided").pluck(:id)
      if manual_ids.any?
        ActiveRecord.after_all_transactions_commit { manual_ids.each { |id| AireManualAllocationSyncJob.perform_later(id) } }
      end

      source_void_ids = TimeTracking::FinancialCorrectionService.record_instrumentless_void!(pay_period: locked, void_event: event).map(&:id)
      if source_void_ids.any?
        ActiveRecord.after_all_transactions_commit { AirePayrollEntryAcknowledgement.dispatch_pending!(ids: source_void_ids) }
      end

      # If a committed correction run is being voided, release source linkage so
      # operators can create another correction run from the original source.
      if was_correction_run && source_period.present?
        if source_period.superseded_by_id == locked.id
          source_period.update!(superseded_by_id: nil)
        end
      end

      # G5 and G6 on the balance after the void: voiding a negative
      # supplemental adds hours back (CALCULATION_DESIGN.md §5.2).
      CertifiedPayroll::FinalGate.new(pay_period: locked, error_class: InvalidStateError)
        .check_overtime!(employee_ids: all_items.map(&:employee_id).uniq.sort)
      # Voiding a supplemental changes its parent's corrected paycheck (the
      # parent plus its remaining supplementals), so F5, F6 and the Copeland
      # check run again on that chain (CP-1.4b review).
      PayrollItem.where(id: all_items.filter_map(&:correction_for_payroll_item_id).uniq).includes(:pay_period).order(:id).each do |parent|
        CertifiedPayroll::FinalGate.new(pay_period: parent.pay_period, error_class: InvalidStateError).check_corrected_paycheck!(parent)
      end

      event
    end
  end

  # ----------------------------------------------------------------
  # create_correction_run!
  # ----------------------------------------------------------------
  # @param source_pay_period [PayPeriod]  – must be voided and not yet superseded
  # @param actor             [User]
  # @param reason            [String]
  # @param new_start_date    [Date]       – optional; defaults to source dates
  # @param new_end_date      [Date]
  # @param new_pay_date      [Date]
  # @param notes             [String]
  # @return [PayPeriod]  the newly created correction run
  def self.create_correction_run!(
    source_pay_period:,
    actor:,
    reason:,
    new_start_date: nil,
    new_end_date:   nil,
    new_pay_date:   nil,
    notes:          nil
  )
    raise ArgumentError, "reason is required" if reason.blank?

    PayPeriod.transaction do
      # Organization, Company, then period, as every payroll change takes
      # them. The new run and its audit event reference the company.
      lock_company!(source_pay_period.company_id)
      locked_source = PayPeriod.lock("FOR UPDATE").find(source_pay_period.id)

      raise NotVoidedError,          "Source pay period must be voided before creating a correction run" unless locked_source.voided?
      raise AlreadySupersededError,  "Source pay period already has a correction run" if locked_source.superseded_by_id.present?

      ensure_native_time_not_paid_elsewhere!(locked_source)
      certified_entries = certified_entries_to_copy(locked_source)
      ensure_certified_entries_fit!(locked_source, certified_entries,
        start_date: new_start_date || locked_source.start_date, end_date: new_end_date || locked_source.end_date)

      # Build the new correction pay period
      correction_run = PayPeriod.create!(
        company_id:         locked_source.company_id,
        created_by: actor,
        company_workweek_id: locked_source.company_workweek_id,
        company_pay_schedule_id: locked_source.company_pay_schedule_id,
        start_date:         new_start_date || locked_source.start_date,
        end_date:           new_end_date   || locked_source.end_date,
        pay_date:           new_pay_date   || locked_source.pay_date,
        status:             "draft",
        correction_status:  "correction",
        run_purpose:        "correction",
        includes_base_salary: locked_source.includes_base_salary,
        includes_recurring_items: locked_source.includes_recurring_items,
        run_purpose_source: "system_correction",
        source_pay_period_id: locked_source.id,
        notes:              build_correction_notes(locked_source, reason, notes),
        # The redo withholds a bonus run the way the run it copies did (#1057).
        **correction_copy_source(locked_source).attributes.slice(*SUPPLEMENTAL_WITHHOLDING_METHOD_FIELDS).symbolize_keys
      )

      # Copy payroll items from the source so operators can adjust hours/amounts.
      # Items start with nil check_number, check_status = nil, voided = false.
      copy_payroll_items!(source: locked_source, target: correction_run)

      copy_certified_entries!(certified_entries, target: correction_run, actor: actor)

      # Link the voided source period to the new correction run
      locked_source.update!(superseded_by_id: correction_run.id)

      # Audit
      PayPeriodCorrectionEvent.record!(
        action_type:           "correction_run_created",
        pay_period:            locked_source,
        resulting_pay_period:  correction_run,
        actor:                 actor,
        reason:                reason,
        extra_metadata: {
          created_correction_run_id: correction_run.id
        }
      )

      correction_run
    end
  end

  # An unpaid committed run is replaced, never reset to draft in place. Fresh
  # item IDs prevent previously reversed loan payments from being reapplied.
  def self.reopen_unpaid!(authorization:, pay_period:, actor:, reason:, scope_attributes: {}, check_number_releases: nil)
    require_override_authorization!(authorization)
    PayPeriod.transaction do
      lock_company!(pay_period.company_id)
      locked = PayPeriod.lock.find(pay_period.id)
      PayrollRevisionPaymentPreflight.new(pay_period: locked, lock: true).ensure_eligible!(reopen: true)
      FulfillmentSteps::Canceller.cancel_open!(pay_period: locked, actor: actor, reason: :reopen_unpaid)
      void!(authorization: authorization, pay_period: locked, actor: actor, reason: reason,
        check_number_releases: check_number_releases)
      correction = create_correction_run!(source_pay_period: locked.reload, actor: actor, reason: reason)
      correction.update!(scope_attributes.slice(:includes_base_salary, :includes_recurring_items))
      correction
    end
  end

  # ----------------------------------------------------------------
  # record_correction_committed!
  # Called from PayPeriodsController#commit for correction-run periods.
  # ----------------------------------------------------------------
  def self.record_correction_committed!(pay_period:, actor:, reason: "Correction run committed")
    source_id = pay_period.source_pay_period_id
    raise InvalidStateError, "Correction run is missing source pay period linkage" if source_id.nil?

    PayPeriod.transaction do
      Company.lock.find(pay_period.company_id)
      source = PayPeriod.lock("FOR UPDATE").find(source_id)

      PayPeriodCorrectionEvent.record!(
        action_type:           "correction_run_committed",
        pay_period:            source,
        resulting_pay_period:  pay_period,
        actor:                 actor,
        reason:                reason,
        # Keep the canonical source-period linkage while capturing the
        # newly committed correction-run totals for audit completeness.
        financial_snapshot_from: :resulting_pay_period
      )
    end
  end

  # ----------------------------------------------------------------
  # audit_trail
  # Returns all correction events associated with a pay period,
  # whether as the primary period or as the resulting correction run.
  # ----------------------------------------------------------------
  def self.audit_trail(pay_period)
    PayPeriodCorrectionEvent
      .where(pay_period_id: pay_period.id)
      .or(PayPeriodCorrectionEvent.where(resulting_pay_period_id: pay_period.id))
      .includes(:actor, :pay_period, :resulting_pay_period)
      .chronological
  end

  # ----------------------------------------------------------------
  # Private helpers
  # ----------------------------------------------------------------
  private_class_method def self.require_override_authorization!(authorization)
    return if AdminOverrideService.authorized_rollback?(authorization)

    raise AdminOverrideService::AccessDenied, "Payroll rollback requires an authorized admin override"
  end

  # Voiding a payroll frees the native days its Payroll time paid, so another
  # run may have claimed them since. The redo copies those hours without the
  # native claim, so it would pay the same days a second time. A correction run
  # copies hours that may trace back through earlier corrections to the run
  # that held the native claim, so the whole lineage is checked.
  MAX_CORRECTION_LINEAGE_DEPTH = 50

  private_class_method def self.ensure_native_time_not_paid_elsewhere!(source)
    copy_source = correction_copy_source(source)
    lineage_ids = correction_lineage_ids(source, copy_source)
    copied_employee_ids = copy_source.payroll_items.where(payroll_reversed_at: nil).reportable.select(:employee_id)
    claimed = PayrollTimeAllocation.native_clock.joins(:payroll_item)
      .where(payroll_items: { pay_period_id: lineage_ids, payroll_reversed_at: nil })
      .where(employee_id: copied_employee_ids)
      .distinct.pluck(:employee_id, :work_date)
    return if claimed.empty?

    clashes = PayrollTimeAllocation.native_clock.joins(payroll_item: :pay_period)
      .where(company_id: copy_source.company_id)
      .where(claimed.map { "(payroll_time_allocations.employee_id = ? AND payroll_time_allocations.work_date = ?)" }.join(" OR "),
        *claimed.flatten)
      .where.not(payroll_items: { pay_period_id: lineage_ids })
      .where(payroll_items: { payroll_reversed_at: nil })
      .where(pay_periods: { parallel_run: false })
      .where.not(pay_periods: { status: "retired_history" })
      .where("pay_periods.correction_status IS DISTINCT FROM 'voided'")
      .distinct.pluck("pay_periods.id")
    return if clashes.empty?

    runs = clashes.sort.map { |id| "##{id}" }.join(", ")
    raise NativeTimeClaimedError, "Payroll time from this voided payroll is already paid on payroll #{runs}. " \
      "Remove those workers from one of the runs so the time is paid once, then create the correction run."
  end

  # The payroll, the run its hours are copied from, and every earlier payroll
  # each one corrects, back to the root. A repeated id ends a walk (a cycle). A
  # chain longer than the depth cap is refused, never checked in part, because
  # the original native claim could sit beyond what was walked.
  private_class_method def self.correction_lineage_ids(source, copy_source)
    seen = Set.new
    [ source, copy_source ].each do |start|
      current = start
      MAX_CORRECTION_LINEAGE_DEPTH.times do
        break if current.nil? || !seen.add?(current.id)

        current = current.source_pay_period_id && PayPeriod.find_by(id: current.source_pay_period_id,
          company_id: source.company_id)
      end
      next if current.nil? || seen.include?(current.id)

      raise NativeTimeClaimedError, "This payroll has been corrected too many times to confirm its Payroll time is paid " \
        "only once. Ask support to review it before creating another correction run."
    end
    seen.to_a
  end

  # The run a correction of this payroll copies its paychecks from. Certified
  # payroll reads it to find the employees a correction replaces certified pay for.
  def self.copy_source_for(source)
    correction_copy_source(source)
  end

  # The last voided correction run of this payroll, or the payroll itself.
  private_class_method def self.correction_copy_source(source)
    previous = PayPeriodCorrectionEvent.where(pay_period: source, action_type: "correction_run_committed")
      .includes(:resulting_pay_period).order(id: :desc).filter_map(&:resulting_pay_period)
      .find { |period| period.voided? && period.company_id == source.company_id }
    previous || source
  end

  CERTIFIED_SWITCH_MESSAGE = "Turn certified payroll back on to correct this payroll; its certified hours must move to the replacement."

  # Holds a void checks besides its payment preflight; the void preview shows
  # them too, so a correction it says to void first is one that can be (p2.33).
  def self.void_hold(pay_period)
    begin
      CertifiedPayroll::FinalGate.new(pay_period: pay_period, error_class: InvalidStateError)
        .require_switch_for_certified_pay!(message: CERTIFIED_SWITCH_MESSAGE)
    rescue InvalidStateError => e
      return e.message
    end
    if NonEmployeeCheckSupersession.joins(:payroll_item).where(payroll_items: { pay_period_id: pay_period.id }).exists?
      return "This pay period contains a payroll check linked to a duplicate software record; review that reconciliation before voiding"
    end

    linked_items = pay_period.payroll_items.select(:id)
    linked_originals = TimeTrackingEntryAllocation.where(payroll_item_id: linked_items).select(:id)
    linked_accounting_items = PayrollItem.where(correction_for_payroll_item_id: linked_items).select(:id)
    if TimeTrackingCorrectionDisposition.where(corrective_payroll_item_id: linked_items).exists? ||
      TimeTrackingCorrectionDisposition.where(corrective_payroll_item_id: linked_accounting_items).exists? ||
      TimeTrackingCorrectionDisposition.where(original_allocation_id: linked_originals).exists?
      "This payroll has an exact source accounting correction. Voiding is held until the correction disposition and source receipt can be reversed together; review the linked correction with payroll support."
    end
  end

  # Organization FOR SHARE -> Company -> the open certified switch row, the
  # canonical chain (CALCULATION_DESIGN.md §3.6 step 0). The row locks last
  # until the caller's transaction ends.
  private_class_method def self.lock_company!(company_id)
    company = Company.find(company_id)
    ModuleSwitch.with_open_locks(company, [ ModuleSwitch::CERTIFIED_PAYROLL_KEY ], organization_lock: "FOR SHARE",
      lock_organization: company.organization_id.present?) { nil }
  end

  # The certified entries a correction of this payroll copies: the copy
  # source's entries for each paycheck the copy takes that carried certified
  # pay (CALCULATION_DESIGN.md §3.6 step 1).
  private_class_method def self.certified_entries_to_copy(source)
    copy_source = correction_copy_source(source)
    items = copy_source.payroll_items.where(payroll_reversed_at: nil).reportable
    certified = items.where(id: PayrollItemCertifiedLine.select(:payroll_item_id)).or(items.where.not(certified_calculated_at: nil))
      .pluck(:employee_id)
    return [] if certified.empty?

    CertifiedPayrollTimeEntry.where(company_id: copy_source.company_id, pay_period_id: copy_source.id, employee_id: certified)
      .in_day_order.includes(:project).to_a
  end

  # The switch and entitlement rule, then the target dates and weekly pay,
  # before the run exists (§3.6 step 0).
  private_class_method def self.ensure_certified_entries_fit!(source, entries, start_date:, end_date:)
    CertifiedPayroll::FinalGate.new(pay_period: correction_copy_source(source), error_class: InvalidStateError)
      .require_switch_for_certified_pay!(message: CERTIFIED_SWITCH_MESSAGE)
    problem = CertifiedPayroll::FinalGate.period_problem(entries, start_date: start_date.to_date, end_date: end_date.to_date)
    raise InvalidStateError, problem if problem
  end

  private_class_method def self.copy_certified_entries!(entries, target:, actor:)
    entries.each do |entry|
      CertifiedPayrollTimeEntry.create!(
        company_id: target.company_id, pay_period: target, employee_id: entry.employee_id, work_date: entry.work_date,
        workweek_started_on: entry.workweek_started_on, started_at: entry.started_at, sequence_in_day: entry.sequence_in_day,
        project_id: entry.project_id, classification_id: entry.classification_id, employee_wage_rate_id: entry.employee_wage_rate_id,
        hours_worked: entry.hours_worked, source_type: entry.source_type, source_reference_ids: entry.source_reference_ids,
        entered_by: actor
      )
    end
    return if entries.empty?

    native = entries.map(&:employee_id).uniq.find { |employee_id| CertifiedPayroll::Lineage.native?(target, employee_id) }
    return unless native

    raise InvalidStateError, "#{Employee.find(native).full_name}'s paycheck replaces one paid from native clock time. " \
      "Native and certified hours can't be combined yet."
  end

  private_class_method def self.zero_worked_buckets(buckets)
    Array(buckets).map { |entry| entry.merge("regular_hours" => 0, "overtime_hours" => 0) }
  end

  private_class_method def self.certified_custom_columns(source_item, certified)
    data = source_item.custom_columns_data.to_h.except(PayrollItem::FLOOR_CAPPED_LOANS_KEY)
    return data unless certified && data["wage_rate_hours"].is_a?(Array)

    data.merge("wage_rate_hours" => data["wage_rate_hours"].map { |entry| entry.is_a?(Hash) ? entry.merge("regular_hours" => 0, "overtime_hours" => 0) : entry })
  end

  private_class_method def self.copy_payroll_items!(source:, target:)
    # Copy every payroll row into the correction run, even if the original paper
    # check was voided. Check voiding is an issuance/audit concern, not a payroll
    # inclusion flag, and operators need the employee row present so they can
    # recalculate or zero it out explicitly in the correction run.
    # A later correction retains the last corrected inputs, not the first
    # superseded payroll's obsolete inputs. The native audit chain identifies
    # the actual generation even when its void event belongs to the root.
    copy_source = correction_copy_source(source)
    scheduled_loan_ids = LoanSchedules.scheduled_loan_ids(target.company_id)
    certified_item_ids = PayrollItemCertifiedLine.where(pay_period_id: copy_source.id).distinct.pluck(:payroll_item_id).to_set
    copy_source.payroll_items.where(payroll_reversed_at: nil).reportable.find_each(batch_size: 500) do |source_item|
      # A certified paycheck's regular and overtime hours came from certified
      # entries, which are copied separately; the copy carries 0 hours and no
      # marker, so the replacement recalculates through the certified path
      # (CALCULATION_DESIGN.md §1.4 step 2, §3.6 step 2).
      certified = source_item.certified_calculated_at.present? || certified_item_ids.include?(source_item.id)
      copied = target.payroll_items.create!(
        company_id:               target.company_id,
        employee_id:              source_item.employee_id,
        financial_correction_origin_item: source_item,
        employment_type:          source_item.employment_type,
        pay_rate:                 source_item.pay_rate,
        scheduled_hours:          source_item.scheduled_hours,
        hours_worked:             certified ? 0 : source_item.hours_worked,
        overtime_hours:           certified ? 0 : source_item.overtime_hours,
        holiday_hours:            source_item.holiday_hours,
        pto_hours:                source_item.pto_hours,
        bonus:                    source_item.bonus,
        reported_tips:            source_item.reported_tips,
        tips_paid_out:            source_item.tips_paid_out,
        tip_pool:                 source_item.tip_pool,
        loan_deduction:           source_item.loan_deduction,
        named_loan_payments:       LoanSchedules.reset_copied_named_payments(source_item.named_loan_payments, scheduled_loan_ids),
        salary_override:          source_item.salary_override,
        non_taxable_pay:          source_item.non_taxable_pay,
        service_charge_wages:     source_item.service_charge_wages,
        custom_earnings:          source_item.custom_earnings,
        custom_deductions:        source_item.custom_deductions,
        payroll_adjustments:      source_item.payroll_adjustments,
        wage_rate_hours:          certified ? zero_worked_buckets(source_item.wage_rate_hours) : source_item.wage_rate_hours,
        bonus_source:             source_item.bonus_source,
        imported_bonus:           source_item.imported_bonus,
        payment_delivery_method:  source_item.effective_payment_delivery_method,
        additional_withholding:   source_item.additional_withholding,
        additional_withholding_override: source_item.additional_withholding_override,
        withholding_tax_adjustment: source_item.withholding_tax_adjustment,
        withholding_tax_override: source_item.withholding_tax_override,
        import_source:            source_item.import_source,
        import_origin:            source_item.import_origin,
        # The floor-cut record is calculation output; the draft recalculates.
        custom_columns_data:      certified_custom_columns(source_item, certified),
        timekeeping_source:       "correction_reference",
        timekeeping_context_snapshot: source_item.timekeeping_context_snapshot
        # Calculated fields (gross_pay, taxes, etc.) start at zero —
        # operator must run Calculate Payroll to recompute.
      )
      source_item.payroll_item_field_entries.each do |entry|
        copied.payroll_item_field_entries.create!(
          LoanSchedules.reset_copied_field_entry(entry.attributes.except("id", "payroll_item_id", "created_at", "updated_at"), scheduled_loan_ids)
        )
      end
    end
    copy_source.pay_period_excluded_employees.each do |excluded|
      target.pay_period_excluded_employees.create!(excluded.attributes.except("id", "pay_period_id", "created_at", "updated_at"))
    end
  end

  private_class_method def self.build_correction_notes(source, reason, extra_notes)
    parts = [
      "Correction run for pay period ##{source.id} " \
      "(#{source.start_date} – #{source.end_date}): #{reason}"
    ]
    parts << extra_notes if extra_notes.present?
    parts.join("\n")
  end
end
