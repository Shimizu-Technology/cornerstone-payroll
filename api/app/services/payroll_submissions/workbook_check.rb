# frozen_string_literal: true

module PayrollSubmissions
  # Checks a client's Cornerstone hours workbook while they send it, using the
  # same parser and Employee ID matching staff review uses. The client sees
  # each problem by row in plain words and fixes it before anything reaches
  # Cornerstone: last period's template, another client's file, unknown or
  # duplicate Employee IDs, "7:30" typed as a time, half-filled weeks.
  class WorkbookCheck
    MAX_LISTED = 8
    PeriodStub = Struct.new(:company, :start_date, :end_date, :pay_date, :company_pay_schedule, keyword_init: true)

    FRIENDLY = {
      "missing_employee_id" => ->(row) {
        "#{row[:label]}: has hours but no Employee ID. For a new hire, delete this row and add them under \"New hire\" on this page."
      },
      "unmatched_employee_id" => ->(row) {
        "#{row[:label]}: Employee ID #{row[:raw_id]} isn't on your Cornerstone employee list. Keep the Employee IDs from the template; add new hires under \"New hire\" on this page."
      },
      "inactive_employee_id" => ->(row) {
        "#{row[:label]}: this employee is no longer active with Cornerstone. If they worked this period and need a final paycheck, message Cornerstone before uploading."
      },
      "duplicate_employee_id" => ->(row) {
        "#{row[:label]}: Employee ID #{row[:raw_id]} is on more than one row. Add the hours together on one row."
      },
      "incomplete_weekly_hours" => ->(row) {
        "#{row[:label]}: enter both Week 1 and Week 2 hours. Type 0 for a week with no hours."
      },
      "weekly_hours_required" => ->(row) {
        columns = row[:weekly] ? "the Week 1 column" : "the Week 1 and Week 2 columns"
        "#{row[:label]}: enter hours in #{columns}, not Regular or Overtime. Cornerstone works out overtime."
      },
      "overtime_split_mismatch" => ->(row) {
        "#{row[:label]}: fill in only the Week hours and leave Regular Hours and Overtime Hours blank. Cornerstone works out overtime."
      },
      "weekly_hours_out_of_range" => ->(row) {
        "#{row[:label]}: a week can't have more than 168 hours. Check for a typo."
      }
    }.freeze

    def initialize(company:, entry:, catalog:)
      @company = company
      @entry = entry
      @catalog = catalog
    end

    # Plain-language problems, empty when the workbook is ready to send.
    def problems(file)
      adapter = PayrollIntake::Adapters::CornerstoneWorkbook.new(pay_period: pay_period, company: @company)
      extracted = adapter.extract(files: [ file ])
      if extracted[:rows].empty?
        return [ "No hours or pay entries were found. Make sure you typed them on the PAYROLL sheet and saved the file before uploading." ]
      end

      rows = adapter.normalize(extracted_rows: extracted[:rows], detected_period: extracted[:detected_period])[:rows]
      messages = rows.flat_map { |row| row_messages(row, extracted[:rows][row[:position]]) }.uniq
      summarize(messages)
    rescue PayrollIntake::UniversalWorkbook::Parser::InvalidWorkbook, ArgumentError => error
      [ file_message(error.message) ]
    end

    private

    def pay_period
      @pay_period ||= @catalog.live_pay_period(@entry) || PeriodStub.new(
        company: @company, start_date: @entry.start_date, end_date: @entry.end_date,
        pay_date: @catalog.pay_date_for(@entry), company_pay_schedule: @entry.schedule
      )
    end

    def row_messages(row, raw)
      raw = raw.to_h.with_indifferent_access
      row_num = raw[:row_number]
      name = raw[:employee_name].presence
      label = name ? "Row #{row_num} (#{name})" : "Row #{row_num}"
      context = { label: label, raw_id: raw[:raw_employee_id], weekly: weekly_schedule? }
      if raw[:raw_employee_id].blank? && name.to_s.match?(/\Atotals?\b/i)
        return [ "#{label}: looks like a totals row. Delete it; Cornerstone adds up the hours." ]
      end
      errors = Array(row[:validation_errors])
      # A bad Week value is blanked by the parser; don't also say "enter both weeks".
      week_parse_error = Array(raw[:parse_errors]).any? { |error| error.to_h.with_indifferent_access[:message].to_s.match?(/Week [12] Hours/) }
      errors = errors.reject { |error| error[:code].to_s == "incomplete_weekly_hours" } if week_parse_error
      errors.map do |error|
        friendly = FRIENDLY[error[:code].to_s]
        friendly ? friendly.call(context) : error[:message].to_s.sub(/\ARow #{row_num}:/, "#{label}:")
      end
    end

    # The parser's file-level messages, reworded for a client.
    def file_message(message)
      this_period = period_label
      case message
      when /workbook (start date|end date|pay date) is/
        "This workbook is for a different pay period. Download the template on this page for #{this_period} and copy your hours into it."
      when /belongs to another client/
        "This workbook is for a different business. Download the template on this page for #{@company.name}."
      when /exceeds the maximum supported/
        "This file is too big to be the hours template. Download the template on this page; it lists only your employees."
      when /schema version/i
        "This is an old version of the template. Download the template on this page and copy your hours into it."
      else
        message
      end
    end

    def period_label
      first, last = @entry.start_date, @entry.end_date
      first.year == last.year ? "#{first.strftime('%b %-d')} – #{last.strftime('%b %-d, %Y')}" : "#{first.strftime('%b %-d, %Y')} – #{last.strftime('%b %-d, %Y')}"
    end

    def weekly_schedule?
      PayrollIntake::WorkweekEvidence.pay_frequency_for(pay_period: pay_period, company: @company) == "weekly"
    end

    def summarize(messages)
      return messages if messages.length <= MAX_LISTED

      messages.first(MAX_LISTED) + [ "…and #{messages.length - MAX_LISTED} more. Fix these first, then upload again to see the rest." ]
    end
  end
end
