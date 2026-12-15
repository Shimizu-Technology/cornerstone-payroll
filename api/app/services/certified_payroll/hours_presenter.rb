# frozen_string_literal: true

module CertifiedPayroll
  # JSON for the certified hours screen (CP-1.1). Reads are by the caller's
  # company only. Hours are input, not payroll figures; nothing here is paid.
  module HoursPresenter
    PAY_PERIOD_LIMIT = 26

    module_function

    # The screen for one pay period: what can be chosen, and the entries in day order.
    def screen(company:, pay_period:, can_manage:)
      entries = pay_period ? entries_for(pay_period) : []
      zone = zones(pay_period)
      {
        can_manage: can_manage,
        pay_periods: pay_periods(company, pay_period),
        pay_period: pay_period && self.pay_period(pay_period),
        workweek: pay_period && workweek(pay_period),
        employees: pay_period ? employees(company, pay_period, entries) : [],
        projects: projects(company, entries),
        classifications: classifications(company, entries),
        entries: entries.map { |entry| entry(entry, zone) },
        warnings: pay_period ? warnings(pay_period, entries, zone) : [],
        # docs/certified-payroll/CALCULATION_DESIGN.md §5.2: shown as a banner.
        schedule_alignment_warning: ScheduleAlignment.warning(company)
      }
    end

    # Newest first; an open period is the default.
    def default_pay_period(company)
      scope = PayPeriod.where(company_id: company.id).where.not(status: "retired_history")
      scope.where(status: TimeEntries::OPEN_STATUSES).where("correction_status IS NULL OR correction_status <> 'voided'")
        .order(start_date: :desc, id: :desc).first || scope.order(start_date: :desc, id: :desc).first
    end

    def pay_periods(company, selected)
      periods = PayPeriod.where(company_id: company.id).where.not(status: "retired_history")
        .order(start_date: :desc, id: :desc).limit(PAY_PERIOD_LIMIT).to_a
      periods << selected if selected && periods.none? { |period| period.id == selected.id }
      periods.map { |period| pay_period(period) }
    end

    def pay_period(period)
      {
        id: period.id, start_date: period.start_date.iso8601, end_date: period.end_date.iso8601, pay_date: period.pay_date.iso8601,
        status: period.status, voided: period.voided?, correction_run: period.correction_status == "correction",
        open: TimeEntries.open?(period), days: (period.end_date - period.start_date).to_i + 1,
        locked_message: TimeEntries.open?(period) ? nil : TimeEntries.locked_message(period)
      }
    end

    def workweek(period)
      week = TimeEntries.workweek_for(period, period.start_date)
      { starts_on_weekday: week.fetch(:start_weekday), timezone: week.fetch(:timezone) }
    end

    def entries_for(period)
      CertifiedPayrollTimeEntry.where(company_id: period.company_id, pay_period_id: period.id)
        .includes(:employee, :project, :classification).to_a
        .sort_by { |entry| [ entry.employee.last_name.downcase, entry.employee.first_name.downcase, entry.employee_id ] + order_key(entry) }
    end

    # SPEC §4.2 order within one employee.
    def order_key(entry)
      [ entry.work_date, entry.started_at ? 0 : 1, entry.started_at || Time.at(0), entry.sequence_in_day, entry.pay_period_id, entry.id ]
    end

    # The timezone of the workweek in effect on each work date, the one the start time was entered in,
    # so a period whose workweek changes partway shows each start time as it was typed.
    def zones(period)
      cache = {}
      lambda do |date|
        cache[date] ||= ActiveSupport::TimeZone[TimeEntries.workweek_for(period, date).fetch(:timezone)] ||
          ActiveSupport::TimeZone[TimeEntries::DEFAULT_TIMEZONE]
      end
    end

    # zone: date -> the timezone the start time is shown in.
    def entry(record, zone)
      {
        id: record.id, employee_id: record.employee_id, work_date: record.work_date.iso8601,
        workweek_started_on: record.workweek_started_on.iso8601, sequence_in_day: record.sequence_in_day,
        start_time: start_time(record, zone),
        started_at: record.started_at&.iso8601, project_id: record.project_id, project_code: record.project&.code,
        classification_id: record.classification_id, classification_name: record.classification&.name,
        employee_wage_rate_id: record.employee_wage_rate_id,
        hours_worked: hours(record.hours_worked), source_type: record.source_type
      }
    end

    def start_time(record, zone)
      record.started_at&.in_time_zone(zone.call(record.work_date))&.strftime("%H:%M")
    end

    # W-2 employees on payroll during the period, and anyone who already has entries on it.
    def employees(company, period, entries)
      listed = Employee.where(company_id: company.id).w2_employees
        .where("status = 'active' OR (termination_date IS NOT NULL AND termination_date >= ?)", period.start_date)
      ids = listed.pluck(:id) | entries.map(&:employee_id)
      Employee.where(company_id: company.id, id: ids).includes(:employee_wage_rates).order(Arel.sql("lower(last_name), lower(first_name), id")).map do |employee|
        # The pay rates certified hours can name (CALCULATION_DESIGN.md §1.5).
        wage_rates = employee.employee_wage_rates.sort_by { |rate| [ rate.is_primary ? 0 : 1, rate.label.to_s ] }.map do |rate|
          { id: rate.id, label: rate.label, rate: rate.rate&.to_d&.to_s("F"), active: rate.active, is_primary: rate.is_primary }
        end
        { id: employee.id, name: employee.full_name, employment_type: employee.employment_type, wage_rates: wage_rates }
      end
    end

    def projects(company, entries)
      used = entries.filter_map(&:project_id)
      CertifiedPayrollProject.where(company_id: company.id).where("status <> 'archived' OR id IN (?)", used.presence || [ 0 ])
        .order(Arel.sql("lower(code), id")).map do |project|
          { id: project.id, code: project.code, name: project.name, status: project.status }
        end
    end

    def classifications(company, entries)
      used = entries.filter_map(&:classification_id)
      CertifiedPayrollClassification.where(company_id: company.id).where("status = 'active' OR id IN (?)", used.presence || [ 0 ])
        .order(Arel.sql("lower(name), id")).map do |classification|
          { id: classification.id, code: classification.code, name: classification.name, status: classification.status }
        end
    end

    # Rate warnings for saved entries, re-checked against today's setup. A locked period shows none.
    def warnings(period, entries, zone)
      return [] if entries.empty? || !TimeEntries.open?(period)

      lines = entries.map do |entry|
        TimeEntries::Line.new(line: entry.id, employee_id: entry.employee_id, work_date: entry.work_date,
          sequence_in_day: entry.sequence_in_day, start_time: start_time(entry, zone), project_id: entry.project_id,
          classification_id: entry.classification_id, employee_wage_rate_id: entry.employee_wage_rate_id,
          hours_worked: entry.hours_worked, errors: [], warnings: [])
      end
      TimeEntries::Batch.new(pay_period: period, lines: lines).warnings.map do |warning|
        { entry_id: warning[:line], message: warning[:message] }
      end
    end

    # What a save or import found, line by line.
    def batch_problems(batch)
      { errors: batch.errors, line_errors: batch.line_errors, warnings: batch.warnings }
    end

    def hours_import(import, batch)
      raw = import.raw
      {
        can_import: batch.valid?,
        counts: { lines: import.lines.size, employees: import.employee_ids.size, existing_entries: import.existing_count },
        errors: batch.errors,
        line_errors: batch.line_errors,
        warnings: batch.warnings,
        rows: import.lines.sort_by(&:line).map do |line|
          {
            line: line.line, employee_id: line.employee&.id, employee_name: line.employee&.full_name || raw.dig(line.line, :employee),
            work_date: line.work_date.is_a?(Date) ? line.work_date.iso8601 : raw.dig(line.line, :work_date),
            sequence_in_day: line.sequence_in_day, start_time: line.start_time.presence,
            project_code: line.project&.code || raw.dig(line.line, :project).presence,
            classification_name: line.classification&.name || raw.dig(line.line, :classification).presence,
            pay_rate_label: line.employee_wage_rate&.label || raw.dig(line.line, :pay_rate).presence,
            hours_worked: line.hours_worked.is_a?(BigDecimal) ? hours(line.hours_worked) : line.hours_worked.to_s,
            errors: line.errors, warnings: line.warnings
          }
        end
      }
    end

    # Hours as a plain string, without trailing zeros past the point ("8", "7.5", "0.25").
    def hours(value)
      text = value.to_d.to_s("F")
      text.end_with?(".0") ? text.delete_suffix(".0") : text
    end
  end
end
