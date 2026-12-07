# frozen_string_literal: true

# Income tax withholding on supplemental wages (issue #1057): Treas. Reg.
# 31.3402(g)-1 and IRS Pub. 15 section 7, applied to Guam territorial income
# tax through 48 U.S.C. 1421i. PayrollCalculator calls this after the
# standard Worksheet 1A amount and uses its result instead for:
#
#   bonus, commission  the run's method (flat rate or aggregate); flat rate
#                      falls back to aggregate when it isn't allowed
#   adjustment         back pay: always aggregate
#   off_cycle_tips     tips are regular wages, combined with the regular
#                      paycheck (same math as aggregate)
#   regular, final     unchanged unless a bonus crosses the $1M limit
#
# Supplemental wages over the year's threshold are withheld at the
# mandatory rate whatever the method or W-4 says, and that amount is a floor
# overrides can't go below. Each result is saved under SNAPSHOT_KEY in the
# paycheck's tax_rule_snapshot; a historical recalculation (corrective
# paycheck, replaced check) replays the saved inputs.
class SupplementalWithholding
  SNAPSHOT_KEY = "supplemental_withholding"
  VERSION = 1
  SETTING_KEY = "withholding.supplemental_method"
  METHODS = OperatingProfileCatalog::SUPPLEMENTAL_WITHHOLDING_METHODS
  METHOD_PURPOSES = %w[bonus commission].freeze
  BACK_PAY_PURPOSES = %w[adjustment].freeze
  TIPS_PURPOSES = %w[off_cycle_tips].freeze
  REGULAR_PURPOSES = %w[regular final].freeze
  SUPPLEMENTAL_PURPOSES = (METHOD_PURPOSES + BACK_PAY_PURPOSES).freeze
  ELIGIBILITY_PURPOSES = (REGULAR_PURPOSES + TIPS_PURPOSES).freeze
  ACTIVE_STATUSES = %w[calculated approved committed].freeze
  STANDALONE_WARNING = "standalone_may_be_zero"
  # Methods that read another paycheck (or found none to read).
  AGGREGATE_METHODS = %w[aggregate tips_combined standalone].freeze
  # Nothing left for the method once the mandatory part is set aside.
  NO_METHOD_WAGES = %w[mandatory_only zero_wages].freeze
  # Payments withheld without regard to W-4 Step 4(c) extra withholding:
  # the flat rate (Reg. (a)(7)) and the mandatory rate (Reg. (a)(2)).
  NO_STEP_4C_METHODS = (%w[flat_rate] + NO_METHOD_WAGES).freeze

  Result = Data.define(:withholding, :mandatory_withholding, :method_used, :snapshot)

  GUAM_CONFIRMATION = Rails.application.config_for(:supplemental_withholding).fetch(:guam_confirmation).to_h
    .transform_keys(&:to_s).transform_values { |value| value.presence&.to_s }.freeze

  class << self
    # A CPR-71 correction run redoes its voided source run, and a corrective
    # paycheck corrects its original run, so both take that run's purpose.
    def effective_purpose(pay_period)
      return pay_period.run_purpose unless pay_period.run_purpose == "correction"

      original = if pay_period.correction_status == "correction"
        pay_period.source_pay_period
      elsif pay_period.supplemental?
        pay_period.corrects_pay_period
      end
      original ? effective_purpose(original) : pay_period.run_purpose
    end

    def applies_to_run?(pay_period)
      pay_period.regular_cycle? && (SUPPLEMENTAL_PURPOSES + TIPS_PURPOSES).include?(effective_purpose(pay_period))
    end

    def method_run?(pay_period)
      pay_period.regular_cycle? && METHOD_PURPOSES.include?(effective_purpose(pay_period))
    end

    # The method a bonus or commission run uses and where it came from: the
    # run's own override, else the company's setting (company override, firm
    # default, plan, platform) on the period end date, the date the
    # firm-default and company-profile guards check.
    def method_resolution(pay_period)
      if pay_period.supplemental_withholding_method.present?
        return {
          "method" => pay_period.supplemental_withholding_method, "source" => "run",
          "source_label" => "Set on this run", "reason" => pay_period.supplemental_withholding_method_reason,
          "set_by" => pay_period.supplemental_withholding_method_set_by&.name,
          "set_at" => pay_period.supplemental_withholding_method_set_at&.utc&.iso8601
        }
      end

      features = CompanyFeatures.for(pay_period.company, on: pay_period.end_date)
      resolution = features.config_resolver.resolve(SETTING_KEY)
      provenance = resolution.provenance
      if provenance.in?(%i[legacy_pinned adapter])
        options = features.profile.options
        provenance = options.is_a?(Hash) && !options.dig(*OperatingProfileCatalog.fetch(SETTING_KEY).path).nil? ? :client : :platform
      end
      since = features.config_resolver.organization_default&.effective_on if provenance == :firm
      {
        "method" => resolution.value, "source" => provenance.to_s,
        "source_label" => PlatformConfigCatalog.label(provenance), "since" => since&.iso8601
      }
    end

    # Attention note on supplemental runs naming who confirmed the Guam
    # treatment with DRT, or that it still awaits confirmation.
    def guam_confirmation_note
      by, on, reference = GUAM_CONFIRMATION.values_at("confirmed_by", "confirmed_on", "reference")
      if by.present?
        confirmed = { "confirmed" => true, "confirmed_by" => by, "confirmed_on" => on, "reference" => reference }
        return confirmed.merge("message" => "Guam treatment of supplemental withholding confirmed with DRT by #{by}" \
          "#{on.present? ? " on #{on}" : ''}#{reference.present? ? " (#{reference})" : ''}.")
      end

      { "confirmed" => false, "message" => "Guam DRT hasn't confirmed this treatment yet (22% flat, 37% over $1 million, " \
        "aggregate). The CPA should confirm it with DRT before a client's first bonus run; the method can be changed on the run." }
    end

    def snapshot_for(item)
      snapshot = item.tax_rule_snapshot.to_h[SNAPSHOT_KEY]
      snapshot.is_a?(Hash) && snapshot["version"] == VERSION ? snapshot : nil
    end

    # Paychecks whose supplemental inputs changed since calculation, and
    # regular-run bonuses that now cross the $1M limit.
    def stale_items(pay_period)
      changed = with_snapshot(pay_period).select do |item|
        snapshot = snapshot_for(item)
        next false unless snapshot && !item.correction_entry?

        current = new(payroll_item: item, employee: item.employee, pay_period: pay_period).freshness_inputs(snapshot)
        current != saved_freshness(snapshot)
      end
      changed + regular_bonuses_now_crossing(pay_period) + calculated_without_rules(pay_period)
    end

    # Paychecks on a supplemental run calculated before these rules (or an
    # older snapshot version) still carry the annualized amount.
    def calculated_without_rules(pay_period)
      return [] unless applies_to_run?(pay_period)

      pay_period.payroll_items.financially_reportable.where(correction_for_payroll_item_id: nil)
        .where("payroll_items.tax_rule_snapshot ->> 'engine' = 'annual_tax_config_v2'")
        .includes(:employee).order(:id).reject { |item| snapshot_for(item) }
    end

    def regular_bonuses_now_crossing(pay_period)
      return [] unless pay_period.regular_cycle? && REGULAR_PURPOSES.include?(effective_purpose(pay_period))

      config = AnnualTaxConfig.for_year(pay_period.pay_date.year)
      return [] unless config

      pay_period.payroll_items.financially_reportable.where("payroll_items.bonus > 0")
        .where("payroll_items.tax_rule_snapshot ->> 'engine' = 'annual_tax_config_v2'")
        .where.not("payroll_items.tax_rule_snapshot ? :key", key: SNAPSHOT_KEY)
        .where(correction_for_payroll_item_id: nil).includes(:employee).order(:id).select do |item|
        bonus = [ money(item.bonus), money(item.fit_taxable_wages) ].min
        next false unless bonus.positive?

        ytd = new(payroll_item: item, employee: item.employee, pay_period: pay_period).send(:ytd_supplemental_before)
        ytd + bonus > BigDecimal(config.supplemental_mandatory_threshold.to_s)
      end
    end

    # Inputs a calculation read from other paychecks. Approval and commit
    # recompute them and require recalculation when one changed.
    def saved_freshness(snapshot)
      saved = {}
      saved["ytd_supplemental_before"] = snapshot["ytd_supplemental_before"] unless snapshot["classification"] == "regular_tips"
      saved["eligible"] = snapshot.dig("eligibility", "eligible") if snapshot.key?("eligibility")
      saved["aggregate"] = snapshot["aggregate"]&.except("total_wages", "total_tax") if snapshot["method_used"].in?(AGGREGATE_METHODS)
      saved["method"] = snapshot["requested_method"] if METHOD_PURPOSES.include?(snapshot["run_purpose"])
      saved
    end

    def with_snapshot(pay_period)
      pay_period.payroll_items.financially_reportable.where("payroll_items.tax_rule_snapshot ? :key", key: SNAPSHOT_KEY)
        .includes(:employee).order(:id)
    end

    # Supplemental payments taxed on their own whose final withholding
    # (after any override or adjustment) is $0: approval needs a review.
    def standalone_items(pay_period)
      with_snapshot(pay_period).select do |item|
        snapshot = snapshot_for(item)
        snapshot && snapshot["method_used"] == "standalone" && snapshot["classification"] == "supplemental" &&
          !item.correction_entry? && item.withholding_tax.to_d.zero?
      end
    end

    # Plain-language lines for Calculate and the paycheck detail.
    def explanation(snapshot, override: nil)
      return [] unless snapshot

      lines = []
      flat_rate = percent(snapshot["flat_rate"])
      method_wages = money_text(snapshot["method_wages"])
      method_withholding = money_text(snapshot["method_withholding"])
      aggregate = snapshot["aggregate"]
      case snapshot["method_used"]
      when "flat_rate"
        evidence = snapshot.dig("eligibility", "pay_date")
        lines << "Flat #{flat_rate} of #{method_wages} = #{method_withholding}." +
          (evidence ? " Eligible: income tax withheld from regular pay on #{evidence}." : "")
      when "aggregate", "tips_combined"
        prior = BigDecimal(aggregate["prior_supplemental_withheld"].to_s)
        label = snapshot["method_used"] == "tips_combined" ? "Tips combined with regular pay" : "Aggregate"
        less = "less #{money_text(aggregate['regular_withheld'])} already withheld" +
          (prior.positive? ? " and #{money_text(prior)} on earlier supplemental pay" : "")
        lines << "#{label}: #{money_text(aggregate['total_wages'])} (regular pay of #{aggregate['source_pay_date']} + this payment) " \
          "→ #{money_text(aggregate['total_tax'])}, #{less} = #{method_withholding}."
      when "standalone"
        lines << "Taxed on its own as one regular pay period: #{method_wages} → #{method_withholding}."
      when "exempt"
        lines << "No income tax withheld: the employee claimed exempt on Form W-4."
      when "mandatory_only"
        lines << "All of this payment is over the supplemental limit, so only the mandatory rate applies."
      when "zero_wages"
        lines << "No wages subject to income tax withholding on this payment."
      when "regular_combined"
        lines << "Regular withholding on the rest of this paycheck: #{method_wages} → #{method_withholding}."
      end
      case snapshot["fallback_reason"]
      when "flat_rate_not_eligible"
        year = snapshot["tax_year"].to_i
        lines << "Aggregate (flat rate not allowed: no income tax withheld from regular pay in #{year - 1} or #{year})."
      end
      if snapshot["method_used"] == "standalone" && snapshot["classification"] == "supplemental"
        year = snapshot["tax_year"].to_i
        lines << if snapshot["warning"] == STANDALONE_WARNING
          "No regular pay in #{year} to combine with, so it withholds $0. Review the warning or enter an override."
        else
          "No regular pay in #{year} to combine with, so it was taxed on its own."
        end
        if snapshot["requested_method"] == "aggregate" && snapshot.dig("eligibility", "eligible")
          lines << "Flat #{flat_rate} is allowed for this employee (withholding on #{snapshot.dig('eligibility', 'pay_date')}); set it on this run if you want it."
        end
      end
      if BigDecimal(snapshot["mandatory_withholding"].to_s).positive?
        lines << "Mandatory #{percent(snapshot['mandatory_rate'])} on #{money_text(snapshot['mandatory_wages'])} over the " \
          "#{money_text(snapshot['mandatory_threshold'], cents: false)} supplemental limit = #{money_text(snapshot['mandatory_withholding'])}."
      end
      if override.present?
        lines << "Override entered: #{money_text(override)} (method would have withheld #{money_text(snapshot['withholding'])})."
      end
      lines
    end

    def money(value)
      BigDecimal((value.presence || 0).to_s).round(2, BigDecimal::ROUND_HALF_UP)
    end

    private

    def money_text(value, cents: true)
      ActiveSupport::NumberHelper.number_to_currency(BigDecimal(value.to_s), precision: cents ? 2 : 0)
    end

    def percent(rate)
      "#{(BigDecimal(rate.to_s) * 100).to_s('F').sub(/\.0\z/, '')}%"
    end
  end

  # tax_calculator: the paycheck's GuamTaxCalculatorV2 (live or rebuilt from
  # the saved snapshot). historical_snapshot: the saved supplemental
  # snapshot when recalculating a historical paycheck.
  def initialize(payroll_item:, employee:, pay_period:, tax_calculator: nil, withholding_wages: nil,
                 w4_dependent_credit: 0, exempt: false, historical_snapshot: nil, historical: false)
    @payroll_item = payroll_item
    @employee = employee
    @pay_period = pay_period
    @tax_calculator = tax_calculator
    @withholding_wages = withholding_wages.nil? ? nil : self.class.money(withholding_wages)
    @w4_dependent_credit = w4_dependent_credit
    @exempt = exempt == true
    @historical_snapshot = historical_snapshot
    @historical = historical
  end

  # nil: keep the standard amount (the run isn't supplemental and no bonus
  # crosses the threshold, or a historical paycheck saved no supplemental
  # inputs).
  def call
    return replay if @historical_snapshot
    return nil if @historical || payroll_item.correction_entry? || !pay_period.regular_cycle?

    purpose = self.class.effective_purpose(pay_period)
    return regular_mandatory(purpose) if REGULAR_PURPOSES.include?(purpose)
    return nil unless self.class.applies_to_run?(pay_period)

    supplemental(purpose)
  end

  # The inputs a calculation read from other paychecks, recomputed now, in
  # the shape saved_freshness reads from the snapshot.
  def freshness_inputs(snapshot)
    inputs = {}
    inputs["ytd_supplemental_before"] = decimal_text(ytd_supplemental_before) unless snapshot["classification"] == "regular_tips"
    inputs["eligible"] = flat_rate_eligibility.fetch("eligible") if snapshot.key?("eligibility")
    inputs["aggregate"] = aggregate_inputs if snapshot["method_used"].in?(AGGREGATE_METHODS)
    # A method changed on the run or the company after this paycheck was
    # calculated (a partial recalculation can leave it behind).
    inputs["method"] = self.class.method_resolution(pay_period).fetch("method") if METHOD_PURPOSES.include?(snapshot["run_purpose"])
    inputs
  end

  private

  attr_reader :payroll_item, :employee, :pay_period, :tax_calculator, :withholding_wages

  def company
    pay_period.company
  end

  def tax_year
    pay_period.pay_date.year
  end

  def annual_config
    tax_calculator.annual_config
  end

  def flat_rate
    BigDecimal(annual_config.supplemental_flat_rate.to_s)
  end

  def mandatory_rate
    BigDecimal(annual_config.supplemental_mandatory_rate.to_s)
  end

  def threshold
    BigDecimal(annual_config.supplemental_mandatory_threshold.to_s)
  end

  # The bonus counts at its gross amount, capped at the paycheck's
  # withholdable wages; deferrals aren't allocated between regular pay and
  # the bonus on a regular run.
  def regular_mandatory(purpose)
    bonus = [ self.class.money(payroll_item.bonus), withholding_wages ].min
    return nil unless bonus.positive?

    ytd = ytd_supplemental_before
    excess = excess_over(ytd, bonus, threshold)
    return nil unless excess.positive?

    method_wages = withholding_wages - excess
    method_used = method_wages.positive? ? "regular_combined" : "mandatory_only"
    build_result(
      purpose: purpose, classification: "regular", requested_method: "regular", resolution: { "source" => "regular_run" },
      supplemental_wages: bonus, ytd: ytd, excess: excess, method_used: method_used,
      method_wages: method_wages, method_withholding: method_wages.positive? ? standard_withholding(method_wages) : 0.to_d
    )
  end

  def supplemental(purpose)
    tips = TIPS_PURPOSES.include?(purpose)
    supplemental_wages = tips ? 0.to_d : withholding_wages
    ytd = tips ? 0.to_d : ytd_supplemental_before
    excess = excess_over(ytd, supplemental_wages, threshold)
    method_wages = withholding_wages - excess

    resolution, requested = if METHOD_PURPOSES.include?(purpose)
      resolved = self.class.method_resolution(pay_period)
      [ resolved, resolved.fetch("method") ]
    elsif tips
      [ { "source" => "tips_rule", "source_label" => "Tips are regular wages" }, "aggregate" ]
    else
      [ { "source" => "back_pay_rule", "source_label" => "Back pay always uses aggregate" }, "aggregate" ]
    end
    eligibility = METHOD_PURPOSES.include?(purpose) ? flat_rate_eligibility : nil
    aggregate = nil
    fallback_reason = nil
    warning = nil

    if !method_wages.positive?
      method_used = excess.positive? ? "mandatory_only" : "zero_wages"
      method_withholding = 0.to_d
    elsif @exempt
      method_used = "exempt"
      method_withholding = 0.to_d
    elsif requested == "flat_rate" && eligibility.fetch("eligible")
      method_used = "flat_rate"
      method_withholding = self.class.money(method_wages * flat_rate)
    else
      fallback_reason = "flat_rate_not_eligible" if requested == "flat_rate"
      aggregate = aggregate_inputs
      if aggregate
        method_used = tips ? "tips_combined" : "aggregate"
        aggregate, method_withholding = aggregate_withholding(aggregate, method_wages)
      else
        method_used = "standalone"
        method_withholding = standard_withholding(method_wages)
        # Withholds nothing, mandatory part included: Calculate says so.
        warning = STANDALONE_WARNING unless tips || method_withholding.positive? || excess.positive?
      end
    end

    build_result(
      purpose: purpose, classification: tips ? "regular_tips" : "supplemental", requested_method: requested,
      resolution: resolution, supplemental_wages: supplemental_wages, ytd: ytd, excess: excess,
      method_used: method_used, method_wages: method_wages, method_withholding: method_withholding,
      eligibility: eligibility, aggregate: aggregate, fallback_reason: fallback_reason, warning: warning
    )
  end

  # Recompute with the saved method and inputs on the recalculated wages.
  def replay
    saved = @historical_snapshot
    rates = saved.values_at("flat_rate", "mandatory_rate", "mandatory_threshold").map { |value| BigDecimal(value.to_s) }
    supplemental_wages = case saved["classification"]
    when "regular" then [ self.class.money(payroll_item.bonus), withholding_wages ].min
    when "supplemental" then withholding_wages
    else 0.to_d
    end
    ytd = BigDecimal(saved["ytd_supplemental_before"].to_s)
    excess = excess_over(ytd, supplemental_wages, rates[2])
    method_wages = withholding_wages - excess
    aggregate = saved["aggregate"]
    method_used = replay_method(saved, method_wages, excess)
    method_withholding = if !method_wages.positive?
      0.to_d
    else
      case method_used
      when "flat_rate" then self.class.money(method_wages * rates[0])
      when "aggregate", "tips_combined"
        aggregate, amount = aggregate_withholding(aggregate, method_wages)
        amount
      when "exempt", *NO_METHOD_WAGES then 0.to_d
      else standard_withholding(method_wages)
      end
    end
    mandatory = self.class.money(excess * rates[1])
    snapshot = saved.deep_dup.merge(
      "supplemental_wages" => decimal_text(supplemental_wages), "ytd_supplemental_after" => decimal_text(ytd + supplemental_wages),
      "mandatory_wages" => decimal_text(excess), "mandatory_withholding" => decimal_text(mandatory),
      "method_wages" => decimal_text(method_wages), "method_withholding" => decimal_text(method_withholding),
      "aggregate" => aggregate, "method_used" => method_used, "withholding" => decimal_text(method_withholding + mandatory)
    ).compact
    Result.new(withholding: method_withholding + mandatory, mandatory_withholding: mandatory,
      method_used: method_used, snapshot: snapshot)
  end

  # The saved method, unless corrected wages moved the payment across the
  # point where nothing is left after the mandatory part.
  def replay_method(saved, method_wages, excess)
    return excess.positive? ? "mandatory_only" : "zero_wages" unless method_wages.positive?
    return saved["method_used"] unless NO_METHOD_WAGES.include?(saved["method_used"])
    return "regular_combined" if saved["classification"] == "regular"
    return "exempt" if @exempt
    return "flat_rate" if saved["requested_method"] == "flat_rate" && saved.dig("eligibility", "eligible")

    # The original calculation had no wages for the method, so it saved no
    # regular paycheck to aggregate with.
    raise ArgumentError, "This correction leaves wages below the supplemental limit that the original payment had none of. " \
      "Recalculate the payment in a new supplemental run instead of a corrective paycheck."
  end

  def build_result(purpose:, classification:, requested_method:, resolution:, supplemental_wages:, ytd:, excess:,
                   method_used:, method_wages:, method_withholding:, eligibility: nil, aggregate: nil,
                   fallback_reason: nil, warning: nil)
    mandatory = self.class.money(excess * mandatory_rate)
    snapshot = {
      "version" => VERSION,
      "tax_year" => tax_year,
      "run_purpose" => purpose,
      "classification" => classification,
      "requested_method" => requested_method,
      "method_resolution" => resolution,
      "method_used" => method_used,
      "fallback_reason" => fallback_reason,
      "warning" => warning,
      "annual_tax_config_id" => annual_config.id,
      "flat_rate" => flat_rate.to_s("F"),
      "mandatory_rate" => mandatory_rate.to_s("F"),
      "mandatory_threshold" => decimal_text(threshold),
      "supplemental_wages" => decimal_text(supplemental_wages),
      "ytd_supplemental_before" => decimal_text(ytd),
      "ytd_supplemental_after" => decimal_text(ytd + supplemental_wages),
      "mandatory_wages" => decimal_text(excess),
      "mandatory_withholding" => decimal_text(mandatory),
      "method_wages" => decimal_text(method_wages),
      "method_withholding" => decimal_text(method_withholding),
      "eligibility" => eligibility,
      "aggregate" => aggregate,
      "aggregate_source_payroll_item_id" => aggregate&.fetch("source_payroll_item_id"),
      "withholding" => decimal_text(method_withholding + mandatory)
    }.compact
    Result.new(withholding: method_withholding + mandatory, mandatory_withholding: mandatory,
      method_used: method_used, snapshot: snapshot)
  end

  def aggregate_withholding(aggregate, method_wages)
    total = BigDecimal(aggregate.fetch("regular_wages")) + BigDecimal(aggregate.fetch("prior_supplemental_wages")) + method_wages
    total_tax = standard_withholding(total)
    already = BigDecimal(aggregate.fetch("regular_withheld")) + BigDecimal(aggregate.fetch("prior_supplemental_withheld"))
    amount = [ total_tax - already, 0.to_d ].max
    [ aggregate.merge("total_wages" => decimal_text(total), "total_tax" => decimal_text(total_tax)), amount ]
  end

  # The employee's regular Worksheet 1A schedule on these wages, as one
  # payment for the regular payroll period.
  def standard_withholding(wages)
    return 0.to_d if @exempt

    self.class.money(tax_calculator.calculate_withholding(wages, w4_dependent_credit: @w4_dependent_credit))
  end

  # Reg. (a)(4)(iv): only the part of this payment over the threshold.
  def excess_over(ytd, amount, limit)
    excess = [ ytd + amount - limit, 0.to_d ].max - [ ytd - limit, 0.to_d ].max
    [ excess, 0.to_d ].max
  end

  # Supplemental wages subject to withholding paid earlier this calendar year
  # by this company: all withholdable wages on bonus, commission and back-pay
  # runs, and the bonus on other runs. Committed paychecks only, as the
  # other YTD totals use.
  def ytd_supplemental_before
    rows = reportable_items_before
      .where(pay_periods: { pay_date: Date.new(tax_year, 1, 1)..Date.new(tax_year, 12, 31) })
      .pluck("payroll_items.bonus", "payroll_items.fit_taxable_wages", "pay_periods.id",
        Arel.sql("COALESCE(payroll_items.correction_for_payroll_item_id, payroll_items.id)"))
    purposes = purposes_for(rows.map { |row| row[2] })
    supplemental = 0.to_d
    regular = Hash.new { |hash, key| hash[key] = [ 0.to_d, 0.to_d ] }
    rows.each do |bonus, taxable, period_id, paycheck_id|
      next supplemental += taxable.to_d if SUPPLEMENTAL_PURPOSES.include?(purposes[period_id])

      regular[paycheck_id][0] += bonus.to_d
      regular[paycheck_id][1] += taxable.to_d
    end
    # A regular-run bonus, with its corrections, capped at the paycheck's
    # corrected withholdable wages.
    capped = regular.values.sum(0.to_d) do |bonus, taxable|
      bonus.positive? && taxable >= 0 ? [ bonus, taxable ].min : bonus
    end
    (supplemental + capped).round(2)
  end

  # Committed paychecks other than this run's, dated on or before its pay
  # date. A same-day run committed before this one is calculated counts,
  # whichever was created first.
  def reportable_items_before
    scope = PayrollItem.joins(:pay_period).financially_reportable
      .where(employee_id: employee.id, pay_period_id: PayPeriod.reportable_for_company(company).select(:id))
      .where.not(pay_period_id: pay_period.id)
    # A practice copy reads calculated runs too, so two same-day rehearsal
    # runs mustn't each count the other.
    return scope.where("pay_periods.pay_date <= ?", pay_period.pay_date) unless company.practice_copy?

    scope.where("pay_periods.pay_date < :date OR (pay_periods.pay_date = :date AND pay_periods.id < :id)",
      date: pay_period.pay_date, id: pay_period.id)
  end

  # Committed corrective-paycheck deltas on these paychecks, so a corrected
  # paycheck reads as corrected.
  def correction_totals(item_ids)
    return {} if item_ids.empty?

    PayrollItem.financially_reportable
      .where(correction_for_payroll_item_id: item_ids, pay_period_id: PayPeriod.reportable_for_company(company).select(:id))
      .group(:correction_for_payroll_item_id)
      .pluck(:correction_for_payroll_item_id, Arel.sql("SUM(fit_taxable_wages)"), Arel.sql("SUM(withholding_tax)"),
        Arel.sql("SUM(additional_withholding)"), Arel.sql("SUM(bonus)"))
      .to_h { |id, *sums| [ id, sums.map(&:to_d) ] }
  end

  # fit_taxable_wages, withholding_tax, additional_withholding and bonus
  # after corrections.
  def corrected_amounts(item, corrections)
    delta = corrections.fetch(item.id, [ 0.to_d ] * 4)
    base = [ item.fit_taxable_wages.to_d, item.withholding_tax.to_d, item.additional_withholding.to_d, item.bonus.to_d ]
    base.zip(delta).map { |value, change| value + change }
  end

  def purposes_for(period_ids)
    PayPeriod.where(id: period_ids.uniq).includes(:source_pay_period, :corrects_pay_period)
      .to_h { |period| [ period.id, self.class.effective_purpose(period) ] }
  end

  # Reg. (a)(7)(iii)(C): income tax withheld from this employee's regular
  # wages by this company in the payment's calendar year or the one before.
  def flat_rate_eligibility
    items = reportable_items_before
      .where(pay_periods: { cycle: "regular", pay_date: Date.new(tax_year - 1, 1, 1)..pay_period.pay_date })
      .where(correction_for_payroll_item_id: nil)
      .order("pay_periods.pay_date DESC", "payroll_items.id DESC")
      .select("payroll_items.*", "pay_periods.pay_date AS evidence_pay_date")
      .to_a
    purposes = purposes_for(items.map(&:pay_period_id))
    corrections = correction_totals(items.map(&:id))
    items.each do |item|
      purpose = purposes[item.pay_period_id]
      next unless ELIGIBILITY_PURPOSES.include?(purpose)

      basis = regular_withholding_basis(item, purpose, corrected_amounts(item, corrections))
      next unless basis

      return { "eligible" => true, "payroll_item_id" => item.id, "pay_period_id" => item.pay_period_id,
        "pay_date" => item.evidence_pay_date.to_date.iso8601, "basis" => basis }
    end
    { "eligible" => false }
  end

  # A paycheck that also paid a bonus counts only if its regular wages alone
  # would have withheld (or Step 4(c) extra was withheld), so a bonus can't
  # make a low-wage employee eligible on its own.
  def regular_withholding_basis(item, purpose, amounts)
    fit, withheld, extra, bonus = amounts
    if bonus.positive? && !TIPS_PURPOSES.include?(purpose)
      regular_wages = fit - bonus
      return nil unless regular_wages.positive?
    end
    return "step_4c" if extra.positive?
    return nil unless withheld.positive?
    return "regular_withholding" unless regular_wages

    calculator, credit = calculator_for_saved(item)
    calculator.calculate_withholding(regular_wages, w4_dependent_credit: credit).to_d.positive? ? "regular_only_recomputed" : nil
  rescue ArgumentError, KeyError, TypeError, NoMethodError
    nil
  end

  def calculator_for_saved(item)
    snapshot = item.tax_rule_snapshot.to_h.deep_stringify_keys
    raise ArgumentError, "No annual tax snapshot" unless snapshot["engine"] == "annual_tax_config_v2"

    w4 = snapshot.fetch("w4")
    calculator = GuamTaxCalculatorV2.new(
      tax_year: snapshot.fetch("tax_year"),
      filing_status: snapshot.fetch("filing_status"),
      pay_frequency: PayrollCalculationContext.employee_value(item.calculation_context_snapshot, :pay_frequency),
      w4_step2_multiple_jobs: w4["step2_multiple_jobs"] == true,
      w4_step4a_other_income: w4["step4a_other_income"].to_d,
      w4_step4b_deductions: w4["step4b_deductions"].to_d,
      w4_form_version: w4["form_version"] || Employee::MIN_SUPPORTED_W4_FORM_VERSION,
      rule_snapshot: snapshot,
      withholding_exempt: w4["withholding_exempt"] == true
    )
    [ calculator, w4["step3_dependent_credit"].to_d ]
  end

  # Reg. (a)(6) / Pub. 15 method 1b: the regular paycheck for the current
  # payroll period (paid or to be paid this calendar year) if calculated,
  # else the latest regular paycheck this year dated on or before this pay
  # date; plus supplemental payments already aggregated with it.
  def aggregate_inputs
    candidates = PayrollItem.joins(:pay_period).financially_reportable
      .where(employee_id: employee.id, correction_for_payroll_item_id: nil)
      .where(pay_periods: { company_id: company.id, cycle: "regular", status: ACTIVE_STATUSES,
        pay_date: Date.new(tax_year, 1, 1)..Date.new(tax_year, 12, 31), **live_run_conditions })
      .where.not(pay_period_id: pay_period.id)
      .order("pay_periods.pay_date DESC", "pay_periods.id DESC", "payroll_items.id DESC")
    current = candidates.where("pay_periods.start_date <= :date AND pay_periods.end_date >= :date", date: pay_period.pay_date)
    preceding = candidates.where("pay_periods.pay_date <= ?", pay_period.pay_date)
    source, period = regular_source(current, "current") || regular_source(preceding, "preceding")
    return nil unless source

    prior = PayrollItem.joins(:pay_period).financially_reportable
      .where(employee_id: employee.id, correction_for_payroll_item_id: nil)
      .where(pay_periods: { company_id: company.id, cycle: "regular", status: ACTIVE_STATUSES, **live_run_conditions })
      .where.not(pay_period_id: pay_period.id)
      .where("payroll_items.tax_rule_snapshot -> ? ->> 'aggregate_source_payroll_item_id' = ?", SNAPSHOT_KEY, source.id.to_s)
      .where(same_day_order_sql, date: pay_period.pay_date, id: pay_period.id)
      .order(:id).to_a
    # A same-day payment that already counted this one never counts back.
    prior = prior.reject { |item| payroll_item.id && Array(self.class.snapshot_for(item)&.dig("aggregate", "prior_payroll_item_ids")).include?(payroll_item.id) }
    # Corrective paychecks on those payments add their wage and withholding
    # differences.
    # Corrective paychecks on those payments add their wage and withholding
    # differences, and the latest one says how much is mandatory now.
    prior_corrections = correction_totals(prior.map(&:id))
    prior_wages = 0.to_d
    prior_withheld = 0.to_d
    prior.each do |item|
      wages, withheld = method_part(item, corrected_amounts(item, prior_corrections))
      prior_wages += wages
      prior_withheld += withheld
    end
    # A regular paycheck whose bonus crossed the limit counts its regular
    # part only.
    regular_wages, regular_withheld = method_part(source, corrected_amounts(source, correction_totals([ source.id ])))
    {
      "source_payroll_item_id" => source.id,
      "source_pay_period_id" => source.pay_period_id,
      "source_pay_date" => source.pay_period.pay_date.iso8601,
      "source_period" => period,
      "regular_wages" => decimal_text(regular_wages),
      "regular_withheld" => decimal_text(regular_withheld),
      "prior_payroll_item_ids" => prior.map(&:id),
      "prior_supplemental_wages" => decimal_text(prior_wages),
      "prior_supplemental_withheld" => decimal_text(prior_withheld)
    }
  end

  # Earlier payments: an earlier pay date, or the same date and committed
  # (paid first) or created before this run. Practice copies order same-day
  # rehearsal runs by creation alone.
  def same_day_order_sql
    return "pay_periods.pay_date < :date OR (pay_periods.pay_date = :date AND pay_periods.id < :id)" if company.practice_copy?

    "pay_periods.pay_date < :date OR (pay_periods.pay_date = :date AND (pay_periods.status = 'committed' OR pay_periods.id < :id))"
  end

  # Parallel comparison and copied training runs aren't live payroll. In a
  # practice copy every run is a rehearsal, as reportable_for_company reads.
  def live_run_conditions
    company.practice_copy? ? {} : { parallel_run: false, test_workspace_role: nil }
  end

  # Wages and withholding on a paycheck after corrections, less the
  # mandatory part its latest calculation set aside.
  def method_part(item, amounts)
    current = PayrollItem.financially_reportable
      .where(correction_for_payroll_item_id: item.id, pay_period_id: PayPeriod.reportable_for_company(company).select(:id))
      .order(id: :desc).find { |correction| self.class.snapshot_for(correction) }
    snapshot = self.class.snapshot_for(current || item)
    mandatory_wages = BigDecimal(snapshot&.fetch("mandatory_wages", nil) || "0")
    mandatory_withholding = BigDecimal(snapshot&.fetch("mandatory_withholding", nil) || "0")
    [ [ amounts[0] - mandatory_wages, 0.to_d ].max, [ amounts[1] - mandatory_withholding, 0.to_d ].max ]
  end

  def regular_source(scope, period)
    items = scope.includes(pay_period: %i[source_pay_period corrects_pay_period]).limit(50).to_a
    source = items.find { |item| REGULAR_PURPOSES.include?(self.class.effective_purpose(item.pay_period)) }
    source && [ source, period ]
  end

  def decimal_text(value)
    BigDecimal(value.to_s).round(2).to_s("F")
  end
end
