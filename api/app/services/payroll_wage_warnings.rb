# frozen_string_literal: true

# Advisory only, except the supplemental "may be $0" warning: approval and
# commit require it reviewed (PayPeriodLifecycleService). Calculators do not
# consume these warnings.
class PayrollWageWarnings
  REVIEW_ACTION = "review_wage_warning"
  SUPPLEMENTAL_STANDALONE = "supplemental_standalone"
  CERTIFIED_CONTACT = "certified_contact_missing"
  CERTIFIED_CONFORMANCE = "certified_conformance_pending"
  CERTIFIED_DEADLINE = "certified_report_deadline"
  # Advisory: the yearly limit cut a 401(k) but the extra pay that matched
  # the uncut amount stayed full. Staff change it or record a review to keep it.
  RETIREMENT_LIMIT_ADDITION = "retirement_limit_addition"
  RETIREMENT_BUCKET_LABELS = { "traditional" => "401(k)", "roth" => "Roth 401(k)" }.freeze
  # Days before a certified report's due date that the reminder appears.
  CERTIFIED_DEADLINE_WARNING_DAYS = 3
  CERTIFIED_TIME_ZONE = "Pacific/Guam"
  # Where each regime's report due date comes from (the rule sets' source citations).
  CERTIFIED_DEADLINE_CITATIONS = { "federal_dbra" => "29 CFR 3.4(a)", "govguam_ch55" => "5 GCA § 55108" }.freeze
  MINIMUM_WAGES = Rails.application.config_for(:guam_minimum_wages).to_h
    .map { |date, amount| [ Date.iso8601(date.to_s), BigDecimal(amount) ] }.sort.freeze
  # When a salary's covered hours or overtime status are unknown, a salary
  # that still clears the floor at this many hours a week (or the employee's
  # configured or recorded weekly hours, when higher) is not flagged.
  PLAUSIBLE_WEEKLY_HOURS = 60

  FEDERAL_MINIMUM_WAGES = Rails.application.config_for(:federal_minimum_wages).to_h
    .map { |date, amount| [ Date.iso8601(date.to_s), BigDecimal(amount) ] }.sort.freeze

  def self.floor_on(date)
    MINIMUM_WAGES.reverse_each.find { |effective_on, _| effective_on <= date }&.last
  end

  def self.federal_floor_on(date)
    FEDERAL_MINIMUM_WAGES.reverse_each.find { |effective_on, _| effective_on <= date }&.last
  end

  # The higher of the Guam and federal minimum on the date, or nil when either
  # isn't on file (certified lines fail closed on an unknown floor).
  def self.effective_floor_on(date)
    guam = floor_on(date)
    federal = federal_floor_on(date)
    [ guam, federal ].max if guam && federal
  end

  def self.salary_rate(pay_rate:, salary_type:, frequency:, covered_hours:, override: nil)
    return unless covered_hours.to_d.positive?

    annual = annual_salary(pay_rate: pay_rate, salary_type: salary_type, frequency: frequency, override: override)
    annual / (52 * covered_hours.to_d) if annual
  end

  def self.annual_salary(pay_rate:, salary_type:, frequency:, override: nil)
    return unless salary_type.present?

    periods = SalaryPayrollCalculator::PERIODS_PER_YEAR[frequency]
    if override.to_d.positive?
      override.to_d * periods if periods
    elsif salary_type == "annual"
      pay_rate.to_d
    elsif salary_type == "per_period"
      pay_rate.to_d * periods if periods
    end
  end

  # Records a staff review of one current warning, as the pay run's Record
  # review does. nil when the warning changed (reload and review again).
  def self.record_review!(period:, warning_key:, reason:, user:, audit_logs: nil)
    audit_logs ||= AuditLog.where(company_id: period.company_id, record_type: "pay_periods", record_id: period.id,
      action: REVIEW_ACTION).to_a
    warning = new(period).warnings(audit_logs: audit_logs).find { |entry| entry.fetch(:key) == warning_key }
    return unless warning
    return warning if warning[:review]

    AuditLog.record!(
      user: user, company_id: period.company_id,
      action: REVIEW_ACTION, record_type: "pay_periods", record_id: period.id,
      metadata: { warning_key: warning.fetch(:key), warning_code: warning.fetch(:code), reason: reason }
    )
  end

  def initialize(period)
    @period = period
  end

  def warnings(audit_logs: [])
    reviews = audit_logs.select { |log| log.action == REVIEW_ACTION }
                        .sort_by { |log| [ log.created_at, log.id ] }
                        .index_by { |log| log.metadata["warning_key"] }
    [ late_payday, *minimum_wage_warnings, *certified_payroll_warnings, *supplemental_standalone_warnings,
      *retirement_limit_addition_warnings ].compact.map do |warning|
      log = reviews[warning.fetch(:key)]
      warning.merge(review: log && { reason: log.metadata.fetch("reason"), owner: log.actor_name, reviewed_at: log.created_at })
    end
  end

  private

  def late_payday
    return unless @period.regular_cycle? && @period.regular_run? && !@period.correction_run?

    days = (@period.pay_date - @period.end_date).to_i
    return if days <= CompanyPaySchedule::MAX_PAY_DATE_OFFSET_DAYS
    return if @period.parallel_run? || @period.correction_status == "voided" || @period.payroll_parallel_run_review.present?

    reason = @period.company_pay_schedule&.payday_exception_reason.presence
    message = "Payday is #{days} days after the period ends. Guam generally requires regular wages within 7 days (22 GCA § 3201)."
    message += " Schedule exception reason: #{reason}" if reason
    warning("late_payday", [ @period.start_date, @period.end_date, @period.pay_date, *Array(reason) ], message)
  end

  def minimum_wage_warnings
    # Compensation for a run resolves at the end of its earning period.
    floor = self.class.floor_on(@period.end_date)
    items = @period.payroll_items.reject { |item| item.correction_entry? || item.timekeeping_source == "correction_reference" }
    certified = PayrollItemCertifiedLine.where(payroll_item_id: items.map(&:id)).in_line_order.group_by(&:payroll_item_id)
    certified_warnings = certified_minimum_wage_warnings(items.select { |item| certified.key?(item.id) }, certified)
    return certified_warnings unless floor

    items = items.reject { |item| certified.key?(item.id) }
    ActiveRecord::Associations::Preloader.new(records: items, associations: :employee).call
    profiles = preload_salary_context(items)
    ordinary_warnings = items.sort_by(&:id).flat_map do |item|
      rates(item, profiles[item.employee_id]).filter_map do |rate_id, label, rate|
        if rate.nil? && rate_id == "salary"
          next if salary_clears_floor?(item, profiles[item.employee_id], floor)

          next warning("minimum_wage_unchecked", [ @period.start_date, @period.end_date, item.employee_id ],
            "#{item.employee.full_name}: Couldn't check minimum wage. Confirm weekly hours and salary setup.")
        end
        next unless rate && rate < floor

        warning("minimum_wage", [ @period.start_date, @period.end_date, item.employee_id, rate_id, rate.to_s("F"), floor.to_s("F") ],
                "#{item.employee.full_name} (#{label}): \$#{money(rate)}/hr is below Guam’s \$#{money(floor)}/hr minimum (22 GCA § 3105). Tips do not count toward this floor.")
      end
    end
    certified_warnings + ordinary_warnings.uniq { |entry| entry.fetch(:key) }
  end

  # A delegated certified paycheck pays each line's applied basic rate, so
  # each line is checked against the higher of the Guam and federal minimum on
  # its own work date (docs/certified-payroll/CALCULATION_DESIGN.md §5.4 F6),
  # instead of the paycheck rate against the Guam floor at period end.
  def certified_minimum_wage_warnings(items, lines_by_item)
    ActiveRecord::Associations::Preloader.new(records: items, associations: :employee).call
    items.sort_by(&:id).flat_map do |item|
      lines_by_item.fetch(item.id).filter_map do |line|
        date = line.work_date
        floor = self.class.effective_floor_on(date)
        unless floor
          next warning("minimum_wage_unchecked", [ date, item.employee_id, line.id ],
            "#{item.employee.full_name}: Couldn't check minimum wage for certified hours on #{date.iso8601}; the minimum wage for that date isn't on file.")
        end
        rate = line.applied_basic_rate.to_d
        next unless rate < floor

        warning("minimum_wage", [ date, item.employee_id, line.time_entry_id, rate.to_s("F"), floor.to_s("F") ],
          "#{item.employee.full_name} (certified hours on #{date.iso8601}): \$#{money(rate)}/hr is below the \$#{money(floor)}/hr " \
          "minimum wage (22 GCA § 3105; 29 U.S.C. § 206). Tips do not count toward this floor.")
      end
    end
  end

  # Certified payroll reviewable warnings (docs/certified-payroll/SPEC.md
  # §5.3, BUILD_PLAN.md CP-1.4), for paychecks with covered certified hours
  # (a frozen line with a regime floor). Advisory like the rest: staff record a
  # review; FinalGate holds the hard blockers.
  def certified_payroll_warnings
    items = @period.payroll_items.reject { |item| item.correction_entry? || item.timekeeping_source == "correction_reference" }
    return [] if items.empty?

    covered = PayrollItemCertifiedLine.where(payroll_item_id: items.map(&:id)).in_line_order.to_a
      .select { |line| Array(line.regime_floors).any? }
    return [] if covered.empty?

    certified_contact_warnings(covered) + certified_conformance_warnings(covered) + certified_deadline_warnings(covered)
  end

  # 29 CFR 5.5(a)(3)(i): payroll records keep each worker's telephone number
  # and email address (when the worker has one).
  def certified_contact_warnings(lines)
    Employee.where(id: lines.map(&:employee_id).uniq).order(:id).filter_map do |employee|
      missing = []
      missing << "phone number" if employee.phone.blank?
      missing << "email address" if employee.email.blank?
      next if missing.empty?

      warning(CERTIFIED_CONTACT, [ @period.start_date, @period.end_date, employee.id, missing ],
        "#{employee.full_name}: no #{missing.join(' or ')} on file. Certified payroll records keep each worker's phone " \
        "number and email address when they have one (29 CFR 5.5(a)(3)(i)). Add them, or record that the worker has none.")
    end
  end

  # A conformed rate DOL hasn't approved yet (SF-1444 pending): if DOL sets a
  # different rate, back pay may be owed from the first day worked
  # (29 CFR 5.5(a)(1)(iii)).
  def certified_conformance_warnings(lines)
    names = Employee.where(id: lines.map(&:employee_id).uniq).index_by(&:id)
    pending = lines.flat_map do |line|
      Array(line.regime_floors).select { |floor| floor["conformance_sf1444_status"] == "pending_dol" }.map { |floor| [ line, floor ] }
    end
    pending.uniq { |line, floor| [ line.employee_id, floor["wd_rate_id"] ] }.map do |line, floor|
      warning(CERTIFIED_CONFORMANCE, [ @period.start_date, @period.end_date, line.employee_id, floor["wd_rate_id"] ],
        "#{names.fetch(line.employee_id).full_name} (#{line.classification_name}): paid at a conformed rate on " \
        "#{floor['wd_number']} that DOL hasn't approved yet (SF-1444 pending). If DOL sets a different rate, back pay " \
        "may be owed (29 CFR 5.5(a)(1)(iii)).")
    end
  end

  # The weekly certified payroll report is due a set number of days after
  # payday (29 CFR 3.4(a): 7 days for federal_dbra), from the rule sets the
  # lines used. Shown from CERTIFIED_DEADLINE_WARNING_DAYS before the due date,
  # and once it has passed, per project at the earliest due date.
  def certified_deadline_warnings(lines)
    # A voided or parallel run reports nothing.
    return [] if @period.correction_status == "voided" || @period.parallel_run?

    rule_sets = CertifiedPayrollRuleSet.where(id: lines.flat_map { |line| Array(line.regime_floors).filter_map { |floor| floor["rule_set_id"] } }.uniq)
      .index_by(&:id)
    today = Time.current.in_time_zone(CERTIFIED_TIME_ZONE).to_date
    lines.group_by(&:project_code).sort_by { |code, _| code.to_s }.filter_map do |code, project_lines|
      terms = project_lines.flat_map { |line| Array(line.regime_floors) }.filter_map do |floor|
        days = rule_sets[floor["rule_set_id"]]&.params&.dig("certified_report_due_days_after_payday")
        [ days.to_i, floor["regime_key"] ] if days
      end.uniq
      next if terms.empty?

      days = terms.map(&:first).min
      due = @period.pay_date + days
      next if today < due - CERTIFIED_DEADLINE_WARNING_DAYS

      # Cite the regimes that set the earliest due date.
      cites = terms.select { |term_days, _| term_days == days }.map { |_, regime| CERTIFIED_DEADLINE_CITATIONS.fetch(regime, regime) }.uniq.sort
      timing = today > due ? "was due" : "is due"
      warning(CERTIFIED_DEADLINE, [ @period.start_date, @period.end_date, @period.pay_date, code, due ],
        "Project #{code}: the certified payroll report for this payroll #{timing} #{CertifiedPayroll::LongDate.call(due)}, " \
        "#{days} days after payday (#{cites.join('; ')}).")
    end
  end

  # A bonus, commission or back-pay payment with no regular paycheck this
  # year to aggregate with, taxed on its own to $0 income tax.
  def supplemental_standalone_warnings
    return [] unless SupplementalWithholding.applies_to_run?(@period)

    SupplementalWithholding.standalone_items(@period).map do |item|
      snapshot = SupplementalWithholding.snapshot_for(item)
      withheld = item.withholding_tax.to_d
      warning(SUPPLEMENTAL_STANDALONE, [ @period.pay_date, item.employee_id, snapshot["method_wages"], snapshot["method_withholding"],
        item.withholding_tax.to_d.to_s("F") ],
        "#{item.employee.full_name}: no regular pay in #{@period.pay_date.year} to combine this payment with, so it was taxed " \
        "on its own and withholds \$#{money(withheld)} income tax. Review the amount or enter a withholding override.")
    end
  end

  # Before the run is committed: a person's requested employee contribution
  # was cut by the yearly limit on this paycheck (no capacity left after it)
  # and a taxable addition equals the uncut amount. Nothing is changed here.
  def retirement_limit_addition_warnings
    return [] if @period.committed? || @period.correction_status == "voided"

    items = @period.payroll_items.reject { |item| item.correction_entry? || item.timekeeping_source == "correction_reference" }
    ActiveRecord::Associations::Preloader.new(records: items, associations: [ :employee, :payroll_item_field_entries ]).call
    items.sort_by(&:id).flat_map do |item|
      snapshot = item.retirement_rule_snapshot.to_h
      additions = taxable_additions(item)
      limit_cuts(snapshot).filter_map do |cut|
        matches = distinct_labels(additions.select { |entry| entry[:amount] == cut[:requested] })
        next if matches.empty?

        warning(RETIREMENT_LIMIT_ADDITION, [ item.id, cut[:bucket], cut[:requested].to_s("F"), cut[:applied].to_s("F"), *matches.map { |entry| entry[:label] } ],
          limit_cut_message(item.employee.full_name, cut, matches))
          .merge(employee_id: item.employee_id, payroll_item_id: item.id)
      end
    end
  rescue ArgumentError, TypeError
    []
  end

  # Equal amounts are a hint that a line covers the contribution, not proof,
  # so the warning asks staff to check rather than saying it does.
  def limit_cut_message(name, cut, matches)
    cut_text = "#{name}’s #{cut[:label]} was cut to #{dollars(cut[:applied])} because of the yearly limit."
    amount = dollars(cut[:requested])
    if matches.one?
      label = matches.first[:label]
      "#{cut_text} This paycheck also has a #{amount} #{label}. If that #{label} is there to cover the #{cut[:label]}, change it to #{dollars(cut[:applied])}."
    else
      "#{cut_text} This paycheck also has #{amount} lines called #{matches.map { |entry| entry[:label] }.to_sentence}. " \
        "If one of them is there to cover the #{cut[:label]}, change that one to #{dollars(cut[:applied])}."
    end
  end

  # Each cut source and each cut bucket total the calculator saved as cut by
  # the yearly deferral limit. Older paychecks didn't save the reason: none.
  def limit_cuts(snapshot)
    limited = Array(snapshot["yearly_limit_cut"]).map(&:to_s) & RETIREMENT_BUCKET_LABELS.keys
    return [] if limited.empty?

    requested = snapshot["requested"].to_h
    applied = snapshot["applied"].to_h
    totals = limited.filter_map do |bucket|
      asked = BigDecimal(requested[bucket].to_s.presence || "0")
      kept = BigDecimal(applied[bucket].to_s.presence || "0")
      { bucket: bucket, label: RETIREMENT_BUCKET_LABELS[bucket], requested: asked.round(2), applied: kept.round(2) } if asked > kept
    end
    sources = Array(snapshot["sources"]).filter_map do |source|
      next unless source.is_a?(Hash) && limited.include?(source["bucket"].to_s)

      asked = BigDecimal(source["requested"].to_s.presence || "0")
      kept = BigDecimal(source["applied"].to_s.presence || "0")
      next unless asked > kept

      { bucket: source["bucket"].to_s, label: RETIREMENT_BUCKET_LABELS[source["bucket"].to_s], requested: asked.round(2), applied: kept.round(2) }
    end
    (totals + sources).uniq { |cut| [ cut[:bucket], cut[:requested] ] }
  end

  def dollars(amount)
    ActiveSupport::NumberHelper.number_to_currency(amount)
  end

  def taxable_additions(item)
    rows = []
    rows << { label: "Bonus", kind: "Bonus box", amount: item.bonus.to_d.round(2) } if item.bonus.to_d.positive?
    item.active_payroll_adjustments.each do |adjustment|
      next unless adjustment["treatment"] == "taxable_addition"

      rows << { label: adjustment["label"], kind: CorrectivePayLines.adjustment_origin(item), note: adjustment["notes"], amount: adjustment["amount"].to_d.round(2) }
    end
    item.payroll_item_field_entries.each do |entry|
      next unless entry.active? && entry.tax_treatment == "taxable_addition"

      rows << { label: entry.label, kind: CorrectivePayLines.field_origin(entry), note: entry.notes, amount: entry.amount.to_d.round(2) }
    end
    Array(item.custom_earnings).each do |earning|
      next unless earning.is_a?(Hash) && earning["label"].present?

      rows << { label: earning["label"].to_s, kind: "extra earning", amount: earning["amount"].to_d.round(2) }
    end
    rows
  end

  # Two lines with the same name say where each came from (the Bonus box, a
  # recurring field, a recurring or pay-period adjustment, as the payroll
  # register says), and the note when that is the same too, so staff can tell
  # which one to change.
  def distinct_labels(rows)
    rows.group_by { |row| row[:label] }.flat_map do |label, same|
      next same if same.one?

      same.map do |row|
        detail = same.count { |other| other[:kind] == row[:kind] } > 1 && row[:note].present? ? "#{row[:kind]}, #{row[:note]}" : row[:kind]
        row.merge(label: "#{label} (#{detail})")
      end
    end
  end

  def preload_salary_context(items)
    return {} unless @period.includes_base_salary?

    salaries = items.select { |item| item.employment_type == "salary" }
    missing_profiles = salaries.select { |item| item.timekeeping_context_snapshot.to_h["overtime_status"].blank? }
    profiles = EmployeeWorkProfile.effective_on(@period.end_date)
      .where(company_id: @period.company_id, employee_id: missing_profiles.map(&:employee_id))
      .to_a.uniq(&:employee_id).index_by(&:employee_id)
    missing_compensation = salaries.filter_map do |item|
      status = item.timekeeping_context_snapshot.to_h["overtime_status"].presence || profiles[item.employee_id]&.overtime_status
      item.employee if status != "exempt" && item.calculation_context_snapshot.to_h["employee"].blank?
    end
    ActiveRecord::Associations::Preloader.new(records: missing_compensation, associations: :employee_compensation_changes).call
    profiles
  end

  def rates(item, profile)
    case item.employment_type
    when "hourly"
      worked_rates = item.wage_rate_hours.filter_map do |entry|
        next unless entry.values_at("regular_hours", "overtime_hours", "holiday_hours", "pto_hours").any?(&:positive?)

        [ entry["employee_wage_rate_id"] || entry["label"], entry["label"], entry["rate"].to_d ]
      end
      unless worked_rates.any? { |_, _, rate| rate == item.pay_rate }
        worked_rates.unshift([ "base", "hourly rate", item.pay_rate ])
      end
      worked_rates
    when "salary"
      return [] unless @period.includes_base_salary?

      status = work_setting(item, profile, "overtime_status").presence
      return [] if status == "exempt"

      rate = salary_rate(item, work_setting(item, profile, "salary_covers_weekly_hours")) if status == "nonexempt"
      [ [ "salary", "salary equivalent", rate ] ]
    else
      []
    end
  end

  def salary_rate(item, covered_hours)
    self.class.salary_rate(**salary_basis(item), covered_hours: covered_hours)
  end

  # The salary equivalent is unknown (no covered hours, or the overtime status
  # is unset or under review). Only a salary that would fall below the floor
  # at the most weekly hours it could cover (covered, standard or recorded
  # hours, and never fewer than PLAUSIBLE_WEEKLY_HOURS) needs staff to
  # confirm the setup.
  def salary_clears_floor?(item, profile, floor)
    annual = self.class.annual_salary(**salary_basis(item))
    return false unless annual&.positive?

    hours = [
      work_setting(item, profile, "salary_covers_weekly_hours").to_d,
      work_setting(item, profile, "standard_weekly_hours").to_d,
      recorded_weekly_hours(item),
      PLAUSIBLE_WEEKLY_HOURS
    ].max
    annual / (52 * hours) >= floor
  end

  # The run's timekeeping snapshot when it recorded an overtime status,
  # otherwise the work profile effective at period end.
  def work_setting(item, profile, key)
    timekeeping = item.timekeeping_context_snapshot.to_h
    source = timekeeping["overtime_status"].present? ? nil : profile
    source ? source.public_send(key) : timekeeping[key]
  end

  # Regular and overtime hours recorded on the paycheck, per week of the period.
  def recorded_weekly_hours(item)
    hours = item.hours_worked.to_d + item.overtime_hours.to_d
    weeks = BigDecimal((@period.end_date - @period.start_date).to_i + 1) / 7
    weeks.positive? ? hours / weeks : 0
  end

  def salary_basis(item)
    basis = item.calculation_context_snapshot.to_h["employee"].to_h
    compensation = item.employee.payroll_compensation_on(@period.end_date) if basis.blank?
    { pay_rate: item.pay_rate, override: item.salary_override,
      salary_type: basis["salary_type"] || compensation&.salary_type,
      frequency: basis["pay_frequency"] || compensation&.pay_frequency }
  end

  def money(amount)
    # Preserve the small difference when a salary equivalent rounds to the floor.
    rounded = amount.round(2)
    rounded > amount ? format("%.4f", amount.floor(4)) : format("%.2f", amount)
  end

  def warning(code, inputs, message)
    { key: Digest::SHA256.hexdigest([ code, *inputs ].to_json), code: code, message: message }
  end
end
