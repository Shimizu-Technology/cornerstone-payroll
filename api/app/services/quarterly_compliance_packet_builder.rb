# frozen_string_literal: true

class QuarterlyCompliancePacketBuilder
  MONTHS_BY_QUARTER = {
    1 => [ 1, 2, 3 ],
    2 => [ 4, 5, 6 ],
    3 => [ 7, 8, 9 ],
    4 => [ 10, 11, 12 ]
  }.freeze

  attr_reader :company, :year, :quarter

  def initialize(company, year, quarter, pay_period_scope: PayPeriod.reportable_committed, client_view: false, federal_line12_override: nil, federal_task_data: nil)
    @pay_period_scope = pay_period_scope
    @client_view = client_view
    @federal_line12_override = federal_line12_override
    @federal_941_task_data = federal_task_data
    @company = company
    @year = Integer(year)
    @quarter = Integer(quarter)
    raise ReportValidationError, "quarter must be 1, 2, 3, or 4" unless MONTHS_BY_QUARTER.key?(@quarter)
  end

  # The quarter's W-1 Guam withholding total as a decimal, without building the
  # full packet. Like the W-1 worksheet, each pay date is rounded to the cent.
  def w1_total
    filing_records.group_by { |record| pay_date_for_record(record) }
      .sum(0.to_d) { |_pay_date, rows| rows.sum(0.to_d) { |row| row.total_income_tax_withheld.to_d }.round(2) }
  end

  def generate
    report = {
      meta: meta,
      due_dates: @client_view ? { official_due_date: due_date.iso8601 } : due_dates,
      source_rules: source_rules,
      workflow: @client_view ? nil : workflow_section,
      pay_periods: pay_period_rows,
      form_500: form_500_section,
      w1: w1_section,
      swica: swica_section,
      federal_941: federal_941_section,
      employee_completeness: FilingEmployeeCompleteness.for(Employee.where(company_id: company.id, id: swica_section[:employees].map { |row| row[:employee_id] }).order(:last_name, :first_name, :id)),
      review_checks: review_checks,
      component_taxability: component_taxability
    }
    if @client_view
      report[:form_500][:deposits].each { |deposit| deposit.except!(:notes, :confirmation_number, :receipt_attached) }
      report.delete(:workflow)
      report.delete(:review_checks)
      report[:federal_941].delete(:filing_steps)
      report[:w1].except!(:filing_steps, :tie_out)
      report[:swica].except!(:filing_steps, :tie_out)
      report[:federal_941][:deposit_schedule].delete(:firm_payment_policy)
      report[:federal_941][:deposit_schedule].except!(:note, :determination_version, :stored_line16_box, :stored_line12, :worksheet_fingerprint, :needs_second_review)
    end
    report
  end

  def federal_report
    federal_941_section.fetch(:report)
  end

  def federal_filing_preparation
    federal_941_section.fetch(:deposit_schedule)
  end

  def federal_confirmation_snapshot
    federal_determination&.confirmation_snapshot
  end

  private

  def federal_determination
    return @federal_determination if defined?(@federal_determination)

    @federal_determination = FederalDepositScheduleDetermination.for_company_year(company: company, year: year)
  end

  def quarter_start
    @quarter_start ||= Date.new(year, MONTHS_BY_QUARTER.fetch(quarter).first, 1)
  end

  def quarter_end
    @quarter_end ||= Date.new(year, MONTHS_BY_QUARTER.fetch(quarter).last, -1)
  end

  def due_date
    @due_date ||= QuarterlyFilingDeadline.weekday(QuarterlyFilingDeadline.nominal(year, quarter))
  end

  def internal_target_date
    @internal_target_date ||= QuarterlyFilingDeadline.weekday(quarter_end + 7.days)
  end

  def pay_periods
    @pay_periods ||= @pay_period_scope
                              .where(company_id: company.id, pay_date: quarter_start..quarter_end)
                              .order(:pay_date, :id)
  end

  def historical_payroll_source
    @historical_payroll_source ||= HistoricalPayrollFilingSource.new(company)
  end

  def historical_records
    return @historical_records if defined?(@historical_records)

    scope = company.historical_import_batches
                   .joins(:historical_paychecks)
                   .where(status: "locked", historical_paychecks: { pay_date: quarter_start..quarter_end })
    @historical_records = if scope.exists?
      historical_payroll_source.validate!(range: quarter_start..quarter_end)
      historical_payroll_source.records(range: quarter_start..quarter_end)
    else
      []
    end
  end

  def filing_records
    @filing_records ||= payroll_items + historical_records
  end

  def payroll_items
    @payroll_items ||= wage_paid_items(quarter_start..quarter_end)
      .includes(:payroll_item_earnings, :payroll_item_deductions, :employee, :pay_period)
      .where.not(employment_type: "contractor")
      .to_a
  end

  def excluded_contractor_items
    @excluded_contractor_items ||= wage_paid_items(quarter_start..quarter_end)
      .includes(:employee, :pay_period).where(employment_type: "contractor").to_a
  end

  def wage_paid_items(range)
    PayrollItem.joins(:pay_period)
      .where(company_id: company.id, pay_period_id: @pay_period_scope.where(company_id: company.id).select(:id))
      .financially_reportable.reportable
      .where("COALESCE(payroll_items.check_date, pay_periods.pay_date) >= ?", range.begin)
      .where("COALESCE(payroll_items.check_date, pay_periods.pay_date) #{range.exclude_end? ? '<' : '<='} ?", range.end)
  end

  def form500_payroll_items
    @form500_payroll_items ||= PayrollItem.where(company_id: company.id, pay_period_id: pay_periods.select(:id))
      .financially_reportable.reportable.where.not(employment_type: "contractor").to_a
  end

  def meta
    {
      report_type: "quarterly_compliance_packet",
      company_id: company.id,
      company_name: company.name,
      ein: company.ein,
      company_address_line1: company.address_line1,
      company_address_line2: company.address_line2,
      company_city: company.city,
      company_state: company.state,
      company_zip: company.zip,
      year: year,
      quarter: quarter,
      quarter_label: "Q#{quarter} #{year}",
      quarter_start: quarter_start.iso8601,
      quarter_end: quarter_end.iso8601,
      period_basis: "wage_paid_date",
      generated_at: Time.current.iso8601,
      pay_periods_included: native_pay_period_rows.length + historical_pay_period_count,
      source_summary: {
        **(prior_provider_history? ? { historical_source_systems: historical_source_systems } : {}),
        cornerstone: {
          pay_period_count: native_pay_period_rows.length,
          payroll_item_count: payroll_items.length
        },
        quickbooks: {
          pay_period_count: historical_pay_period_count,
          record_count: historical_records.length,
          opening_summary_count_excluded: historical_payroll_source.opening_summary_count(range: quarter_start..quarter_end)
        }
      },
      document_status: "draft_not_filed"
    }
  end

  def due_dates
    {
      official_due_date: due_date.iso8601,
      internal_target_date: internal_target_date.iso8601,
      form_500_policy: "per_pay_period",
      notes: [
        "Quarterly filing periods are based on pay date/check date, not pay-period end date.",
        "Cornerstone's operating policy is to prepare quarterly filings in the first week after quarter end.",
        "Cornerstone's operating policy is to deposit Form 500 amounts with each pay period even when the legal schedule may allow less frequent deposits."
      ]
    }
  end

  def historical_source_systems
    @historical_source_systems ||= historical_payroll_source.source_systems(range: quarter_start..quarter_end)
  end

  def prior_provider_history?
    historical_source_systems.include?("prior_provider")
  end

  def source_rules
    {
      guam_track: "Guam withholding belongs to Form 500 and W-1; SWICA reports quarterly employee wage detail.",
      federal_track: "Federal Form 941 reports Social Security, Medicare, Additional Medicare, deposits, and liability schedule.",
      form_941_guam_lines_2_3: "Skipped by default for Guam employers unless employees are subject to U.S. federal income tax withholding.",
      schedule_b: "Schedule B is a liability schedule by pay date, not a payment list.",
      imported_payroll: prior_provider_history? ?
        "Locked historical wages (QuickBooks import or prior-provider history) feed quarterly W-1, SWICA, and Form 941 review. They never create a new Form 500 payment or Cornerstone payroll liability." :
        "Locked QuickBooks wages feed quarterly W-1, SWICA, and Form 941 review. They never create a new Form 500 payment or Cornerstone payroll liability."
    }
  end

  def pay_period_rows
    @pay_period_rows ||= native_pay_period_rows + historical_pay_period_rows
  end

  def native_pay_period_rows
    @native_pay_period_rows ||= payroll_items.group_by(&:pay_period_id).values.map do |period_items|
      period = period_items.first.pay_period
      {
        id: period.id,
        source: "cornerstone",
        read_only: false,
        start_date: period.start_date.iso8601,
        end_date: period.end_date.iso8601,
        pay_date: period_items.map { |item| pay_date_for_record(item) }.max.iso8601,
        wage_paid_dates: period_items.map { |item| pay_date_for_record(item).iso8601 }.uniq.sort,
        employee_count: period_items.map(&:employee_id).uniq.count,
        gross_pay: money(period_items.sum(&:gross_pay)),
        net_pay: money(period_items.sum(&:net_pay)),
        deductions: money(deductions_total(period_items)),
        guam_withholding: money(total_income_tax_withheld(period_items)),
        social_security_tax: money(period_items.sum(&:social_security_tax)),
        medicare_tax: money(period_items.sum(&:medicare_tax)),
        employer_social_security_tax: money(period_items.sum(&:employer_social_security_tax)),
        employer_medicare_tax: money(period_items.sum(&:employer_medicare_tax)),
        federal_941_liability: money(federal_liability_for_items(period_items))
      }
    end.sort_by { |row| [ row[:pay_date], row[:id] ] }
  end

  def historical_pay_period_rows
    @historical_pay_period_rows ||= historical_records
      .group_by { |record| historical_period_group_key(record) }
      .map do |key, records|
        first = records.first
        {
          id: key,
          source: first.source_system == "prior_provider" ? "prior_provider" : "quickbooks",
          read_only: true,
          payment_status: "paid_before_cornerstone",
          record_type: first.record_type,
          start_date: records.map(&:period_start).compact.min&.iso8601,
          end_date: records.map(&:period_end).compact.max&.iso8601,
          pay_date: records.map(&:pay_date).max.iso8601,
          employee_count: records.map(&:employee_id).uniq.count,
          gross_pay: money(records.sum(&:gross_pay)),
          net_pay: money(records.sum(&:net_pay)),
          deductions: money(records.sum { |record| record.pretax_deductions + record.after_tax_deductions }),
          guam_withholding: money(total_income_tax_withheld(records)),
          social_security_tax: money(records.sum(&:social_security_tax)),
          medicare_tax: money(records.sum(&:medicare_tax)),
          employer_social_security_tax: money(records.sum(&:employer_social_security_tax)),
          employer_medicare_tax: money(records.sum(&:employer_medicare_tax)),
          federal_941_liability: money(federal_liability_for_records(records))
        }
      end
      .sort_by { |row| [ row[:pay_date], row[:id] ] }
  end

  def workflow_section
    return nil unless persisted_packet

    persisted_packet.workflow_payload
  end

  def persisted_packet
    return @persisted_packet if defined?(@persisted_packet)

    @persisted_packet = QuarterlyCompliancePacket.find_by(company: company, year: year, quarter: quarter)
  end

  def form500_filings_by_pay_period_id
    @form500_filings_by_pay_period_id ||= Form500Filing.where(company_id: company.id, pay_period_id: pay_periods.select(:id)).index_by(&:pay_period_id)
  end

  def form_500_section
    @form_500_section ||= begin
      items_by_period = form500_payroll_items.group_by(&:pay_period_id)
      deposits = pay_periods.map do |period|
        filing = form500_filings_by_pay_period_id[period.id]
        {
          pay_period_id: period.id,
          pay_date: period.pay_date.iso8601,
          quarter_ending: quarter_end.iso8601,
          amount: filing&.payment_amount.nil? ? nil : money(filing.payment_amount),
          expected_amount: money(total_income_tax_withheld(items_by_period.fetch(period.id, []))),
          status: filing&.status || "needs_payment_confirmation",
          payment_date: filing&.payment_date&.iso8601,
          confirmation_number: filing&.confirmation_number,
          receipt_attached: filing&.receipt_attached || false,
          notes: filing&.notes
        }
      end

      {
        policy: "per_pay_period",
        period_basis: "pay_period_pay_date",
        total_guam_withholding: money(total_income_tax_withheld(form500_payroll_items)),
        historical_payroll_excluded: true,
        excluded_historical_withholding: money(total_income_tax_withheld(historical_records)),
        historical_exclusion_note: "#{prior_provider_history? ? 'Historical' : 'QuickBooks'} payroll was paid before Cornerstone and does not create a second Form 500 deposit or payment task.",
        total_confirmed_payments: money(deposits.select { |row| row[:payment_date].present? && !row[:amount].nil? }.sum { |row| row[:amount].to_f }),
        unconfirmed_amount_count: deposits.count { |row| row[:payment_date].present? && row[:amount].nil? },
        unreconciled_balance: money(total_income_tax_withheld(form500_payroll_items).to_f - deposits.select { |row| row[:payment_date].present? && !row[:amount].nil? }.sum { |row| row[:amount].to_f }),
        deposits: deposits
      }
    end
  end

  def w1_section
    @w1_section ||= begin
      daily = liability_rows_by_pay_date(filing_records, :total_income_tax_withheld)
      {
        filing_channel: "GuamTax.com Quarterly -> W-1",
        quarter_ending_month: quarter_end.month,
        quarter_ending_year: year,
        daily_liabilities: daily,
        monthly_liabilities: monthly_totals(daily, :amount),
        total_guam_withholding: money(daily.sum { |row| row[:amount].to_f }),
        credits_adjustments: nil,
        balance_due_or_overpayment: nil,
        filing_status: "not_started",
        tie_out: tie_out(
          label: "W-1 Guam withholding",
          expected: total_income_tax_withheld(filing_records),
          actual: daily.sum { |row| row[:amount].to_f }
        ),
        filing_steps: [
          "Log in to GuamTax.com.",
          "Choose Quarterly, then W-1.",
          "File the W-1 for #{quarter_end.strftime('%B %Y')}.",
          "Enter withholding liability by actual pay date from this worksheet.",
          "Review Form 500 payments retrieved by GuamTax.",
          "Record the filing confirmation and attach proof in Cornerstone Payroll."
        ]
      }
    end
  end

  def swica_section
    @swica_section ||= begin
      employees = employee_rows
      {
        filing_channel: "GuamTax.com Quarterly -> SWICA (SW-2)",
        filing_status: "not_started",
        employees: employees,
        totals: {
          employee_count: employees.length,
          total_wages: money(employees.sum { |row| row[:swica_wages].to_f }),
          total_tax_withheld: money(employees.sum { |row| row[:guam_withholding].to_f })
        },
        excluded_contractor_summary: {
          employee_count: excluded_contractor_items.map(&:employee_id).uniq.length,
          item_count: excluded_contractor_items.length,
          total_wages: money(excluded_contractor_items.sum(&:gross_pay))
        },
        filing_upload_supported: false,
        filing_upload_note: "Cornerstone does not yet generate the complete GuamTax SWICA upload sequence (A, B, W, T, and F records). Use the SW-2 review form or enter the return in GuamTax.",
        wage_record_export_ready: swica_upload_validation[:ready],
        wage_record_export_note: swica_upload_validation[:ready] ?
          "Code W wage-detail records are available for accountant review. This draft is not a complete GuamTax filing upload." :
          swica_upload_validation[:message],
        wage_record_validation_errors: swica_upload_validation[:errors],
        filing_steps: [
          "Log in to GuamTax.com.",
          "Choose Quarterly, then SWICA (SW-2).",
          "Use File SWICA for manual entry. Cornerstone's text export contains Code W wage-detail records only and is not a complete filing upload.",
          "Confirm employee count, total wages, and total tax withheld against this worksheet.",
          "Record the filing confirmation and attach proof in Cornerstone Payroll."
        ],
        tie_out: tie_out(
          label: "SWICA wages and withholding",
          expected: filing_records.sum(&:gross_pay),
          actual: employees.sum { |row| row[:swica_wages].to_f }
        )
      }
    end
  end

  def federal_941_task_data
    @federal_941_task_data ||= persisted_packet&.quarterly_compliance_tasks&.find_by(task_type: "federal_941")&.data || {}
  end

  def worksheet_fingerprint
    fields = federal_941_task_data.slice(*QuarterlyComplianceTask::FEDERAL_WORKSHEET_FIELDS)
    Digest::SHA256.hexdigest(JSON.generate(fields.sort.to_h)) if fields.present?
  end

  def estimated_prior_line12(current, line12)
    return unless current&.confirmed? && line12 >= 2_500 && line12 < 100_000

    prior_end = quarter_start - 1
    prior_quarter = (prior_end.month + 2) / 3
    return if current.filed_line12("#{prior_end.year}_q#{prior_quarter}")

    report = Form941GuAggregator.new(company, prior_end.year, prior_quarter, pay_period_scope: @pay_period_scope).generate
    report.dig(:lines, :line12_total_after_credits).to_d if report.dig(:meta, :pay_periods_included).positive?
  end

  def federal_941_section
    @federal_941_section ||= begin
      aggregator = Form941GuAggregator.new(company, year, quarter, pay_period_scope: @pay_period_scope)
      report = aggregator.generate
      calculated_line12 = report.dig(:lines, :line12_total_after_credits).to_d
      line12 = (@federal_line12_override || federal_941_task_data["final_line12"].presence || calculated_line12).to_d
      report[:lines][:line12_total_after_credits] = line12.to_f
      if federal_941_task_data["line13_deposits"].present?
        report[:lines][:line13_total_deposits] = federal_941_task_data["line13_deposits"].to_d.to_f
      end
      range = quarter_start..quarter_end
      current = federal_determination
      previous = FederalDepositScheduleDetermination.for_company_year(company: company, year: year - 1)
      raw = aggregator.recorded_daily_liabilities(range: Date.new(year, 1, 1)..quarter_end)
      previous_raw = Form941GuAggregator.new(company, year - 1, 4, include_historical: false, pay_period_scope: @pay_period_scope)
        .recorded_daily_liabilities(range: Date.new(year - 1, 1, 1)..Date.new(year - 1, 12, 31))
      resolution = FederalDepositScheduleResolver.new(
        determination: current, previous_determination: previous, quarter_range: range,
        liabilities: raw, previous_liabilities: previous_raw, line12: line12,
        estimated_prior_line12: estimated_prior_line12(current, line12)
      ).call
      rounding = report.dig(:withholding_reconciliation, :employer_rounding_residual).to_d
      recorded_total = raw.sum(0.to_d) { |date, amount| range.cover?(date) ? amount : 0 }
      reviewed_rounding = line12 - recorded_total == rounding ? rounding : 0
      liabilities = Federal941FilingLiabilities.new(raw: raw, range: range, line12: line12, reviewed_rounding: reviewed_rounding)
      {
        filing_channel: "IRS Form 941",
        filing_status: "not_started",
        report: report,
        deposit_schedule: resolution.merge(
          final_line12: line12.to_s("F"),
          stored_line16_box: federal_941_task_data["final_line16_box"],
          stored_line12: federal_941_task_data["final_line12"].presence,
          needs_second_review: current&.needs_second_review? || false,
          determination_version: current&.lock_version,
          worksheet_fingerprint: worksheet_fingerprint,
          liability_ties_out: liabilities.ties_out?,
          worksheet_reconciled: quarter == 4 && QuarterlyComplianceTask.reconciled_worksheet?(federal_941_task_data),
          employer_rounding_residual: liabilities.rounding_residual.to_f,
          employer_rounding_date: liabilities.rounding_date,
          unallocated_reduction: liabilities.unallocated_reduction.to_f,
          monthly_liabilities: resolution[:line16_box] == 2 ? liabilities.monthly.map { |row| row.merge(total_liability: row[:total_liability].to_f) } : [],
          daily_liabilities: resolution[:line16_box] == 3 ? liabilities.daily.map { |row| row.merge(amount: row[:amount].to_f) } : [],
          firm_payment_policy: "pay_each_pay_period",
          note: "Use wages-paid dates to report federal liabilities. Firm payments and EFTPS receipt dates are tracked separately."
        ),
        filing_steps: [
          "Prepare IRS Form 941 for #{report.dig(:meta, :quarter_label)}.",
          "For Guam employers, leave lines 2 and 3 blank unless employees are subject to U.S. federal income tax withholding.",
          "Enter Social Security wages, Social Security tips, Medicare wages/tips, and Additional Medicare from this worksheet.",
          "Complete Part 2 using monthly liability or Schedule B as required.",
          "Record filing/payment confirmations and attach proof in Cornerstone Payroll."
        ]
      }
    end
  end

  def employee_rows
    employees_by_id = Employee.where(company_id: company.id, id: filing_records.map(&:employee_id).uniq).index_by(&:id)

    filing_records.group_by(&:employee_id).filter_map do |employee_id, records|
      employee = employees_by_id[employee_id]
      next unless employee

      gross = records.sum(&:gross_pay)
      next if gross.to_f.zero? && total_income_tax_withheld(records).zero?

      {
        employee_id: employee.id,
        name: employee.full_name,
        ssn_last_four: employee.ssn_last_four,
        status: employee.status,
        termination_date: employee.termination_date&.iso8601,
        gross_pay: money(gross),
        net_pay: money(records.sum(&:net_pay)),
        deductions: money(records.sum { |record| deductions_for_record(record) }),
        swica_wages: money(gross),
        reported_tips: money(records.sum(&:reported_tips)),
        non_taxable_pay: money(records.sum { |record| non_taxable_pay_for_record(record) }),
        guam_withholding: money(total_income_tax_withheld(records)),
        social_security_tax: money(records.sum(&:social_security_tax)),
        employer_social_security_tax: money(records.sum(&:employer_social_security_tax)),
        medicare_tax: money(records.sum(&:medicare_tax)),
        employer_medicare_tax: money(records.sum(&:employer_medicare_tax)),
        federal_941_liability: money(federal_liability_for_records(records)),
        social_security_wages: money(records.sum { |record| social_security_wages_for_record(record) }),
        social_security_tips: money(records.sum { |record| social_security_tips_for_record(record) }),
        medicare_wages_tips: money(records.sum { |record| medicare_wages_for_record(record) }),
        pay_dates: records.map { |record| pay_date_for_record(record).iso8601 }.uniq.sort,
        sources: records.map { |record| historical_record?(record) ? (record.source_system == "prior_provider" ? "prior_provider" : "quickbooks") : "cornerstone" }.uniq.sort
      }
    end
  end

  def component_taxability
    @component_taxability ||= begin
      earnings = payroll_items.flat_map(&:payroll_item_earnings)
      grouped = earnings.group_by { |earning| [ earning.category, earning.label ] }
      grouped.map do |(category, label), rows|
        amount = rows.sum(&:amount)
        {
          category: category,
          label: label,
          amount: money(amount),
          guam_withholding_wages: taxable_earning_category?(category),
          swica_wages: taxable_earning_category?(category),
          social_security_wages: ss_wage_category?(category),
          social_security_tips: category == "tips",
          medicare_wages_tips: taxable_earning_category?(category),
          non_taxable: non_taxable_category?(category)
        }
      end.concat(historical_component_taxability).sort_by { |row| [ row[:category], row[:label] ] }
    end
  end

  def review_checks
    checks = []
    checks << review_check(
      "pay_date_basis",
      true,
      "Packet uses committed payroll selected by pay date/check date.",
      details: {
        basis: "wage_paid_date",
        quarter_start: quarter_start.iso8601,
        quarter_end: quarter_end.iso8601,
        pay_periods_included: pay_period_rows.length,
        cornerstone_pay_periods: native_pay_period_rows.length,
        quickbooks_pay_periods: historical_pay_period_count
      },
      href: "/pay-periods"
    )
    checks << review_check(
      "w1_ties_to_payroll",
      w1_section[:tie_out][:status] == "ok",
      "W-1 withholding ties to quarterly Guam withholding.",
      details: w1_section[:tie_out].slice(:expected, :actual, :difference),
      href: "/pay-periods"
    )
    checks << review_check(
      "swica_excludes_zero_pay",
      true,
      "SWICA detail excludes employees with no quarter wages/withholding.",
      details: {
        employee_count: swica_section.dig(:totals, :employee_count),
        total_wages: swica_section.dig(:totals, :total_wages),
        total_tax_withheld: swica_section.dig(:totals, :total_tax_withheld)
      },
      href: "/employees"
    )
    checks << review_check(
      "employment_tax_classification_consistent",
      employment_tax_classification_issues.empty?,
      "Contractor-tagged payroll rows must not contain W-2 withholding or FICA amounts.",
      details: {
        issue_count: employment_tax_classification_issues.length,
        issues: employment_tax_classification_issues.first(10)
      },
      href: "/pay-periods"
    )
    checks << review_check(
      "form_500_payments_reconciled",
      form_500_section[:unreconciled_balance].to_f.zero? && form_500_section[:unconfirmed_amount_count].to_i.zero?,
      "Cornerstone Form 500 payment confirmations reconcile to Cornerstone payroll only; imported #{prior_provider_history? ? 'historical' : 'QuickBooks'} payments are not recreated.",
      details: {
        expected_withholding: form_500_section[:total_guam_withholding],
        imported_withholding_excluded: form_500_section[:excluded_historical_withholding],
        confirmed_payments: form_500_section[:total_confirmed_payments],
        unconfirmed_amount_count: form_500_section[:unconfirmed_amount_count],
        unreconciled_balance: form_500_section[:unreconciled_balance]
      },
      href: "/pay-periods"
    )
    checks << review_check(
      "swica_wage_records_ready",
      swica_upload_validation[:ready],
      "SWICA Code W wage-detail draft has the required employee identifiers and fields. It is not a complete filing upload.",
      details: { errors: swica_upload_validation[:errors].first(5).join("; ").presence || "none" },
      href: "/employees"
    )
    checks << review_check(
      "component_taxability_present",
      component_taxability.any?,
      "Pay component taxability map is present for payroll items with earnings detail.",
      details: { mapped_components: component_taxability.length },
      href: "/pay-periods"
    )
    federal = federal_filing_preparation
    checks << review_check(
      "deposit_schedule_confirmed", federal[:confirmed],
      "Review the filed lookback evidence and confirm the annual federal deposit schedule."
    )
    checks << review_check(
      "federal_liability_ties_to_line12", (federal[:line16_box] == 1 || federal[:liability_ties_out]) && federal[:unallocated_reduction].zero?,
      "Reconcile federal liabilities by wage-paid date to Form 941 line 12. Retain a signed worksheet for manual adjustments."
    )
    if federal[:prior_quarter_line12_required]
      checks << review_check("filed_prior_quarter_line12", false,
        "Prior quarter may qualify for box 1 — enter the filed Q#{quarter == 1 ? 4 : quarter - 1} line 12.")
    end
    if federal[:negative_deposit_period_needs_review] || federal[:prior_year_trigger_needs_review]
      checks << review_check("next_day_trigger_evidence", false,
        "Review prior-year trigger evidence or negative liabilities that may affect the $100,000 next-day threshold.")
    end
    if federal[:employer_rounding_residual].nonzero?
      checks << review_check("employer_fractions_of_cents", true,
        "Employer fractions-of-cents adjustment of #{format('$%.2f', federal[:employer_rounding_residual])} on #{federal[:employer_rounding_date]}.")
    end
    if federal[:unallocated_reduction].positive?
      checks << review_check("unallocated_liability_reduction", false,
        "Review the unallocated federal liability reduction of #{format('$%.2f', federal[:unallocated_reduction])}.")
    end
    reconciliation = federal_941_section.dig(:report, :withholding_reconciliation)
    checks << review_check(
      "form_941_withholding_reconciled",
      reconciliation.present? && !reconciliation[:requires_review],
      "Review employee withholding rounding and any remaining recorded-liability difference before filing Form 941.",
      details: reconciliation || {},
      href: "/reports"
    )
    checks << review_check(
      "form_941_lines_2_3_skipped",
      federal_941_section.dig(:report, :lines, :line2_wages_tips_other).nil? && federal_941_section.dig(:report, :lines, :line3_fit_withheld).nil?,
      "Form 941 lines 2 and 3 are skipped by default for Guam employers.",
      details: {
        line2: federal_941_section.dig(:report, :lines, :line2_wages_tips_other),
        line3: federal_941_section.dig(:report, :lines, :line3_fit_withheld),
        line5e: federal_941_section.dig(:report, :lines, :line5e_total_ss_medicare),
        line12: federal_941_section.dig(:report, :lines, :line12_total_after_credits)
      }
    )
    checks
  end

  def review_check(key, ok, message, details: {}, href: nil)
    { key: key, status: ok ? "ok" : "needs_review", message: message, details: details, href: href }
  end

  def liability_rows_by_pay_date(records, column)
    records.group_by { |record| pay_date_for_record(record) }.map do |pay_date, rows|
      {
        pay_date: pay_date.iso8601,
        month: pay_date.month,
        amount: money(rows.sum(&column))
      }
    end.sort_by { |row| row[:pay_date] }
  end

  def swica_upload_validation
    @swica_upload_validation ||= begin
      errors = []
      employees_map = Employee.where(company_id: company.id, id: employee_rows.map { |row| row[:employee_id] }).index_by(&:id)

      employee_rows.each do |row|
        employee = employees_map[row[:employee_id]]
        errors << "#{row[:name]} is missing a valid 9-digit SSN" unless employee&.valid_filing_ssn?
        errors << "#{row[:name]} is missing address line 1" if employee&.address_line1.blank?
        errors << "#{row[:name]} is missing city" if employee&.city.blank?
        errors << "#{row[:name]} is missing ZIP" if employee&.zip.blank?
      end

      duplicate_ssns = employees_map.values.map(&:ssn_digits).compact.tally.select { |_ssn, count| count > 1 }.keys
      errors << "Duplicate SSNs detected for this quarter" if duplicate_ssns.any?
      {
        ready: errors.empty?,
        errors: errors,
        message: errors.empty? ?
          "SWICA Code W wage-detail records can be generated for accountant review. They are not a complete filing upload." :
          "Fix employee SSN/address issues before generating the SWICA Code W wage-record draft."
      }
    end
  end

  def employment_tax_classification_issues
    @employment_tax_classification_issues ||= excluded_contractor_items.filter_map do |item|
      employee_tax = item.total_income_tax_withheld.to_f + item.social_security_tax.to_f + item.medicare_tax.to_f
      employer_tax = item.employer_social_security_tax.to_f + item.employer_medicare_tax.to_f
      next unless employee_tax.nonzero? || employer_tax.nonzero?

      {
        payroll_item_id: item.id,
        employee_id: item.employee_id,
        employee_name: item.employee.full_name,
        pay_date: pay_date_for_record(item).iso8601,
        gross_pay: money(item.gross_pay),
        employee_tax: money(employee_tax),
        employer_tax: money(employer_tax)
      }
    end
  end

  def monthly_totals(rows, key)
    MONTHS_BY_QUARTER.fetch(quarter).map do |month|
      amount = rows.select { |row| row[:month] == month }.sum { |row| row[key].to_f }
      {
        month: Date::MONTHNAMES[month],
        month_number: month,
        amount: money(amount)
      }
    end
  end

  def federal_liability_for_items(items)
    base_liability = items.sum(&:social_security_tax).to_f +
      items.sum(&:employer_social_security_tax).to_f +
      items.sum(&:medicare_tax).to_f +
      items.sum(&:employer_medicare_tax).to_f

    (base_liability + additional_medicare_tax_for_items(items)).round(2)
  end

  def additional_medicare_tax_for_items(items)
    items.sum { |item| additional_medicare_tax_by_item_id[item.id].to_f }
  end

  def additional_medicare_tax_by_item_id
    @additional_medicare_tax_by_item_id ||= additional_medicare_tax_allocations(payroll_items)
  end

  def additional_medicare_tax_allocations(items)
    Array(items).group_by { |item| [ item.employee_id, pay_date_for_record(item).year ] }.each_with_object(Hash.new(0.0)) do |((employee_id, _tax_year), employee_items), allocations|
      running_wages = prior_medicare_wages_by_employee_before(employee_items.map { |item| pay_date_for_record(item) }.min)[employee_id].to_f

      employee_items.sort_by { |item| [ pay_date_for_record(item), item.id ] }.each do |item|
        # Modern committed items already include Additional Medicare in the
        # stored employee Medicare amount. Reconstruct only legacy rows whose
        # committed snapshot predates the taxable-base field.
        if item.additional_medicare_taxable_wages.present?
          running_wages += (item.medicare_taxable_wages || item.gross_pay).to_f
          next
        end

        previous_excess = [ running_wages - Form941GuAggregator::ADD_MEDICARE_THRESHOLD, 0.0 ].max
        running_wages += item.gross_pay.to_f
        current_excess = [ running_wages - Form941GuAggregator::ADD_MEDICARE_THRESHOLD, 0.0 ].max
        taxable_excess = (current_excess - previous_excess).round(2)
        next unless taxable_excess.positive?

        allocations[item.id] = (taxable_excess * Form941GuAggregator::ADD_MEDICARE_RATE).round(2)
      end
    end
  end

  def prior_medicare_wages_by_employee_before(date)
    @prior_medicare_wages_by_employee_before ||= {}
    @prior_medicare_wages_by_employee_before[date] ||= begin
      tax_year_start = Date.new(date.year, 1, 1)

      wage_paid_items(tax_year_start...date)
                 .where.not(employment_type: "contractor")
                 .group(:employee_id)
                 .sum(:gross_pay)
                 .transform_values(&:to_f)
    end
  end

  def historical_record?(record)
    record.respond_to?(:historical_source?) && record.historical_source?
  end

  def pay_date_for_record(record)
    historical_record?(record) ? record.pay_date : (record.check_date || record.pay_period.pay_date)
  end

  def historical_period_group_key(record)
    if record.record_type == "source_snapshot"
      "#{record.source_system == 'prior_provider' ? 'prior_provider' : 'quickbooks'}:period:#{record.historical_pay_period_id}"
    else
      record.key
    end
  end

  def historical_pay_period_count
    historical_records
      .select { |record| record.record_type == "source_snapshot" }
      .map(&:historical_pay_period_id)
      .uniq
      .length
  end

  def deductions_for_record(record)
    return record.pretax_deductions.to_d + record.after_tax_deductions.to_d if historical_record?(record)

    gross = record.gross_pay.to_d
    taxes = record.total_income_tax_withheld.to_d + record.social_security_tax.to_d + record.medicare_tax.to_d
    [ gross - record.net_pay.to_d - taxes, 0.to_d ].max
  end

  def non_taxable_pay_for_record(record)
    historical_record?(record) ? record.non_taxable_pay.to_d : record.non_taxable_pay.to_d
  end

  def social_security_wages_for_record(record)
    stored = record.social_security_taxable_wages
    return stored.to_d unless stored.nil?

    [ record.gross_pay.to_d - record.reported_tips.to_d, 0.to_d ].max
  end

  def social_security_tips_for_record(record)
    stored = record.social_security_taxable_tips
    stored.nil? ? record.reported_tips.to_d : stored.to_d
  end

  def medicare_wages_for_record(record)
    stored = record.medicare_taxable_wages
    stored.nil? ? record.gross_pay.to_d : stored.to_d
  end

  def federal_liability_for_records(records)
    native, imported = records.partition { |record| !historical_record?(record) }
    imported_liability = imported.sum(0.to_d) do |record|
      record.social_security_tax.to_d + record.employer_social_security_tax.to_d +
        record.medicare_tax.to_d + record.employer_medicare_tax.to_d
    end
    federal_liability_for_items(native).to_d + imported_liability
  end

  # Each source keeps its own amounts. A single-source quarter keeps the
  # original labels; a mixed quarter names the source on every row.
  def historical_component_taxability
    groups = historical_records.group_by { |record| record.source_system == "prior_provider" ? "prior_provider" : "quickbooks" }
    groups.sort.flat_map do |source, records|
      suffix = groups.size > 1 ? (source == "prior_provider" ? " (prior provider)" : " (QuickBooks)") : ""
      tips = records.sum(0.to_d, &:reported_tips)
      non_taxable = records.sum(0.to_d, &:non_taxable_pay)
      other_taxable = records.sum(0.to_d, &:gross_pay) - tips - non_taxable

      [
        imported_component("regular", "Imported taxable wages#{suffix}", other_taxable, source),
        imported_component("tips", "Imported reported tips#{suffix}", tips, source),
        imported_component("non_taxable", "Imported non-taxable pay#{suffix}", non_taxable, source)
      ].compact
    end
  end

  def imported_component(category, label, amount, source)
    return if amount.zero?

    {
      category: category,
      label: label,
      amount: money(amount),
      guam_withholding_wages: taxable_earning_category?(category),
      swica_wages: taxable_earning_category?(category),
      social_security_wages: ss_wage_category?(category),
      social_security_tips: category == "tips",
      medicare_wages_tips: taxable_earning_category?(category),
      non_taxable: non_taxable_category?(category),
      source: source
    }
  end

  def deductions_total(items)
    items.sum { |item| deductions_for_record(item) }
  end


  def total_income_tax_withheld(items)
    items.sum(&:total_income_tax_withheld).round(2)
  end

  def tie_out(label:, expected:, actual:)
    diff = money(actual.to_f - expected.to_f)
    {
      label: label,
      expected: money(expected),
      actual: money(actual),
      difference: diff,
      status: diff.to_f.zero? ? "ok" : "needs_review"
    }
  end

  def taxable_earning_category?(category)
    !non_taxable_category?(category)
  end

  def ss_wage_category?(category)
    taxable_earning_category?(category) && category != "tips"
  end

  def non_taxable_category?(category)
    %w[non_taxable reimbursement].include?(category)
  end

  def money(value)
    BigDecimal(value.to_s).round(2).to_f
  end
end
