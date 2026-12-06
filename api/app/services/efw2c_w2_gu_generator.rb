# frozen_string_literal: true

require "bigdecimal"

# SSA Publication No. 42-014 (EFW2C, Tax Year 2026) 1,024-byte CRLF fixed-width
# generator for Form W-2c / W-3c corrections on Guam W-2GU employers.
#
# Key territorial & statutory invariants:
# - Every record is strictly 1,024 printable ASCII bytes + CRLF (1,026 bytes/line).
# - RCE position 226 is strictly blank/space (reserved in 2026 EFW2C; never "G").
# - Guam-only Box 1/2 employees are omitted completely from SSA output.
# - Federal Box 1 (pos 244-265) and Box 2 (pos 266-287) on RCW (and pos 11-70
#   on RCT) are ALWAYS blank spaces for Guam W-2GU employees.
# - RCO is emitted ONLY for SSA-reportable employees touching an RCO-mapped
#   Box 12 code (EE, TA, TP, TT); RCU is emitted ONLY when RCO count > 0.
# - Decrypted SSNs are read solely here and never logged or placed in error messages.
class Efw2cW2GuGenerator
  include Efw2Formatting

  RECORD_LENGTH = 1024
  MAX_11_DIGIT_CENTS = 99_999_999_999
  MAX_15_DIGIT_CENTS = 999_999_999_999_999
  PRINTABLE_ASCII_RECORD = /\A[\x20-\x7E]{#{RECORD_LENGTH}}\z/

  class InvalidFile < ArgumentError
    attr_reader :problems

    def initialize(problems)
      @problems = Array(problems)
      super(@problems.join("; "))
    end
  end

  # [rcw_orig_pos, rcw_corr_pos, rct_orig_pos, rct_corr_pos] (1-based)
  RCW_MONEY_MAP = {
    "social_security_wages" => [ 288, 299, 71, 86 ],
    "social_security_tax_withheld" => [ 310, 321, 101, 116 ],
    "medicare_wages_tips" => [ 332, 343, 131, 146 ],
    "medicare_tax_withheld" => [ 354, 365, 161, 176 ],
    "social_security_tips" => [ 376, 387, 191, 206 ],
    "nonqualified_plans" => [ 640, 651, 551, 566 ]
  }.freeze

  # Box 12 codes mapped directly on RCW -> RCT (1-based).
  RCW_BOX12_MAP = {
    "D" => [ 442, 453, 281, 296 ],
    "E" => [ 464, 475, 311, 326 ],
    "F" => [ 486, 497, 341, 356 ],
    "G" => [ 508, 519, 371, 386 ],
    "H" => [ 530, 541, 401, 416 ],
    "S" => [ 574, 585, 461, 476 ],
    "Q" => [ 662, 673, 581, 596 ],
    "C" => [ 706, 717, 641, 656 ],
    "V" => [ 728, 739, 671, 686 ],
    "Y" => [ 750, 761, 701, 716 ],
    "AA" => [ 772, 783, 731, 746 ],
    "BB" => [ 794, 805, 761, 776 ],
    "DD" => [ 816, 827, 791, 806 ],
    "W" => [ 838, 849, 821, 836 ]
  }.freeze

  # Box 12 codes mapped on optional RCO -> RCU (1-based, Pub. 42-014 2026 p. 77).
  RCO_BOX12_MAP = {
    "EE" => [ 211, 222, 281, 296 ],
    "TA" => [ 431, 442, 581, 596 ],
    "TP" => [ 453, 464, 611, 626 ],
    "TT" => [ 475, 486, 641, 656 ]
  }.freeze

  SUPPORTED_BOX12_CODES = (RCW_BOX12_MAP.keys + RCO_BOX12_MAP.keys).freeze

  # Box 13 indicators: [rcw_orig_pos, rcw_corr_pos] (1-based)
  RCW_BOX13_MAP = {
    "statutory_employee" => [ 1000, 1004 ],
    "retirement_plan" => [ 1001, 1006 ],
    "third_party_sick_pay" => [ 1002, 1008 ]
  }.freeze

  attr_reader :batch, :rcw_count, :rco_count

  def initialize(batch:, submitter:, resub: false)
    @batch = batch
    @company = batch.company
    @submitter = submitter
    @resub = resub == true
    @ssa_items = W2c::ChannelEligibility.ssa_reportable_items(batch)
    @employees = Employee.where(company_id: @company.id, id: @ssa_items.map(&:employee_id)).index_by(&:id)
    @rcw_count = 0
    @rco_count = 0
  end

  def generate
    raise ReportValidationError, Company::DEMO_UNAVAILABLE_MESSAGE if @company.demo? && !LocalDeployment.local?
    raise InvalidFile, [ "Test workspaces cannot export SSA EFW2C files" ] if @company.practice_copy?

    validate_inputs!

    records = [ submitter_record, employer_record ]
    @rcw_count = 0
    @rco_count = 0

    @ssa_items.each do |item|
      rcw, rco = employee_records(item)
      records << rcw
      @rcw_count += 1
      if rco
        records << rco
        @rco_count += 1
      end
    end

    records << rct_total_record(records)
    records << rcu_total_record(records) if @rco_count.positive?
    records << final_record

    self_check!(records)
    records.join("\r\n") + "\r\n"
  end

  def filename
    slug = @company.name.to_s.parameterize.presence || "company-#{@company.id}"
    "#{slug}-#{@batch.tax_year}-W2C-#{@batch.sequence_number}-EFW2C.txt"
  end

  def problems
    list = []
    list << "This batch does not target SSA" unless @batch.targets?("ssa")
    list << "No SSA-reportable employees to export (Guam-only Box 1/2 corrections are excluded from SSA EFW2C)" if @ssa_items.empty?
    list << "Employee count exceeds the 7-digit EFW2C field" if @ssa_items.size > 9_999_999

    unless @submitter
      list << "Add the practice submitter profile before exporting an SSA EFW2C file"
    else
      @submitter.missing_fields.each { |field| list << "Submitter #{field} is required" }
      @submitter.errors.full_messages.each { |msg| list << msg } unless @submitter.valid?
      validate_identity(@submitter, "Submitter", list)
      validate_widths(@submitter, "Submitter", { name: 57, contact_name: 27 }, list)
      validate_text(@submitter, "Submitter", %i[name address_line1 address_line2 city contact_name], list)
      list << "Submitter contact email must follow SSA email formatting rules" unless valid_contact_email?(@submitter.contact_email)
      list << "Submitter contact phone must contain 10 digits" unless @submitter.contact_phone.to_s.gsub(/\D/, "").match?(/\A\d{10}\z/)
    end

    list.concat(employer_problems(@company))

    @ssa_items.each do |item|
      employee = @employees[item.employee_id]
      unless employee
        list << "An employee record for W-2c item ##{item.id} is unavailable"
        next
      end

      label = employee.full_name.presence || "Employee ##{employee.id}"
      before = W2c::ChannelEligibility.ssa_sanitized_values(item.canonical_before)
      after = W2c::ChannelEligibility.ssa_sanitized_values(item.canonical_after)

      validate_ssn_pair(item, label, list)
      validate_name_values(before, "#{label} (Previously Reported)", list) if name_changed?(before, after)
      validate_name_values(after, "#{label} (Correct)", list)
      validate_text(employee, label, %i[address_line1 address_line2 city], list)
      validate_address(employee, label, list)
      validate_money_bounds(before, after, label, list)
      validate_box12_codes(before, after, label, list)
    end

    list.uniq
  end

  private

  def validate_inputs!
    found = problems
    raise InvalidFile, found if found.any?
  end

  def validate_ssn_pair(item, label, list)
    correct_ssn = item.effective_after_ssn_digits
    list << "#{label}: valid 9-digit Correct SSN is required" unless valid_ssa_ssn?(correct_ssn)
    if item.ssn_changed?
      orig_ssn = item.before_ssn_digits
      list << "#{label}: valid 9-digit Previously Reported SSN is required" unless orig_ssn.to_s.match?(/\A\d{9}\z/)
    end
  end

  def valid_ssa_ssn?(digits)
    digits.to_s.match?(/\A(?!000|666|9)\d{3}(?!00)\d{2}(?!0000)\d{4}\z/)
  end

  def validate_name_values(values, label, list)
    %w[first_name middle_name last_name].each do |field|
      raw = values[field].to_s
      text = transliterated(raw)
      if text.include?("?") || text.match?(/[^\x00-\x7F]/)
        list << "#{label}: #{field.humanize.downcase} contains characters not allowed in EFW2C"
      end
    end
    first = clean(values["first_name"], name: true)
    middle = clean(values["middle_name"], name: true)
    last = clean(values["last_name"], name: true)
    list << "#{label}: first and last name are required for EFW2C" if first.blank? || last.blank?
    list << "#{label}: first name exceeds 15 characters" if first.length > 15
    list << "#{label}: middle name exceeds 15 characters" if middle.length > 15
    list << "#{label}: last name exceeds 20 characters" if last.length > 20
  end

  def validate_money_bounds(before, after, label, list)
    RCW_MONEY_MAP.each_key do |field|
      b_cents = cents(before.fetch(field, "0.00"))
      a_cents = cents(after.fetch(field, "0.00"))
      next if b_cents == a_cents

      unless b_cents.between?(0, MAX_11_DIGIT_CENTS) && a_cents.between?(0, MAX_11_DIGIT_CENTS)
        list << "#{label}: #{W2c::Fields.label(field)} exceeds EFW2C 11-digit money bounds"
      end
    end
  end

  def validate_box12_codes(before, after, label, list)
    before_12 = before.fetch("box12", {})
    after_12 = after.fetch("box12", {})
    (before_12.keys | after_12.keys).sort.each do |code|
      b_cents = cents(before_12.fetch(code, "0.00"))
      a_cents = cents(after_12.fetch(code, "0.00"))
      next if b_cents == a_cents

      unless SUPPORTED_BOX12_CODES.include?(code)
        list << "#{label}: Box 12 code #{code} is not mapped in this EFW2C generator"
        next
      end
      unless b_cents.between?(0, MAX_11_DIGIT_CENTS) && a_cents.between?(0, MAX_11_DIGIT_CENTS)
        list << "#{label}: Box 12 code #{code} exceeds EFW2C 11-digit money bounds"
      end
    end
  end

  def record(type)
    (" " * RECORD_LENGTH).tap { |r| put(r, 1, 3, type) }
  end

  def put(record, position, width, value)
    text = value.to_s
    raise InvalidFile, [ "EFW2C field at position #{position} exceeds #{width} characters" ] if text.length > width
    raise InvalidFile, [ "EFW2C field at position #{position} contains non-ASCII characters" ] unless text.ascii_only?

    record[position - 1, width] = text.ljust(width)
  end

  def put_money(record, position, width, amount_cents)
    max = (10**width) - 1
    unless amount_cents.between?(0, max)
      raise InvalidFile, [ "Amount at position #{position} is negative or exceeds the #{width}-digit EFW2C field" ]
    end

    put(record, position, width, amount_cents.to_s.rjust(width, "0"))
  end

  def put_address(record, object, positions)
    line2, line1, city, state, zip, extension = positions
    put(record, line2, 22, clean(object.address_line2))
    put(record, line1, 22, clean(object.address_line1))
    put(record, city, 22, clean(object.city))
    put(record, state, 2, clean(object.state))
    digits = object.zip.to_s.strip.delete("-")
    put(record, zip, 5, digits[0, 5])
    put(record, extension, 4, digits[5, 4])
  end

  def cents(value)
    (BigDecimal(value.to_s) * 100).round.to_i
  end

  # Pub. 42-014 §4.3 — RCA Submitter Record (1,024 bytes)
  def submitter_record
    s = @submitter
    r = record("RCA")
    put(r, 4, 9, s.ein.to_s.delete("-"))
    put(r, 13, 8, clean(s.bso_user_id))
    put(r, 30, 2, "98")
    put(r, 32, 57, clean(s.name))
    put_address(r, s, [ 89, 111, 133, 155, 157, 162 ])
    put(r, 212, 27, clean(s.contact_name))
    put(r, 239, 15, s.contact_phone.to_s.gsub(/\D/, ""))
    put(r, 262, 40, s.contact_email.to_s.strip)
    put(r, 316, 1, "A")
    put(r, 317, 1, @resub ? "1" : "0")
    r
  end

  # Pub. 42-014 §4.4 — RCE Employer Record (1,024 bytes)
  def employer_record
    r = record("RCE")
    put(r, 4, 4, @batch.tax_year.to_s)
    # Pos 8-16: Originally Reported EIN (blank when EIN is not corrected).
    put(r, 17, 9, @company.ein.to_s.delete("-"))
    put(r, 40, 4, clean(@company.establishment_number))
    put(r, 44, 57, clean(@company.name))
    put_address(r, @company, [ 101, 123, 145, 167, 169, 174 ])
    put(r, 223, 1, @company.employment_code.to_s)
    # Pos 224: Originally Reported Third-Party Sick Pay Indicator (blank if unchanged).
    put(r, 225, 1, any_third_party_sick_pay? ? "1" : "0")
    # Pos 226 MUST remain strictly blank/space in 2026 EFW2C (reserved; never "G").
    put(r, 226, 1, " ")
    put(r, 227, 1, @company.kind_of_employer.to_s)
    put(r, 228, 27, clean(@company.filing_contact_name))
    put(r, 255, 15, @company.phone.to_s.gsub(/\D/, ""))
    put(r, 285, 40, @company.email.to_s.strip)
    r
  end

  # Pub. 42-014 §4.5 (RCW) and §4.6 (RCO) — 1,024 bytes each.
  def employee_records(item)
    employee = @employees.fetch(item.employee_id)
    before = W2c::ChannelEligibility.ssa_sanitized_values(item.canonical_before)
    after = W2c::ChannelEligibility.ssa_sanitized_values(item.canonical_after)

    rcw = record("RCW")
    put(rcw, 4, 9, item.before_ssn_digits) if item.ssn_changed?
    put(rcw, 13, 9, item.effective_after_ssn_digits)

    if name_changed?(before, after)
      put(rcw, 22, 15, clean(before["first_name"], name: true))
      put(rcw, 37, 15, clean(before["middle_name"], name: true))
      put(rcw, 52, 20, clean(before["last_name"], name: true))
    end
    put(rcw, 72, 15, clean(after["first_name"], name: true))
    put(rcw, 87, 15, clean(after["middle_name"], name: true))
    put(rcw, 102, 20, clean(after["last_name"], name: true))

    put_address(rcw, employee, [ 122, 144, 166, 188, 190, 195 ])

    # Federal Box 1 (244-265) and Box 2 (266-287) stay strictly blank spaces
    # for Guam W-2GU employees; only SSA-reportable boxes are written.
    RCW_MONEY_MAP.each do |field, (orig_pos, corr_pos, _, _)|
      b_cents = cents(before.fetch(field, "0.00"))
      a_cents = cents(after.fetch(field, "0.00"))
      next if b_cents == a_cents

      put_money(rcw, orig_pos, 11, b_cents)
      put_money(rcw, corr_pos, 11, a_cents)
    end

    before_12 = before.fetch("box12", {})
    after_12 = after.fetch("box12", {})

    RCW_BOX12_MAP.each do |code, (orig_pos, corr_pos, _, _)|
      b_cents = cents(before_12.fetch(code, "0.00"))
      a_cents = cents(after_12.fetch(code, "0.00"))
      next if b_cents == a_cents

      put_money(rcw, orig_pos, 11, b_cents)
      put_money(rcw, corr_pos, 11, a_cents)
    end

    before_13 = before.fetch("box13", {})
    after_13 = after.fetch("box13", {})
    RCW_BOX13_MAP.each do |field, (orig_pos, corr_pos)|
      next if before_13[field] == after_13[field]

      put(rcw, orig_pos, 1, before_13[field] ? "1" : "0")
      put(rcw, corr_pos, 1, after_13[field] ? "1" : "0")
    end

    before_14b = Array(before["box14b"])
    after_14b = Array(after["box14b"])
    if before_14b != after_14b
      before_14b.first(2).each_with_index { |code, idx| put(rcw, 1009 + (idx * 3), 3, code) }
      after_14b.first(2).each_with_index { |code, idx| put(rcw, 1015 + (idx * 3), 3, code) }
    end

    rco = build_rco_record(before_12, after_12)
    [ rcw, rco ]
  end

  def build_rco_record(before_12, after_12)
    touched = RCO_BOX12_MAP.each_with_object([]) do |(code, (orig_pos, corr_pos, _, _)), acc|
      b_cents = cents(before_12.fetch(code, "0.00"))
      a_cents = cents(after_12.fetch(code, "0.00"))
      next if b_cents == a_cents

      acc << [ orig_pos, corr_pos, b_cents, a_cents ]
    end
    return nil if touched.empty?

    rco = record("RCO")
    touched.each do |orig_pos, corr_pos, b_cents, a_cents|
      put_money(rco, orig_pos, 11, b_cents)
      put_money(rco, corr_pos, 11, a_cents)
    end
    rco
  end

  def rct_total_record(records)
    rcws = records.select { |entry| entry.start_with?("RCW") }
    r = record("RCT")
    put(r, 4, 7, rcws.size.to_s.rjust(7, "0"))

    (RCW_MONEY_MAP.values + RCW_BOX12_MAP.values).each do |rcw_orig, rcw_corr, rct_orig, rct_corr|
      populated = rcws.select { |row| row[rcw_orig - 1, 11].strip.present? || row[rcw_corr - 1, 11].strip.present? }
      next if populated.empty?

      orig_sum = populated.sum { |row| row[rcw_orig - 1, 11].to_i }
      corr_sum = populated.sum { |row| row[rcw_corr - 1, 11].to_i }
      put_money(r, rct_orig, 15, orig_sum)
      put_money(r, rct_corr, 15, corr_sum)
    end
    r
  end

  def rcu_total_record(records)
    rcos = records.select { |entry| entry.start_with?("RCO") }
    r = record("RCU")
    put(r, 4, 7, rcos.size.to_s.rjust(7, "0"))

    RCO_BOX12_MAP.each_value do |rco_orig, rco_corr, rcu_orig, rcu_corr|
      populated = rcos.select { |row| row[rco_orig - 1, 11].strip.present? || row[rco_corr - 1, 11].strip.present? }
      next if populated.empty?

      orig_sum = populated.sum { |row| row[rco_orig - 1, 11].to_i }
      corr_sum = populated.sum { |row| row[rco_corr - 1, 11].to_i }
      put_money(r, rcu_orig, 15, orig_sum)
      put_money(r, rcu_corr, 15, corr_sum)
    end
    r
  end

  def final_record
    record("RCF").tap { |r| put(r, 4, 9, @rcw_count.to_s.rjust(9, "0")) }
  end

  def name_changed?(before, after)
    %w[first_name middle_name last_name].any? { |field| clean(before[field], name: true) != clean(after[field], name: true) }
  end

  def any_third_party_sick_pay?
    @ssa_items.any? { |item| item.canonical_after.dig("box13", "third_party_sick_pay") == true }
  end

  def self_check!(records)
    errors = []
    errors << "Every EFW2C record must be exactly 1,024 printable ASCII bytes" unless records.all? { |r| r.bytesize == RECORD_LENGTH && r.ascii_only? && r.match?(PRINTABLE_ASCII_RECORD) }
    errors << "EFW2C file must begin with RCA and RCE" unless records[0]&.start_with?("RCA") && records[1]&.start_with?("RCE")
    errors << "EFW2C file must end with RCF" unless records.last&.start_with?("RCF")

    rce = records[1]
    errors << "RCE position 226 must be strictly blank (reserved in 2026 EFW2C)" unless rce && rce[225, 1] == " "

    rcws = records.select { |r| r.start_with?("RCW") }
    rcos = records.select { |r| r.start_with?("RCO") }
    rct = records.find { |r| r.start_with?("RCT") }
    rcu = records.find { |r| r.start_with?("RCU") }
    rcf = records.last

    errors << "RCW count mismatch" unless rcws.size == @rcw_count
    errors << "RCO count mismatch" unless rcos.size == @rco_count
    errors << "RCU must be present if and only if RCO count > 0" unless rcu.present? == rcos.any?
    errors << "RCT record count mismatch" unless rct && rct[3, 7].to_i == rcws.size
    errors << "RCF record count mismatch" unless rcf && rcf[3, 9].to_i == rcws.size
    errors << "RCU record count mismatch" if rcu && rcu[3, 7].to_i != rcos.size

    if rcws.any? { |row| row[243, 44] != (" " * 44) }
      errors << "Guam Box 1/2 fields on RCW must remain blank spaces"
    end
    if rct && rct[10, 60] != (" " * 60)
      errors << "Guam Box 1/2 totals on RCT must remain blank spaces"
    end
    if rcos.any? { |row| row[3, RECORD_LENGTH - 3].strip.empty? }
      errors << "Blank RCO records are not permitted"
    end

    if rct
      (RCW_MONEY_MAP.values + RCW_BOX12_MAP.values).each do |rcw_orig, rcw_corr, rct_orig, rct_corr|
        populated = rcws.select { |row| row[rcw_orig - 1, 11].strip.present? || row[rcw_corr - 1, 11].strip.present? }
        if populated.empty?
          errors << "RCT total at #{rct_orig} must be blank when no RCW populates it" unless rct[rct_orig - 1, 30] == (" " * 30)
        else
          orig_sum = populated.sum { |row| row[rcw_orig - 1, 11].to_i }
          corr_sum = populated.sum { |row| row[rcw_corr - 1, 11].to_i }
          errors << "RCT orig total mismatch at #{rct_orig}" unless rct[rct_orig - 1, 15].to_i == orig_sum
          errors << "RCT corr total mismatch at #{rct_corr}" unless rct[rct_corr - 1, 15].to_i == corr_sum
        end
      end
    end

    if rcu
      RCO_BOX12_MAP.each_value do |rco_orig, rco_corr, rcu_orig, rcu_corr|
        populated = rcos.select { |row| row[rco_orig - 1, 11].strip.present? || row[rco_corr - 1, 11].strip.present? }
        if populated.empty?
          errors << "RCU total at #{rcu_orig} must be blank when no RCO populates it" unless rcu[rcu_orig - 1, 30] == (" " * 30)
        else
          orig_sum = populated.sum { |row| row[rco_orig - 1, 11].to_i }
          corr_sum = populated.sum { |row| row[rco_corr - 1, 11].to_i }
          errors << "RCU orig total mismatch at #{rcu_orig}" unless rcu[rcu_orig - 1, 15].to_i == orig_sum
          errors << "RCU corr total mismatch at #{rcu_corr}" unless rcu[rcu_corr - 1, 15].to_i == corr_sum
        end
      end
    end

    raise InvalidFile, errors if errors.any?
  end
end
