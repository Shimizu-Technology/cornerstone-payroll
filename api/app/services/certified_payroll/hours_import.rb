# frozen_string_literal: true

require "csv"

module CertifiedPayroll
  # Pasted or uploaded CSV (or tab-separated) certified hours for one pay period
  # (docs/certified-payroll/BUILD_PLAN.md CP-1.1). It reads each row, matches the
  # employee, project and classification by name or code, and hands the lines
  # to TimeEntries::Batch, the same checks the weekly grid uses. #preview writes
  # nothing; TimeEntries.replace! saves the file all or none. Saving replaces
  # the pay period's entries for every employee the file names; employees the
  # file doesn't mention keep theirs. Line numbers count the header row.
  #
  # The header row is required and names the columns, in any order: employee
  # (a payroll employee ID or the full name), work date (YYYY-MM-DD or
  # M/D/YYYY), project (code or name; blank for private or shop work),
  # classification (code or name), hours, and optionally sequence (the line's
  # order that day, required when an employee has more than one line on a day),
  # start time (HH:MM, 24-hour clock) and pay rate (the label of one of the
  # employee's pay rates; blank for their single active rate or hourly rate).
  class HoursImport
    MAX_BYTES = 300_000
    MAX_ROWS = TimeEntries::MAX_LINES
    HEADERS = {
      employee: %w[employee employee_id employee_name worker worker_name name],
      work_date: %w[work_date date day worked_on],
      project: %w[project project_code project_name job],
      classification: %w[classification classification_code classification_name trade craft],
      hours: %w[hours hours_worked],
      sequence: %w[sequence sequence_in_day seq order],
      start_time: %w[start_time start started_at time_in],
      pay_rate: %w[pay_rate rate wage_rate]
    }.freeze
    REQUIRED = %i[employee work_date hours].freeze
    US_DATE = %r{\A(\d{1,2})/(\d{1,2})/(\d{4})\z}

    class Invalid < StandardError; end

    attr_reader :lines, :raw

    def initialize(pay_period:, text:)
      @pay_period = pay_period
      @company_id = pay_period.company_id
      @text = text.to_s
      @lines = []
      @raw = {}
      parse!
    end

    def batch
      @batch ||= TimeEntries::Batch.new(pay_period: @pay_period, lines: lines)
    end

    def employee_ids
      lines.filter_map { |line| line.employee&.id }.uniq
    end

    # What the named employees have on this pay period now: before a save, the entries it would replace.
    def existing_count
      CertifiedPayrollTimeEntry.where(company_id: @company_id, pay_period_id: @pay_period.id, employee_id: employee_ids).count
    end

    private

    def parse!
      text = @text.delete_prefix("﻿").gsub("\r\n", "\n").tr("\r", "\n")
      raise Invalid, "Paste the hours with a header row, one line of work per row." if text.strip.empty?
      raise Invalid, "That is too large to import. Split it into files under #{MAX_BYTES / 1000} KB." if text.bytesize > MAX_BYTES

      records = read_records(text)
      raise Invalid, "Paste the hours with a header row, one line of work per row." if records.size < 2

      header_line, header = records.first
      columns = locate_columns(header_line, header)
      records = records.drop(1)
      raise Invalid, "Import at most #{MAX_ROWS} rows at a time." if records.size > MAX_ROWS

      lookups = build_lookups
      records.each { |line, cells| @lines << build_line(line, cells, columns, header.size, lookups) }
    end

    # [[line number, cells]], skipping blank lines; a malformed quote is reported against its line.
    def read_records(text)
      delimiter = text.lines.find { |line| line.strip.present? }.to_s.include?("\t") ? "\t" : ","
      csv = CSV.new(text, col_sep: delimiter, liberal_parsing: true)
      records = []
      embedded = 0
      loop do
        cells = csv.shift
        break if cells.nil?

        start = csv.lineno + embedded
        embedded += cells.sum { |cell| cell.to_s.count("\n") }
        next if cells.all? { |cell| cell.to_s.strip.empty? }

        records << [ start, cells.map { |cell| cell.to_s.strip } ]
      end
      records
    rescue CSV::MalformedCSVError => error
      raise Invalid, "Line #{error.line_number}: #{error.message.sub(/\s*in line \d+\.?\z/, '')}. Check the quotes around that line."
    end

    def locate_columns(line, header)
      names = header.map { |cell| cell.downcase.gsub(/[^a-z0-9]+/, "_").gsub(/\A_|_\z/, "") }
      # Two columns for one field (hours and hours_worked, say) would leave one of them unread.
      HEADERS.each do |key, accepted|
        repeated = header.select.with_index { |_cell, index| accepted.include?(names[index]) }
        next if repeated.size < 2

        raise Invalid, "Line #{line}: the header has #{repeated.size} #{key.to_s.tr('_', ' ')} columns (#{repeated.join(', ')}). Keep one."
      end
      columns = HEADERS.to_h { |key, accepted| [ key, names.index { |name| accepted.include?(name) } ] }
      missing = REQUIRED.reject { |key| columns[key] }
      if missing.any?
        raise Invalid, "Line #{line}: the header row needs #{missing.map { |key| key.to_s.tr('_', ' ') }.to_sentence} columns " \
          "(and project, classification, sequence and start time where they apply)."
      end

      columns
    end

    def build_lookups
      employees = Employee.where(company_id: @company_id).w2_employees.to_a
      by_name = Hash.new { |hash, key| hash[key] = [] }
      employees.each do |employee|
        [ employee.full_name, "#{employee.first_name} #{employee.last_name}", "#{employee.last_name}, #{employee.first_name}" ].uniq.each do |name|
          by_name[squish(name)] << employee unless by_name[squish(name)].include?(employee)
        end
      end
      projects = CertifiedPayrollProject.where(company_id: @company_id).order(:id).to_a
      classifications = CertifiedPayrollClassification.where(company_id: @company_id).order(:id).to_a
      {
        employees_by_id: employees.index_by(&:id), employees_by_name: by_name,
        wage_rates: EmployeeWageRate.where(employee_id: employees.map(&:id)).group_by(&:employee_id),
        projects: { code: projects.group_by { |record| record.code.downcase }, name: projects.group_by { |record| squish(record.name) } },
        classifications: { code: classifications.group_by { |record| record.code.downcase }, name: classifications.group_by { |record| squish(record.name) } }
      }
    end

    def squish(value)
      value.to_s.squish.downcase
    end

    def build_line(number, cells, columns, width, lookups)
      cell = ->(key) { columns[key] ? cells[columns[key]].to_s : "" }
      line = TimeEntries::Line.new(line: number, sequence_in_day: cell.call(:sequence), start_time: cell.call(:start_time),
        hours_worked: cell.call(:hours), errors: [], warnings: [], reported: [])
      @raw[number] = { employee: cell.call(:employee), work_date: cell.call(:work_date), project: cell.call(:project),
        classification: cell.call(:classification), pay_rate: cell.call(:pay_rate) }
      if cells.size > width
        line.errors << "has #{cells.size} values but the header has #{width}. Put a value that contains a comma in quotes."
      end
      resolve_employee(line, cell.call(:employee), lookups)
      resolve_date(line, cell.call(:work_date))
      resolve_work(line, cell.call(:project), cell.call(:classification), lookups)
      resolve_pay_rate(line, cell.call(:pay_rate), lookups)
      line
    end

    # A pay rate by its label among the employee's own rates (CALCULATION_DESIGN.md §1.5).
    def resolve_pay_rate(line, label, lookups)
      return if label.empty? || line.employee_id.nil?

      matches = lookups[:wage_rates][line.employee_id].to_a.select { |rate| squish(rate.label) == squish(label) }
      return line.employee_wage_rate_id = matches.first.id if matches.one?

      line.reported << :employee_wage_rate
      line.errors << "names a pay rate “#{label}” that isn't one of this employee's pay rates."
    end

    def resolve_employee(line, value, lookups)
      if value.empty?
        line.reported << :employee
        return line.errors << "has no employee."
      end
      if value.match?(/\A\d+\z/)
        employee = lookups[:employees_by_id][value.to_i]
        return line.employee_id = employee.id if employee

        line.reported << :employee
        return line.errors << "has employee ID #{value}, which isn't one of this company's payroll employees."
      end

      matches = lookups[:employees_by_name][squish(value)]
      line.reported << :employee unless matches.size == 1
      return line.employee_id = matches.first.id if matches.size == 1
      return line.errors << "names #{matches.size} employees called “#{value}”. Use the employee ID instead." if matches.size > 1

      line.errors << "doesn't match an employee on payroll: “#{value}”. Use the employee ID or the full name as it appears in Payroll."
    end

    def resolve_date(line, value)
      match = US_DATE.match(value)
      date = if match
        parts = [ match[3].to_i, match[1].to_i, match[2].to_i ]
        Date.new(*parts) if Date.valid_date?(*parts)
      else
        TimeEntries.iso_date(value)
      end
      return line.work_date = date if date

      line.reported << :work_date
      line.errors << (value.empty? ? "has no work date." : "has a work date that isn't a date: “#{value}”. Use YYYY-MM-DD.")
    end

    def resolve_work(line, project_label, classification_label, lookups)
      unless project_label.empty?
        project = find(lookups[:projects], project_label)
        if project.nil?
          line.reported << :project
          line.errors << "doesn't match a certified payroll project: “#{project_label}”. Use its code, or leave it blank for private work."
        elsif project == :ambiguous
          line.reported << :project
          line.errors << "matches more than one project: “#{project_label}”. Use the code of the one you mean."
        else
          line.project_id = project.id
        end
      end
      return if classification_label.empty?

      classification = find(lookups[:classifications], classification_label)
      if classification.nil?
        line.reported << :classification
        line.errors << "doesn't match any classification: “#{classification_label}”. Add it on the Classifications page first, or fix the spelling."
      elsif classification == :ambiguous
        line.reported << :classification
        line.errors << "matches more than one classification: “#{classification_label}”. Use the code of the one you mean."
      else
        line.classification_id = classification.id
      end
    end

    # A code match or a name match, or :ambiguous when the code and the name point at different
    # records or the name fits more than one record in use. Codes are unique per company. An archived
    # record is matched only when nothing in use has the name, so the line says it is archived.
    def find(index, label)
      by_code = index[:code][label.downcase]&.first
      named = index[:name][squish(label)] || []
      in_use = named.reject { |record| record.status == "archived" }
      return :ambiguous if in_use.size > 1

      by_name = in_use.first || named.first
      return :ambiguous if by_code && by_name && by_code.id != by_name.id

      by_code || by_name
    end
  end
end
