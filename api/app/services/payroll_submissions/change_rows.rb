# frozen_string_literal: true

module PayrollSubmissions
  # The "Changes this period" form, stored as structured evidence. Rows are
  # validated and normalized here and never applied to payroll or employee
  # records automatically. Bank details are deliberately not collected.
  class ChangeRows
    MAX_ROWS = 100
    MAX_TEXT = 500
    KINDS = {
      "extra_hours" => { employee: :required, fields: {} },
      "owner_pay" => { employee: :required, fields: { "amount" => :money } },
      "paid_leave" => { employee: :required, fields: { "hours" => :hours } },
      "new_hire" => { employee: :none, fields: { "name" => :name, "starting_wage" => :money, "wage_unit" => :wage_unit, "start_date" => :optional_date, "hours" => :optional_hours } },
      "wage_change" => { employee: :required, fields: { "new_wage" => :money, "wage_unit" => :wage_unit, "wage_per" => :optional_wage_per, "effective_date" => :optional_date } },
      "deduction" => { employee: :required, fields: { "deduction_action" => :deduction_action, "description" => :name, "amount" => :optional_money } },
      "direct_deposit_addition" => { employee: :required, fields: {} }
    }.freeze
    # The words the client and staff both read; use label_for. The send page's
    # picker has the same ones in web/src/services/payrollSubmissions.ts.
    LABELS = {
      "extra_hours" => "Hours not in your files",
      "owner_pay" => "Owner pay",
      "paid_leave" => "Vacation or time off",
      "new_hire" => "New hire",
      "wage_change" => "Raise",
      "deduction" => "Deduction or insurance",
      "direct_deposit_addition" => "Switch to direct deposit"
    }.freeze
    REVEL_SOURCE = "mosa_revel"
    REVEL_LABELS = { "extra_hours" => "Hours not in the Revel report" }.freeze
    BASES = %w[total each].freeze
    WAGE_UNITS = %w[hourly salary].freeze
    DEDUCTION_ACTIONS = %w[start continue stop].freeze

    class Invalid < StandardError
      attr_reader :details

      def initialize(details)
        @details = details
        super(details.values.flatten.first || "Check the changes this period")
      end
    end

    # rates_on: the submission period's end date; extra hours are checked
    # against the job rates in effect on it (M3-4).
    # extra_hours_config: { mode: "split" | "workweek", workweeks: [...] }
    # source_type: the files this client sends, for the words in a refusal.
    # actor, period_start and previous_rows check raises: who is asking, when a
    # raise with no date starts, and the client's last answers. A raise sent
    # before is not checked again, since staff may have approved it by now.
    # whole_form: false checks one entry on its own (AnswerLater).
    def self.normalize!(rows, **options)
      new(rows, **options).normalize!
    end

    # A row that says something for payroll now: not "none this payday", and
    # not an every-payday entry the client will send later.
    def self.answered?(row) = !row["skipped"] && !row["later"]

    # What a client still owes for an entry they said they'd send later.
    def self.owed_words(kind, name) = kind == "owner_pay" ? "pay for #{name}" : "hours for #{name}"
    def self.waiting_words(kind, name) = "Waiting for #{name}'s #{kind == 'owner_pay' ? 'pay' : 'hours'}"

    def self.label_for(kind, source_type: nil)
      (REVEL_LABELS[kind] if source_type == REVEL_SOURCE) || LABELS[kind]
    end

    # What a raise's amount is for (RaisePay.per), as the client saw it. nil on
    # a salary sent before the form asked: it could be a year's or a payday's.
    def self.raise_per(row)
      row["wage_per"].presence || ("hour" if row["wage_unit"] == RaisePay::HOURLY)
    end

    # One raise, to tell whether two rows ask for the same thing.
    def self.raise_key(row, period_start:)
      [ row["employee_id"], row["new_wage"], row["wage_unit"], raise_per(row), row["effective_date"].presence || period_start&.iso8601 ]
    end

    # What an answer pays for. Two answers with the same one would pay it twice.
    def self.pays_for(row)
      return unless answered?(row)

      case row["kind"]
      when "owner_pay" then row.values_at("kind", "employee_id")
      when "extra_hours" then row.values_at("kind", "employee_id", "employee_wage_rate_id", "workweek")
      end
    end

    def initialize(rows, company_id:, rates_on: nil, extra_hours_config: nil, source_type: nil, actor: nil, period_start: nil, previous_rows: nil, whole_form: true)
      @rows = rows
      @company_id = company_id
      @rates_on = rates_on || PayrollBusinessClock.today
      @extra_hours_config = extra_hours_config
      @source_type = source_type
      @actor = actor
      @whole_form = whole_form
      @period_start = period_start
      @sent_raises = Array(previous_rows).select { |row| row["kind"] == "wage_change" }.map { |row| raise_key(row) }
      @errors = Hash.new { |hash, key| hash[key] = [] }
    end

    def normalize!
      rows = parse_rows
      raise Invalid, { "changes" => [ "List no more than #{MAX_ROWS} changes" ] } if rows.size > MAX_ROWS

      employee_ids = rows.flat_map { |row| Array(row["employee_ids"]) + [ row["employee_id"] ] }.compact.map { |id| integer(id) }.compact.uniq
      @employees = Employee.where(company_id: @company_id, id: employee_ids).with_compensation_history.index_by(&:id)
      @defaults = PayrollStandingChange.where(company_id: @company_id)
        .preload(employee: %i[employee_compensation_changes employee_wage_rates employee_wage_rate_versions]).index_by(&:id)
      normalized = rows.each_with_index.map { |row, index| normalize_row(row, index) }
      missing = @defaults.values.select { |item| item.active? && item.availability_error(rates_on: @rates_on).nil? && item.required? }.reject { |item| normalized.any? { |row| row["standing_change_id"] == item.id } }
      @errors["changes"] << "Every period defaults changed. Reload and fill in or skip every default." if @whole_form && missing.any?
      check_raises!(normalized)
      twice = normalized.filter_map { |row| self.class.pays_for(row) }.tally.select { |_paid, count| count > 1 }.keys.map(&:first)
      @errors["changes"] << "Keep one owner-pay row per employee." if twice.include?("owner_pay")
      @errors["changes"] << "#{label_for("extra_hours")}: keep one row per employee, job, and workweek." if twice.include?("extra_hours")
      default_ids = normalized.filter_map { |row| row["standing_change_id"] }
      @errors["changes"] << "Keep one answer per every-period default." if default_ids.uniq.size != default_ids.size
      raise Invalid, @errors.to_h if @errors.any?

      normalized
    end

    private

    def raise_key(row) = self.class.raise_key(row, period_start: @period_start)

    # Each refusal sits on its own row, so the form shows it beside that person.
    def check_raises!(rows)
      seen = {}
      rows.each_with_index do |row, index|
        next unless row["kind"] == "wage_change" && (employee = @employees[row["employee_id"]])

        key = "changes.#{index + 1}"
        if seen[employee.id]
          @errors[key] << "#{employee.full_name} is already on the raises list. Keep one row for each person."
          next
        end
        seen[employee.id] = true
        next if @errors.key?(key) || @sent_raises.include?(raise_key(row))

        problem = raise_problem(employee, row)
        @errors[key] << problem if problem
      end
    end

    # The same rules as "Ask for a raise" on the person's page, so a raise the
    # client can send is one staff can approve.
    def raise_problem(employee, row)
      return unless @period_start

      request = ClientPeopleRequest.new(employee: employee, actor: @actor, company: employee.company, attributes: {
        kind: "raise", pay_rate: row["new_wage"], requested_effective_on: row["effective_date"].presence || @period_start.iso8601
      })
      request.build_raise(check_own_record: @actor.present?)
      basis = employee.payroll_compensation_on(PayrollBusinessClock.today)
      if RaisePay.unit(basis) == row["wage_unit"]
        asked = self.class.raise_per(row)
        return if asked.nil? || asked == RaisePay.per(basis)

        return "#{employee.full_name} is now paid #{RaisePay.paid_words(RaisePay.per(basis))}. Check the new pay, then send again."
      end

      paid = basis.hourly_pay_basis? ? "by the hour" : "a set amount, not by the hour"
      "#{employee.full_name} is paid #{paid}. To change how someone is paid, write it in the notes instead."
    rescue ClientPeopleRequest::Refused, EmployeeProfileIdentity::LinkCheckUnavailable => error
      error.message
    end

    def label_for(kind)
      self.class.label_for(kind, source_type: @source_type)
    end

    def parse_rows
      value = @rows
      value = JSON.parse(value) if value.is_a?(String)
      value = value.to_unsafe_h.values if value.respond_to?(:to_unsafe_h)
      value = value.values if value.is_a?(Hash)
      raise Invalid, { "changes" => [ "Changes must be a list" ] } unless value.nil? || value.is_a?(Array)

      Array(value).map do |row|
        row = row.to_unsafe_h if row.respond_to?(:to_unsafe_h)
        raise Invalid, { "changes" => [ "Each change must be a set of fields" ] } unless row.is_a?(Hash)

        row.stringify_keys
      end
    rescue JSON::ParserError
      raise Invalid, { "changes" => [ "Changes could not be read" ] }
    end

    def normalize_row(row, index)
      key = "changes.#{index + 1}"
      kind = row["kind"].to_s
      spec = KINDS[kind]
      unless spec
        @errors[key] << "Choose what kind of change this is"
        return {}
      end

      result = { "kind" => kind }
      if row["standing_change_id"].present?
        item = @defaults[integer(row["standing_change_id"])]
        unless item && item.active? && item.kind == kind && item.employee_id == integer(row["employee_id"]) && item.employee_wage_rate_id == integer(row["employee_wage_rate_id"])
          @errors[key] << "Every period default changed. Reload before sending."
          return result
        end
        result.merge!("standing_change_id" => item.id, "employee_id" => item.employee_id, "label" => item.display_label)
        availability_error = item.availability_error(rates_on: @rates_on)
        @errors[key] << availability_error if availability_error
        if ActiveModel::Type::Boolean.new.cast(row["skipped"])
          @errors[key] << "#{item.display_label}: enter a value; None this period is not allowed." unless item.allow_none?
          return result.merge("skipped" => true, "employee_wage_rate_id" => item.employee_wage_rate_id).compact
        end
        # "I'll send this later": allowed for every entry, required or not.
        # Payroll waits for it (PayrollExpectedEntries).
        if ActiveModel::Type::Boolean.new.cast(row["later"])
          return result.merge("later" => true, "employee_wage_rate_id" => item.employee_wage_rate_id).compact
        end
      elsif ActiveModel::Type::Boolean.new.cast(row["skipped"])
        @errors[key] << "Only an every-period default can be marked Not this period."
      elsif ActiveModel::Type::Boolean.new.cast(row["later"])
        @errors[key] << "Only an every-payday entry can be sent later. Fill this one in, or remove it."
      end
      case spec[:employee]
      when :required
        id = integer(row["employee_id"])
        if id && @employees.key?(id)
          result["employee_id"] = id
        else
          @errors[key] << "#{label_for(kind)}: choose an employee from this company"
        end
      when :optional_many
        ids = Array(row["employee_ids"]).map { |value| integer(value) }
        if ids.any? { |id| id.nil? || !@employees.key?(id) }
          @errors[key] << "#{label_for(kind)}: choose employees from this company"
        else
          result["employee_ids"] = ids.uniq
        end
      end

      employee = @employees[result["employee_id"]]
      if kind == "owner_pay" && employee && (!employee.active? || !employee.payroll_compensation_on(@rates_on).variable_salary?)
        @errors[key] << "Choose an active employee with variable salary for owner pay."
      end
      if kind == "extra_hours" && employee
        compensation = employee.payroll_compensation_on(@rates_on)
        regular = RegularPayRate.regular?(row)
        if regular && (row["employee_wage_rate_id"].present? || row["standing_change_id"].present?)
          @errors[key] << "Choose either a saved job or the regular pay rate for extra hours."
        end
        if regular && row["shown_rate"].blank?
          @errors[key] << "Check the regular pay rate shown for #{employee.full_name}, then send again."
        end
        rate = if regular
          RegularPayRate.for(employee, @rates_on)
        else
          employee.wage_rates_on(@rates_on).find { |candidate| candidate.id == integer(row["employee_wage_rate_id"]) }
        end
        unless employee.active? && compensation.hourly_pay_basis? && rate && !rate.rate.nil?
          @errors[key] << (regular ? RegularPayRate.refusal(employee, @rates_on) : "Choose an active employee and their saved job and rate for extra hours.")
        else
          result["rate_source"] = RegularPayRate::SOURCE if regular
          result["employee_wage_rate_id"] = rate.id unless regular
          result.merge!("wage_rate_label" => rate.label, "wage_rate" => rate.rate.to_s("F"))
          normalize_extra_hours!(row, result, compensation, key)
          moved = shown_rate_refusal(row, employee, rate)
          @errors[key] << moved if moved
        end
      end
      spec[:fields].each do |field, type|
        value = coerce(type, row[field])
        if value == :invalid
          @errors[key] << "#{label_for(kind)}: #{field_message(field, type)}"
        elsif !value.nil?
          result[field] = value
        end
      end
      note = row["note"].to_s.strip
      @errors[key] << "#{label_for(kind)}: keep the note under #{MAX_TEXT} characters" if note.length > MAX_TEXT
      result["note"] = note if note.present?
      result
    end

    # The form sends the saved job's rate it showed beside an extra-hours row
    # (shown_rate). The server's own rate is the one stored. A row with a
    # shown rate that differs, or isn't a number, is refused, so the client
    # never sends hours at a rate they didn't see. A row without one (an old
    # page, or another caller) is accepted as before. shown_rate itself is
    # never stored, so stored rows and their fingerprints don't change.
    def shown_rate_refusal(row, employee, rate)
      text = row["shown_rate"].to_s.strip
      return nil if text.empty?

      shown = BigDecimal(text, exception: false)
      shown = nil unless shown&.finite?
      return nil if shown && shown == rate.rate

      was = shown ? ", not $#{rate_text(shown)}" : ""
      label = rate.id ? "#{rate.label} rate" : "regular pay rate"
      "#{employee.full_name}'s #{label} is now $#{rate_text(rate.rate)}#{was}. Check it and send again."
    end

    # Whole cents as today ($20.00); a rate saved with more places keeps them ($20.125).
    def rate_text(value)
      whole, places = value.to_d.to_s("F").split(".")
      "#{whole}.#{places.to_s.sub(/0+\z/, '').ljust(2, '0')}"
    end

    def normalize_extra_hours!(row, result, compensation, key)
      label = label_for("extra_hours")
      if compensation.employment_type == "contractor"
        ot_text = row["overtime_hours"].to_s.strip
        if ot_text.present? && BigDecimal(ot_text, exception: false)&.positive?
          @errors[key] << "#{label}: 1099 contractors do not receive overtime hours"
          return
        end
        raw_hours = row["hours"].to_s.strip.presence || row["regular_hours"].to_s.strip
        hours = decimal(raw_hours, max: 1000, required: true, money: false)
        if hours == :invalid
          @errors[key] << "#{label}: enter hours greater than zero"
        else
          result.merge!("hours" => hours, "hours_mode" => "straight_time")
        end
        return
      end

      mode, workweeks = resolve_extra_hours_mode(row)
      case mode
      when "split"
        reg_text = row["regular_hours"].to_s.strip
        ot_text = row["overtime_hours"].to_s.strip
        if reg_text.empty? && ot_text.empty?
          @errors[key] << "#{label}: enter regular hours and/or overtime hours (at least one greater than zero)"
          return
        end
        reg = reg_text.empty? ? "0" : nonnegative_hours(reg_text)
        ot = ot_text.empty? ? "0" : nonnegative_hours(ot_text)
        if reg == :invalid || ot == :invalid
          @errors[key] << "#{label}: enter valid non-negative regular and overtime hours"
          return
        end
        total = (BigDecimal(reg) + BigDecimal(ot)).round(2)
        if !total.positive? || total > 1000
          @errors[key] << "#{label}: enter regular hours and/or overtime hours greater than zero (up to 1000 total)"
          return
        end
        result.merge!(
          "hours" => PayrollIntake::ExtraHoursPolicy.format_hours(total),
          "regular_hours" => reg,
          "overtime_hours" => ot,
          "hours_mode" => "split"
        )
      when "workweek"
        hours = decimal(row["hours"].to_s.strip, max: 1000, required: true, money: false)
        if hours == :invalid
          @errors[key] << "#{label}: enter hours greater than zero"
        elsif BigDecimal(hours) > 168
          @errors[key] << "#{label}: hours in a single workweek cannot exceed 168"
        end
        chosen_week = if workweeks.size == 1
          raw_wk = integer(row["workweek"])
          if row["workweek"].present? && raw_wk != 1
            @errors[key] << "#{label}: choose a valid workweek for this period"
            nil
          else
            1
          end
        else
          max_week = workweeks.any? ? workweeks.size : 2
          raw_wk = integer(row["workweek"])
          if raw_wk && raw_wk.between?(1, max_week)
            raw_wk
          else
            @errors[key] << "#{label}: choose which workweek the hours were worked"
            nil
          end
        end
        return if hours == :invalid || BigDecimal(hours) > 168 || chosen_week.nil?

        week_meta = workweeks.find { |candidate| candidate[:index] == chosen_week }
        result.merge!(
          "hours" => hours,
          "workweek" => chosen_week,
          "workweek_start_date" => week_meta&.dig(:start_date),
          "workweek_end_date" => week_meta&.dig(:end_date),
          "hours_mode" => "workweek"
        ).compact!
      else
        hours = decimal(row["hours"].to_s.strip, max: 1000, required: true, money: false)
        if hours == :invalid
          @errors[key] << "#{label}: enter hours greater than zero"
        else
          result["hours"] = hours
        end
      end
    end

    def resolve_extra_hours_mode(row)
      if @extra_hours_config.present?
        return [ @extra_hours_config[:mode].to_s, Array(@extra_hours_config[:workweeks]) ]
      end

      return [ "split", [] ] if row.key?("regular_hours") || row.key?("overtime_hours")
      return [ "workweek", [] ] if row["workweek"].present?

      [ "legacy_untyped", [] ]
    end

    def nonnegative_hours(text)
      return :invalid unless text.match?(/\A\d{1,9}(\.\d{1,2})?\z/)

      number = BigDecimal(text)
      return :invalid unless number >= 0 && number <= 1000

      number.to_s("F").delete_suffix(".0")
    end

    def coerce(type, value)
      text = value.to_s.strip
      case type
      when :hours then decimal(text, max: 1000, required: true, money: false)
      when :optional_hours then text.empty? ? nil : decimal(text, max: 1000, required: true, money: false)
      when :money then decimal(text, max: 10_000_000, required: true, money: true)
      when :optional_money then text.empty? ? nil : decimal(text, max: 10_000_000, required: true, money: true)
      when :basis then BASES.include?(text) ? text : :invalid
      when :wage_unit then WAGE_UNITS.include?(text) ? text : :invalid
      when :optional_wage_per then text.empty? ? nil : RaisePay::PERS.include?(text) ? text : :invalid
      when :deduction_action then DEDUCTION_ACTIONS.include?(text) ? text : :invalid
      when :name then text.present? && text.length <= 200 ? text : :invalid
      when :optional_date
        return nil if text.empty?

        Date.iso8601(text).iso8601
      end
    rescue Date::Error
      :invalid
    end

    # Money is stored as "1200.00"; hours as "6.5" or "35".
    def decimal(text, max:, required:, money:)
      return :invalid if text.empty? && required
      return :invalid unless text.match?(/\A\d{1,9}(\.\d{1,2})?\z/)

      number = BigDecimal(text)
      return :invalid unless number.positive? && number <= max

      money ? format("%.2f", number) : number.to_s("F").delete_suffix(".0")
    end

    def integer(value)
      Integer(value.to_s, 10)
    rescue ArgumentError, TypeError
      nil
    end

    def field_message(field, type)
      return "enter the new pay as a number, like 16.50" if field == "new_wage"

      case type
      when :hours, :optional_hours then "enter hours greater than zero"
      when :money, :optional_money then "enter an amount greater than zero"
      when :basis then "choose whether the amount is the total or for each owner"
      when :wage_unit, :optional_wage_per then "choose hourly or salary"
      when :deduction_action then "choose start, continue or stop"
      when :optional_date then "enter a valid date"
      else "enter the #{field.tr('_', ' ')}"
      end
    end
  end
end
