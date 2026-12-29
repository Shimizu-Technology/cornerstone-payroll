# frozen_string_literal: true

require "pdf/reader"

module EmployeeDocuments
  # Use the issued statement for legacy revisions. Live payroll cannot tell us
  # what appeared in an earlier revision, especially its YTD columns.
  module PrintedFigures
    class Unreadable < StandardError; end

    SECTIONS = [ "EARNINGS", "DEDUCTIONS", "SUMMARY", "NON-TAXABLE ADDITIONS",
      "EMPLOYER CONTRIBUTIONS", "YEAR-TO-DATE SUMMARY" ].freeze
    AMOUNT = /-?\$[\d,]+\.\d{2}(?:\/yr)?/
    VALUES = /\s+((?:—|-?[\d,]+\.\d{2}|#{AMOUNT})(?:\s+(?:—|-?[\d,]+\.\d{2}|#{AMOUNT}))*)\z/

    module_function

    # The earnings table heading a contractor statement prints when no line
    # was paid by the hour: it has no Hours column.
    NO_HOURS_HEADING = %w[Description Rate Current YTD].freeze

    # older: the same figures as a stub posted before contractor statements
    # dropped their Hours column would have read them (an Hours "—" cell on
    # every earnings line). Only set for such a statement, and never stored:
    # it lets a posted stub with that column still match the same money.
    Digests = Data.define(:full, :current, :older) do
      def initialize(full:, current:, older: nil)
        super
      end

      def attributes
        { printed_figures_sha256: full, current_figures_sha256: current }
      end

      def same_current?(previous)
        [ current, older&.current ].include?(previous.current)
      end

      def same_full?(previous)
        [ full, older&.full ].include?(previous.full)
      end
    end

    def for_document(document)
      if document.printed_figures_sha256 && document.current_figures_sha256
        return Digests.new(full: document.printed_figures_sha256, current: document.current_figures_sha256)
      end

      bytes = R2StorageService.new.download(document.storage_key)
      raise Unreadable unless bytes && Digest::SHA256.hexdigest(bytes) == document.sha256

      digest(bytes)
    end

    def digest(bytes)
      section = nil
      no_hours_column = false
      figures = Hash.new { |hash, key| hash[key] = [] }
      pdf = PDF::Reader.new(StringIO.new(bytes))
      pdf.pages.each do |page|
        rows(page).each do |line|
          # The current summary starts with a two-cell table heading.
          if line.match?(/\ASUMMARY\s+Current\z/)
            section = "SUMMARY"
          elsif SECTIONS.include?(line)
            section = line
          elsif section == "EARNINGS" && line.split == NO_HOURS_HEADING
            no_hours_column = true
          elsif section && (values = line[VALUES, 1]) && values.match?(AMOUNT)
            figures[section] << values.split.map { |value| value.delete(",") }
          end
        end
      end
      raise Unreadable unless %w[EARNINGS SUMMARY].all? { |heading| figures[heading].any? }

      digests(figures, older: (digests(with_hours_column(figures)) if no_hours_column))
    # PDF::Reader::Error is a helper class, not one of these errors' parents.
    rescue PDF::Reader::MalformedPDFError, PDF::Reader::UnsupportedFeatureError, PDF::Reader::InvalidPageError, ArgumentError => error
      raise Unreadable, error.class.name
    end

    def digests(figures, older: nil)
      current = figures.except("YEAR-TO-DATE SUMMARY").filter_map do |heading, entries|
        values = if heading == "SUMMARY"
          entries
        else
          # The last cell is YTD. Ignore rows that exist solely to display
          # earlier pay, while retaining rows with current hours or amounts.
          entries.map { |entry| entry.size == 1 ? entry : entry[0...-1] }.select do |entry|
            entry.any? { |value| value.delete("$").to_d.nonzero? }
          end
        end
        [ heading, values ] if values.any?
      end
      Digests.new(full: Digest::SHA256.hexdigest(figures.sort.to_json),
        current: Digest::SHA256.hexdigest(current.sort.to_json), older: older)
    end

    # Earnings as the five-column table printed them: each line ends in rate,
    # current and YTD (every cell filled), and gets its "—" Hours cell back just
    # before the rate. A label ending in a number or a dash ("Phase 1.00") adds
    # cells in front, which stay where they are. The gross total row leaves
    # Hours and Rate blank (two cells), so it reads the same either way.
    def with_hours_column(figures)
      figures.merge("EARNINGS" => figures["EARNINGS"].map { |entry| entry.size >= 3 ? [ *entry[0...-3], "—", *entry.last(3) ] : entry })
    end

    def rows(page)
      # Group glyphs by baseline, excluding oversized watermarks. Page#text
      # uses a grid whose spacing can collapse adjacent table rows. The glyphs
      # are 2.15.1's (no space glyphs), which stored digests were taken from.
      PdfText.glyphs(page).select { |run| run.font_size < 20 }
        .group_by { |run| run.y.round }.sort_by { |y, _| -y }.map do |_, row|
        line = +""
        previous = nil
        row.sort_by(&:x).each do |run|
          line << " " if previous && run.x - (previous.x + previous.width) > run.font_size * 0.2
          line << run.text
          previous = run
        end
        line.strip
      end
    end
  end
end
