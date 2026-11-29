# frozen_string_literal: true

require "rails_helper"

RSpec.describe PayrollImport::RevelPdfParser do
  let(:rows) do
    [
      { name: "Example, Avery", regular_hours: 40.0, regular_pay: 800.0 },
      { name: "Fixture, Casey R.", regular_hours: 32.5, regular_pay: 650.0 },
      {
        name: "Boundary-Safe, Jordan",
        regular_hours: 40.0,
        regular_pay: 1_000.0,
        overtime_hours: 4.0,
        overtime_pay: 150.0
      }
    ]
  end
  let(:fixture_pdf) { build_revel_pdf(rows) }
  let(:parser) { described_class.new(fixture_pdf) }

  describe ".parse" do
    it "rejects a missing file" do
      expect { described_class.parse("/tmp/nonexistent_abc123.pdf") }
        .to raise_error(ArgumentError, /File not found/)
    end

    it "rejects a non-PDF extension" do
      file = Tempfile.new([ "revel-wrong-extension", ".txt" ])
      file.write("not a PDF")
      file.close

      expect { described_class.parse(file.path) }.to raise_error(ArgumentError, /not a PDF/)
    ensure
      file&.unlink
    end

    it "rejects another payroll report before interpreting its numbers as Revel hours" do
      pdf = build_revel_pdf(rows, header: "Employee Payroll register Hours Pay")
      expect { described_class.parse(pdf) }.to raise_error(ArgumentError, /couldn’t find the Revel payroll table/)
    end

    it "parses a deidentified, production-shaped PDF through PDF::Reader" do
      records = described_class.parse(fixture_pdf)

      expect(records.map { |record| record[:employee_name] })
        .to eq([ "Example, Avery", "Fixture, Casey R.", "Boundary-Safe, Jordan" ])
      expect(records.sum { |record| record[:total_hours] }).to eq(116.5)
      expect(records.sum { |record| record[:total_pay] }).to eq(2_600.0)
      expect(records.last).to include(
        regular_hours: 40.0,
        overtime_hours: 4.0,
        regular_pay: 1_000.0,
        overtime_pay: 150.0,
        total_hours: 44.0,
        total_pay: 1_150.0
      )
    end

    it "reads the pay period from Revel's real filename" do
      path = build_revel_pdf([ { name: "Example, Avery", regular_hours: 40, overtime_hours: 0, regular_pay: 600 } ])

      result = described_class.parse_with_metadata(path, source_name: "payroll_2026-10-19_00-00_to_2026-11-01_23-59.pdf")

      expect(result.dig(:metadata, :period)).to eq(start_date: "2026-10-19", end_date: "2026-11-01")
    end

    it "reads Revel's US report dates as month/day" do
      parser = described_class.allocate

      expect(parser.send(:detect_period, "From 10/19/2026 12:00 AM To 11/01/2026 11:59 PM", "report.pdf"))
        .to eq(start_date: "2026-10-19", end_date: "2026-11-01")
      expect(parser.send(:detect_period, "From 11/02/26 12:00 AM To 11/15/26 11:59 PM", "report.pdf"))
        .to eq(start_date: "2026-11-02", end_date: "2026-11-15")
    end

    it "returns the complete downstream import shape with numeric, plausible values" do
      required_keys = %i[
        employee_name regular_hours overtime_hours regular_pay overtime_pay
        doubletime_hours total_hours total_pay hourly_rate
      ]

      described_class.parse(fixture_pdf).each do |record|
        expect(record.keys).to include(*required_keys)
        expect(record[:total_hours]).to be_a(Numeric)
        expect(record[:doubletime_hours]).to be_a(BigDecimal).and eq(BigDecimal("0.00"))
        expect(record[:total_pay]).to be_a(Numeric)
        expect(record[:total_hours]).to be_between(0, 200)
        expect(record[:total_pay]).to be >= 0
      end
    end
  end

  describe "older PDF layouts" do
    let(:finch) { { name: "Finch, Avery", regular_hours: 40, regular_pay: 0 } }

    it "keeps hours when the pay columns contain dashes" do
      pdf = build_revel_pdf([ finch ]) do |row|
        row[:name].ljust(40) + "- - - 40.00 - - - - - 40.00 - -"
      end
      row = described_class.parse(pdf).sole
      expect(row).to include(regular_hours: 40.0, overtime_hours: 0.0, total_hours: 40.0, regular_pay: 0.0)
      expect(PayrollImport::RevelHoursValidation.errors(row)).to be_empty
    end

    it "reads overtime when the Role column is absent" do
      pdf = build_revel_pdf([ finch ], header: RevelPdfFixtureHelper::REVEL_HEADER.sub("Role".ljust(20), "")) do |row|
        row[:name].ljust(40) + "- - 40.00 2.25 - 600.00 50.62 - 42.25 650.62 -"
      end
      row = described_class.parse(pdf).sole
      expect(row).to include(regular_hours: 40.0, overtime_hours: 2.25, doubletime_hours: 0.to_d, total_hours: 42.25)
      expect(PayrollImport::RevelHoursValidation.errors(row)).to be_empty
    end

    it "keeps a shifted row for manual entry and refuses to infer double-time" do
      pdf = build_revel_pdf([ finch ]) do |row|
        row[:name].ljust(40) + "- - 12.00 40.00 2.25 600.00 50.62 - 42.25 650.62 -"
      end
      row = described_class.parse(pdf).sole
      expect(row).to eq(employee_name: "Finch, Avery", unreadable_hours: true)
      expect(PayrollImport::RevelHoursValidation.errors(row).sole).to include(code: "revel_hours_unreadable", message: include("enter the hours by hand"))
    end

    it "still distinguishes confirmed double-time" do
      pdf = build_revel_pdf([ finch.merge(doubletime_hours: 2.25, doubletime_pay: 67.50) ])
      row = described_class.parse(pdf).sole
      expect(row[:doubletime_hours]).to eq(BigDecimal("2.25"))
      expect(PayrollImport::RevelHoursValidation.errors(row).sole).to include(code: "doubletime_not_supported")
    end
  end

  describe "name normalization and multiline extraction" do
    {
      "Example, Avery" => "Example, Avery",
      "Example," => "Example",
      "Fixture, Casey R." => "Fixture, Casey R.",
      "Young  Paul" => "Young Paul"
    }.each do |input, expected|
      it "normalizes #{input.inspect}" do
        expect(parser.send(:normalize_name, input)).to eq(expected)
      end
    end

    it "merges a last-name line with a following first-name payroll row" do
      data_row = revel_row(name: "Avery", regular_hours: 40, regular_pay: 800)
      lines = [ RevelPdfFixtureHelper::REVEL_HEADER, "Example,", data_row, "Totals 40.00 800.00" ]

      employee_lines = parser.send(:find_employee_lines, lines, 0)
      records = parser.send(:parse_employee_lines, employee_lines, has_role: true)

      expect(records.one?).to be(true)
      expect(records.first).to include(employee_name: "Example, Avery", total_hours: 40.0, total_pay: 800.0)
    end
  end

  describe "deidentified corpus regression" do
    let(:corpora) do
      [
        [
          { name: "Alpha, Ana", regular_hours: 40.0, regular_pay: 720.0 },
          { name: "Beta, Ben", regular_hours: 38.0, regular_pay: 760.0 }
        ],
        [
          { name: "Gamma, Gia", regular_hours: 40.0, regular_pay: 1_000.0, overtime_hours: 6.0, overtime_pay: 225.0 },
          { name: "Delta, Dev", regular_hours: 20.0, regular_pay: 500.0 },
          { name: "Epsilon, Eli", regular_hours: 0.0, regular_pay: 0.0, overtime_hours: 8.0, overtime_pay: 300.0 }
        ],
        [
          { name: "Zeta, Zoe", regular_hours: 80.0, regular_pay: 1_600.0 },
          { name: "Eta, Evan", regular_hours: 41.5, regular_pay: 1_037.5 }
        ]
      ]
    end

    it "parses every generated report with exact counts, totals, and no blank or outlier rows" do
      corpora.each do |corpus|
        records = described_class.parse(build_revel_pdf(corpus))

        expect(records.length).to eq(corpus.length)
        expect(records.sum { |record| record[:total_hours] })
          .to eq(corpus.sum { |row| row.fetch(:total_hours, row.fetch(:regular_hours) + row.fetch(:overtime_hours, 0.0)) })
        expect(records.sum { |record| record[:total_pay] })
          .to eq(corpus.sum { |row| row.fetch(:total_pay, row.fetch(:regular_pay) + row.fetch(:overtime_pay, 0.0)) })
        expect(records).to all(satisfy { |record| record[:employee_name].present? && record[:total_hours] <= 200 })
      end
    end
  end
end
