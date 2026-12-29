# frozen_string_literal: true

# Reserves immutable payroll-liability journal entries for one outgoing
# payment. A reservation becomes a paid settlement only when the payment is
# explicitly marked paid; voiding or deleting a draft payment releases it.
class PayrollLiabilityCheckAllocationService
  class Error < StandardError; end
  # The selected tax has less left to pay than the payment.
  class InsufficientBalanceError < Error; end

  def self.allocate!(**options, &block)
    new(**options).allocate!(&block)
  end

  # exact_amounts ({ entry_id => amount }) reserves those amounts as they are,
  # for a payment that takes over another one's reservation.
  # linking_old_payment: the first link of a check made before its payroll's
  # taxes were tracked (PayrollLiabilityOldFitCheckLink), which may already be
  # paid; a paid payment's links still never change once made.
  def initialize(non_employee_check:, entry_ids:, line_amounts: nil, exact_amounts: nil, recording_remittance: false, linking_old_payment: false)
    @non_employee_check = non_employee_check
    @linking_old_payment = linking_old_payment
    @line_amounts = line_amounts
    @exact_amounts = exact_amounts
    @recording_remittance = recording_remittance
    @entry_ids = Array(entry_ids).map { |id| Integer(id) }.uniq
  rescue ArgumentError, TypeError
    raise Error, "Liability selections are invalid"
  end

  def allocate!
    NonEmployeeCheck.transaction do
      Company.lock.find(non_employee_check.company_id)
      payment = NonEmployeeCheck.lock.find(non_employee_check.id)
      raise Error, "A voided payment cannot reserve liabilities" if payment.voided?
      raise Error, "A paid payment cannot change its liability allocation" if payment.paid_at.present? && !@linking_old_payment
      raise Error, "Select at least one payroll liability" if entry_ids.empty?
      raise Error, "This payment already has liability allocations" if payment.payroll_liability_check_allocations.exists?

      lock_selected_pay_periods!(payment.company_id)
      entries = active_entries.includes(:payroll_liability_posting).lock
        .where(id: entry_ids, company_id: payment.company_id).order(:id).to_a
      raise Error, "One or more selected liabilities are unavailable" unless entries.length == entry_ids.length

      refuse_unresolved_proof!(payment.company_id, entries) unless @recording_remittance

      authorities = entries.map(&:authority).uniq
      raise Error, "One payment can cover only one recipient" unless authorities.one?
      validate_payment_recipient!(payment, authorities.first)

      amount = payment.amount.to_d.round(2)
      if @line_amounts
        plan = self.class.plan_lines(entries, @line_amounts, company_id: payment.company_id)
        raise Error, "Unable to allocate the full payment" unless plan.values.sum == amount

        insert_allocations!(payment, plan, "recorded_proof_lines")
        next payment.reload
      end

      available = available_amount(entries, payment.company_id)
      raise InsufficientBalanceError, "Selected liabilities have no unreserved balance" unless available.positive?
      if amount > available
        raise InsufficientBalanceError, "Payment exceeds the selected unreserved liability of #{format('%.2f', available)}"
      end

      if @exact_amounts
        reserve_exact!(payment, entries, amount)
      else
        create_allocations!(payment, entries, amount)
      end
      yield payment if block_given?
      payment.reload
    end
  end

  private

  attr_reader :non_employee_check, :entry_ids

  def refuse_unresolved_proof!(company_id, entries)
    unsettled = RemittanceSettlement.current.unapplied.where(company_id:)
    allocations = PayrollLiabilityCheckAllocation.where(company_id:, payroll_liability_entry_id: entries.map(&:id))
    fit_period_ids = entries.filter_map do |entry|
      entry.payroll_liability_posting.pay_period_id if entry.category == RemittanceSettlements::FitCheckStatus::FIT_CATEGORY
    end
    payment_ids = NonEmployeeCheck.where(company_id:, id: allocations.select(:non_employee_check_id))
      .or(NonEmployeeCheck.where(company_id:, auto_generated_type: "fit_deposit", pay_period_id: fit_period_ids))
      .select(:id)
    unresolved = unsettled.naming_payments(payment_ids)
    entries.group_by { |entry| [ entry.authority, entry.payroll_liability_posting.pay_period_id, entry.category ] }.each_key do |authority, period_id, category|
      unresolved = unresolved.or(unsettled.where(authority:)
        .where("intended_allocation @> ?::jsonb", [ { pay_period_id: period_id, category: } ].to_json))
    end
    if unresolved.exists?
      raise Error, "Recorded remittance proof is unresolved. Apply, correct or withdraw it in the Liability Center before preparing another payment."
    end
  end

  def active_entries
    reversed_source_ids = PayrollLiabilityPosting.reversals.select(:source_posting_id)
    PayrollLiabilityEntry.joins(:payroll_liability_posting)
      .merge(PayrollLiabilityPosting.source_postings.where.not(id: reversed_source_ids))
  end

  def lock_selected_pay_periods!(company_id)
    pay_period_ids = PayrollLiabilityEntry.joins(:payroll_liability_posting)
      .where(id: entry_ids, company_id:)
      .distinct
      .pluck("payroll_liability_postings.pay_period_id")
    PayPeriod.where(id: pay_period_ids, company_id:).order(:id).lock.load
  end

  def available_amount(entries, company_id)
    liability = entries.sum { |entry| entry.amount.to_d }
    reserved = PayrollLiabilityCheckAllocation
      .joins(:non_employee_check)
      .where(company_id:, payroll_liability_entry_id: entries.map(&:id))
      .where(non_employee_checks: { voided: false })
      .sum(:amount).to_d
    (liability - reserved).round(2)
  end

  def validate_payment_recipient!(payment, authority)
    expected = authority == PayrollLiabilityPostingService::GUAM_DRT ? "Treasurer of Guam" : authority
    return if payment.payable_to.to_s.squish.casecmp?(expected.squish)

    raise Error, "Payment recipient must be #{expected} for the selected payroll liabilities"
  end

  def reserve_exact!(payment, entries, requested)
    reserved = reserved_by_entry(payment, entries)
    raise Error, "Unable to allocate the full payment" unless @exact_amounts.keys.sort == entry_ids.sort && @exact_amounts.values.sum == requested

    if entries.any? { |entry| @exact_amounts.fetch(entry.id) > entry.amount.to_d - reserved.fetch(entry.id, 0).to_d }
      raise Error, "One or more of these tax amounts is already on another payment"
    end

    insert_allocations!(payment, @exact_amounts, "exact_replacement")
  end

  def reserved_by_entry(payment, entries)
    PayrollLiabilityCheckAllocation
      .joins(:non_employee_check)
      .where(company_id: payment.company_id, payroll_liability_entry_id: entries.map(&:id))
      .where(non_employee_checks: { voided: false })
      .group(:payroll_liability_entry_id)
      .sum(:amount)
  end

  def create_allocations!(payment, entries, requested)
    plan = self.class.distribute(entries, requested, reserved_by_entry(payment, entries))
    raise Error, "Unable to allocate the full payment" unless plan.values.sum == requested

    insert_allocations!(payment, plan, "oldest_selected_entry_first")
  end

  def insert_allocations!(payment, plan, strategy)
    now = Time.current
    rows = plan.map do |entry_id, amount|
      {
        company_id: payment.company_id,
        non_employee_check_id: payment.id,
        payroll_liability_entry_id: entry_id,
        amount:,
        metadata: { "allocation_strategy" => strategy },
        created_at: now,
        updated_at: now
      }
    end
    PayrollLiabilityCheckAllocation.insert_all!(rows)
  end

  # Build under the caller's company lock. A credit on one line can't use up
  # available funds on a different period or category.
  def self.plan_lines(entries, line_amounts, company_id:, excluding_payment_id: nil)
    reserved = PayrollLiabilityCheckAllocation.joins(:non_employee_check)
      .where(company_id:, payroll_liability_entry_id: entries.map(&:id), non_employee_checks: { voided: false })
    reserved = reserved.where.not(non_employee_check_id: excluding_payment_id) if excluding_payment_id
    reserved = reserved.group(:payroll_liability_entry_id).sum(:amount)

    entries.group_by { |entry| [ entry.payroll_liability_posting.pay_period_id, entry.category ] }
      .each_with_object({}) do |(line, line_entries), result|
        next unless line_amounts.key?(line)

        available = line_entries.sum { |entry| entry.amount - reserved.fetch(entry.id, 0) }
        requested = [ line_amounts.fetch(line), available ].min
        result.merge!(distribute(line_entries, requested, reserved)) if requested.positive?
      end
  end

  def self.distribute(entries, requested, reserved)
    remaining = requested
    entries.sort_by { |entry| [ entry.payroll_liability_posting.liability_date, entry.id ] }.each_with_object({}) do |entry, plan|
      break plan if remaining.zero?

      next unless entry.amount.positive?

      open_amount = entry.amount.to_d - reserved.fetch(entry.id, 0).to_d
      next unless open_amount.positive?

      allocated = [ open_amount, remaining ].min
      plan[entry.id] = allocated
      remaining -= allocated
    end
  end
end
