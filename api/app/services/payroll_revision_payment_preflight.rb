# frozen_string_literal: true

# One conservative eligibility check shared by the read-only preview and the
# locked mutation. A paper package is not evidence that a check was delivered.
class PayrollRevisionPaymentPreflight
  SUPPLEMENTAL_VOID_BLOCKER = "This payroll has supplemental paychecks that correct it. " \
    "Void those supplemental paychecks first, then void this payroll"

  attr_reader :pay_period, :employee_items, :other_payments, :result

  def initialize(pay_period:, lock: false, payroll_item: nil, suggest_void_order: true)
    @pay_period = pay_period
    @locked = lock
    @suggest_void_order = suggest_void_order
    @single_paycheck = payroll_item.present?
    items = pay_period.payroll_items.reportable.order(:id)
    items = items.where(id: payroll_item.id) if payroll_item
    @employee_items = (lock ? items.lock : items).to_a
    allocated_ids = PayrollLiabilityCheckAllocation.joins(payroll_liability_entry: :payroll_liability_posting)
      .where(payroll_liability_postings: { pay_period_id: pay_period.id }).select(:non_employee_check_id)
    payments = NonEmployeeCheck.where(pay_period_id: pay_period.id)
      .or(NonEmployeeCheck.where(id: allocated_ids)).order(:id)
    @other_payments = (lock ? payments.lock : payments).to_a
  end

  def call(reopen: false)
    blockers = []
    bank_proof_backed_ids = []
    if RemittanceSettlement.unresolved_for_period(pay_period).exists?
      blockers << PayrollLiabilityPaymentGuard::UNRESOLVED_PROOF_MESSAGE
    end
    blockers << "Only a committed, active payroll can be reversed" unless pay_period.committed? && !pay_period.voided? && pay_period.superseded_by_id.nil?
    blockers << "Copied or promoted history must use the historical correction workflow" if pay_period.training_baseline? || pay_period.promotion_source_pay_period_id.present?
    employee_items.each do |item|
      if (pending = TimeTracking::PaymentCancellationBridge.resolution_blocker_for(item))
        blockers << "#{item.employee_full_name}: #{pending}"
      end
      # p2.33: a paycheck already financially reversed is out of this
      # payroll's money, so its old deposit can't block the rest.
      if item.payroll_reversed_at.present? || !item.net_pay.to_d.positive?
        nil
      elsif item.effective_payment_delivery_method == "direct_deposit"
        blockers.concat(Array(direct_deposit_blocker(item)))
      elsif !pay_period.voided? && pay_date_passed? && (switched_on = paper_switch_date(item)) && switched_on > earliest_pay_date
        # p2.33: switching to paper after payday doesn't unsend the deposit.
        # A switch made by the pay date, with its check not issued, still
        # reopens: the check is the payment.
        blockers << "#{item.employee_full_name}: this payment was a direct deposit until it was changed to a paper check " \
          "after the pay date had passed, so the deposit counts as sent and this payroll can't be undone"
      end
      delivered = item.check_events.where(check_number: item.check_number, event_type: "delivered").exists?
      reconciled = item.check_reconciliation_events.where(check_number: item.check_number).order(:created_at, :id).last
      # p5.04: a delivered detached AIRE check stopped at the bank (active
      # whole-payroll proof) is reversed with the payroll; clearing never is.
      if delivered && Timekeeping::Retirement::DetachedInstrumentRetirementPolicy.delivered_check_retired?(item)
        delivered = false
        bank_proof_backed_ids << item.id
      end
      if delivered || reconciled&.event_type.in?(%w[cleared replacement_required])
        blockers << "Employee check #{item.check_number} has issued or clearing evidence; use the paid-check correction workflow"
      end
    end
    # p5.04: the period-wide detached check is for whole-payroll voids only;
    # a single-paycheck reversal is held by its own paycheck's void authority.
    unless @single_paycheck
      blockers.concat(Timekeeping::Retirement::DetachedInstrumentRetirementPolicy.whole_payroll_void_blockers(pay_period, employee_items))
    end
    # p2.33: a correction is voided only while it is the last change to each
    # person's year (shown in the preview, and checked again under the lock).
    unless reopen || @single_paycheck
      blockers.concat(CorrectionVoidLastChange.new(pay_period: pay_period, items: employee_items,
        suggest_next_step: @suggest_void_order).messages)
    end
    other_payments.each do |payment|
      next if released_bookkeeping_only?(payment)

      reconciled = payment.check_reconciliation_events.where(check_number: payment.check_number).order(:created_at, :id).last
      if payment.paid_at.present? || reconciled&.event_type.in?(%w[cleared replacement_required])
        blockers << "Payment #{payment.check_number || payment.id} to #{payment.payable_to} has payment or clearing evidence"
      end
      if payment.payment_method != "check"
        blockers << "Payment #{payment.id} uses #{payment.payment_method}; external payment reversal is not supported"
      end
      period_ids = payment.payroll_liability_check_allocations.joins(payroll_liability_entry: :payroll_liability_posting)
        .pluck("payroll_liability_postings.pay_period_id").uniq
      if period_ids.any? { |id| id != pay_period.id } || (payment.pay_period_id.present? && payment.pay_period_id != pay_period.id)
        blockers << "Payment #{payment.check_number || payment.id} covers another payroll; reconcile it separately"
      end
    end
    blockers << "This payroll has recorded paid or submitted tax filing evidence or an unresolved filing exception; use the filing correction workflow" if filing_evidence?
    later_ids = later_committed_runs.distinct.order(:id).pluck(:id)
    # A whole-payroll void of an original is refused while a committed
    # supplemental still pays its workers. A supplemental itself, a single
    # paycheck reversal (held by its own check) and reopen (below) are not.
    if !reopen && !@single_paycheck && !pay_period.supplemental? &&
        pay_period.supplemental_pay_periods.reportable_committed.where(company_id: pay_period.company_id).exists?
      blockers << SUPPLEMENTAL_VOID_BLOCKER
    end
    if reopen
      if pay_period.time_tracking_imports.where(status: "applied").any?(&:finalized_batch?) ||
          TimeTrackingEntryAllocation.where(payroll_item_id: employee_items.map(&:id)).exists? ||
          TimeTrackingManualAllocation.where(payroll_item_id: employee_items.map(&:id)).exists?
        blockers << "This payroll has linked time-source processing evidence; use a reviewed source correction"
      end
      blockers << "A later payroll for these employees is committed; review dependent totals before reopening" if later_ids.any?
      blockers << "This payroll has supplemental paycheck corrections; use the reviewed correction workflow" if pay_period.supplemental_pay_periods.exists? || employee_items.any?(&:correction_entry?)
    end
    {
      eligible: blockers.empty?, blockers: blockers.uniq, requires_unpaid_acknowledgement: true,
      later_committed_run_ids: later_ids,
      # p5.04: delivered checks accepted on active bank stop-payment proof
      # rather than as unissued, for a separate operator acknowledgement.
      bank_proof_backed_payroll_item_ids: bank_proof_backed_ids,
      employee_checks: employee_items.filter_map do |item|
        next unless item.check_number.present? || item.net_pay.to_d.positive?
        { id: item.id, check_number: item.check_number, payee: item.employee_full_name,
          amount: item.net_pay.to_f, status: item.check_status, already_voided: item.voided?,
          bank_proof_backed: bank_proof_backed_ids.include?(item.id) }
      end,
      other_payments: other_payments.map do |payment|
        { id: payment.id, check_number: payment.check_number, payee: payment.payable_to,
          amount: payment.amount.to_f, status: payment.check_status, already_voided: payment.voided? }
      end
    }
  end

  def ensure_eligible!(reopen: false)
    @result = call(reopen: reopen)
    raise PayPeriodCorrectionService::InvalidStateError, result[:blockers].join(". ") unless result[:eligible]
    @eligible_for_retirement = true
    self
  end

  def later_committed_runs
    PayPeriod.reportable_committed.where(company_id: pay_period.company_id)
      .where.not(id: pay_period.id)
      .where(<<~SQL.squish, date: pay_period.pay_date, committed_at: pay_period.committed_at, id: pay_period.id)
        pay_periods.pay_date > :date OR (pay_periods.pay_date = :date AND
          (pay_periods.committed_at > :committed_at OR
            ((pay_periods.committed_at IS NULL OR CAST(:committed_at AS timestamp) IS NULL OR
              pay_periods.committed_at = :committed_at) AND pay_periods.id > :id)))
      SQL
      .joins(:payroll_items).where(payroll_items: { employee_id: live_employee_ids })
  end

  # p2.33: a paycheck already financially reversed no longer depends on, or
  # is depended on by, later pay.
  def live_employee_ids
    employee_items.select { |item| item.payroll_reversed_at.nil? }.map(&:employee_id)
  end

  def retirement_payment_ids
    unless @locked && @eligible_for_retirement
      raise PayPeriodCorrectionService::InvalidStateError, "Retirement requires a locked, successful payment preflight"
    end

    other_payments.reject(&:voided?).map(&:id)
  end

  def retire!(actor:, reason:)
    # p5.04: the stop payments a whole-payroll void relies on, read again at
    # the void itself on the actual Guam business date: every detached
    # paycheck (voided ones too) and every earlier check a reissue replaced.
    # A stop that lapsed at Guam midnight since the preflight rolls it back.
    unless @single_paycheck
      lapsed = Timekeeping::Retirement::DetachedInstrumentRetirementPolicy.whole_payroll_void_blockers(pay_period, employee_items)
      raise PayPeriodCorrectionService::InvalidStateError, lapsed.join(". ") if lapsed.any?
    end
    employee_items.each do |item|
      next if item.voided? || item.check_number.blank?
      item.void!(user: actor, reason: reason, payroll_obligation_retained: false)
    end
    other_payments.each do |payment|
      next if payment.voided?
      payment.void!(reason: reason)
      AuditLog.record!(user: actor, company_id: pay_period.company_id,
        action: "void_non_employee_check", record_type: "NonEmployeeCheck", record_id: payment.id,
        metadata: { reason: reason, pay_period_id: pay_period.id, voided_at: payment.voided_at })
    end
  end

  private

  # The app never sends a deposit; staff send them at the bank. So a whole
  # payroll can be reopened or voided through its pay date while no transfer is
  # confirmed: whoever does it must confirm that every payment listed is unpaid
  # (AdminOverrideService). After the pay date the money has normally gone out,
  # so an unconfirmed deposit counts as sent. A payroll already voided was
  # confirmed unpaid then, so its date no longer matters. Hours linked to a time source stay
  # blocked, because that source has no way to hear that a deposit was undone.
  def direct_deposit_blocker(item)
    name = item.employee_full_name
    if @single_paycheck || time_source_linked?(item)
      "#{name}: direct-deposit reversal is not supported; verify the external payment first"
    elsif item.direct_deposit_payment_confirmation
      "#{name}: the direct deposit is recorded as sent, so this payroll can't be undone"
    elsif !pay_period.voided? && pay_date_passed?
      "#{name}: the pay date has passed, so the direct deposit counts as sent and this payroll can't be undone"
    end
  end

  # Correcting a pay date doesn't unsend deposits already made for the date it
  # replaced, so the earliest date this payroll ever had is the cutoff. Each
  # correction's append-only liability posting keeps the date it replaced.
  def pay_date_passed?
    return @pay_date_passed if defined?(@pay_date_passed)

    replaced = pay_period.payroll_liability_postings.where(posting_type: "replacement").filter_map do |posting|
      posting.metadata["old_pay_date"].presence&.then { |date| Date.iso8601(date) }
    end
    @pay_date_passed = PayrollBusinessClock.today > earliest_pay_date
  end

  def earliest_pay_date
    @earliest_pay_date ||= begin
      replaced = pay_period.payroll_liability_postings.where(posting_type: "replacement").filter_map do |posting|
        posting.metadata["old_pay_date"].presence&.then { |date| Date.iso8601(date) }
      end
      [ pay_period.pay_date, *replaced ].min
    end
  end

  # The Guam date of the latest change of this committed direct deposit to a
  # paper check (PayrollPaymentMethodService#change_committed!). New changes
  # mark the check assignment; every change, old ones too, has written this
  # audit entry in the same transaction.
  def paper_switch_date(item)
    marked = item.check_events.where(event_type: "assigned")
      .where("check_events.details ->> 'payment_delivery_change' = 'true'").maximum(:created_at)
    audited = AuditLog.where(company_id: item.company_id, action: "payroll_item#payment_delivery_method_changed",
      record_type: "PayrollItem", record_id: item.id)
      .where("audit_logs.metadata ->> 'from' = 'direct_deposit' AND audit_logs.metadata ->> 'to' = 'paper_check' " \
        "AND audit_logs.metadata ->> 'committed' = 'true'").maximum(:created_at)
    time = [ marked, audited ].compact.max
    time && PayrollBusinessClock.date_for(time)
  end

  def time_source_linked?(item)
    item.time_tracking_entry_allocations.exists? || item.time_tracking_manual_allocations.exists? ||
      TimeTracking::FinancialCorrectionService.links_for(item).any?
  end

  def released_bookkeeping_only?(payment)
    return false unless payment.voided?

    applications = payment.remittance_settlement_applications
    applications.exists? &&
      !applications.where.not(state: "released", released_reason: "bookkeeping_reallocation").exists? &&
      !payment.check_reconciliation_events.exists? && !payment.recorded_delivery_evidence?
  end

  def filing_evidence?
    date = pay_period.pay_date
    quarter = (date.month - 1) / 3 + 1
    # An exception leaves filing or payment unresolved until staff reconcile it.
    Form500Filing.where(pay_period_id: pay_period.id, status: %w[paid filed exception]).exists? ||
      PayrollFilingRecord.where(company_id: pay_period.company_id, tax_year: date.year)
        .where("quarter = ? OR quarter IS NULL", quarter).exists? ||
      QuarterlyComplianceTask.joins(:quarterly_compliance_packet)
        .where(quarterly_compliance_packets: { company_id: pay_period.company_id, year: date.year, quarter: quarter })
        .where("quarterly_compliance_tasks.paid_at IS NOT NULL OR quarterly_compliance_tasks.filed_at IS NOT NULL").exists?
  end
end
