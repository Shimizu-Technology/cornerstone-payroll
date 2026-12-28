# frozen_string_literal: true

# SSA identity and character rules shared by save-time and file preflight.
module Efw2Formatting
  extend self

  STATES = %w[AL AK AZ AR CA CO CT DE DC FL GA HI ID IL IN IA KS KY LA ME MD MA MI MN MS MO MT NE NV NH NJ NM NY NC ND OH OK OR PA RI SC SD TN TX UT VT VA WA WV WI WY GU AS MP PR VI AA AE AP].freeze
  # Vendored from https://data.iana.org/TLD/tlds-alpha-by-domain.txt; no runtime network lookup.
  TLDS = File.readlines(Rails.root.join("vendor/iana/tlds-alpha-by-domain.txt"), chomp: true).reject { |line| line.start_with?("#") }.to_set.freeze
  ADDRESS_LINE_WIDTH = 22
  # Stored street lines as staff see them. Line 1 (street or PO box) fills the
  # EFW2 Delivery Address; line 2 (suite, unit, attention) the Location Address.
  ADDRESS_LINES = { address_line1: "street address", address_line2: "address line 2" }.freeze
  # The staff-entered "Address for SSA filing" line that replaces each stored line in the e-file.
  SSA_ADDRESS_FIELDS = { address_line1: :ssa_address_line1, address_line2: :ssa_address_line2 }.freeze

  BAD_EIN_PREFIXES = %w[00 07 08 09 17 18 19 28 29 49 69 70 78 79 89].freeze

  class Problems < Array
    def initialize(scope:, employee_id: nil)
      super()
      @scope, @employee_id = scope, employee_id
    end

    def add(code, message, **details)
      self << { scope: @scope, employee_id: @employee_id, code: code, message: message, **details }
    end
  end

  def add_problem(problems, code, message, **details)
    problems.is_a?(Problems) ? problems.add(code, message, **details) : problems << message
  end

  def clean(value, name: false)
    text = transliterated(value).upcase
    text.gsub(name ? /[^A-Z '-]/ : /[^ -~]/, "").strip
  end

  def transliterated(value)
    ActiveSupport::Inflector.transliterate(value.to_s.unicode_normalize(:nfkd).gsub(/\p{Mn}/, "").gsub(/[ĐđØøŁłÆæŒœÐðÞþß]/, { "Đ" => "D", "đ" => "d", "Ø" => "O", "ø" => "o", "Ł" => "L", "ł" => "l", "Æ" => "AE", "æ" => "ae", "Œ" => "OE", "œ" => "oe", "Ð" => "D", "ð" => "d", "Þ" => "TH", "þ" => "th", "ß" => "ss" }).tr("’‘ʼ", "'''"))
  end

  # Street lines are checked as the e-file writes them: the Address for SSA
  # filing line when entered, otherwise the stored line.
  def validate_text(object, label, fields, problems)
    fields.each do |field|
      override = object.try(SSA_ADDRESS_FIELDS[field]).presence if SSA_ADDRESS_FIELDS.key?(field)
      text = transliterated(override || object.public_send(field))
      name = override ? "Address for SSA filing #{ADDRESS_LINES.fetch(field)}" : field.to_s.humanize.downcase
      add_problem(problems, :text_unsupported, "#{label}: #{name} contains letters that cannot be written in the e-file; edit this field") if text.include?("?") || text.match?(/[^\x00-\x7F]/)
    end
  end

  def employer_problems(company, structured: false)
    problems = structured ? Problems.new(scope: :employer) : []
    validate_identity(company, "Employer", problems)
    validate_text(company, "Employer", %i[name address_line1 address_line2 city filing_contact_name], problems)
    validate_widths(company, "Employer", { name: 57, filing_contact_name: 27, establishment_number: 4 }, problems)
    add_problem(problems, :contact_name_missing, "Employer contact name is required") if clean(company.filing_contact_name).blank?
    add_problem(problems, :phone_invalid, "Employer contact phone must contain 10 digits") unless company.phone.to_s.gsub(/\D/, "").match?(/\A\d{10}\z/)
    email_issue = contact_email_issue(company.email)
    add_problem(problems, :email_invalid, "Employer contact email #{email_issue}", rule: email_issue_rule(company.email)) if email_issue
    add_problem(problems, :filing_codes_invalid, "Invalid employer filing codes") unless %w[N F S T Y].include?(company.kind_of_employer) && %w[R F A M].include?(company.employment_code)
    problems
  end

  # Which SSA rule a contact email breaks, in words for staff, or nil when
  # it passes. Never repeats the address, so the message can be logged.
  def contact_email_issue(value)
    case email_issue_rule(value)
    when nil then nil
    when :missing then "is missing"
    when :not_plain_text then "has letters or symbols outside plain English text. Use only plain letters, numbers and symbols such as . - _"
    when :too_long then "is longer than the 40 characters the e-file allows. Use a shorter address"
    when :at_sign then "needs exactly one @"
    when :dots then "has a dot in the wrong place: two dots in a row, or a dot right before or after the @"
    when :characters then "has a space or a symbol the e-file doesn't allow"
    when :unknown_ending then "doesn't end in a known domain ending such as .com or .net"
    else "isn't a complete address like name@example.com"
    end
  end

  # The first SSA email rule the value breaks (:missing, :not_plain_text,
  # :too_long, :at_sign, :dots, :characters, :unknown_ending or :malformed),
  # checked in the same order as valid_contact_email?; nil when it passes.
  def email_issue_rule(value)
    email = value.to_s
    return :missing if email.strip.empty?
    return :not_plain_text unless email.ascii_only?
    return :too_long if email.bytesize > 40
    return :at_sign unless email.count("@") == 1
    return nil if valid_contact_email?(email)

    local, domain = email.split("@", -1)
    return :malformed if local.empty? || domain.empty?
    return :dots if email.include?("..") || local.start_with?(".") || local.end_with?(".") || domain.start_with?(".") || domain.end_with?(".")
    return :characters unless local.match?(/\A[A-Za-z0-9.~!#$%^&*_+{}|?'=\/`-]+\z/)

    labels = domain.split(".", -1)
    return :malformed if labels.length < 2
    return :characters unless labels.all? { |label| label.match?(/\A[A-Za-z0-9](?:[A-Za-z0-9-]*[A-Za-z0-9])?\z/) }

    :unknown_ending
  end

  def valid_contact_email?(value)
    email = value.to_s
    return false unless email.ascii_only? && email.bytesize <= 40 && email.count("@") == 1

    local, domain = email.split("@", -1)
    return false if local.blank? || domain.blank? || email.include?("..") || local.start_with?(".") || local.end_with?(".")
    return false unless local.match?(/\A[A-Za-z0-9.~!#$%^&*_+{}|?'=\/`-]+\z/)

    labels = domain.split(".", -1)
    labels.length >= 2 && labels.all? { |label| label.match?(/\A[A-Za-z0-9](?:[A-Za-z0-9-]*[A-Za-z0-9])?\z/) } && TLDS.include?(labels.last.upcase)
  end

  def valid_ein?(value)
    ein = value.to_s.strip.delete("-")
    ein.match?(/\A\d{9}\z/) && ein.chars.uniq.length > 1 && !BAD_EIN_PREFIXES.include?(ein[0, 2])
  end

  def reserved_ein_prefix?(value)
    ein = value.to_s.strip.delete("-")
    ein.match?(/\A\d{9}\z/) && BAD_EIN_PREFIXES.include?(ein[0, 2])
  end

  def validate_identity(object, label, problems)
    add_problem(problems, :ein_invalid, "#{label}: valid nine-digit EIN required") unless valid_ein?(object.ein)
    add_problem(problems, :name_missing, "#{label}: name required") if clean(object.name).blank?
    validate_address(object, label, problems)
  end

  def validate_widths(object, label, widths, problems, name: false)
    widths.each do |field, width|
      if clean(object.public_send(field), name: name).length > width
        add_problem(problems, :field_too_long, "#{label}: #{field.to_s.humanize.downcase} exceeds the #{width}-character e-file field")
      end
    end
  end

  # What an EFW2 Location/Delivery Address field writes for one stored line:
  # the "Address for SSA filing" line when entered, otherwise the stored line,
  # USPS-abbreviated only when it does not fit. Never truncated.
  def filing_address_line(object, field)
    override = object.try(SSA_ADDRESS_FIELDS.fetch(field))
    return clean(override) if override.present?

    Efw2AddressAbbreviation.abbreviate(clean(object.public_send(field)), width: ADDRESS_LINE_WIDTH)
  end

  # Street lines the e-file writes differently from the stored address, lines
  # still too long to write, and every Address for SSA filing line (even one
  # matching the stored line), for staff to review:
  # { field:, before:, after:, source: "abbreviated" | "ssa_address" }.
  def filing_address_changes(object)
    ADDRESS_LINES.keys.filter_map do |field|
      after = filing_address_line(object, field)
      override = object.try(SSA_ADDRESS_FIELDS.fetch(field)).present?
      next if !override && after == clean(object.public_send(field)) && after.length <= ADDRESS_LINE_WIDTH

      { field: field.to_s, before: object.public_send(field).to_s.squish, after: after,
        source: override ? "ssa_address" : "abbreviated" }
    end
  end

  def validate_address(object, label, problems)
    validate_widths(object, label, { city: 22 }, problems)
    ADDRESS_LINES.each do |field, name|
      line = filing_address_line(object, field)
      next if line.length <= ADDRESS_LINE_WIDTH

      message = if object.try(SSA_ADDRESS_FIELDS.fetch(field)).present?
        "#{label}: the Address for SSA filing #{name} \"#{line}\" is #{line.length} characters; the SSA e-file allows #{ADDRESS_LINE_WIDTH}. Shorten it"
      elsif object.respond_to?(SSA_ADDRESS_FIELDS.fetch(field))
        "#{label}: the #{name} \"#{line}\" is #{line.length} characters even after USPS abbreviation; the SSA e-file allows #{ADDRESS_LINE_WIDTH}. " \
          "Enter a shorter #{name} under Address for SSA filing"
      else
        "#{label}: the #{name} \"#{line}\" is #{line.length} characters even after USPS abbreviation; the SSA e-file allows #{ADDRESS_LINE_WIDTH}. Shorten the #{name}"
      end
      add_problem(problems, :address_too_long, message, address_line: field.to_s)
    end
    add_problem(problems, :address_missing, "#{label}: street and city required") if clean(object.address_line1).blank? || clean(object.city).blank?
    add_problem(problems, :state_invalid, "#{label}: Use the 2-letter code, e.g. GU") if object.state.to_s.strip.length > 2
    add_problem(problems, :address_invalid, "#{label}: valid US/territory state and ZIP required") unless STATES.include?(object.state.to_s.strip.upcase) && object.zip.to_s.strip.match?(/\A\d{5}(-?\d{4})?\z/)
  end
end
