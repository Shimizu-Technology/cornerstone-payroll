# frozen_string_literal: true

# Payrolls from before tax tracking (ending before
# CheckCatchUps::FitLinks::START_PPE, June 30, 2026) made their
# federal income tax check with no link to Taxes owed. When such a payroll's
# taxes are posted later (PayrollLiabilityBackfillService, or a corrected pay
# date), that tax would show as owed again although the check paid it. Inside
# the posting's transaction, this links the payroll's one unlinked, unvoided
# federal income tax check when its payee, amount and payroll match the posted
# tax exactly; otherwise it refuses the posting and names the check to look
# at. A corrected pay date is never blocked by it: the caller leaves the taxes
# as they were instead (restate_for_pay_date!). It never makes, voids or
# changes a check: it only adds the link.
class PayrollLiabilityOldFitCheckLink
  class Refused < PayrollLiabilityPostingService::InvalidStateError; end

  PAYEE = "Treasurer of Guam"
  CATEGORY = RemittanceSettlements::FitCheckStatus::FIT_CATEGORY

  def self.call!(posting:)
    new(posting).call!
  end

  # A payroll's Guam income tax checks that aren't voided or replaced: the
  # one the app made with it (or a lost-check replacement, which keeps its
  # type), and any tax deposit check made out to the Treasurer of Guam that
  # staff recorded by hand.
  def self.fit_checks(company_id:, pay_period_ids:)
    guam_income_tax_checks(company_id: company_id).where(pay_period_id: pay_period_ids)
  end

  # The same checks for any payroll.
  def self.guam_income_tax_checks(company_id:)
    scope = NonEmployeeCheck.active.where(company_id: company_id)
    scope.where(auto_generated_type: NonEmployeeCheck::AUTO_GENERATED_TYPES.fetch(:fit_deposit))
      .or(scope.where(check_type: "tax_deposit")
        .where("BTRIM(REGEXP_REPLACE(LOWER(payable_to), '[[:space:]]+', ' ', 'g')) = ?", PAYEE.downcase))
  end

  def self.old_payroll?(period)
    period.end_date < CheckCatchUps::FitLinks::START_PPE
  end

  def initialize(posting)
    @posting = posting
    @period = posting.pay_period
  end

  def call!
    return unless self.class.old_payroll?(period)

    checks = unlinked_checks
    return if checks.empty?

    entries = posting.entries.where(authority: PayrollLiabilityPostingService::GUAM_DRT, category: CATEGORY).order(:id).to_a
    withheld = entries.sum { |entry| entry.amount.to_d }.round(2)
    if checks.size > 1
      refuse!("it has #{checks.size} federal income tax checks (#{checks.map { |check| describe(check) }.join('; ')}), and only one can be linked")
    end

    check = checks.first
    refuse!("its federal income tax check (#{describe(check)}) is made out to #{check.payable_to}, not #{PAYEE}") unless check.payable_to.to_s.squish.casecmp?(PAYEE)
    unless check.amount.to_d.round(2) == withheld && withheld.positive?
      refuse!("its federal income tax check (#{describe(check)}) doesn't match the #{money(withheld)} withheld")
    end
    # A catch-up records the check as paid from its exact state; a link would
    # change that state and stop the catch-up from being undone.
    refuse!("its federal income tax check (#{describe(check)}) was marked paid in a catch-up") if CheckCatchUp.current.exists?(non_employee_check_id: check.id)

    PayrollLiabilityCheckAllocationService.allocate!(non_employee_check: check, entry_ids: entries.map(&:id), linking_old_payment: true)
  rescue PayrollLiabilityCheckAllocationService::Error => e
    refuse!("its federal income tax check (#{describe(check)}) couldn't be linked: #{e.message}")
  end

  private

  attr_reader :posting, :period

  # The payroll's own federal income tax checks (.fit_checks) that aren't
  # linked to any tax.
  def unlinked_checks
    self.class.fit_checks(company_id: period.company_id, pay_period_ids: period.id)
      .where.not(id: PayrollLiabilityCheckAllocation.where(company_id: period.company_id).select(:non_employee_check_id))
      .order(:id).to_a
  end

  def describe(check)
    label = if check.payment_method.present? && check.payment_method != "check"
      "#{check.payment_method.upcase} payment"
    else
      check.check_number.present? ? "check #{check.check_number}" : "the check with no number yet"
    end
    "#{label} for #{money(check.amount)}"
  end

  def money(amount)
    ActiveSupport::NumberHelper.number_to_currency(amount.to_d)
  end

  def refuse!(problem)
    raise Refused,
      "Taxes for the payroll ending #{period.end_date.strftime('%m/%d/%Y')} weren't posted: #{problem}. " \
      "Look at the check on the Payments & check register. If it paid this tax, leave this payroll off Taxes owed; if it's wrong, fix it and post again."
  end
end
