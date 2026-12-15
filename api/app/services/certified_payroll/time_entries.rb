# frozen_string_literal: true

module CertifiedPayroll
  # Every write to certified hours (docs/certified-payroll/BUILD_PLAN.md CP-1.1,
  # SPEC.md §4.2 item 6). The weekly grid and the CSV import both hand their
  # lines to Batch, which checks them the same way and builds the rows in the
  # same order, so the same week entered either way saves identical rows.
  #
  # A save replaces the named employees' entries on one pay period, all or
  # none. It takes the canonical lock chain (Organization -> Company -> the
  # open payroll.certified_payroll switch, through Setup.with_open_switch!),
  # then the pay period FOR UPDATE, so a concurrent approve, commit or void
  # (which lock the company and then the pay period) either finishes first or
  # waits, and two saves never both hold FOR SHARE and deadlock upgrading it.
  # A save on a calculated run invalidates its calculation
  # (docs/certified-payroll/CALCULATION_DESIGN.md §3.2). The database trigger
  # refuses the write anyway once the period is approved, committed or voided.
  module TimeEntries
    OPEN_STATUSES = %w[draft calculated].freeze
    LOCKED = "This pay period is approved or committed, so its certified hours are locked. Unapprove it to change them."
    VOIDED = "This pay period was voided. Enter the hours on its correction run instead."
    DEFAULT_TIMEZONE = "Pacific/Guam"
    MAX_LINES = 500
    START_TIME = /\A([01]?\d|2[0-3]):([0-5]\d)\z/

    # The lines that would be saved, or why not. Nothing is written.
    class Rejected < StandardError
      attr_reader :batch

      def initialize(batch)
        super("Some lines need a fix. Nothing was saved.")
        @batch = batch
      end
    end

    # One line as entered. line is the CSV line or grid row number shown with errors.
    Line = Struct.new(:line, :employee_id, :work_date, :sequence_in_day, :start_time, :project_id, :classification_id,
      :hours_worked, :employee, :project, :classification, :started_at, :workweek_started_on, :errors, :warnings,
      :reported, :employee_wage_rate_id, :employee_wage_rate, keyword_init: true) do
      def error? = errors.any?
      # A field the CSV import already explained (it couldn't match the name), so it isn't reported twice.
      def reported?(field) = Array(reported).include?(field)
      def sequence_given? = !sequence_in_day.nil?
    end

    module_function

    def open?(pay_period)
      # committed_at too, in case a status and its commit stamp ever disagree (review round 2).
      OPEN_STATUSES.include?(pay_period.status) && !pay_period.voided? && pay_period.committed_at.nil?
    end

    def locked_message(pay_period)
      pay_period.voided? ? VOIDED : LOCKED
    end

    # Replaces employee_ids' entries on the pay period with the batch's lines.
    # lines: Line structs with ids, from the grid or HoursImport. Raises
    # Rejected when any line has an error, and Setup::Invalid when the period is
    # locked; writes nothing either way.
    def replace!(pay_period:, employee_ids:, actor:, source_type:, revalidate: nil)
      Setup.with_open_switch!(pay_period.company, revalidate: revalidate) do |locked, switch|
        period = PayPeriod.where(company_id: locked.id).lock("FOR UPDATE").find(pay_period.id)
        raise Setup::Invalid, locked_message(period) unless open?(period)

        batch = Batch.new(pay_period: period, lines: yield(period))
        raise Rejected, batch unless batch.valid?

        employee_ids = (Array(employee_ids) | batch.employee_ids).uniq.sort
        unknown = employee_ids - batch.company_employee_ids(employee_ids)
        raise ActiveRecord::RecordNotFound if unknown.any?

        existing = CertifiedPayrollTimeEntry.where(company_id: locked.id, pay_period_id: period.id, employee_id: employee_ids)
        before = existing.in_day_order.map { |entry| summary(entry) }
        incoming = batch.attributes_for_insert(company: locked, actor: actor, source_type: source_type).map { |attrs| summary(CertifiedPayrollTimeEntry.new(attrs)) }
        # An unchanged save writes nothing, so saved certified lines (which
        # cascade from their entries) stay with a calculated run (review round 1).
        next [ existing.in_day_order.to_a, batch ] if incoming.sort_by(&:to_a) == before.sort_by(&:to_a)

        entries = begin
          CertifiedPayrollTimeEntry.transaction(requires_new: true) do
            existing.delete_all
            batch.attributes_for_insert(company: locked, actor: actor, source_type: source_type).map do |attrs|
              CertifiedPayrollTimeEntry.create!(attrs)
            end
          end
        rescue ActiveRecord::RecordNotUnique
          raise Setup::Conflict, "Two lines share an employee, work date and sequence. Reload and try again."
        rescue ActiveRecord::CheckViolation => error
          raise Setup::Conflict, error.cause.try(:result)&.error_field(PG::Result::PG_DIAG_MESSAGE_PRIMARY).presence || "That change isn't allowed."
        end

        Setup.audit_record!(locked, actor, switch, "certified_payroll_time_entries#replace", period, {
          changed_fields: %w[certified_payroll_time_entries], pay_period_id: period.id, employee_ids: employee_ids,
          source_type: source_type, before_values: { entries: before }, after_values: { entries: entries.map { |entry| summary(entry) } }
        }, subject: "Certified hours #{period.start_date.iso8601} to #{period.end_date.iso8601}")
        if period.calculated? && before != entries.map { |entry| summary(entry) }
          period.invalidate_calculation!(reason: "Certified hours changed after this payroll was calculated.")
        end
        [ entries, batch ]
      end
    end

    # Removes the named employees' certified entries from a draft or
    # calculated run, whatever the switch and entitlement: it only removes
    # input, so a run whose switch was turned off can still be paid or deleted
    # (CALCULATION_DESIGN.md §1.4 step 8). Paychecks are left alone; a marked
    # paycheck still needs ResetPay. Audited with the removed entries.
    def discard!(pay_period:, employee_ids:, actor:, reason:)
      reason = reason.is_a?(String) ? reason.strip : ""
      raise Setup::Invalid, "Give a reason for removing these certified hours." if reason.empty?

      employee_ids = Array(employee_ids)
      raise Setup::Invalid, "Choose the workers whose certified hours to remove, each once." if employee_ids.empty? || employee_ids.uniq != employee_ids

      PayPeriodWorksheetDrafts.with_lock(pay_period, actor: actor) do
        raise Setup::Invalid, locked_message(pay_period) unless open?(pay_period)

        # All or nothing: every requested worker must have certified hours on
        # this payroll, or nothing is removed and nothing is recorded (review
        # round 3, GPT).
        entries = CertifiedPayrollTimeEntry.where(company_id: pay_period.company_id, pay_period_id: pay_period.id,
          employee_id: employee_ids).in_day_order.lock.to_a
        missing = employee_ids - entries.map(&:employee_id).uniq
        if missing.any?
          raise Setup::Invalid, "No certified hours on this payroll for worker #{missing.sort.join(', ')}. Nothing was removed."
        end

        removed = entries.map { |entry| summary(entry) }
        CertifiedPayrollTimeEntry.where(id: entries.map(&:id)).delete_all
        AuditLog.record!(user: actor, company_id: pay_period.company_id, action: "certified_payroll_time_entries#discard",
          record_type: "PayPeriod", record_id: pay_period.id,
          subject_name: "Certified hours #{pay_period.start_date.iso8601} to #{pay_period.end_date.iso8601}",
          metadata: { reason: reason, pay_period_id: pay_period.id, employee_ids: employee_ids.sort,
            changed_fields: %w[certified_payroll_time_entries], before_values: { entries: removed }, after_values: { entries: [] } })
        pay_period.invalidate_calculation!(reason: "Certified hours were removed after this payroll was calculated.") if pay_period.calculated?
        removed.size
      end
    end

    # Why a covered line on this project and date can't be paid on a pay
    # period with these dates: every regime in force that day that requires
    # weekly pay needs a period of at most 7 days (SPEC §5.3). A regime whose
    # rule set marks weekly pay not applicable (the H-2B layer, which inherits
    # the project's other regimes) is skipped.
    def weekly_pay_problems(start_date:, end_date:, project:, work_date:)
      span = (end_date - start_date).to_i + 1
      CertifiedPayrollProjectRegime.where(company_id: project.company_id, project_id: project.id, effective_on: ..work_date)
        .where("ends_on IS NULL OR ends_on >= ?", work_date).ordered.filter_map do |layer|
        next if CertifiedPayrollRuleSet.not_applicable_keys(layer.regime_key).include?("requires_weekly_pay")

        weekly = begin
          value = Rules.for(layer.regime_key, on: work_date).params["requires_weekly_pay"]
          [ true, false ].include?(value) ? value : "can't be checked: the #{layer.regime_key} rule set has no weekly-pay rule on #{work_date.iso8601}."
        rescue Rules::NotFound
          "can't be checked: the rule library has no #{layer.regime_key} version in effect on #{work_date.iso8601}."
        end
        if weekly.is_a?(String)
          weekly
        elsif weekly && span > 7
          "is on project #{project.code}, whose #{SetupPresenter::REGIME_LABELS.fetch(layer.regime_key)} layer " \
            "requires weekly pay, but this pay period runs #{span} days. Enter these hours on a weekly pay period."
        end
      end
    end

    # The workweek in effect on a work date: its first weekday and the timezone start times are read in.
    # Sunday and Guam time when the company has none set.
    def workweek_for(pay_period, date)
      week = CompanyWorkweek.for_date(pay_period.company_id, date) || pay_period.resolved_company_workweek
      { start_weekday: week&.starts_on_weekday || 0, timezone: week&.timezone.presence || DEFAULT_TIMEZONE }
    end

    def iso_date(value)
      Date.iso8601(value.to_s.strip)
    rescue Date::Error
      nil
    end

    def summary(entry)
      {
        employee_id: entry.employee_id, work_date: entry.work_date.iso8601, sequence_in_day: entry.sequence_in_day,
        started_at: entry.started_at&.iso8601, project_id: entry.project_id, classification_id: entry.classification_id,
        employee_wage_rate_id: entry.employee_wage_rate_id, hours_worked: entry.hours_worked.to_s("F"), source_type: entry.source_type
      }
    end

    # Grid lines for one employee, from the request: [{ work_date, sequence_in_day,
    # start_time, project_id, classification_id, employee_wage_rate_id,
    # hours_worked }]. Shapes that aren't a list of objects are refused here;
    # values are checked by Batch.
    def grid_lines(employee_id, raw)
      raise Setup::Invalid, "Send the lines as a list." unless raw.is_a?(Array)
      raise Setup::Invalid, "Save at most #{MAX_LINES} lines at a time." if raw.size > MAX_LINES

      raw.each_with_index.map do |item, index|
        item = item.respond_to?(:to_unsafe_h) ? item.to_unsafe_h : item
        raise Setup::Invalid, "Line #{index + 1} isn't a line of hours." unless item.is_a?(Hash)

        item = item.stringify_keys
        Line.new(line: index + 1, employee_id: employee_id, work_date: item["work_date"], sequence_in_day: item["sequence_in_day"],
          start_time: item["start_time"], project_id: item["project_id"], classification_id: item["classification_id"],
          employee_wage_rate_id: item["employee_wage_rate_id"], hours_worked: item["hours_worked"], errors: [], warnings: [])
      end
    end

    # Checks lines against one pay period and builds what would be saved.
    class Batch
      attr_reader :pay_period, :lines, :errors

      def initialize(pay_period:, lines:)
        @pay_period = pay_period
        @company_id = pay_period.company_id
        @lines = lines
        @errors = []
        @rate_warnings = {}
        @weekly_rules = {}
        @errors << TimeEntries.locked_message(pay_period) unless TimeEntries.open?(pay_period)
        @errors << "Save at most #{MAX_LINES} lines at a time." if lines.size > MAX_LINES
        check! if @errors.empty?
      end

      def valid?
        errors.empty? && lines.none?(&:error?)
      end

      def employee_ids
        lines.filter_map { |line| line.employee&.id }.uniq
      end

      # The ids among these that are this company's W-2 employees.
      def company_employee_ids(ids)
        Employee.where(company_id: @company_id, id: ids).w2_employees.pluck(:id)
      end

      def warnings
        lines.flat_map { |line| line.warnings.map { |text| { line: line.line, message: text } } }
      end

      def line_errors
        lines.flat_map { |line| line.errors.map { |text| { line: line.line, message: text } } }
      end

      # Attribute hashes in SPEC §4.2 order (employee, then work date, start time, sequence).
      def attributes_for_insert(company:, actor:, source_type:)
        ordered_lines.map do |line|
          { company: company, pay_period: pay_period, employee: line.employee, work_date: line.work_date,
            workweek_started_on: line.workweek_started_on, started_at: line.started_at, sequence_in_day: line.sequence_in_day,
            project: line.project, classification: line.classification, employee_wage_rate_id: line.employee_wage_rate&.id,
            hours_worked: line.hours_worked, source_type: source_type, source_reference_ids: [], entered_by: actor }
        end
      end

      def ordered_lines
        lines.sort_by do |line|
          [ line.employee.last_name.downcase, line.employee.first_name.downcase, line.employee.id, line.work_date,
            line.started_at ? 0 : 1, line.started_at || Time.at(0), line.sequence_in_day ]
        end
      end

      private

      def check!
        lookups!
        lines.each { |line| check_line(line) }
        lines.reject(&:error?).group_by { |line| [ line.employee.id, line.work_date ] }.each_value { |day| check_day(day) }
        lines.each { |line| rate_warning(line) unless line.error? }
      end

      def lookups!
        ids = ->(attribute) { lines.filter_map { |line| integer(line[attribute]) }.uniq }
        @employees = Employee.where(company_id: @company_id, id: ids.call(:employee_id)).w2_employees.index_by(&:id)
        @projects = CertifiedPayrollProject.where(company_id: @company_id, id: ids.call(:project_id)).index_by(&:id)
        @classifications = CertifiedPayrollClassification.where(company_id: @company_id, id: ids.call(:classification_id)).index_by(&:id)
        @wage_rates = EmployeeWageRate.where(company_id: @company_id, id: ids.call(:employee_wage_rate_id)).index_by(&:id)
      end

      def integer(value)
        return value if value.is_a?(Integer) && value.positive?
        return value.strip.to_i if value.is_a?(String) && value.strip.match?(/\A[1-9]\d*\z/)

        nil
      end

      def blank?(value)
        value.nil? || (value.is_a?(String) && value.strip.empty?)
      end

      def check_line(line)
        line.errors ||= []
        line.warnings ||= []
        check_employee(line) unless line.reported?(:employee)
        check_date(line) unless line.reported?(:work_date)
        check_hours(line)
        check_sequence(line)
        check_work(line) unless line.reported?(:project) || line.reported?(:classification)
        check_wage_rate(line) unless line.reported?(:employee_wage_rate)
        check_start_time(line) if line.work_date.is_a?(Date)
        check_weekly_pay(line) unless line.error?
      end

      def check_employee(line)
        employee = @employees[integer(line.employee_id)]
        return line.errors << "needs an employee of this company who is on payroll (not a contractor)." unless employee
        if employee.termination_date && employee.termination_date < pay_period.start_date
          return line.errors << "names #{employee.full_name}, who left before this pay period."
        end

        line.employee = employee
      end

      def check_date(line)
        raw = line.work_date
        date = raw.is_a?(Date) ? raw : TimeEntries.iso_date(raw)
        return line.errors << "needs a work date as YYYY-MM-DD#{raw.blank? ? '' : " (got “#{raw}”)"}." unless date
        unless date.between?(pay_period.start_date, pay_period.end_date)
          return line.errors << "has a work date of #{date.iso8601}, outside this pay period (#{pay_period.start_date.iso8601} to #{pay_period.end_date.iso8601})."
        end

        line.work_date = date
        line.workweek_started_on = date - ((date.wday - workweek(date).fetch(:start_weekday)) % 7)
      end

      def check_hours(line)
        text = line.hours_worked.is_a?(Numeric) ? line.hours_worked.to_s : line.hours_worked.to_s.strip
        hours = BigDecimal(text, exception: false) if text.match?(/\A\d+(\.\d+)?\z/) || line.hours_worked.is_a?(Numeric)
        return line.errors << "needs hours worked as a number, such as 8 or 7.5." unless hours&.finite?
        return line.errors << "has hours worked of 0 or less. Leave the line out instead." unless hours.positive?
        return line.errors << "has more than #{CertifiedPayrollTimeEntry::MAX_HOURS} hours on one line." if hours > CertifiedPayrollTimeEntry::MAX_HOURS
        return line.errors << "has hours worked with more than 4 decimal places." if hours != hours.round(4)

        line.hours_worked = hours
      end

      def check_sequence(line)
        return line.sequence_in_day = nil if blank?(line.sequence_in_day)

        value = integer(line.sequence_in_day)
        return line.sequence_in_day = value if value && value <= CertifiedPayrollTimeEntry::MAX_SEQUENCE

        line.errors << "needs a sequence from 1 to #{CertifiedPayrollTimeEntry::MAX_SEQUENCE} (its order that day)."
      end

      def check_work(line)
        unless blank?(line.project_id)
          project = @projects[integer(line.project_id)]
          return line.errors << "names a project that isn't one of this company's certified payroll projects." unless project
          return line.errors << "uses project #{project.code}, which is archived. Restore it first." if project.archived?

          line.project = project
        end
        if blank?(line.classification_id)
          line.errors << "needs a classification for hours on project #{line.project.code}." if line.project
          return
        end

        classification = @classifications[integer(line.classification_id)]
        return line.errors << "names a classification that isn't on this company's list." unless classification
        return line.errors << "uses #{classification.name}, which is archived. Restore it first." if classification.archived?

        line.classification = classification
      end

      # HH:MM in the company's workweek timezone, on the work date.
      def check_start_time(line)
        return line.start_time = nil if blank?(line.start_time)

        match = START_TIME.match(line.start_time.to_s.strip)
        return line.errors << "needs a start time as HH:MM on a 24-hour clock, such as 07:00 or 13:30." unless match

        line.start_time = format("%02d:%02d", match[1].to_i, match[2].to_i)
        zone = ActiveSupport::TimeZone[workweek(line.work_date).fetch(:timezone)] || ActiveSupport::TimeZone[DEFAULT_TIMEZONE]
        line.started_at = zone.local(line.work_date.year, line.work_date.month, line.work_date.day, match[1].to_i, match[2].to_i)
      end

      # A covered line's pay period must meet every regime in force on its date
      # that requires weekly pay (SPEC §5.3, BUILD_PLAN CP-1.1).
      def check_weekly_pay(line)
        return unless line.project

        @weekly_rules[[ line.project.id, line.work_date ]] ||= TimeEntries.weekly_pay_problems(start_date: pay_period.start_date,
          end_date: pay_period.end_date, project: line.project, work_date: line.work_date)
        line.errors.concat(@weekly_rules[[ line.project.id, line.work_date ]])
      end

      # The pay rate the hours are paid at (CALCULATION_DESIGN.md §1.5 step 1):
      # one of the employee's own wage rates, or blank for the single active
      # rate or the hourly pay rate.
      def check_wage_rate(line)
        return line.employee_wage_rate_id = nil if blank?(line.employee_wage_rate_id)

        id = integer(line.employee_wage_rate_id)
        rate = id && @wage_rates[id]
        unless rate && line.employee && rate.employee_id == line.employee.id
          return line.errors << "names a pay rate that isn't one of #{line.employee&.full_name || "this employee"}'s pay rates."
        end

        line.employee_wage_rate = rate
      end

      def layers_on(project, date)
        CertifiedPayrollProjectRegime.where(company_id: @company_id, project_id: project.id, effective_on: ..date)
          .where("ends_on IS NULL OR ends_on >= ?", date).ordered
      end

      # Lines of one employee on one date: their order must be unambiguous.
      def check_day(day)
        label = "#{day.first.employee.full_name} on #{day.first.work_date.iso8601}"
        if day.size == 1
          day.first.sequence_in_day ||= 1
        elsif day.any? { |line| !line.sequence_given? }
          day.reject(&:sequence_given?).each do |line|
            line.errors << "needs a sequence: #{label} has #{day.size} lines, so each one needs its order that day (1, 2, …)."
          end
        end
        day.select(&:sequence_given?).group_by(&:sequence_in_day).each_value do |same|
          next if same.size == 1

          same.drop(1).each { |line| line.errors << "repeats sequence #{line.sequence_in_day} for #{label}, already on line #{same.first.line}." }
        end

        timed = day.count(&:started_at)
        if timed.positive? && timed < day.size
          day.reject(&:started_at).each { |line| line.errors << "needs a start time: other lines for #{label} have one, so every line that day needs one." }
        elsif timed == day.size && day.size > 1 && day.none?(&:error?)
          by_sequence = day.sort_by(&:sequence_in_day)
          by_sequence.each_cons(2) do |earlier, later|
            next if later.started_at > earlier.started_at

            later.errors << "starts at #{later.start_time}, not after sequence #{earlier.sequence_in_day} (#{earlier.start_time}). " \
              "Number the lines in the order they were worked."
          end
        end

        total = day.sum(&:hours_worked)
        return if total <= CertifiedPayrollTimeEntry::MAX_HOURS

        day.each { |line| line.errors << "brings #{label} to #{total.to_s('F')} hours; a day has at most 24." }
      end

      # A missing rate doesn't stop the save here; it stops the calculation.
      # The pay-rate warning is per employee and chosen wage rate, and covers
      # private lines too (CALCULATION_DESIGN.md §1.5).
      def rate_warning(line)
        pay_key = [ :pay_rate, line.employee.id, line.employee_wage_rate&.id, line.work_date ]
        pay_warning = @rate_warnings.fetch(pay_key) { @rate_warnings[pay_key] = pay_rate_warning(line) }
        line.warnings << pay_warning if pay_warning
        return unless line.project

        key = [ line.project.id, line.classification.id, line.work_date ]
        warning = @rate_warnings.fetch(key) do
          @rate_warnings[key] = resolve_warning(line)
        end
        line.warnings << warning if warning
      end

      def pay_rate_warning(line)
        @base_rates ||= {}
        (@base_rates[line.employee.id] ||= BaseRate.new(line.employee))
          .for(work_date: line.work_date, employee_wage_rate_id: line.employee_wage_rate&.id)
        nil
      rescue CalculationError => error
        error.message
      end

      def resolve_warning(line)
        if layers_on(line.project, line.work_date).none?
          return "Project #{line.project.code} has no regime layer in effect on #{line.work_date.iso8601}, so these hours have no certified rate."
        end

        RateResolver.resolve(company: pay_period.company, employee: line.employee, project: line.project,
          classification: line.classification, work_date: line.work_date, employee_base_rate: "0")
        nil
      rescue RateResolver::Error => error
        "#{line.classification.name} on project #{line.project.code} has no usable rate on #{line.work_date.iso8601} (#{error.message}). " \
          "Add it to the wage determination before approval."
      end

      def workweek(date)
        @workweeks ||= {}
        @workweeks[date] ||= TimeEntries.workweek_for(pay_period, date)
      end
    end
  end
end
