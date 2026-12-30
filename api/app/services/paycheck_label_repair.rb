# frozen_string_literal: true

# An operator can repair one reporting label on an already-paid paycheck.
# Commit receipts, approval evidence, check packages and liability postings
# are historical records. The repair records new evidence in the audit log.
class PaycheckLabelRepair
  class Error < StandardError; end

  ACTION = "payroll#paycheck_label_repaired"
  TAX_FIELDS = %w[withholding_tax additional_withholding social_security_tax medicare_tax additional_medicare_tax
    employer_social_security_tax employer_medicare_tax].freeze
  EXPECTED_FIELDS = (%w[gross_pay net_pay] + TAX_FIELDS).freeze
  BASE_FIELDS = %w[fit_taxable_wages social_security_taxable_wages social_security_taxable_tips
    medicare_taxable_wages additional_medicare_taxable_wages].freeze
  PAYMENT_FIELDS = (%w[net_pay check_number check_date payment_delivery_method check_printed_at check_print_count] + TAX_FIELDS).freeze
  REPAIR_TYPES = %w[employee_wages contractor_pay].freeze
  QUARTERLY_FORMS = { "federal_941" => "941", "swica" => "SWICA", "w1" => "W-1", "form_500_payment" => "Form 500" }.freeze
  ID = /\A[1-9]\d{0,18}\z/
  MONEY = /\A-?\d{1,12}(?:\.\d{1,2})?\z/
  Result = Data.define(:status, :before, :after, :notices)

  def initialize(company_id:, payroll_item_id:, employee_id:, actor_id:, reason:, repair:, expected:, apply: false, line_label: nil,
                 line_amount: nil, filed_quarter_ack: nil)
    @company_id = record_id(company_id, "Company ID")
    @item_id = record_id(payroll_item_id, "Paycheck ID")
    @employee_id = record_id(employee_id, "Employee ID")
    @actor_id = record_id(actor_id, "Acting user ID")
    @reason = reason.to_s.strip
    @repair = repair.to_s
    @apply = apply == true
    @line_label = line_label.to_s
    @filed_quarter_ack = filed_quarter_ack.to_s
    raise Error, "Give a reason for the repair." if @reason.blank?
    raise Error, "Choose employee_wages or contractor_pay." unless @repair.in?(REPAIR_TYPES)

    amounts = expected.to_h.stringify_keys
    @expected = EXPECTED_FIELDS.index_with { |field| money(amounts[field], field) }
    if @repair == "contractor_pay"
      @line_amount = money(line_amount, "Line amount")
      raise Error, "Give the name of the line and a positive amount." if @line_label.blank? || !@line_amount.positive?
    end
  end

  def call
    TenantScope.with_company(@company_id) do
      ApplicationRecord.uncached do
        result = nil
        ApplicationRecord.transaction(requires_new: true) do
          result = repair_with_locks
          raise ActiveRecord::Rollback unless @apply
        end
        result
      end
    end
  rescue ActiveRecord::RecordNotFound
    raise Error, "That company or paycheck could not be found."
  rescue ActiveRecord::RecordInvalid => error
    raise Error, "The repair could not be saved. #{error.record.errors.full_messages.to_sentence}"
  rescue EmployeeYearFicaContext::UnreconciledLedgerError
    raise Error, "The worker's yearly Social Security and Medicare wages need review before this repair."
  end

  private

  def repair_with_locks
    @company = Company.find(@company_id)
    period_id = @company.payroll_items.where(id: @item_id).pick(:pay_period_id)
    raise Error, "That paycheck could not be found in this company." unless period_id

    CheckWriteLock.lock!(company_id: @company_id, pay_period_ids: [ period_id ])
    @item = @company.payroll_items.lock.find(@item_id)
    raise Error, "The paycheck belongs to a different worker than the supplied employee ID." unless @item.employee_id == @employee_id

    @period = @item.pay_period
    @employee = @company.employees.find(@item.employee_id)
    @year = @period.pay_date.year
    @wage_date = @item.check_date || @period.pay_date
    @quarters = [ @period.pay_date, @wage_date ].map { |date| (date.month + 2) / 3 }.uniq.sort
    @actor = User.active.find_by(id: @actor_id)
    unless @actor&.staff_member? && @actor.can_access_company?(@company_id)
      raise Error, "Choose an active payroll staff user with access to this company."
    end

    previous = previous_repair
    if previous
      unless previous["request"] == request_values && previous["after_values"]["Paycheck"] == paycheck_values.as_json
        raise Error, "This paycheck already has a repair and its details need review."
      end

      current = report_values
      return Result.new(status: :already_applied, before: current, after: current, notices: annual_filing_notices + open_payroll_notices)
    end

    validate_paycheck!
    filings = validate_filings!
    notices = filing_notices(filings) + open_payroll_notices
    before = report_values
    payment = payment_values
    prior_sources = source_values
    previous_gross = @item.gross_pay.to_d
    prepared_checks = [ prepared_check_label(@item) ]
    if @repair == "employee_wages"
      restore_employee_wages!
    else
      move_contractor_pay!
      adjust_saved_ytd_gross!(@item.gross_pay.to_d - previous_gross)
    end
    PayrollYtdSnapshotRefresh.call(pay_period: @period, employee_ids: [ @employee.id ]) do |check|
      prepared_checks << prepared_check_label(check)
    end
    prepared_checks = prepared_checks.compact.uniq
    if prepared_checks.any?
      notices << "These checks will show as not prepared because their pay stub's year-to-date changes. " \
        "If they were already handed out, mark them printed first. Otherwise make a new check package."
      notices.concat(prepared_checks)
    end
    @item.reload
    assert_payment!(payment)
    after = report_values
    current_review = PayrollReview::CalculationSnapshot.new(pay_period: @period).call

    if @apply
      # Recalculate current report/review fingerprints. Never replace the
      # checksum of the approval or filing evidence actually seen at the time.
      AuditLog.record!(user: @actor, company_id: @company_id, organization_id: @company.organization_id,
        action: ACTION, record_type: "PayrollItem", record_id: @item.id, metadata: {
          reason: @reason, employee_id: @employee_id, request: request_values, before_values: before.as_json, after_values: after.as_json,
          before_sources: prior_sources, after_sources: source_values,
          calculation_checksum: current_review.fetch(:checksum), filed_quarter_ack: @filed_quarter_ack.presence
        }.compact)
    end
    Result.new(status: @apply ? :applied : :dry_run, before: before, after: after, notices: notices)
  end

  def previous_repair
    AuditLog.where(company_id: @company_id, action: ACTION, record_type: "PayrollItem", record_id: @item_id)
      .newest_first.pick(:metadata)
  end

  def prepared_check_label(check)
    return if check.check_printed_at.present? || !check.check_prepared?

    date = check.check_date || check.pay_period.pay_date
    "#{date.iso8601} (payroll #{check.pay_period_id}, check #{check.check_number.presence || 'number not assigned'})"
  end

  def adjust_saved_ytd_gross!(increase)
    # Match commit and void's employee-then-company aggregate lock order.
    employee_total = EmployeeYtdTotal.lock.find_by(company_id: @company_id, employee_id: @employee_id, year: @year)
    company_total = CompanyYtdTotal.lock.find_by(company_id: @company_id, year: @year)
    # Full add/subtract also rebuilds retirement and changes other totals.
    # The label repair only changes gross, so apply the exact decimal delta.
    [ employee_total, company_total ].compact.each do |total|
      total.update!(gross_pay: total.gross_pay.to_d + increase)
    end
  end

  def record_id(value, label)
    return value.to_i if ID.match?(value.to_s) && value.to_i <= 2**63 - 1

    raise Error, "#{label} must be a positive whole number."
  end

  def money(value, label)
    return value.to_d if MONEY.match?(value.to_s)

    raise Error, "#{label.humanize} must be given in dollars and cents."
  end

  def request_values
    { "repair" => @repair, "expected" => @expected.transform_values { |value| value.to_s("F") },
      "line_label" => @line_label, "line_amount" => @line_amount&.to_s("F") }
  end

  def validate_paycheck!
    raise Error, "This paycheck was voided." if @item.voided? || @period.voided? || @item.payroll_reversed_at?
    raise Error, "This payroll is still open. Repair only a final paycheck." unless @period.committed?
    if @period.correction_run? || @period.corrects_pay_period_id? || @period.superseded_by_id? ||
        @item.correction_entry? || @item.financial_correction_origin_item_id? ||
        @item.correction_payroll_items.exists? || @company.payroll_items.exists?(financial_correction_origin_item_id: @item.id) ||
        TimeTrackingFinancialCorrectionLink.exists?(company_id: @company_id, predecessor_payroll_item_id: @item.id)
      raise Error, "This paycheck has a correction. Review the correction history first."
    end
    if @item.legacy_disposition || @item.fica_basis_proof || @item.certified_calculated_at? || @wage_date.year != @year
      raise Error, "This paycheck has special reporting history. Review it separately."
    end
    raise Error, "This paycheck is no longer marked as contractor pay." unless @item.contractor?

    @expected.each do |field, amount|
      raise Error, "The saved #{field.humanize.downcase} differs from the expected amount." unless @item[field].to_d == amount
    end
  end

  def validate_filings!
    records = PayrollFilingRecord.where(company_id: @company_id, tax_year: @year)
    annual = records.where(filing_type: PayrollFilingRecord::ANNUAL_TYPES).map { |record| "#{record.display_name} #{@year}" }.uniq.sort
    if annual.any?
      raise Error, "Recorded annual filing blocks this repair. #{annual.join(', ')}."
    end

    filings = recorded_quarterly_filings(records)
    names = filings.map { |form, quarter| "#{form} #{@year} Q#{quarter}" }.sort
    return filings if @filed_quarter_ack.split(", ", -1).sort == names

    if names.empty?
      raise Error, "There are no recorded quarterly filings to acknowledge for this paycheck."
    end

    raise Error, "Recorded quarterly filings block this repair. Review each filing and pass FILED_QUARTER_ACK='#{names.join(', ')}' to confirm all of them."
  end

  def recorded_quarterly_filings(records)
    filings = records.where(filing_type: QUARTERLY_FORMS.keys, quarter: @quarters).map do |record|
      form = record.filing_type == "federal_941" && record.amendment? ? "941-X" : QUARTERLY_FORMS.fetch(record.filing_type)
      [ form, record.quarter ]
    end
    packets = QuarterlyCompliancePacket.where(company_id: @company_id, year: @year, quarter: @quarters)
    tasks = QuarterlyComplianceTask.joins(:quarterly_compliance_packet)
      .where(quarterly_compliance_packet_id: packets.select(:id), task_type: QuarterlyCompliancePacket::TASK_FILING_TYPES.keys)
    filed_tasks = tasks.where.not(filed_at: nil).or(tasks.where(status: %w[filed filed_and_paid]))
    filed_tasks.pluck(:task_type, "quarterly_compliance_packets.quarter").each do |task_type, quarter|
      filings << [ QUARTERLY_FORMS.fetch(QuarterlyCompliancePacket::TASK_FILING_TYPES.fetch(task_type)), quarter ]
    end
    packets.where(status: %w[filed filed_and_paid]).pluck(:quarter).each do |quarter|
      filings << [ "Quarterly payroll packet", quarter ]
    end
    if Form500Filing.exists?(company_id: @company_id, pay_period_id: @period.id, status: %w[paid filed])
      filings << [ "Form 500", (@period.pay_date.month + 2) / 3 ]
    end
    filings.uniq
  end

  def filing_notices(filings)
    notices = annual_filing_notices
    if filings.any?
      notices << "Acknowledged recorded quarterly filings: #{@filed_quarter_ack}."
    end
    return notices unless @repair == "employee_wages"

    @quarters.each do |quarter|
      due_date = QuarterlyFilingDeadline.weekday(QuarterlyFilingDeadline.nominal(@year, quarter))
      past_due = PayrollBusinessClock.today > due_date
      next unless past_due || filings.any? { |_form, filed_quarter| filed_quarter == quarter }

      label = "#{@year} Q#{quarter}"
      notices << "#{label} is past its 941 due date (#{due_date.iso8601}). This quarter may already have been filed outside the app." if past_due
      notices << "If #{label} was filed, review the before and after figures below for the amendment. " \
        "Cover 941 lines 5a and 5c wages and tax, SWICA wages and withholding, and Form 500 and W-1 withholding."
    end
    notices
  end

  def annual_filing_notices
    return [] unless @year < PayrollBusinessClock.today.year

    [ "W-2s or 1099s for #{@year} may already have been filed outside the app." ]
  end

  def open_payroll_notices
    worker_periods = @company.payroll_items.where(employee_id: @employee_id).financially_reportable.select(:pay_period_id)
    open_periods = @company.pay_periods.reportable_periods.where(id: worker_periods, status: %w[draft calculated approved]).order(:pay_date, :id)
    labels = open_periods.pluck(:id, :pay_date, :status).map { |id, date, status| "#{date.iso8601} (payroll #{id}, #{status})" }
    labels.empty? ? [] : [ "Recalculate these before finishing them: #{labels.join(', ')}." ]
  end

  def restore_employee_wages!
    type = @employee.payroll_compensation_on(@period.end_date).employment_type
    context = @item.calculation_context_snapshot
    recorded_type = PayrollCalculationContext.employee_value(context, :employment_type)
    unless type.in?(%w[hourly salary]) && (recorded_type.blank? || recorded_type == type)
      raise Error, "The saved employee pay setup does not match this repair."
    end

    gross = @item.gross_pay.to_d
    reported = W2GuTaxableWages.for_item(@item)
    annual = AnnualTaxConfig.current(@year, lock: true)
    raise Error, "The tax rules for this year need verification." unless annual

    rules = @item.tax_rule_snapshot
    expected_rules = { "tax_year" => @year, "social_security_wage_base" => annual.ss_wage_base,
      "social_security_rate" => annual.ss_rate, "medicare_rate" => annual.medicare_rate,
      "additional_medicare_rate" => annual.additional_medicare_rate, "additional_medicare_threshold" => annual.additional_medicare_threshold }
    unless expected_rules.all? { |key, value| !rules.key?(key) || rules[key].to_d == value.to_d } &&
        rules["engine"] != "contractor_no_withholding" && !rules.dig("annual_fica_context", "mode")
      raise Error, "The saved tax rules do not match the employee tax rules for this year."
    end

    ledger = EmployeeYearFicaContext.new(employee: @employee, year: @year, excluding_pay_period_id: @period.id)
    tips = (@item.cash_tips_reported || @item.reported_tips).to_d
    calculated = ledger.recorded_increment(wages_delta: gross, tips_delta: tips, rules: expected_rules)
    fica = TAX_FIELDS - %w[withholding_tax additional_withholding]
    unless gross.positive? && reported[:medicare] == gross && calculated[:medicare_taxable_wages] == gross &&
        calculated.values_at(:social_security_taxable_wages, :social_security_taxable_tips).sum == gross &&
        calculated[:additional_medicare_taxable_wages].zero? &&
        fica.all? { |field| @item[field].to_d == calculated.fetch(field.to_sym) }
      raise Error, "Social Security and Medicare do not match the employee rates for this pay."
    end

    @item.update!(employment_type: type, **calculated.slice(*BASE_FIELDS.map(&:to_sym)),
      fit_taxable_wages: reported[:box1], tax_rule_snapshot: expected_rules.merge(rules).merge(
        "annual_fica_context" => ledger.snapshot))
  end

  def move_contractor_pay!
    type = PayrollCalculationContext.employee_value(@item.calculation_context_snapshot, :contractor_pay_type) ||
      @employee.payroll_compensation_on(@period.end_date).contractor_pay_type
    unless type == "hourly" && (TAX_FIELDS - %w[withholding_tax additional_withholding]).all? { |field| @item[field].to_d.zero? }
      raise Error, "This repair needs an hourly contractor paycheck with no Social Security or Medicare tax."
    end

    adjustments = @item.payroll_adjustments.deep_dup
    adjustment_matches = adjustments.each_index.select do |index|
      adjustment = adjustments.fetch(index)
      adjustment["label"] == @line_label && adjustment["treatment"] == "non_taxable_addition" &&
        PayrollItem.normalize_payroll_adjustments([ adjustment ]).any? { |entry| entry["active"] }
    end
    fields = @item.payroll_item_field_entries.active.by_treatment("non_taxable_addition").where(label: @line_label).to_a
    scalar = @line_label == "Non-Taxable Pay" && @item.non_taxable_pay.to_d.nonzero?
    sources = adjustment_matches.map { |index| adjustments.fetch(index).fetch("amount").to_d } + fields.map(&:amount)
    sources << @item.non_taxable_pay if scalar
    earnings = @item.payroll_item_earnings.where(category: PayrollEarningsRounding::NON_TAXABLE_CATEGORIES, label: @line_label).to_a
    earning = earnings.first
    unless sources == [ @line_amount ] && earnings.size <= 1 &&
        (!earning || (earning.amount == @line_amount && earning.hours.to_d.zero? && earning.rate.to_d.zero?))
      raise Error, "The non-taxable line is missing, ambiguous, or differs from the expected amount."
    end

    label = "Pay for earlier work — #{@line_label}"
    if @item.payroll_item_earnings.exists?(label: label) || Array(@item.custom_earnings).any? { |row| row["label"] == label }
      raise Error, "An earnings line with the repaired name already exists."
    end

    attributes = { gross_pay: @item.gross_pay + @line_amount }
    if adjustment_matches.any?
      adjustment = adjustments.fetch(adjustment_matches.first)
      adjustment["treatment"] = "taxable_addition"
      adjustment["label"] = label
      @item.mark_payroll_adjustments_overridden!
      attributes[:payroll_adjustments] = adjustments
    else
      fields.first&.update!(active: false)
      attributes[:non_taxable_pay] = 0 if scalar
      attributes[:custom_earnings] = Array(@item.custom_earnings) + [ { "label" => label, "amount" => @line_amount.to_f } ]
      @item.mark_custom_earnings_overridden!
    end
    earning ||= @item.payroll_item_earnings.build
    earning.update!(category: "other", label: label, amount: @line_amount, hours: nil, rate: nil)
    @item.update!(**attributes)
  end

  def payment_values
    entries = @item.payroll_liability_entries.order(:id)
    allocations = PayrollLiabilityCheckAllocation.where(company_id: @company_id, payroll_liability_entry_id: entries.select(:id)).order(:id)
    payments = @company.non_employee_checks.where(id: allocations.select(:non_employee_check_id)).order(:id)
    [ @item.attributes.slice(*PAYMENT_FIELDS), @item.effective_payment_delivery_method,
      @item.direct_deposit_payment_confirmation&.attributes, entries.map(&:attributes), allocations.map(&:attributes),
      payments.pluck(:id, :amount, :paid_at, :payment_date, :payment_method, :check_number, :voided) ]
  end

  def assert_payment!(before)
    other_pay = non_taxable_pay
    unless before == payment_values && (@item.gross_pay.to_d + other_pay - @item.total_deductions.to_d).round(2) == @item.net_pay
      raise Error, "The repair would change the payment or its taxes, or the pay stub does not add up."
    end
    return unless @repair == "contractor_pay"

    unless PayrollEarningsRounding.taxable_total(@item) == @item.gross_pay
      raise Error, "The saved earnings do not add up to the repaired gross pay."
    end
  end

  def non_taxable_pay
    (@item.non_taxable_pay.to_d + @item.non_taxable_payroll_adjustments_total.to_d +
      @item.non_taxable_payroll_field_entries_total.to_d).round(2)
  end

  def paycheck_values
    @item.attributes.slice("employment_type", *EXPECTED_FIELDS, *BASE_FIELDS, "check_number", "payment_delivery_method",
      "total_deductions").merge("non_taxable_total" => non_taxable_pay,
        "earnings" => @item.payroll_item_earnings.order(:id).pluck(:category, :label, :amount),
        "line_amount" => @line_amount)
  end

  def source_values
    @item.attributes.slice("non_taxable_pay", "payroll_adjustments", "custom_earnings")
      .merge("custom_column_sources" => @item.custom_columns_data.to_h.slice(
        "payroll_adjustments_overridden", "custom_earnings_overridden",
        PayrollItem::PAYROLL_ADJUSTMENTS_SOURCE_KEY, PayrollItem::CUSTOM_EARNINGS_SOURCE_KEY),
        "field_entries" => @item.payroll_item_field_entries.order(:id).pluck(:id, :label, :tax_treatment, :active, :amount),
        "annual_fica_context" => @item.tax_rule_snapshot["annual_fica_context"]).as_json
  end

  def report_values
    w2 = W2GuAggregator.new(@company, @year).generate
    row = w2[:employees].find { |employee| employee[:employee_id] == @employee.id } || {}
    contractor = Form1099NecAggregator.new(@company, @year).generate[:all_contractors]
      .find { |entry| entry[:employee_id] == @employee.id } || {}
    totals = @employee.ytd_totals_before(year: @year, pay_date: Date.new(@year + 1, 1, 1),
      pay_period_id: 0, for_reporting: true)
    result = {
      "Paycheck" => paycheck_values,
      "Worker's year" => totals.slice(:gross_pay, :net_pay, :withholding_tax, :additional_withholding, :social_security_tax, :medicare_tax),
      "W-2" => row.slice(:box1_wages_tips_other_comp, :box2_federal_income_tax_withheld, :box3_social_security_wages,
        :box4_social_security_tax_withheld, :box5_medicare_wages_tips, :box6_medicare_tax_withheld, :box7_social_security_tips),
      "1099" => contractor.slice(:total_compensation, :federal_withheld, :requires_filing)
    }
    @quarters.each do |quarter|
      packet = QuarterlyCompliancePacketBuilder.new(@company, @year, quarter).generate
      result["941 Q#{quarter}"] = packet.dig(:federal_941, :report, :lines).compact
      result["SWICA Q#{quarter}"] = packet.dig(:swica, :totals)
      result["Form 500 Q#{quarter}"] = { withholding: packet.dig(:form_500, :total_guam_withholding) }
      result["W-1 Q#{quarter}"] = { withholding: packet.dig(:w1, :total_guam_withholding) }
    end
    result
  end
end
