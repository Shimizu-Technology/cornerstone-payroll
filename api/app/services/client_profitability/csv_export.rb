# frozen_string_literal: true

require "csv"

module ClientProfitability
  # CSV of a Report: one row per client line, then one row per person on it.
  # Names are neutralized against spreadsheet formulas; numbers stay numbers.
  class CsvExport
    BASIS_LABELS = {
      "pay_date" => "Pay date (matches the Annual Payroll Summary)",
      "work_period" => "Work period (each paycheck spread over the days it covers)"
    }.freeze
    HEADERS = [ "Section", "Client", "Person", "Hours", "Pending hours", "Cost", "Overhead share in cost", "Fees",
                "Tax prep fees", "Other fees", "Margin", "Margin %", "Fees per hour", "Dates" ].freeze
    # A cell a spreadsheet could read as a formula, even behind leading
    # whitespace (including no-break and Unicode spaces), control characters
    # (C0, DEL, C1) or invisible format characters (zero-width space, BOM).
    FORMULA = /\A[[:space:]\p{Cc}\p{Cf}]*[=+\-@\t\r]/
    COVERAGE_LABELS = {
      "confirmed_legacy" => "Tax hours (confirmed)", "transition" => "Changing over", "native" => "Payroll time", "missing" => "Tax hours not refreshed"
    }.freeze
    SOURCE_LABELS = { "legacy" => "Tax hours", "native" => "Payroll time", "time_only" => "Time-only contributions" }.freeze

    def initialize(report)
      @report = report
    end

    def filename
      period = @report.fetch(:period)
      "client-profitability-#{period[:from]}#{period[:from] == period[:through] ? '' : "-to-#{period[:through]}"}.csv"
    end

    def generate
      CSV.generate do |csv|
        csv << [ "Client profitability", text(@report.dig(:period, :label)) ]
        csv << [ "Pending hours costed", @report.dig(:options, :cost_pending) ? "Yes" : "No",
                 "Overhead spread across clients", @report.dig(:options, :spread_overhead) ? "Yes" : "No" ]
        csv << [ "Count pay by", BASIS_LABELS.fetch(@report.dig(:options, :cost_basis) || "pay_date") ]
        csv << []
        csv << HEADERS
        write_time_change_header(csv) if @report[:time_sources]
        @report[:clients].each { |line| write_line(csv, "Client", line) }
        write_line(csv, "Internal / overhead#{@report.dig(:overhead, :spread) ? ' (spread across clients)' : ''}", @report[:overhead]) if @report[:overhead]
        @report[:unassigned].each { |line| write_line(csv, unassigned_section(line), line) }
        @report[:unallocated_costs].each do |entry|
          csv << [ "Pay not matched to hours", text(entry[:name]), "", "", "", entry[:cost], "", "", "", "", "", "", "" ]
        end
        if @report.dig(:imported_pay_not_linked, :paycheck_count).to_i.positive?
          csv << [ "Imported pay not linked to an employee (not in totals)", "", "", "", "", @report.dig(:imported_pay_not_linked, :cost),
                   "", "", "", "", "", "", "" ]
        end
        if @report.dig(:unlinked_fees, :fees).to_d.nonzero?
          csv << [ "Fees not linked to a client", "", "", "", "", "", "", @report.dig(:unlinked_fees, :fees),
                   @report.dig(:unlinked_fees, :tax_prep_fees), "", "", "", "" ]
        end
        totals = @report[:totals]
        csv << [ "Total", "", "", totals[:hours], totals[:pending_hours], totals[:cost], "", totals[:fees], totals[:tax_prep_fees],
                 totals[:other_fees], totals[:margin], totals[:margin_percent], totals[:effective_rate] ]
        write_unresolved(csv) if @report[:time_sources]
      end
    end

    private

    def write_line(csv, section, line)
      csv << [ section, text(line[:name]), "", line[:hours], line[:pending_hours], line[:cost], line[:overhead_cost], line[:fees],
               line[:tax_prep_fees], line[:other_fees], line[:margin], line[:margin_percent], line[:effective_rate] ]
      line[:people].each do |person|
        csv << [ "Person", text(line[:name]), text(person[:name]), person[:hours], person[:pending_hours], person[:cost],
                 "", "", "", "", "", "", "" ]
      end
      Array(line[:service_periods]).each do |period|
        csv << [ "Service period", text(line[:name]), text(period[:label]), period[:hours], period[:pending_hours],
                 "", "", "", "", "", "", "", "" ]
      end
    end

    def unassigned_section(line)
      case line[:kind]
      when "no_client" then @report[:time_sources] ? "No client chosen" : "No client in Tax"
      when "time_only" then "Time-only contributions"
      else "Not linked yet"
      end
    end

    # Across the time change (p2.07): how each month counts and where the
    # counted hours came from.
    def write_time_change_header(csv)
      csv << [ "Coverage", *Array(@report.dig(:coverage, :months)).map { |month| "#{month[:label]}: #{COVERAGE_LABELS.fetch(month[:classification])}" } ]
      @report.dig(:time_sources, :sources).each do |source|
        csv << [ "Hours from", SOURCE_LABELS.fetch(source[:source]), "", source[:hours], source[:pending_hours] ]
      end
      csv << []
    end

    def write_unresolved(csv)
      unresolved = @report.dig(:time_sources, :unresolved)
      csv << []
      csv << [ "Not counted (unresolved)", "", "", unresolved[:hours] ]
      unresolved[:items].each do |item|
        csv << [ "Not counted", text(item[:label]), text(item[:name]), item[:hours], "", "", "", "", "", "", "", "", "",
                 "#{item[:from]} to #{item[:through]}" ]
      end
    end

    def text(value)
      value = value.to_s
      value.match?(FORMULA) ? "'#{value.sub(/\A[\t\r]+/, '')}" : value
    end
  end
end
