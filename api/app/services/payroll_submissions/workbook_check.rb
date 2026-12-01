# frozen_string_literal: true

module PayrollSubmissions
  # Checks a client's Cornerstone hours workbook while they send it, using the
  # same parser and Employee ID matching staff review uses. The client sees
  # each problem by row in plain words and fixes it before anything reaches
  # Cornerstone: last period's template, another client's file, a CSV or
  # other file that isn't this period's template, unknown or duplicate
  # Employee IDs, "7:30" typed as a time, half-filled weeks.
  #
  # Staff intake keeps accepting CSVs and workbooks without START HERE; only
  # the portal requires the downloaded template.
  class WorkbookCheck
    MAX_LISTED = 8
    MAX_ECHOED_TEXT = PayrollIntake::UniversalWorkbook::Parser::MAX_ECHOED_TEXT
    TEMPLATE_REQUIRED = "Please use the hours template downloaded for this pay period (Download template). Other files can be emailed to Cornerstone."
    OVERTIME_SETTING_UNSUPPORTED = "Your hours workbook settings need an update from Cornerstone before you can upload hours for this pay period. Please contact Cornerstone to update your overtime setting, then try uploading again."
    WORKWEEK_NOT_SET_UP = "Cornerstone is still setting up your workweek, which it needs to work out overtime, so it will check these hours by hand. You don't need to do anything."
    WORKWEEK_MISMATCH = "This pay period doesn't line up with the workweek Cornerstone has on file, so Cornerstone will check the weekly hours by hand. You don't need to do anything."
    Result = Struct.new(:problems, :notices, keyword_init: true)
    PeriodStub = Struct.new(:company, :start_date, :end_date, :pay_date, :company_pay_schedule, keyword_init: true) do
      def company_id = company.id
      def resolved_company_workweek = CompanyWorkweek.for_date(company.id, start_date)
    end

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

    # Problems block the upload; notices go with an accepted upload and tell
    # the client Cornerstone will finish a check by hand.
    def call(file)
      problems = problems(file)
      Result.new(problems: problems, notices: problems.empty? ? notices : [])
    end

    # The notices for a workbook already accepted for this period. They depend
    # on the period's workweek, not the file, so they can be rechecked when a
    # response is replayed or a later revision keeps the workbook.
    def notices
      [ workweek_notice ].compact
    end

    # Plain-language problems, empty when the workbook is ready to send.
    def problems(file)
      adapter = PayrollIntake::Adapters::CornerstoneWorkbook.new(pay_period: pay_period, company: @company)
      adapter.validate_overtime_setting!
      extracted = adapter.extract(files: [ file ], require_template: true)
      if extracted[:rows].empty?
        return [ "No hours or pay entries were found. Make sure you typed them on the PAYROLL sheet and saved the file before uploading." ]
      end

      rows = adapter.normalize(extracted_rows: extracted[:rows], detected_period: extracted[:detected_period])[:rows]
      messages = rows.flat_map { |row| row_messages(row, extracted[:rows][row[:position]]) }.uniq
      summarize(messages)
    rescue PayrollIntake::Adapters::CornerstoneWorkbook::IncompatibleOvertimeSettingError
      [ OVERTIME_SETTING_UNSUPPORTED ]
    rescue PayrollIntake::UniversalWorkbook::Parser::TemplateRequired
      [ TEMPLATE_REQUIRED ]
    rescue PayrollIntake::UniversalWorkbook::Parser::InvalidWorkbook, ArgumentError => error
      [ file_message(error.message) ]
    end

    private

    # The same legal-workweek check staff review runs before it previews these
    # hours. The client can't fix the workweek, so a miss is passed to
    # Cornerstone instead of refusing the hours.
    def workweek_notice
      settings = PayrollIntake::EffectiveSettings.for(company: @company, pay_period: pay_period, source_type: "cornerstone_workbook")
      workweek = pay_period.resolved_company_workweek
      return WORKWEEK_NOT_SET_UP unless workweek&.confirmed?

      PayrollIntake::WorkweekEvidence.new(
        pay_period: pay_period,
        allow_misaligned: settings.allow_misaligned_workweek?,
        overtime_mode: settings.overtime_mode,
        workweek_alignment: settings.workweek_alignment
      ).capture!
      nil
    rescue ArgumentError
      WORKWEEK_MISMATCH
    end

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
      label = name ? "Row #{row_num} (#{echo(name)})" : "Row #{row_num}"
      context = { label: label, raw_id: echo(raw[:raw_employee_id]), weekly: weekly_schedule? }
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
      when /contains macros/
        "This file has macros, which Cornerstone can't accept. Download the template on this page, copy your hours into it, and save it as an Excel Workbook (.xlsx)."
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

    def echo(text)
      text = text.to_s
      text.length > MAX_ECHOED_TEXT ? "#{text[0, MAX_ECHOED_TEXT]}…" : text
    end

    def summarize(messages)
      return messages if messages.length <= MAX_LISTED

      messages.first(MAX_LISTED) + [ "…and #{messages.length - MAX_LISTED} more. Fix these first, then upload again to see the rest." ]
    end
  end
end
