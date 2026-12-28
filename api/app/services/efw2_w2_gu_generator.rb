# frozen_string_literal: true

# SSA Pub 42-007, tax year 2026, v4 (11/12/2026). Positions are one-based.
# Tax year 2027 reuses the TY2026 v4 layout unchanged: SSA has not published a TY2027 edition
# (see LAYOUT_SOURCES). The year-specific limits (Social Security wage base and maximum tax) are the
# published SSA values from the frozen year-keyed table, never an editable AnnualTaxConfig row.
# Wages come exclusively from W2GuAggregator. This class formats and verifies.
class Efw2W2GuGenerator
  include Efw2Formatting

  class InvalidFile < ArgumentError
    attr_reader :problems
    def initialize(problems)
      @problems = problems
      super(problems.join("; "))
    end
  end

  RW_MONEY = [ 188, 199, 210, 221, 232, 243, 254, 276, 287, 298, 309, 320, 331, 353, 364, 375, 386, 408, 419, 430, 441, 452, 463, 474 ].freeze
  RT_MONEY = [ 10, 25, 40, 55, 70, 85, 100, 130, 145, 160, 175, 190, 205, 235, 250, 265, 280, 310, 340, 355, 370, 385, 295, 400 ].freeze
  RO_MONEY = ((12..89).step(11).to_a + (111..243).step(11).to_a + [ 275, 286, 297, 308, 319, 330, 341, 363, 374 ]).freeze
  RU_MONEY = ((10..115).step(15).to_a + [ 145 ] + (160..325).step(15).to_a + (355..475).step(15).to_a).freeze
  BOXES = %i[box1_wages_tips_other_comp box2_federal_income_tax_withheld box3_social_security_wages box4_social_security_tax_withheld box5_medicare_wages_tips box6_medicare_tax_withheld box7_social_security_tips].freeze
  BOX12 = { "D" => [ "RW", 287, "RT", 145 ], "AA" => [ "RW", 441, "RT", 370 ], "TA" => [ "RO", 221, "RU", 295 ], "TP" => [ "RO", 232, "RU", 310 ], "TT" => [ "RO", 243, "RU", 325 ] }.freeze
  FILING_BLOCKER_CODES = %i[
    box12_tp_unresolved
    box12_tt_unresolved
    box12_tp_negative
    box12_tt_negative
    tip_wage_misclassification
    occupation_code_missing
    cutover_overlap_unresolved
    prior_provider_overlap_unresolved
  ].freeze

  # Tax years this layout can write. The record layout is identical across them; only the
  # year-keyed Social Security limits differ.
  SUPPORTED_YEARS = [ 2026, 2027 ].freeze
  LAYOUT_SOURCES = {
    2026 => "SSA Pub 42-007, EFW2 Tax Year 2026, Version 4 (11/12/2026)",
    2027 => "Provisional: SSA Pub 42-007 TY2026 Version 4 layout; the TY2027 edition is not yet published. Re-verify every position against it before the January 2028 filing"
  }.freeze
  # Employee Social Security tax maximum = wage base x the 6.2% employee rate (SSA states this per year).
  SS_EMPLOYEE_RATE_PER_MILLE = 62

  attr_reader :report

  # The published SSA Social Security wage base for a supported year, in cents. This is the frozen
  # W2GuAggregator table, deliberately not AnnualTaxConfig: an admin-edited row must never loosen or
  # tighten what the e-file validation accepts.
  def self.published_wage_base_cents(year)
    (W2GuAggregator::SS_WAGE_BASE_BY_YEAR.fetch(year.to_i).to_d * 100).round.to_i
  end

  # Employee Social Security tax maximum for a wage base: 6.2%, rounded half up to the cent like `cents`.
  def self.ss_tax_max_cents_for(wage_base_cents)
    (BigDecimal(wage_base_cents) * SS_EMPLOYEE_RATE_PER_MILLE / 1000).round.to_i
  end

  # A stored AnnualTaxConfig base that differs from the published value, as an employer readiness problem.
  # It never changes what this generator validates (the published value always applies), so it is reported
  # by the year-end checklist rather than blocking a valid file. Payroll caps wages at the stored value,
  # so a difference also means the year's Social Security wages need review.
  def self.stored_wage_base_problem(year)
    return unless supported_year?(year)

    stored = stored_wage_base(year.to_i)
    return if stored.nil? || (stored.to_d * 100).round.to_i == published_wage_base_cents(year)

    format_dollars = ->(cents) { ActiveSupport::NumberHelper.number_to_currency(BigDecimal(cents) / 100) }
    { scope: :employer, employee_id: nil, code: :ss_wage_base_config_mismatch,
      message: "The stored #{year} Social Security wage base #{format_dollars.call((stored.to_d * 100).round.to_i)} differs from the published SSA value " \
               "#{format_dollars.call(published_wage_base_cents(year))}; correct the tax configuration and review the year's Social Security wages before filing" }
  end

  # The year-end clients list builds a checklist per client, so a GET request reads the global config row once.
  # Outside a request there is no cache, and every call reads the current row.
  def self.stored_wage_base(year)
    cache = Current.w2_duplicate_paycheck_cache
    key = [ :stored_ss_wage_base, year ]
    return cache[key] if cache&.key?(key)

    AnnualTaxConfig.for_year(year)&.ss_wage_base.tap { |value| cache[key] = value if cache }
  end

  def self.supported_year?(year)
    SUPPORTED_YEARS.include?(year.to_i)
  end

  # False once the year's layout has been checked against its own published SSA edition.
  def self.provisional_layout?(year)
    year.to_i != 2026
  end

  def initialize(company:, year:, submitter:, report: nil)
    @company, @year, @submitter = company, year.to_i, submitter
    @report = report || W2GuAggregator.new(company, year).generate
    @employees = company.employees.where(id: @report.fetch(:employees).pluck(:employee_id)).index_by(&:id)
  end

  def generate
    # The SSA/GuamTax wage file is an electronic filing; a demo never produces one outside DEPLOYMENT_ENV=local.
    raise ReportValidationError, Company::DEMO_UNAVAILABLE_MESSAGE if @company.demo? && !LocalDeployment.local?

    validate_inputs!
    records = [ submitter_record, employer_record ]
    report.fetch(:employees).each { |row| records.concat(employee_records(row)) }
    records << total_record("RT", "RW", records, RW_MONEY, RT_MONEY)
    records << total_record("RU", "RO", records, RO_MONEY, RU_MONEY)
    records << record("RF").tap { |r| put(r, 8, 9, report[:employees].length.to_s.rjust(9, "0")) }
    self_check!(records)
    records.join("\r\n") + "\r\n"
  end

  private

  def put(record, position, width, value)
    raise InvalidFile, [ "EFW2 field at position #{position} exceeds #{width} characters" ] if value.to_s.length > width

    record[position - 1, width] = value.to_s.ljust(width)
  end

  def money(record, position, width, cents)
    raise InvalidFile, [ "Amount is negative or exceeds the #{width}-digit EFW2 field" ] unless cents.between?(0, (10**width) - 1)

    put(record, position, width, cents.to_s.rjust(width, "0"))
  end

  def cents(value)
    (value.to_d * 100).round.to_i
  end

  def record(type)
    (" " * 512).tap { |r| put(r, 1, 2, type) }
  end

  def address(record, object, positions)
    line2, line1, city, state, zip, extension = positions
    put(record, line2, 22, filing_address_line(object, :address_line2))
    put(record, line1, 22, filing_address_line(object, :address_line1))
    put(record, city, 22, clean(object.city))
    put(record, state, 2, clean(object.state))
    digits = object.zip.to_s.strip.delete("-")
    put(record, zip, 5, digits[0, 5])
    put(record, extension, 4, digits[5, 4])
  end

  def submitter_record
    s = @submitter
    r = record("RA")
    put(r, 3, 9, s.ein.delete("-"))
    put(r, 12, 8, clean(s.bso_user_id))
    put(r, 29, 1, "0")
    put(r, 36, 2, "98")
    put(r, 38, 57, clean(s.name))
    address(r, s, [ 95, 117, 139, 161, 163, 168 ])
    put(r, 217, 57, clean(s.name))
    address(r, s, [ 274, 296, 318, 340, 342, 347 ])
    put(r, 396, 27, clean(s.contact_name))
    put(r, 423, 15, s.contact_phone.gsub(/\D/, ""))
    put(r, 446, 40, s.contact_email)
    put(r, 500, 1, "A")
    r
  end

  def employer_record
    r = record("RE")
    put(r, 3, 4, @year)
    put(r, 8, 9, @company.ein.delete("-"))
    put(r, 26, 1, "0")
    put(r, 27, 4, clean(@company.establishment_number))
    put(r, 40, 57, clean(@company.name))
    address(r, @company, [ 97, 119, 141, 163, 165, 170 ])
    put(r, 174, 1, @company.kind_of_employer)
    put(r, 219, 1, @company.employment_code)
    put(r, 220, 1, "G")
    put(r, 221, 1, "0")
    # The employer supplies its own filing contact; RA identifies the practice.
    put(r, 222, 27, clean(@company.filing_contact_name))
    put(r, 249, 15, @company.phone.gsub(/\D/, ""))
    put(r, 279, 40, @company.email)
    r
  end

  def employee_records(row)
    employee = @employees.fetch(row[:employee_id])
    rw, ro = record("RW"), record("RO")
    RW_MONEY.each { |p| money(rw, p, 11, 0) }
    RO_MONEY.each { |p| money(ro, p, 11, 0) }
    put(rw, 3, 9, employee.ssn_digits)
    [ [ 12, 15, employee.first_name ], [ 27, 15, employee.middle_name ], [ 42, 20, employee.last_name ], [ 62, 4, employee.name_suffix ] ].each do |p, w, value|
      put(rw, p, w, clean(value, name: true))
    end
    address(rw, employee, [ 66, 88, 110, 132, 134, 139 ])
    BOXES.each_with_index do |box, index|
      target, position = index < 2 ? [ ro, 363 + index * 11 ] : [ rw, 210 + (index - 2) * 11 ]
      money(target, position, 11, cents(row.fetch(box)))
    end
    Array(row[:box12]).each do |entry|
      type, position = BOX12.fetch(entry[:code])
      money(type == "RW" ? rw : ro, position, 11, cents(entry[:amount]))
    end
    put(rw, 486, 1, row[:box13_statutory_employee] ? "1" : "0")
    put(rw, 488, 1, row[:box13_retirement_plan] ? "1" : "0")
    put(rw, 489, 1, row[:box13_third_party_sick_pay] ? "1" : "0")
    occupation_codes = W2GuAggregator.box14b_codes(row[:box14b_tipped_occupation_codes])
    occupation_codes.select { Array(row[:box12]).any? { |e| e[:code] == "TP" && cents(e[:amount]).positive? } }.each_with_index { |code, i| put(rw, 490 + i * 3, 3, code) }
    [ rw, ro ]
  end

  def total_record(type, source, records, source_positions, total_positions)
    r = record(type)
    rows = records.select { |entry| entry.start_with?(source) }
    put(r, 3, 7, rows.length.to_s.rjust(7, "0"))
    money(r, 325, 15, 0) if type == "RT"
    source_positions.zip(total_positions).each do |p, t|
      money(r, t, 15, rows.sum { |entry| entry[p - 1, 11].to_i })
    end
    r
  end

  public

  def problems
    structured_problems.map { |problem| problem[:message] }
  end

  def structured_problems
    problems = []
    problems << "Only tax years #{SUPPORTED_YEARS.to_sentence(two_words_connector: " and ")} are supported by this EFW2 layout" unless self.class.supported_year?(@year)
    problems.map! { |message| { scope: :employer, employee_id: nil, code: :year_unsupported, message: message } }
    submitter_problems = Efw2Formatting::Problems.new(scope: :submitter)
    add_problem(submitter_problems, :submitter_missing, "Add the practice submitter profile") unless @submitter
    if @submitter
      @submitter.missing_fields.each { |field| add_problem(submitter_problems, :required_field_missing, "Submitter #{field} is required") }
      @submitter.errors.full_messages.each { |message| add_problem(submitter_problems, :submitter_validation, message) } unless @submitter.valid?
      validate_identity(@submitter, "Submitter", submitter_problems)
      validate_widths(@submitter, "Submitter", { name: 57, contact_name: 27 }, submitter_problems)
      validate_text(@submitter, "Submitter", %i[name address_line1 address_line2 city contact_name], submitter_problems)
      submitter_email_issue = contact_email_issue(@submitter.contact_email)
      add_problem(submitter_problems, :email_invalid, "Submitter contact email #{submitter_email_issue}", rule: email_issue_rule(@submitter.contact_email)) if submitter_email_issue
      add_problem(submitter_problems, :phone_invalid, "Submitter contact phone must contain 10 digits") unless @submitter.contact_phone.to_s.gsub(/\D/, "").match?(/\A\d{10}\z/)
    end
    problems.concat(submitter_problems)
    problems.concat(employer_problems(@company, structured: true))
    population_problems = Efw2Formatting::Problems.new(scope: :employee)
    add_problem(population_problems, :no_wage_records, "No employee wage records to export") if report[:employees].empty?
    ids = report[:employees].pluck(:employee_id)
    add_problem(population_problems, :duplicate_employee_rows, "Duplicate employee rows must be resolved") if ids.uniq.length != ids.length
    add_problem(population_problems, :employee_count_overflow, "Employee count exceeds the 7-digit EFW2 field") if ids.length > 9_999_999
    if report.dig(:meta, :employee_count) && report[:meta][:employee_count] != ids.length
      add_problem(population_problems, :employee_count_mismatch, "Aggregator employee count mismatch")
    end
    problems.concat(population_problems)
    ssns = @employees.values.map(&:ssn_digits).compact
    duplicate_ssns = ssns.tally.select { |_ssn, count| count > 1 }.keys
    duplicates = @employees.values.group_by(&:ssn_digits).slice(*duplicate_ssns).values
    duplicates.each do |group|
      group.each { |employee| problems << { scope: :employee, employee_id: employee.id, code: :ssn_duplicate, message: "#{[ employee.full_name, employee.name_suffix ].compact_blank.join(" ")}: duplicate SSN shared with #{group.reject { |other| other.id == employee.id }.map { |other| [ other.full_name, other.name_suffix ].compact_blank.join(" ") }.join(', ')}; correct the employee records" } }
    end
    report[:employees].each do |row|
      employee = @employees[row[:employee_id]]
      if !employee
        problems << { scope: :employee, employee_id: row[:employee_id], code: :employee_unavailable, message: "An employee wage record is unavailable; refresh the report" }
        next
      end
      employee_problems = Efw2Formatting::Problems.new(scope: :employee, employee_id: employee.id)
      label = [ employee.full_name, employee.name_suffix ].compact_blank.join(" ")
      validate_text(employee, label, %i[first_name middle_name last_name name_suffix address_line1 address_line2 city], employee_problems)
      add_problem(employee_problems, :ssn_invalid, "#{label}: valid SSN required") unless employee.ssn_digits.to_s.match?(/\A(?!000|666|9)\d{3}(?!00)\d{2}(?!0000)\d{4}\z/)
      if clean(employee.first_name, name: true).blank? || clean(employee.last_name, name: true).blank?
        add_problem(employee_problems, :employee_name_invalid, "#{label}: name format is invalid for e-file")
      end
      validate_widths(employee, label, { first_name: 15, middle_name: 15, last_name: 20, name_suffix: 4 }, employee_problems, name: true)
      validate_address(employee, label, employee_problems)
      if wage_base_cents
        add_problem(employee_problems, :ss_wage_base_exceeded, "#{label}: Social Security wages plus tips exceed #{@year} wage base") if cents(row[BOXES[2]]) + cents(row[BOXES[6]]) > wage_base_cents
        add_problem(employee_problems, :ss_tax_max_exceeded, "#{label}: Social Security tax exceeds #{ActiveSupport::NumberHelper.number_to_currency(ss_tax_max_cents / 100.0)}") if cents(row[BOXES[3]]) > ss_tax_max_cents
      end
      BOXES.each_with_index do |box, i|
        amount = cents(row[box])
        add_problem(employee_problems, :box_amount_negative, "#{label}: Box #{i + 1} is negative") if amount.negative?
        add_problem(employee_problems, :box_amount_overflow, "#{label}: Box #{i + 1} exceeds the 11-digit e-file field") if amount > 99_999_999_999
      end
      ss_wages = cents(row[BOXES[2]]) + cents(row[BOXES[6]])
      add_problem(employee_problems, :medicare_wages_invalid, "#{label}: Box 5 Medicare wages must equal or exceed Box 3 wages plus Box 7 tips") if cents(row[BOXES[4]]) < ss_wages
      add_problem(employee_problems, :ss_wages_missing, "#{label}: Box 4 Social Security tax requires Box 3 wages or Box 7 tips") if cents(row[BOXES[3]]).positive? && ss_wages.zero?
      add_problem(employee_problems, :medicare_wages_missing, "#{label}: Box 6 Medicare tax requires Box 5 Medicare wages") if cents(row[BOXES[5]]).positive? && cents(row[BOXES[4]]).zero?
      Array(row[:box12]).each do |entry|
        amount = cents(entry[:amount])
        add_problem(employee_problems, :box12_amount_invalid, "#{label}: Box 12 #{entry[:code]} is negative or exceeds the 11-digit e-file field") unless amount.between?(0, 99_999_999_999)
      end
      Array(row[:box12]).each { |entry| add_problem(employee_problems, :box12_code_unsupported, "#{label}: unsupported Box 12 code #{entry[:code]}") unless BOX12.key?(entry[:code]) }
      entries = Array(row[:box12])
      add_problem(employee_problems, :box12_duplicate, "#{label}: duplicate Box 12 codes") if entries.pluck(:code).uniq.length != entries.length
      if row[:missing_tip_classification] || row[:unresolved_tip_preview]
        add_problem(employee_problems, :box12_tp_unresolved, "#{label}: Box 12 TP (cash tips) is unresolved; complete Box 12 review before exporting an EFW2 wage file")
      end
      if row[:missing_qualified_overtime]
        add_problem(employee_problems, :box12_tt_unresolved, "#{label}: Box 12 TT (qualified overtime) is unresolved; complete Box 12 review before exporting an EFW2 wage file")
      end
      if row[:negative_box12_tp]
        add_problem(employee_problems, :box12_tp_negative, "#{label}: Box 12 TP (cash tips) is negative; resolve the annual correction before exporting an EFW2 wage file")
      end
      if row[:negative_box12_tt]
        add_problem(employee_problems, :box12_tt_negative, "#{label}: Box 12 TT (qualified overtime) is negative; resolve the annual correction before exporting an EFW2 wage file")
      end
      if row[:tip_wage_misclassification]
        add_problem(employee_problems, :tip_wage_misclassification, "#{label}: amounts booked as tips (Box 7) were reviewed as mandatory service charges (wages); complete the wage vs tip correction before exporting an EFW2 wage file")
      end
      codes = Array(row[:box14b_tipped_occupation_codes])
      add_problem(employee_problems, :occupation_code_invalid, "#{label}: invalid tipped occupation codes") if codes.any? { |code| !code.to_s.match?(/\A\d{3}\z/) }
      has_positive_tp = entries.any? { |entry| entry[:code] == "TP" && cents(entry[:amount]).positive? }
      if (has_positive_tp && codes.blank?) || row[:missing_box14b_occupation_code]
        add_problem(employee_problems, :occupation_code_missing, "#{label}: Box 14b Treasury tipped occupation code is required for all periods with positive Box 12 TP")
      end
      problems.concat(employee_problems)
    end
    problems.concat(cutover_overlap_problems)
    problems.uniq
  end

  private

  # The published Social Security wage base in cents for this year; nil for an unsupported year,
  # which already carries its own blocking problem.
  def wage_base_cents
    self.class.published_wage_base_cents(@year) if self.class.supported_year?(@year)
  end

  def ss_tax_max_cents
    self.class.ss_tax_max_cents_for(wage_base_cents)
  end

  def cutover_overlap_problems
    return [] unless @company&.id && self.class.supported_year?(@year)

    found = []
    PayrollBridgeOverlap.new(company_id: @company.id, year: @year).w2_blocking.each do |overlap|
      item = overlap.payroll_item
      label = [ item.employee.full_name, item.employee.name_suffix ].compact_blank.join(" ")
      found << {
        scope: :employee,
        employee_id: item.employee_id,
        code: :cutover_overlap_unresolved,
        message: "#{label}: paycheck ##{item.id} overlaps an imported historical balance cutover; resolve the cutover overlap before exporting an EFW2 wage file"
      }
    end

    decision = @company.payroll_filing_responsibilities.find_by(tax_year: @year, quarter: nil, filing_type: "w2_gu")
    through = decision&.prior_provider_through
    if through
      year_range = Date.new(@year, 1, 1)..Date.new(@year, 12, 31)
      imported = HistoricalPaycheck
        .joins(:historical_import_batch, :historical_pay_period)
        .where(company_id: @company.id, pay_date: year_range, historical_import_batches: { status: "locked" })
        .where.not(employee_id: nil)
      imported_overlap = imported.where.not(historical_pay_periods: { period_type: "regular" })
        .where(historical_paychecks: { period_start: ..through }).exists? ||
        imported.where(historical_pay_periods: { period_type: "regular" })
          .where(historical_paychecks: { pay_date: ..through }).exists?
      native_overlap = YearEnd::W2PayrollItems.scope(@company.id, @year)
        .where(pay_periods: { pay_date: Date.new(@year, 1, 1)..through }).exists?
      if imported_overlap || native_overlap
        found << {
          scope: :employer,
          employee_id: nil,
          code: :prior_provider_overlap_unresolved,
          message: "Wages paid on or before #{through.iso8601} overlap the prior provider's filing period; resolve the cutover overlap before exporting an EFW2 wage file"
        }
      end
    end

    found
  end

  def validate_inputs!
    found = problems
    raise InvalidFile, found if found.any?
  end

  def self_check!(records)
    problems = []
    expected = [ "RA", "RE", *Array.new(report[:employees].length) { [ "RW", "RO" ] }.flatten, "RT", "RU", "RF" ]
    problems << "Record order/count mismatch" unless records.map { |r| r[0, 2] } == expected
    problems << "Records must be 512 ASCII bytes" unless records.all? { |r| r.bytesize == 512 && r.ascii_only? }
    { "RW" => [ RW_MONEY, RT_MONEY, "RT" ], "RO" => [ RO_MONEY, RU_MONEY, "RU" ] }.each do |type, (positions, totals, total_type)|
      rows = records.select { |r| r.start_with?(type) }
      total = records.find { |r| r.start_with?(total_type) }
      problems << "#{type} count mismatch" unless total[2, 7].to_i == rows.length
      positions.zip(totals).each { |p, t| problems << "#{total_type} total mismatch at #{t}" unless rows.sum { |r| r[p - 1, 11].to_i } == total[t - 1, 15].to_i }
    end
    BOXES.each_with_index do |box, i|
      type, position = i < 2 ? [ "RU", 460 + i * 15 ] : [ "RT", 40 + (i - 2) * 15 ]
      actual = records.find { |r| r.start_with?(type) }[position - 1, 15].to_i
      problems << "Aggregator total mismatch for #{box}" unless actual == cents(report[:totals].fetch(box))
    end
    BOX12.each do |code, (_, _, type, position)|
      key = "box12_code_#{code.downcase}_total".to_sym
      next unless report[:totals].key?(key)

      problems << "Aggregator Box 12 #{code} total mismatch" unless records.find { |r| r.start_with?(type) }[position - 1, 15].to_i == cents(report[:totals][key])
    end
    problems << "RF count mismatch" unless records.last[7, 9].to_i == report[:employees].length
    raise InvalidFile, problems if problems.any?
  end
end
