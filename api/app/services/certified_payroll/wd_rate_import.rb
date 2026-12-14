# frozen_string_literal: true

require "csv"

module CertifiedPayroll
  # Pasted or uploaded CSV (or tab-separated) rates for one wage determination
  # revision (docs/certified-payroll/BUILD_PLAN.md CP-0.4). #preview reads and
  # checks every row and writes nothing; #apply! writes the rows, all or none.
  # A file with any row error applies nothing, and the errors name the row
  # (line numbers count the header). Rates in the file add or replace the
  # revision's rates for those classifications; classifications the file doesn't
  # mention stay as they are, and a replaced rate keeps its conformance fields.
  #
  # Columns, with or without a header row: classification (a classification's
  # code or its name), basic hourly rate, fringe hourly rate (optional, 0 when
  # blank). Headers are matched by name, in any order.
  class WdRateImport
    MAX_BYTES = 200_000
    MAX_ROWS = 500
    MAX_RATE = CertifiedPayrollWdRate::MAX_RATE
    CLASSIFICATION_HEADERS = %w[classification classification_code classification_name code trade craft occupation job_classification name].freeze
    BASIC_HEADERS = %w[basic basic_rate basic_hourly_rate basic_hourly base base_rate wage wage_rate rate].freeze
    FRINGE_HEADERS = %w[fringe fringe_rate fringe_hourly_rate fringe_benefits fringes].freeze
    # A dollar amount as typed: digits with optional cents, or correctly grouped thousands ("1,017.48").
    AMOUNT = /\A(?:\d{1,3}(?:,\d{3})+|\d+)(?:\.\d+)?\z/

    class Invalid < StandardError; end

    Row = Struct.new(:line, :classification_id, :classification_code, :classification_name, :basic_hourly_rate,
      :fringe_hourly_rate, :action, :previous_basic_hourly_rate, :previous_fringe_hourly_rate, :error, keyword_init: true) do
      def error? = error.present?
    end

    attr_reader :rows

    def initialize(wage_determination:, text:)
      @wage_determination = wage_determination
      @text = text.to_s
      @rows = []
      parse!
    end

    def errors
      rows.select(&:error?).map { |row| { line: row.line, message: row.error } }
    end

    def valid?
      rows.any? && errors.empty?
    end

    def counts
      rows.reject(&:error?).group_by(&:action).transform_values(&:size).reverse_merge("add" => 0, "update" => 0, "unchanged" => 0)
    end

    # Writes the rows inside the caller's transaction and locks; returns what changed.
    def apply!(actor:)
      raise Invalid, "Fix the rows with errors before importing." unless valid?

      added = []
      updated = []
      rows.each do |row|
        next if row.action == "unchanged"

        if row.action == "add"
          rate = CertifiedPayrollWdRate.new(company_id: @wage_determination.company_id, wage_determination: @wage_determination,
            classification_id: row.classification_id, basic_hourly_rate: row.basic_hourly_rate,
            fringe_hourly_rate: row.fringe_hourly_rate, created_by: actor)
          rate.save!
          added << summary(row)
        else
          rate = CertifiedPayrollWdRate.where(wage_determination_id: @wage_determination.id, classification_id: row.classification_id).lock.sole
          rate.update!(basic_hourly_rate: row.basic_hourly_rate, fringe_hourly_rate: row.fringe_hourly_rate)
          updated << summary(row).merge(previous_basic_hourly_rate: row.previous_basic_hourly_rate.to_s("F"),
            previous_fringe_hourly_rate: row.previous_fringe_hourly_rate.to_s("F"))
        end
      end
      { added: added, updated: updated, unchanged: rows.count { |row| row.action == "unchanged" } }
    end

    private

    def summary(row)
      { classification_id: row.classification_id, classification_code: row.classification_code,
        basic_hourly_rate: row.basic_hourly_rate.to_s("F"), fringe_hourly_rate: row.fringe_hourly_rate.to_s("F") }
    end

    def parse!
      text = @text.delete_prefix("﻿").gsub("\r\n", "\n").tr("\r", "\n")
      raise Invalid, "Paste the rates, one trade per line." if text.strip.empty?
      raise Invalid, "That is too large to import. Split it into files under #{MAX_BYTES / 1000} KB." if text.bytesize > MAX_BYTES

      records = read_records(text)
      raise Invalid, "Paste the rates, one trade per line." if records.empty?

      columns, records = locate_columns(records)
      raise Invalid, "Import at most #{MAX_ROWS} rows at a time." if records.size > MAX_ROWS

      lookup = classification_lookup
      existing = CertifiedPayrollWdRate.where(wage_determination_id: @wage_determination.id).index_by(&:classification_id)
      seen = {}
      records.each do |line, cells|
        row = Row.new(line: line)
        build_row(row, cells, columns, lookup, existing, seen)
        @rows << row
      end
    end

    # [[line number, cells]], skipping blank lines. A malformed quote is reported against its line.
    def read_records(text)
      delimiter = text.lines.find { |line| line.strip.present? }.to_s.include?("\t") ? "\t" : ","
      # Blank lines are read as empty rows (not skipped by the parser), so the line count stays physical.
      csv = CSV.new(text, col_sep: delimiter, liberal_parsing: true)
      records = []
      # csv.lineno doesn't count the line breaks inside quoted cells, so they are added back to get the physical line.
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

    # A header row is recognised by its names; without one the columns are classification, basic, fringe.
    def locate_columns(records)
      first = records.first.last
      headers = first.map { |cell| cell.downcase.gsub(/[^a-z0-9]+/, "_").gsub(/\A_|_\z/, "") }
      named = headers.any? { |header| CLASSIFICATION_HEADERS.include?(header) || BASIC_HEADERS.include?(header) || FRINGE_HEADERS.include?(header) }
      # A row with an amount in it is data, even when a classification code such as TRADE reads like a header name.
      named &&= first.none? { |cell| AMOUNT.match?(cell.delete("$").strip) }
      return [ { classification: 0, basic: 1, fringe: 2, width: 3 }, records ] unless named

      columns = {
        classification: headers.index { |header| CLASSIFICATION_HEADERS.include?(header) },
        basic: headers.index { |header| BASIC_HEADERS.include?(header) },
        fringe: headers.index { |header| FRINGE_HEADERS.include?(header) },
        width: first.size
      }
      unless columns[:classification] && columns[:basic]
        raise Invalid, "Line #{records.first.first}: the header needs a classification column and a basic rate column."
      end

      [ columns, records.drop(1) ]
    end

    def classification_lookup
      scope = CertifiedPayrollClassification.where(company_id: @wage_determination.company_id).to_a
      { by_code: scope.group_by { |record| record.code.downcase }, by_name: scope.group_by { |record| record.name.downcase } }
    end

    def build_row(row, cells, columns, lookup, existing, seen)
      label = cells[columns[:classification]].to_s
      row.classification_name = label
      if cells.size > columns[:width]
        return row.error = "has #{cells.size} values but the rows take #{columns[:width]}. Put an amount that contains a comma in quotes, like \"1,017.48\"."
      end
      return row.error = "has no classification." if label.empty?

      match = find_classification(label, lookup)
      return row.error = match if match.is_a?(String)

      row.classification_id = match.id
      row.classification_code = match.code
      row.classification_name = match.name
      if seen.key?(match.id)
        return row.error = "repeats #{match.name}, already on line #{seen[match.id]}."
      end

      seen[match.id] = row.line
      basic = parse_rate(cells[columns[:basic]], "basic hourly rate", required: true)
      return row.error = basic if basic.is_a?(String)

      fringe = columns[:fringe] ? parse_rate(cells[columns[:fringe]], "fringe hourly rate", required: false) : BigDecimal("0")
      return row.error = fringe if fringe.is_a?(String)

      row.basic_hourly_rate = basic
      row.fringe_hourly_rate = fringe
      before = existing[match.id]
      if before.nil?
        row.action = "add"
      elsif before.basic_hourly_rate == basic && before.fringe_hourly_rate == fringe
        row.action = "unchanged"
      else
        row.action = "update"
        row.previous_basic_hourly_rate = before.basic_hourly_rate
        row.previous_fringe_hourly_rate = before.fringe_hourly_rate
      end
    end

    # The matching classification, or the error text.
    def find_classification(label, lookup)
      key = label.downcase
      by_code = lookup[:by_code][key]&.first
      by_name = lookup[:by_name][key]&.find { |record| !record.archived? } || lookup[:by_name][key]&.first
      if by_code && by_name && by_code.id != by_name.id
        return "matches two classifications (#{by_code.code} by code and #{by_name.name} by name). Use the code of the one you mean."
      end

      found = by_code || by_name
      return "doesn't match any classification: “#{label}”. Add it on the Classifications page first, or fix the spelling." unless found
      return "uses #{found.name}, which is archived. Restore it on the Classifications page first." if found.archived?

      found
    end

    def parse_rate(raw, name, required:)
      shown = raw.to_s.strip
      if shown.empty?
        return required ? "has no #{name}." : BigDecimal("0")
      end

      shown = shown.delete_prefix("$").strip

      return "has a #{name} that isn't a dollar amount: “#{raw}”. Use a number such as 11.45." unless AMOUNT.match?(shown)

      text = shown.delete(",")
      return "has a #{name} with more than 4 decimal places: “#{raw}”." if text.include?(".") && text.split(".").last.length > 4

      value = BigDecimal(text)
      return "has a #{name} that must be more than 0." if required && value <= 0
      return "has a #{name} above #{MAX_RATE}: “#{raw}”." if value > MAX_RATE

      value
    end
  end
end
