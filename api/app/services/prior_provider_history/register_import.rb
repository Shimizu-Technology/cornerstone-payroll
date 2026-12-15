# frozen_string_literal: true

module PriorProviderHistory
  # Stages an uploaded register into one tax year's draft for review. It
  # replaces the draft's pay dates with the register's, keeps the provider
  # name, a still-valid takeover date and the server-owned attestations, and
  # resets employee confirmations and both recording statements. It never records, confirms registers,
  # confirms identities or fills a missing amount: what the file lacks is
  # listed under METADATA_KEY and left blank, and Plan, RegisterConfirmation,
  # Conversion and Activation still decide everything after it.
  #
  # Employees are matched to the client's roster (contractors excluded) on SSN
  # last four and name together; a name-only match is flagged, and anything
  # else is left unmatched with its paychecks held under METADATA_KEY for the
  # operator to add to an employee or leave out (RegisterImportResolution).
  # METADATA_KEY is server-owned: draft saves keep the stored copy.
  class RegisterImport
    METADATA_KEY = "register_import"
    SWITCH_OFF_ERROR = "Turn on Register import across tax years for this client to import a register file"
    QUICKBOOKS_PROVIDER = "QuickBooks Payroll"
    MAX_LISTED = 200
    DEFAULT_BREAKDOWN_LABELS = {
      "earnings_breakdown" => "Earnings",
      "pretax_deduction_breakdown" => "Pre-tax deductions",
      "after_tax_deduction_breakdown" => "Post-tax deductions",
      "employer_contribution_breakdown" => "Employer contributions"
    }.freeze
    BREAKDOWN_TOTALS = {
      "earnings_breakdown" => "gross_pay",
      "pretax_deduction_breakdown" => "pretax_deductions",
      "after_tax_deduction_breakdown" => "after_tax_deductions",
      "employer_contribution_breakdown" => "employer_contributions"
    }.freeze

    # Unmatched register employees still waiting in a staged payload.
    def self.unmatched_count(payload)
      metadata = payload.is_a?(Hash) ? payload.stringify_keys[METADATA_KEY] : nil
      metadata.is_a?(Hash) ? Array(metadata["unmatched_employees"]).size : 0
    end

    def self.unmatched_error(count)
      "Add the #{count} unmatched #{count == 1 ? 'employee' : 'employees'} from the imported register to an employee, " \
        "or leave #{count == 1 ? 'it' : 'them'} out, first"
    end

    def initialize(company:, actor:, file:, tax_year:, lock_version:, step: 0)
      @company, @actor, @file = company, actor, file
      @tax_year = tax_year
      @lock_version = lock_version
      @step = step
    end

    def call
      Authorization.ensure_authorized!(actor: actor, company_id: company.id)
      year = PriorProviderHistoryDraft.parse_tax_year(@tax_year)
      raise ArgumentError, "Choose the tax year (2000–2200) this register belongs to" unless year
      raise ArgumentError, "Choose a .csv or .xlsx register file to import" unless @file.respond_to?(:path) && @file.respond_to?(:original_filename)
      raise ArgumentError, SWITCH_OFF_ERROR unless TaxYearScope.switch_on?(company)

      step = step_value
      parsed = RegisterFileParser.new(path: @file.path, filename: @file.original_filename, byte_size: @file.size).call
      ensure_tax_year!(parsed, year)
      sha256 = Digest::SHA256.file(@file.path).hexdigest

      ModuleSwitch.with_open_locks(company, [ TaxYearScope::SWITCH_KEY ]) do |locks|
        raise ArgumentError, SWITCH_OFF_ERROR unless TaxYearScope.switch_open?(locks)

        @company = locks.fetch(:company)
        @actor = Authorization.ensure_authorized!(actor: actor, company_id: company.id, lock: true)
        draft, = PriorProviderHistoryDraft.for_update(company_id: company.id, payload: { "tax_year" => year }, tax_year: year)
        TaxYearScope.ensure_cross_year_allowed!(company, year, switch_on: true)
        raise RegisterConfirmation::Conflict, "The saved draft was removed. Reload before importing." if draft.new_record? && @lock_version.present?
        if draft.persisted? && @lock_version.to_s != draft.lock_version.to_s
          raise RegisterConfirmation::Conflict.new("#{draft.updated_by.name} saved newer changes. Reload before importing.", draft)
        end

        payload = staged_payload(draft, parsed, year, sha256)
        if payload.to_json.bytesize > PriorProviderHistoryDraft::MAX_BYTES
          raise ArgumentError, "This register is too large for one saved draft. Remove unused columns or extra detail rows and upload the full year’s register again, or contact support for a large-register import"
        end

        draft.update!(payload: payload, step: step, tax_year: year, updated_by: actor)
        metadata = payload.fetch(METADATA_KEY)
        AuditLog.record!(user: actor, organization_id: company.organization_id, company_id: company.id,
          action: "prior_provider_histories#import_register", record_type: "prior_provider_history_drafts", record_id: draft.id,
          subject_name: company.name, metadata: metadata.slice("format", "filename", "sha256", "tax_year", "period_count", "paycheck_count", "missing_columns")
            .merge("unmatched_count" => metadata.fetch("unmatched_employees").size, "missing_field_count" => metadata.fetch("missing_field_count")))
        draft
      end
    end

    private

    attr_reader :company, :actor

    def step_value
      step = Integer((@step.presence || 0).to_s, 10)
      raise ArgumentError unless step.between?(0, 3)

      step
    rescue ArgumentError
      raise ArgumentError, "Step must be a number from 0 to 3"
    end

    def ensure_tax_year!(parsed, year)
      years = parsed.periods.map { |period| period.pay_date.year }.uniq.sort
      return if years == [ year ]

      if years.size > 1
        raise ArgumentError, "The register has pay dates in #{years.to_sentence}. Import one tax year at a time"
      end

      raise ArgumentError, "The register’s pay dates are in #{years.first}, not #{year}. Choose #{years.first} or upload the #{year} register"
    end

    def staged_payload(draft, parsed, year, sha256)
      base = draft.persisted? && draft.payload.is_a?(Hash) ? draft.payload : {}
      roster = company.employees.where.not(employment_type: "contractor").to_a
      matcher = RosterMatcher.new(roster)
      prefix = "register-#{sha256.first(10)}"
      unmatched = {}
      missing_fields = []
      ssn_missing = 0
      warnings = parsed.warnings.dup
      references_filled = false
      periods = parsed.periods.each_with_index.map do |period, position|
        key = "#{prefix}-#{position + 1}"
        reference = SpreadsheetText.neutralize(period.source_reference)
        unless reference
          references_filled = true
          reference = RegisterConfirmation.filled_reference(register_name, period.pay_date.iso8601)
        end
        checks = []
        period.rows.each do |row|
          ssn_missing += 1 if row.ssn_last4.nil?
          match = matcher.match(row.source_name, row.ssn_last4)
          if match[:employee]
            check = paycheck(row, match[:employee])
            checks << check
            warnings << match[:warning] if match[:warning]
            blanks = Amounts::FIELDS.select { |field| parsed.present_fields.include?(field) && check[field] == "" }
            blanks << "ssn_last4" if parsed.ssn_column && row.ssn_last4.nil?
            if blanks.any?
              missing_fields << { "period_key" => key, "pay_date" => period.pay_date.iso8601, "employee_id" => match[:employee].id,
                "source_name" => match[:employee].full_name, "fields" => blanks }
            end
          else
            # When the file's identity is ambiguous (multiple roster matches, or
            # no SSN last four with more than one row in the same pay period),
            # hold each paycheck as its own entry so staff can assign same-name
            # people separately instead of all-or-nothing.
            split_identity = match[:candidates].many? || (row.ssn_last4.nil? && period.rows.count { |other| other.ssn_last4.nil? && matcher.same_name?(other.source_name, row.source_name) } > 1)
            entry_key = split_identity ? "#{match[:key]}|row-#{row.row_number}" : match[:key]
            identity = unmatched[entry_key] ||= {
              "source_key" => entry_key, "source_name" => SpreadsheetText.neutralize(row.source_name),
              "ssn_last4" => row.ssn_last4, "reason" => match[:reason], "candidate_employee_ids" => match[:candidates], "rows" => []
            }
            identity["rows"] << { "period_key" => key, "pay_date" => period.pay_date.iso8601, "paycheck" => paycheck(row, nil) }
          end
        end
        duplicates = checks.group_by { |check| check["employee_id"] }.select { |_id, rows| rows.many? }
        duplicates.each_value do |rows|
          warnings << "#{rows.first['source_employee_name']} has #{rows.size} paychecks on #{period.pay_date.iso8601}; combine them into one before recording"
        end
        register = period.register_totals.presence || (parsed.periods.one? ? parsed.tieout.register_totals : {})
        staged = {
          "key" => key, "start_date" => period.start_date.iso8601, "end_date" => period.end_date.iso8601,
          "pay_date" => period.pay_date.iso8601, "source_reference" => reference, "paychecks" => checks,
          "register_totals" => register
        }
        # Register totals the provider's file states survive paycheck edits on the page.
        staged["register_totals_source"] = "file" if register.any?
        staged
      end
      warnings << "Register references were filled from the file name; edit them if the register has page numbers" if references_filled
      matched_ids = periods.flat_map { |period| period["paychecks"].map { |check| check["employee_id"] } }.uniq
      last_pay = parsed.periods.map(&:pay_date).max
      provider = base["provider_name"].to_s.strip.presence || (parsed.format == RegisterFileParser::QUICKBOOKS ? QUICKBOOKS_PROVIDER : "")
      missing_columns = Amounts::FIELDS - parsed.present_fields
      missing_columns += [ "ssn_last4" ] unless parsed.ssn_column
      metadata = {
        "format" => parsed.format, "format_label" => RegisterFileParser::FORMAT_LABELS.fetch(parsed.format),
        "filename" => register_name, "sha256" => sha256, "tax_year" => year,
        "imported_at" => Time.current.utc.iso8601, "imported_by_name" => actor.name,
        "row_count" => parsed.row_count, "period_count" => periods.size,
        "paycheck_count" => periods.sum { |period| period["paychecks"].size },
        "employee_count" => matched_ids.size,
        "missing_columns" => missing_columns,
        "missing_fields" => missing_fields.first(MAX_LISTED),
        "missing_field_count" => missing_fields.sum { |entry| entry["fields"].size },
        # Rows (matched or not) whose SSN last four the file didn't give.
        "ssn_missing_count" => ssn_missing,
        "unmatched_employees" => unmatched.values,
        "left_out_employees" => [],
        "review_warnings" => warnings.uniq.first(MAX_LISTED),
        "register_tieout" => tieout(parsed.tieout)
      }
      payload = {
        "tax_year" => year, "takeover_on" => takeover_on(base["takeover_on"], last_pay, year), "provider_name" => provider,
        "complete_history_confirmed" => false, "same_employer_confirmed" => false,
        # Every employee is confirmed again against the new register.
        "periods" => periods, "identities" => {}, METADATA_KEY => metadata
      }
      attestations = base[RegisterConfirmation::ATTESTATIONS_KEY]
      payload[RegisterConfirmation::ATTESTATIONS_KEY] = attestations if attestations
      payload
    end

    # Every Cornerstone amount, blank when the file didn't give it. A blank
    # breakdown becomes one line for its (explicit) total.
    def paycheck(row, employee)
      check = Amounts::FIELDS.to_h { |field| [ field, row.amounts[field].is_a?(String) ? row.amounts[field] : "" ] }
      Amounts::BREAKDOWNS.each do |field|
        given = row.breakdowns[field]
        total = check.fetch(BREAKDOWN_TOTALS.fetch(field))
        check[field] = if given.is_a?(Array)
          given
        elsif total.present? && !BigDecimal(total).zero?
          [ { "label" => DEFAULT_BREAKDOWN_LABELS.fetch(field), "amount" => total } ]
        else
          []
        end
      end
      name = SpreadsheetText.neutralize(row.source_name)
      check.merge!("employee_id" => employee&.id, "source_employee_name" => employee&.full_name || name, "provider_source_name" => name)
      check["provider_payment_reference"] = SpreadsheetText.neutralize(row.payment_reference) if row.payment_reference.is_a?(String)
      check.compact
    end

    # The parser refuses any stated total that doesn't tie, so a total here is
    # either checked against every imported paycheck (matched or not) or
    # unchecked; it is never shown as matching unless all of them are checked.
    def tieout(result)
      status = if result.checked.empty? && result.unchecked.empty?
        "not_in_file"
      elsif result.unchecked.empty?
        "matched"
      elsif result.checked.empty?
        "unchecked"
      else
        "partial"
      end
      { "source" => result.source, "status" => status, "checked" => result.checked.first(MAX_LISTED),
        "unchecked" => result.unchecked.first(MAX_LISTED), "applied_to_pay_date" => result.register_totals.any? }
    end

    # The draft's takeover date when it still follows every imported pay date
    # in the year; otherwise the day after the last pay date, as the page
    # suggests (December 31 after a December 31 pay date, which the page
    # explains has no takeover date left). The live pay-period guard then
    # needs the first run to start and pay after that history.
    def takeover_on(current, last_pay, year)
      date = begin
        Date.iso8601(current.to_s)
      rescue Date::Error
        nil
      end
      return date.iso8601 if date && date.year == year && date > last_pay

      following = last_pay + 1
      (following.year == year ? following : Date.new(year, 12, 31)).iso8601
    end

    def register_name
      @register_name ||= SpreadsheetText.neutralize(File.basename(@file.original_filename.to_s).gsub(/[\u0000-\u001F\u007F]/, " ").squish.first(200))
    end

    # Strict roster matching: SSN last four and name together, or a unique
    # name when the file has no SSN (flagged). Anything else stays unmatched.
    class RosterMatcher
      def initialize(roster)
        @roster = roster
        @by_ssn = roster.group_by(&:ssn_last_four)
        @keys = roster.to_h { |employee| [ employee.id, name_keys(employee) ] }
      end

      def same_name?(left, right)
        name_key(left) == name_key(right)
      end

      def match(source_name, ssn_last4)
        key = name_key(source_name)
        named = @roster.select { |employee| @keys.fetch(employee.id).include?(key) }
        source_key = "#{key}|#{ssn_last4}"
        unless ssn_last4
          return { employee: named.first, warning: "#{named.first.full_name} was matched by name only; confirm the SSN last four in Employees" } if named.one?

          return unmatched(source_key, named.many? ? "More than one employee here has this name; the file has no SSN last four" : "No employee here has this name", named)
        end

        same_ssn = Array(@by_ssn[ssn_last4])
        both = same_ssn & named
        return { employee: both.first } if both.one?
        return unmatched(source_key, "More than one employee here has this name and SSN last four", both) if both.many?
        return unmatched(source_key, "An employee here has this SSN last four under a different name", same_ssn) if same_ssn.any?
        return unmatched(source_key, "An employee here has this name but a different SSN last four", named) if named.any?

        unmatched(source_key, "No employee here has this name or SSN last four", [])
      end

      private

      def unmatched(key, reason, candidates)
        { employee: nil, key: key, reason: reason, candidates: candidates.map(&:id) }
      end

      # Word order and punctuation never matter ("Example, Avery M." is "Avery M Example").
      def name_key(value)
        QuickbooksHistory::NameNormalizer.call(value).split.sort.join(" ")
      end

      def name_keys(employee)
        first, last, middle = employee.first_name, employee.last_name, employee.middle_name.to_s.strip
        variants = [ [ first, last ], [ employee.full_name ] ]
        variants << [ first, middle.first, last ] if middle.present?
        variants.map { |parts| name_key(parts.compact.join(" ")) }.reject(&:blank?).uniq
      end
    end
  end
end
