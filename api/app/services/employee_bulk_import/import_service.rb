# frozen_string_literal: true

module EmployeeBulkImport
  class ImportService
    MAX_FILE_SIZE = 10.megabytes

    REQUIRED_COLUMNS = %w[
      first_name last_name employment_type pay_rate pay_frequency hire_date
      address_line1 city state zip
    ].freeze

    VALID_COLUMNS = %w[
      first_name middle_name last_name email ssn
      date_of_birth hire_date employment_type salary_type pay_rate pay_frequency
      filing_status allowances additional_withholding
      w4_dependent_credit w4_step2_multiple_jobs w4_step4a_other_income w4_step4b_deductions
      w4_form_version w4_effective_on
      retirement_rate roth_retirement_rate
      department
      address_line1 address_line2 city state zip phone
      contractor_type contractor_pay_type business_name contractor_ein w9_on_file
    ].freeze

    BOOLEAN_COLUMNS = %w[w4_step2_multiple_jobs w9_on_file].freeze
    INTEGER_COLUMNS = %w[allowances w4_form_version].freeze
    NUMERIC_COLUMNS = %w[
      pay_rate additional_withholding
      w4_dependent_credit w4_step4a_other_income w4_step4b_deductions
      retirement_rate roth_retirement_rate
    ].freeze
    DATE_COLUMNS = %w[date_of_birth hire_date w4_effective_on].freeze

    attr_reader :company, :errors, :actor, :ip_address, :user_agent, :request_id

    def initialize(company, actor: nil, ip_address: nil, user_agent: nil, request_id: nil)
      @company = company
      @actor = actor
      @ip_address = ip_address
      @user_agent = user_agent
      @request_id = request_id
      @errors = []
    end

    def parse(file)
      rows = read_file(file)
      return { rows: [], errors: @errors } if @errors.any?

      headers = normalize_headers(rows.first)
      validate_headers(headers)
      return { rows: [], errors: @errors } if @errors.any?

      departments = company.departments.index_by { |d| d.name.downcase.strip }
      existing_employees = company.employees.pluck(:first_name, :last_name).map { |f, l| "#{f.downcase.strip} #{l.downcase.strip}" }.to_set
      flagged_emails = EmployeeContactValidator.flagged_emails_for_organization(organization_id: company.organization_id)
      seen_in_file = Set.new
      seen_emails_in_file = Hash.new(0)

      parsed_rows = rows.drop(1).each_with_index.map do |row, idx|
        result = parse_row(row, headers, idx + 2, departments, existing_employees, seen_in_file, flagged_emails, seen_emails_in_file)
        if result
          name_key = "#{result[:raw]['first_name']&.downcase&.strip} #{result[:raw]['last_name']&.downcase&.strip}"
          seen_in_file.add(name_key)
          normalized_email = result[:attributes][:email]
          seen_emails_in_file[normalized_email] += 1 if normalized_email.present?
        end
        result
      end.compact

      { rows: parsed_rows, errors: @errors }
    end

    def create_employees!(validated_rows)
      results = { created: 0, failed: 0, errors: [], warnings: [] }

      ActiveRecord::Base.transaction do
        company.lock!
        dept_cache = company.departments.index_by { |d| d.name.downcase.strip }
        flagged_emails = EmployeeContactValidator.flagged_emails_for_organization(organization_id: company.organization_id)

        validated_rows.each do |row_data|
          attrs = row_data[:attributes].dup
          dept_name = attrs.delete(:_department_name)
          confirm_same_person_email = attrs.delete(:confirm_same_person_email)

          if dept_name.present? && attrs[:department_id].blank?
            dept_key = dept_name.downcase.strip
            dept = dept_cache[dept_key] || begin
              d = company.departments.find_or_create_by!(name: dept_name)
              dept_cache[dept_key] = d
              d
            rescue ActiveRecord::RecordInvalid, ActiveRecord::RecordNotUnique
              company.departments.find_by!(name: dept_name)
            end
            attrs[:department_id] = dept.id
          end

          employee = company.employees.new(attrs)
          contact_result = EmployeeContactValidator.call(
            employee: employee,
            company: company,
            email: attrs.key?(:email) ? attrs[:email] : :unchanged,
            phone: attrs.key?(:phone) ? attrs[:phone] : :unchanged,
            confirm_same_person_email: confirm_same_person_email,
            actor: actor,
            source: "import",
            flagged_emails: flagged_emails
          )

          unless contact_result.valid?
            contact_result.apply_errors_to(employee)
            results[:failed] += 1
            results[:errors] << { row: row_data[:row_number], messages: employee.errors.full_messages }
            next
          end

          employee.email = contact_result.normalized_email if attrs.key?(:email)
          employee.phone = contact_result.normalized_phone if attrs.key?(:phone)
          employee.contact_source = "import" if EmployeeContactValidator::CONTACT_FIELDS.any? { |field| employee.public_send(field).present? }
          if contact_result.warnings.any?
            results[:warnings] << { row: row_data[:row_number], warnings: contact_result.warnings }
          end

          employee.created_by = actor
          employee.initial_compensation_source = "bulk_import"
          employee.initial_compensation_actor = actor || Current.user || Current.actor || AuditActor.operator("Employee bulk import")
          EmployeeIntakePolicy.prepare!(employee, actor: actor)
          # Refuses a contractor TIN already on file, including an earlier row
          # of this file (saved above in this transaction); the batch rolls back.
          employee.check_duplicate_contractor_tin = true
          if employee.save
            EmployeeContactValidator.record_same_person_confirmation_audit!(
              employee: employee,
              result: contact_result,
              actor: actor,
              company: company,
              ip_address: ip_address,
              user_agent: user_agent,
              request_id: request_id
            )
            create_w4_election!(employee)
            EmployeeDocumentReadiness.seed_new_hire!(employee: employee, actor: actor)
            results[:created] += 1
          else
            results[:failed] += 1
            results[:errors] << { row: row_data[:row_number], messages: employee.errors.full_messages }
          end
        end

        if results[:failed] > 0
          raise ActiveRecord::Rollback
        end
      end

      if results[:failed] > 0
        results[:created] = 0
        company.employees.reset
      end

      results
    end

    def self.template_headers
      %w[
        first_name last_name middle_name email ssn
        date_of_birth hire_date employment_type salary_type pay_rate pay_frequency
        filing_status allowances additional_withholding
        w4_dependent_credit w4_step2_multiple_jobs w4_step4a_other_income w4_step4b_deductions
        w4_form_version w4_effective_on
        retirement_rate roth_retirement_rate
        department
        address_line1 address_line2 city state zip phone
        contractor_type contractor_pay_type business_name contractor_ein w9_on_file
      ]
    end

    def self.template_csv
      require "csv"
      CSV.generate do |csv|
        csv << template_headers
        csv << [
          "John", "Doe", "", "john@example.com", "123-45-6789",
          "1990-01-15", "2024-03-01", "hourly", "", "15.00", "biweekly",
          "single", "0", "0",
          "0", "false", "0", "0", "2020", "2026-01-01",
          "0", "0",
          "Kitchen",
          "123 Main St", "", "Hagatna", "GU", "96910", "671-555-0100",
          "", "", "", "", ""
        ]
      end
    end

    private

    def read_file(file)
      size = file.respond_to?(:size) ? file.size : File.size(file.path)
      if size > MAX_FILE_SIZE
        @errors << "File is too large (max #{MAX_FILE_SIZE / 1.megabyte} MB)"
        return []
      end

      filename = file.respond_to?(:original_filename) ? file.original_filename : file.path
      ext = File.extname(filename).downcase

      case ext
      when ".csv"
        read_csv(file)
      when ".xlsx", ".xls"
        read_excel(file)
      else
        @errors << "Unsupported file format '#{ext}'. Please upload a CSV or Excel (.xlsx) file."
        []
      end
    rescue StandardError => e
      @errors << "Failed to read file: #{e.message}"
      []
    end

    def read_csv(file)
      require "csv"
      content = file.respond_to?(:read) ? file.read : File.read(file.path)
      content = content.force_encoding("UTF-8").encode("UTF-8", invalid: :replace, undef: :replace, replace: "")
      CSV.parse(content)
    end

    def read_excel(file)
      require "roo"
      path = file.respond_to?(:tempfile) ? file.tempfile.path : file.path
      spreadsheet = Roo::Spreadsheet.open(path)
      sheet = spreadsheet.sheet(0)
      (sheet.first_row..sheet.last_row).map { |i| sheet.row(i).map { |c| c.to_s.strip } }
    end

    def normalize_headers(header_row)
      return [] unless header_row

      header_row.map do |h|
        h.to_s.strip.downcase
          .gsub(/\s+/, "_")
          .gsub(/[^a-z0-9_]/, "")
      end
    end

    def required_columns
      EmployeeIntakePolicy.enabled?(company) ? REQUIRED_COLUMNS - %w[hire_date address_line1 city state zip] : REQUIRED_COLUMNS
    end

    def validate_headers(headers)
      required = required_columns
      missing = required - headers
      if missing.any?
        @errors << "Missing required columns: #{missing.join(', ')}. Required: #{required.join(', ')}"
      end
    end

    def parse_row(row, headers, row_number, departments, existing_employees, seen_in_file, flagged_emails = nil, seen_emails_in_file = nil)
      return nil if row.nil? || row.all? { |c| c.to_s.strip.empty? }

      data = {}
      headers.each_with_index do |header, idx|
        next unless VALID_COLUMNS.include?(header)
        data[header] = row[idx].to_s.strip
      end

      contact_result = validate_contact_for_row(data, flagged_emails: flagged_emails)
      row_errors = validate_row_data(data, contact_result: contact_result)
      EmployeeContactValidator::ADDRESS_FIELDS.each do |attribute|
        field = attribute.to_s
        next unless W9Digital.full_tin?(data[field])

        row_errors << "#{field.humanize} #{EmployeeContactValidator::ADDRESS_TIN_ERROR}"
        data.delete(field)
      end
      row_warnings = contact_result.warnings.dup
      if contact_result.normalized_email.present? && seen_emails_in_file && seen_emails_in_file[contact_result.normalized_email] >= 1 &&
          row_warnings.none? { |warning| warning[:code] == "shared_company_email" }
        row_warnings << {
          code: "shared_company_email",
          field: "email",
          message: "Another row in this import uses this email address. Family members may share one, but email invites require a unique address.",
          matching_employee_count: seen_emails_in_file[contact_result.normalized_email]
        }
      end

      attrs = build_attributes(data, departments, contact_result: contact_result)
      full_name = "#{data['first_name']&.downcase&.strip} #{data['last_name']&.downcase&.strip}"
      duplicate = existing_employees.include?(full_name) || seen_in_file.include?(full_name)

      new_dept = data["department"].present? && !departments.key?(data["department"].downcase.strip)

      {
        row_number: row_number,
        raw: data,
        attributes: attrs,
        errors: row_errors,
        warnings: row_warnings,
        valid: row_errors.empty?,
        duplicate: duplicate,
        new_department: new_dept
      }
    end

    def validate_contact_for_row(data, flagged_emails: nil)
      candidate = Employee.new(
        company: company,
        first_name: data["first_name"],
        last_name: data["last_name"]
      )
      EmployeeContactValidator.call(
        employee: candidate,
        company: company,
        email: data["email"].presence,
        phone: data["phone"].presence,
        actor: actor,
        source: "import",
        flagged_emails: flagged_emails
      )
    end

    def validate_row_data(data, flagged_emails: nil, contact_result: nil)
      errors = []

      required_columns.each do |col|
        errors << "#{col} is required" if data[col].blank?
      end

      if data["employment_type"].present? && !Employee::EMPLOYMENT_TYPES.include?(data["employment_type"])
        errors << "employment_type must be one of: #{Employee::EMPLOYMENT_TYPES.join(', ')}"
      end

      if data["salary_type"].present? && !Employee::SALARY_TYPES.include?(data["salary_type"])
        errors << "salary_type must be one of: #{Employee::SALARY_TYPES.join(', ')}"
      end

      if data["pay_rate"].present?
        begin
          rate = BigDecimal(data["pay_rate"])
          errors << "pay_rate must be >= 0" if rate.negative?
        rescue ArgumentError
          errors << "pay_rate must be a number"
        end
      end

      if data["pay_frequency"].present? && !%w[biweekly weekly semimonthly monthly].include?(data["pay_frequency"])
        errors << "pay_frequency must be one of: biweekly, weekly, semimonthly, monthly"
      end

      if data["filing_status"].present? && !%w[single married married_separate head_of_household].include?(data["filing_status"])
        errors << "filing_status must be one of: single, married, married_separate, head_of_household"
      end

      if data["allowances"].present?
        val = Integer(data["allowances"]) rescue nil
        errors << "allowances must be a non-negative integer" if val.nil? || val.negative?
      end

      if data["w4_form_version"].present?
        version = Integer(data["w4_form_version"]) rescue nil
        if version.nil? || version < 1987 || version > Date.current.year + 1
          errors << "w4_form_version must be a valid Form W-4 revision year"
        end
      end

      if data["employment_type"] != "contractor" && data["w4_effective_on"].blank? && !EmployeeIntakePolicy.enabled?(company)
        errors << "w4_effective_on is required for W-2 employees unless incomplete employee entry is enabled"
      end

      contractor_type = data["contractor_type"].presence || "individual"
      business_contractor = data["employment_type"] == "contractor" && contractor_type == "business"

      if business_contractor
        errors << "business_name is required for business contractors" if data["business_name"].blank?
        if data["contractor_ein"].blank? && !EmployeeIntakePolicy.enabled?(company)
          errors << "contractor_ein is required for business contractors"
        elsif data["contractor_ein"].present? && data["contractor_ein"].gsub(/\D/, "").length != 9
          errors << "contractor_ein must be exactly 9 digits"
        end
      elsif data["ssn"].blank? && !EmployeeIntakePolicy.enabled?(company)
        errors << "ssn is required for W-2 employees and individual contractors"
      end

      if data["ssn"].present? && !business_contractor
        digits = data["ssn"].gsub(/\D/, "")
        errors << "ssn must be exactly 9 digits" unless digits.length == 9
      end

      if data["employment_type"] == "contractor"
        if data["contractor_type"].present? && !Employee::CONTRACTOR_TYPES.include?(data["contractor_type"])
          errors << "contractor_type must be one of: #{Employee::CONTRACTOR_TYPES.join(', ')}"
        end
        if data["contractor_pay_type"].present? && !Employee::CONTRACTOR_PAY_TYPES.include?(data["contractor_pay_type"])
          errors << "contractor_pay_type must be one of: #{Employee::CONTRACTOR_PAY_TYPES.join(', ')}"
        end
      end

      %w[w4_dependent_credit w4_step4a_other_income w4_step4b_deductions additional_withholding].each do |col|
        next if data[col].blank?
        begin
          val = BigDecimal(data[col])
          errors << "#{col} must be >= 0" if val.negative?
        rescue ArgumentError
          errors << "#{col} must be a number"
        end
      end

      %w[retirement_rate roth_retirement_rate].each do |col|
        next if data[col].blank?
        begin
          val = BigDecimal(data[col])
          unless val >= 0 && val <= 1
            errors << "#{col} must be between 0 and 1 (e.g. 0.05 for 5%)"
          end
        rescue ArgumentError
          errors << "#{col} must be a number between 0 and 1"
        end
      end

      DATE_COLUMNS.each do |col|
        next if data[col].blank?
        begin
          Date.parse(data[col])
        rescue ArgumentError, Date::Error
          errors << "#{col} must be a valid date (YYYY-MM-DD)"
        end
      end

      contact_result ||= validate_contact_for_row(data, flagged_emails: flagged_emails)
      contact_result.errors.each do |field, messages|
        messages.each { |message| errors << "#{field} #{message}" }
      end

      errors
    end

    def build_attributes(data, departments, contact_result: nil)
      attrs = {}

      # String fields
      %w[first_name middle_name last_name email address_line1 address_line2 city state zip phone business_name contractor_ein].each do |col|
        attrs[col.to_sym] = data[col] if data[col].present?
      end

      if contact_result
        attrs[:email] = contact_result.normalized_email if attrs.key?(:email)
        attrs[:phone] = contact_result.normalized_phone if attrs.key?(:phone) && contact_result.errors[:phone].blank?
      else
        attrs[:email] = EmployeeContactValidator.normalize_email(attrs[:email]) if attrs.key?(:email)
        if attrs.key?(:phone)
          normalized_phone, phone_error = EmployeeContactValidator.normalize_phone(attrs[:phone])
          attrs[:phone] = normalized_phone if phone_error.blank?
        end
      end
      if EmployeeContactValidator::CONTACT_FIELDS.any? { |field| attrs[field].present? }
        attrs[:contact_source] = "import"
      end

      # SSN → encrypted field
      if data["ssn"].present?
        attrs[:ssn_encrypted] = data["ssn"].gsub(/\D/, "")
      end

      # Employment type with defaults
      attrs[:employment_type] = data["employment_type"].presence || "hourly"
      attrs[:salary_type] = data["salary_type"].presence || "annual" if attrs[:employment_type] == "salary"
      attrs[:pay_frequency] = data["pay_frequency"].presence || company.pay_frequency
      attrs[:status] = "active"

      # Filing status defaults for W-2 employees
      unless attrs[:employment_type] == "contractor"
        attrs[:filing_status] = data["filing_status"].presence || "single"
      end

      # Contractor fields
      if attrs[:employment_type] == "contractor"
        attrs[:contractor_type] = data["contractor_type"].presence || "individual"
        attrs[:contractor_pay_type] = data["contractor_pay_type"].presence || "flat_fee"
      end

      # Integer fields (allowances)
      INTEGER_COLUMNS.each do |col|
        next if data[col].blank?
        attrs[col.to_sym] = Integer(data[col]) rescue 0
      end

      # Numeric fields
      NUMERIC_COLUMNS.each do |col|
        next if data[col].blank?
        attrs[col.to_sym] = BigDecimal(data[col]) rescue 0
      end

      # Boolean fields
      BOOLEAN_COLUMNS.each do |col|
        next if data[col].blank?
        attrs[col.to_sym] = %w[true yes 1 y].include?(data[col].downcase)
      end

      # Date fields
      DATE_COLUMNS.each do |col|
        next if data[col].blank?
        attrs[col.to_sym] = Date.parse(data[col]) rescue nil
      end

      # Department lookup by name
      if data["department"].present?
        dept_key = data["department"].downcase.strip
        dept = departments[dept_key]
        attrs[:department_id] = dept.id if dept
        attrs[:_department_name] = data["department"].strip
      end

      attrs
    end

    def create_w4_election!(employee)
      return if employee.contractor?

      EmployeeW4ElectionChangeService.new(
        employee: employee,
        attributes: EmployeeW4Election::PROFILE_ATTRIBUTES.index_with { |attribute| employee.public_send(attribute) },
        actor: actor,
        source: "employee_creation",
        reason: "Initial W-4 election from employee bulk import"
      ).call!
    end
  end
end
