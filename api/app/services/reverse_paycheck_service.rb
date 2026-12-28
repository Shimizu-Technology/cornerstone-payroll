# frozen_string_literal: true

# Explicit accounting reversal, independent of retiring a payment instrument.
# Connected source corrections continue through their reviewed correction flow.
class ReversePaycheckService
  # Every saved source that can become a tax, deduction, contribution or loan
  # obligation. A nonzero value means a shared payment may settle part of it.
  LIABILITY_FIELDS = %i[
    withholding_tax additional_withholding social_security_tax medicare_tax additional_medicare_tax
    employer_social_security_tax employer_medicare_tax retirement_payment roth_retirement_payment
    employer_retirement_match employer_roth_retirement_match insurance_payment loan_payment loan_deduction
    total_deductions
  ].freeze
  ADDITION_TREATMENTS = %w[taxable_addition non_taxable_addition].freeze

  def self.call(payroll_item:, actor:, reason:, expected_check_number: CheckActionReview::UNSPECIFIED)
    new(payroll_item, actor, reason, expected_check_number).call
  end

  def initialize(item, actor, reason, expected_check_number)
    @item, @actor, @reason = item, actor, reason.to_s.strip
    @expected_check_number = expected_check_number
  end

  def call
    raise ArgumentError, "Reversal reason is required (minimum 10 characters)" if reason.length < 10

    TimeTracking::PaymentCancellationBridge.with_item_lock(item.id) do
      ApplicationRecord.transaction do
        # Organization FOR SHARE first, then Company, as a whole-run void takes
        # them (docs/certified-payroll/CALCULATION_DESIGN.md §5.4).
        unlocked = Company.find(item.company_id)
        company = ModuleSwitch.with_open_locks(unlocked, [ ModuleSwitch::CERTIFIED_PAYROLL_KEY ], organization_lock: "FOR SHARE",
          lock_organization: unlocked.organization_id.present?) { |locked| locked.fetch(:company) }
        period = PayPeriod.lock.find(item.pay_period_id)
        item.lock!
        CheckActionReview.verify!(item, @expected_check_number)
        raise ArgumentError, "This paycheck has already been reversed" unless item.payroll_included?
        raise ArgumentError, "Only a committed paycheck can be reversed" unless period.committed?
        CertifiedPayroll::FinalGate.new(pay_period: period, error_class: ArgumentError).require_switch_for_certified_pay!(
          employee_ids: [ item.employee_id ],
          message: "Turn certified payroll back on to reverse this paycheck; its certified pay must stay on record with the switch on."
        )
        raise ArgumentError, "Review the linked source accounting correction before reversing this paycheck" if item.source_accounting_correction_linked?
        raise ArgumentError, "Review the duplicate check reconciliation before reversing this paycheck" if item.duplicate_check_linked?
        if item.correction_entry? || item.correction_payroll_items.joins(:pay_period).merge(PayPeriod.reportable_committed).exists?
          raise ArgumentError, "This paycheck has supplemental corrections; use the reviewed payroll correction workflow"
        end
        if item.time_tracking_entry_allocations.exists? || item.time_tracking_manual_allocations.exists? || item.time_tracking_financial_correction_links.exists?
          raise ArgumentError, "This paycheck reserves connected source hours; use the reviewed source correction workflow"
        end
        # Employee payment evidence belongs to this paycheck. Filing evidence
        # still applies to the entire period. A shared liability or payee
        # payment blocks unless this paycheck provably contributes nothing it
        # could settle.
        payments = PayrollRevisionPaymentPreflight.new(pay_period: period, lock: true, payroll_item: item).ensure_eligible!
        active_payments = payments.other_payments.reject(&:voided?)
        item_liability_free = liability_free?
        if active_payments.any? && (!item_liability_free || active_payments.any? { |payment| allocated_to_item_or_unattributed?(payment) })
          raise ArgumentError, "This payroll has shared liability payments; reconcile them before reversing one paycheck"
        end
        PayrollLiabilityPaymentGuard.ensure_clear!(pay_period: period,
          error_class: ArgumentError, action: "reversing this paycheck", retirement_preflight: payments)

        # Under a native_active period ownership fence a prior-period reversal
        # is late legacy work (p4.02, #893). After every row lock above, so
        # the guard's advisory locks come last.
        reverse_under_cutover_guard!(company, period) do
          year = period.pay_date.year
          employee_ytd = EmployeeYtdTotal.lock.find_by(employee_id: item.employee_id, year: year)
          company_ytd = CompanyYtdTotal.lock.find_by(company: company, year: year)
          unless employee_ytd && company_ytd && item.legacy_disposition.nil?
            raise ArgumentError, "Review the historical payroll and YTD ledgers before reversing this paycheck"
          end
          # Capture legacy liabilities before recording the item offset. Period
          # reversal later reverses both the original posting and this offset.
          # A liability-free paycheck in a legacy-unposted period has nothing to
          # offset; capturing would post the other paychecks' historical (often
          # already paid) obligations for the first time, so the period stays
          # unposted. A later capture omits this reversed paycheck.
          unless item_liability_free && !period.payroll_liability_postings.exists?
            PayrollLiabilityPostingService.post!(pay_period: period, actor: actor) unless period.payroll_liability_postings.exists?
            reverse_liabilities!(period)
          end
          item.void!(user: actor, reason: reason, payroll_obligation_retained: false) if item.check_number.present? && !item.voided?
          employee_ytd.subtract_payroll_item!(item)
          company_ytd.subtract_payroll_item!(item)
          LoanTransaction.payments.where(payroll_item_id: item.id, source: "payroll").order(:employee_loan_id, :id).each do |payment|
            payment.employee_loan.reverse_payroll_payment!(payment, actor: actor, reason: reason)
          end
          item.update!(payroll_reversed_at: Time.current, payroll_reversed_by_id: actor.id, payroll_reversal_reason: reason)
          PayrollYtdSnapshotRefresh.call(pay_period: period, employee_ids: [ item.employee_id ])
          AuditLog.record!(user: actor, company_id: company.id, action: "payroll_item#reversed",
            record_type: "PayrollItem", record_id: item.id, subject_name: item.employee_full_name,
            metadata: { reason: reason, pay_period_id: period.id, gross_pay: item.gross_pay, net_pay: item.net_pay })
          item
        end
      end
    end
  rescue PayPeriodCorrectionService::CorrectionError => e
    raise ArgumentError, e.message
  end

  private

  attr_reader :item, :actor, :reason

  # Organization and Company are already held from the top of #call; this
  # only marks them for the guard.
  def reverse_under_cutover_guard!(company, period, &)
    Timekeeping::Cutover::LiveLegacyWork.with_company_lock(company) { cutover_guard(company, period, &) }
  end

  def cutover_guard(company, period, &)
    Timekeeping::Cutover::LiveLegacyWork.call(company: company, period: period, action_type: "cancellation",
      obligation_key: "payroll_item:#{item.id}", key_parts: [ item.id, "paycheck_reversal" ], payment_key_parts: [ item.id, "paycheck" ],
      evidence_sha256: Timekeeping::Cutover::LiveLegacyWork.digest({ "payroll_item_id" => item.id, "reason_sha256" => Digest::SHA256.hexdigest(reason) }),
      outcome: lambda { |reversed|
        { "status" => "cancelled", "payroll_item_id" => reversed.id, "pay_period_id" => period.id, "result_code" => "cancelled_in_full" }
      },
      replay: ->(_outcome) { item.reload }, prior_only: true, &)
  end

  # True only when the paycheck has no liability source at all. Anything that
  # cannot be shown to be zero (including an unexplained gross/net difference)
  # counts as a contribution, so the shared-payment guard fails closed.
  def liability_free?
    item.gross_pay.to_d == item.net_pay.to_d &&
      LIABILITY_FIELDS.none? { |field| item.public_send(field).to_d.nonzero? } &&
      item.named_loan_payments.to_h.values.all? { |amount| zero_amount?(amount) } &&
      Array(item.custom_deductions).empty? &&
      Array(item.payroll_adjustments).all? { |row| row.is_a?(Hash) && ADDITION_TREATMENTS.include?(row["treatment"].to_s) } &&
      item.payroll_item_deductions.none? { |row| row.amount.to_d.nonzero? } &&
      item.payroll_item_field_entries.none? { |row| row.kind != "addition" && row.amount.to_d.nonzero? } &&
      !item.loan_transactions.exists? &&
      !item.payroll_liability_entries.exists?
  end

  def zero_amount?(value)
    (value.is_a?(Numeric) || value.is_a?(String)) && BigDecimal(value.to_s).zero?
  rescue ArgumentError
    false
  end

  # A payment reserving this paycheck's journal entries, or entries without a
  # paycheck, may settle this paycheck's share; treat it as related.
  def allocated_to_item_or_unattributed?(payment)
    payment.payroll_liability_check_allocations.joins(:payroll_liability_entry)
      .where(payroll_liability_entries: { payroll_item_id: [ item.id, nil ] }).exists?
  end

  def reverse_liabilities!(period)
    # A legacy demo period never posted liabilities, so there is nothing to reverse.
    return if period.company.legacy_demo?

    entries = period.payroll_liability_postings.joins(:entries)
      .where(payroll_liability_entries: { payroll_item_id: item.id })

    posting = PayrollLiabilityPosting.create!(company: period.company, pay_period: period,
      posting_type: "paycheck_reversal", liability_date: period.pay_date, posted_at: Time.current,
      posted_by: actor, reason: reason, idempotency_key: "payroll-item:#{item.id}:reverse",
      metadata: { payroll_item_id: item.id })
    # Net every existing journal entry, including prior pay-date restatements.
    components = PayrollLiabilityEntry.where(payroll_liability_posting_id: entries.select(:id), payroll_item_id: item.id).order(:id).group_by(&:component_key)
    rows = components.values.filter_map do |component_entries|
      amount = -component_entries.sum(&:amount)
      next if amount.zero?

      entry = component_entries.last
      entry.attributes.except("id", "created_at", "updated_at").merge(
        "payroll_liability_posting_id" => posting.id, "amount" => amount,
        "metadata" => entry.metadata.except("reverses_entry_id").merge("reverses_entry_ids" => component_entries.map(&:id)),
        "created_at" => Time.current, "updated_at" => Time.current
      )
    end
    PayrollLiabilityEntry.insert_all!(rows) if rows.any?
  end
end
