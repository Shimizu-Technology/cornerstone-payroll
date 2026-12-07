# frozen_string_literal: true

class RemittanceEstimateProjection
  SCHEMA_VERSION = "remittance_estimate.v1"
  WITHHELD = %w[retirement_employee roth_retirement_employee insurance_employee garnishment child_support benefit_employee].freeze
  TAX = %w[guam_income_tax_withheld social_security_employee social_security_employer medicare_employee medicare_employer additional_medicare_employee].freeze
  DEFAULT_ORDER_AUTHORITIES = PayrollLiabilityPostingService::FIELD_CATEGORY_MAP
    .slice("garnishment", "child_support").transform_values { |_, name| name.downcase }.freeze
  DATED_STATES = %w[verified attested].freeze

  def self.generic_order_recipient?(category, authority)
    DEFAULT_ORDER_AUTHORITIES[category] == authority.strip.downcase
  end

  def initialize(company:, center:, recipient_reviews:, reader: nil)
    @company = company
    @center = center
    @recipient_reviews = recipient_reviews
    @reader = reader || (Rails.configuration.x.remittance_evidence_reader.presence&.constantize || RemittanceEvidenceReader).new(company:)
  end

  def call
    { schema_version: SCHEMA_VERSION, rows: }.merge(RemittanceEstimateCoverage.new(company: @company, recent_since: @center.fetch(:as_of) << 6).call)
  end

  def rows
    obligations = @center.fetch(:obligations)
    periods = @company.pay_periods.reportable_committed.where(id: obligations.pluck(:pay_period_id))
      .includes(:company_pay_schedule).index_by(&:id)
    entries = @company.payroll_liability_entries.where(id: obligations.flat_map { |row| row.fetch(:entry_ids) })
      .includes(payroll_liability_check_allocations: :non_employee_check).index_by(&:id)
    @wage_delivery = @reader.wage_delivery(periods.keys)
    @remittance_dates = @reader.remittance_dates(entries.values.select { |entry| withheld?(entry) }
      .flat_map { |entry| active_allocations(entry).map(&:id) })
    @final_wage_periods = final_wage_periods(periods)
    fallback_schedules = periods.values.reject(&:company_pay_schedule).map(&:start_date).uniq
      .index_with { |date| CompanyPaySchedule.for_date(@company.id, date) }

    obligations.filter_map do |row|
      period = periods[row.fetch(:pay_period_id)]
      next unless period

      schedule = period.company_pay_schedule || fallback_schedules.fetch(period.start_date)
      payday = PaydayRule.proposed_pay_date(schedule, period.end_date) if schedule&.confirmed?
      project_row(row, period, row.fetch(:entry_ids).filter_map { |id| entries[id] }, payday)
    end
  end

  private

  def project_row(row, period, entries, payday)
    withheld = entries.select { |entry| withheld?(entry) }
    withheld_amount = money(withheld)
    authority = row.fetch(:authority)
    reasons = review_reasons(period, entries, withheld_amount, authority, payday)
    wage_due_on = [ payday, period.end_date + 7 ].min if payday
    estimate = wage_due_on + 5 if reasons.empty?
    delivery = dated_evidence(@wage_delivery[period.id]) || RemittanceEvidenceReader::UNVERIFIED_WAGE
    payment, fully_recorded, any_recorded = remittance_evidence(withheld)
    typed_date = row.fetch(:due_date)

    {
      pay_period_id: period.id, period_start: period.start_date, period_end: period.end_date, pay_date: period.pay_date,
      authority:,
      withheld_amount: money(entries.select { |entry| withheld?(entry) || (TAX.include?(entry.category) && !employer?(entry)) }).to_f,
      employer_amount: money(entries.select { |entry| employer?(entry) }).to_f,
      scheduled_payday: payday, wage_due_on:, estimated_latest_on: estimate, typed_due_on: typed_date,
      basis_label: basis_label(estimate, payday, wage_due_on),
      review_reasons: reasons, wage_delivery: delivery.slice(:state, :date, :basis), remittance: payment,
      **row.slice(:firm_date_from_draft_drt),
      flags: flags(delivery:, payment:, fully_recorded:, any_recorded:, payday:, wage_due_on:,
        pay_date: period.pay_date, estimate:, typed_date:, withheld_amount:)
    }
  end

  def review_reasons(period, entries, withheld_amount, authority, payday)
    generic_order = entries.any? { |entry| self.class.generic_order_recipient?(entry.category, authority) }
    order_review = "recipient_terms_unreviewed" if generic_order
    return [ "tax_deposits_out_of_scope", *order_review ] if entries.any? { |entry| TAX.include?(entry.category) }
    unless withheld_amount.positive?
      reason = entries.all? { |entry| employer?(entry) } ? "employer_only" : "no_positive_withholding"
      return [ reason, *order_review ]
    end

    reasons = []
    reasons << "non_regular_run" unless period.regular_cycle? && period.run_purpose == "regular" && !period.correction_run?
    reasons << "schedule_unconfirmed" unless payday
    reasons << "possible_final_wages" if @final_wage_periods.include?(period.id)
    return reasons << order_review if generic_order

    case @recipient_reviews[authority]
    when "no_earlier_term"
      reasons
    when "earlier_term_applies"
      reasons << "earlier_term_applies"
    else
      reasons << "recipient_terms_unreviewed"
    end
  end

  def basis_label(estimate, payday, wage_due_on)
    return unless estimate

    payday == wage_due_on ? "Estimated from the scheduled payday" : "Estimated from the latest lawful payday"
  end

  def final_wage_periods(periods)
    return Set.new if periods.empty?

    items = PayrollItem.where(company: @company, pay_period_id: periods.keys).financially_reportable
      .where("gross_pay > 0 OR net_pay > 0").includes(:employee)
    events = EmployeeStatusEvent.where(company: @company, employee_id: items.map(&:employee_id).uniq)
      .pluck(:employee_id, :event_type, :effective_date, :id).group_by(&:first)

    items.each_with_object(Set.new) do |item, affected|
      period = periods.fetch(item.pay_period_id)
      history = events.fetch(item.employee_id, [])
      affected.add(period.id) if possible_final_wages?(item.employee, period, history)
    end
  end

  def possible_final_wages?(employee, period, history)
    terminations = history.filter_map { |_, type, date, id| [ date, id ] if type == "terminated" }
    terminations << [ employee.termination_date, 0 ] if employee.termination_date
    latest = terminations.select { |date, _| date <= period.pay_date }.max
    if latest
      return history.none? do |_, type, date, id|
        type == "reactivated" && date <= period.start_date && ([ date, id ] <=> latest).positive?
      end
    end

    # Preserve review for an undated legacy separation without dated history.
    employee.status.in?(%w[terminated inactive]) && terminations.empty? &&
      history.none? { |_, type, _| type == "deactivated" }
  end

  def remittance_evidence(entries)
    unknown = RemittanceEvidenceReader::UNVERIFIED_PAYMENT
    return [ unknown, false, false ] unless entries.any? { |entry| entry.amount.to_d.positive? }

    allocations = entries.index_with { |entry| active_allocations(entry) }
    paid = allocations.transform_values { |rows| rows.select { |row| row.non_employee_check.paid_at.present? } }
    fully_recorded = paid.all? { |entry, rows| rows.sum { |row| row.amount.to_d } >= entry.amount.to_d }
    any_recorded = paid.values.any?(&:present?)
    return [ unknown, fully_recorded, any_recorded ] unless fully_recorded && allocations == paid

    evidence = allocations.values.flatten.index_with { |row| dated_evidence(@remittance_dates[row.id]) }
    return [ unknown, fully_recorded, any_recorded ] unless evidence.values.all?

    completion_evidence = paid.filter_map do |entry, rows|
      next unless entry.amount.to_d.positive?

      covered = 0.to_d
      rows.group_by { |row| evidence.fetch(row).fetch(:date) }.sort.find do |_, same_day|
        covered += same_day.sum { |row| row.amount.to_d }
        covered >= entry.amount.to_d
      end
    end
    state = evidence.values.any? { |row| row[:state] == "attested" } ? "attested" : "verified"
    date = completion_evidence.map(&:first).max
    completing_rows = completion_evidence.select { |day, _| day == date }.flat_map(&:last)
    completing_ids = completing_rows.map { |row| evidence.fetch(row)[:settlement_id] }.uniq
    settlement_id = completing_ids.first if completing_ids.one?
    [ { state:, date:, settlement_id: }, fully_recorded, any_recorded ]
  end

  def flags(delivery:, payment:, fully_recorded:, any_recorded:, payday:, wage_due_on:, pay_date:, estimate:, typed_date:, withheld_amount:)
    flags = []
    flags << "pay_date_after_scheduled_payday" if payday && pay_date && pay_date > payday
    if delivery[:date] && payday && delivery[:date] > payday
      flags << "wage_delivery_after_scheduled_payday"
    elsif delivery[:date] && wage_due_on && delivery[:date] > wage_due_on
      flags << "wage_delivery_after_wage_due_on"
    elsif delivery[:date].nil? && withheld_amount.positive?
      flags << "delivery_date_unverified"
    end
    if withheld_amount.positive? && payment[:date].nil?
      flags << "payment_date_unverified"
      flags << "no_payment_recorded" unless any_recorded
    end
    return flags unless estimate

    flags << "estimate_passed_no_record" if !fully_recorded && @center.fetch(:as_of) > estimate
    flags << "typed_date_later" if typed_date && typed_date > estimate
    flags << (payment[:date] > estimate ? "paid_after_estimate" : "paid_by_estimate") if delivery[:date] && payment[:date]
    flags
  end

  def dated_evidence(evidence)
    evidence if evidence && DATED_STATES.include?(evidence[:state]) && evidence[:date].is_a?(Date)
  end

  def active_allocations(entry)
    entry.payroll_liability_check_allocations.reject { |row| row.non_employee_check.voided? }
  end

  def withheld?(entry)
    WITHHELD.include?(entry.category) && !employer?(entry)
  end

  def employer?(entry)
    entry.category.end_with?("_employer") || entry.metadata["employer_contribution"] == true
  end

  def money(entries)
    entries.sum { |entry| entry.amount.to_d }.round(2)
  end
end
