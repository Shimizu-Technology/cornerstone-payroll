#!/usr/bin/env ruby
# frozen_string_literal: true

# Independent Worksheet 1A manifest auditor and Benjo spreadsheet generator.
# Uses Ruby stdlib only (zero dependency on Rails or GuamTaxCalculatorV2) so
# spreadsheet formulas and golden checks are genuinely independent of app code.

require "bigdecimal"
require "bigdecimal/util"
require "csv"
require "digest"
require "json"
require "optparse"

module Worksheet1aManifestAudit
  FILING_STATUSES = %w[single married head_of_household].freeze
  SCHEDULES = %w[standard step2].freeze
  FICA_FIELDS = %w[ss_wage_base ss_rate medicare_rate additional_medicare_rate additional_medicare_threshold].freeze
  ROW_FIELDS = %w[min_income max_income base_tax rate excess_threshold].freeze

  # Official 2026 standard schedules (min_income, max_income, rate) for drift check.
  OFFICIAL_2026_STANDARD = {
    "single" => [
      [ "0", "7500", "0" ], [ "7500", "19900", "0.1" ], [ "19900", "57900", "0.12" ],
      [ "57900", "113200", "0.22" ], [ "113200", "209275", "0.24" ], [ "209275", "263725", "0.32" ],
      [ "263725", "648100", "0.35" ], [ "648100", nil, "0.37" ]
    ],
    "married" => [
      [ "0", "19300", "0" ], [ "19300", "44100", "0.1" ], [ "44100", "120100", "0.12" ],
      [ "120100", "230700", "0.22" ], [ "230700", "422850", "0.24" ], [ "422850", "531750", "0.32" ],
      [ "531750", "788000", "0.35" ], [ "788000", nil, "0.37" ]
    ],
    "head_of_household" => [
      [ "0", "15550", "0" ], [ "15550", "33250", "0.1" ], [ "33250", "83000", "0.12" ],
      [ "83000", "121250", "0.22" ], [ "121250", "217300", "0.24" ], [ "217300", "271750", "0.32" ],
      [ "271750", "656150", "0.35" ], [ "656150", nil, "0.37" ]
    ]
  }.freeze

  def self.canonicalize(value)
    case value
    when Hash then value.sort.to_h.transform_values { |entry| canonicalize(entry) }
    when Array then value.map { |entry| canonicalize(entry) }
    else value
    end
  end

  def self.canonical_digest(payload)
    Digest::SHA256.hexdigest(canonicalize(payload).to_json)
  end

  def self.exact_decimal(value, scale)
    unless value.is_a?(String) && value.match?(/\A\d+(?:\.\d+)?\z/)
      raise ArgumentError, "Expected nonnegative decimal string, got #{value.inspect}"
    end

    number = BigDecimal(value)
    unless number.finite? && number < 10**10 && number == number.round(scale)
      raise ArgumentError, "Decimal #{value.inspect} exceeds scale #{scale} or bounds"
    end

    number.to_s("F")
  end

  def self.audit(manifest_bytes:, source_pdf_bytes: nil, allow_draft: false)
    manifest_sha256 = Digest::SHA256.hexdigest(manifest_bytes)
    raw = JSON.parse(manifest_bytes)
    raise ArgumentError, "schema_version must be integer 1" unless raw["schema_version"].eql?(1)

    year = raw.fetch("tax_year")
    raise ArgumentError, "tax_year must be an integer >= 2027" unless year.is_a?(Integer) && year >= 2027

    source = raw.fetch("source")
    warnings = []
    final_url_ok = source["url"].to_s.match?(%r{\Ahttps://www\.irs\.gov/(?:pub/irs-pdf/p15t\.pdf|pub/irs-prior/p15t--#{year}\.pdf)\z})
    if !allow_draft
      raise ArgumentError, "source.status must be 'final' (pass --allow-draft only for local dry runs)" unless source["status"] == "final"
      raise ArgumentError, "source.tax_year must equal #{year}" unless source["tax_year"].eql?(year)
      raise ArgumentError, "source.revision must mention #{year}" unless source["revision"].to_s.match?(/\b#{year}\b/)
      raise ArgumentError, "source.url must be an official final IRS Pub 15-T PDF URL" unless final_url_ok
      raise ArgumentError, "source.sha256 must be a 64-char lowercase hex SHA-256" unless source["sha256"].to_s.match?(/\A[0-9a-f]{64}\z/)
    elsif source["status"] != "final" || !final_url_ok
      warnings << "DRAFT/PROJECTION MODE: source is not a final IRS Pub 15-T URL/status; never use for production verification"
    end

    pdf_matched = nil
    if source_pdf_bytes
      actual_pdf_sha = Digest::SHA256.hexdigest(source_pdf_bytes)
      expected_pdf_sha = source["sha256"]
      if expected_pdf_sha && actual_pdf_sha != expected_pdf_sha
        raise ArgumentError, "Source PDF SHA-256 mismatch: expected #{expected_pdf_sha}, got #{actual_pdf_sha}"
      end
      pdf_matched = expected_pdf_sha ? (actual_pdf_sha == expected_pdf_sha) : false
    end

    fica = FICA_FIELDS.to_h do |field|
      [ field, exact_decimal(raw.fetch("fica").fetch(field), field.end_with?("_rate") ? 5 : 2) ]
    end

    raw_filings = raw.fetch("filings")
    by_status = raw_filings.to_h { |entry| [ entry.fetch("filing_status"), entry ] }
    unless raw_filings.size == FILING_STATUSES.size && by_status.keys.sort == FILING_STATUSES.sort
      raise ArgumentError, "Manifest must include single, married, and head_of_household once each"
    end

    dataset_filings = FILING_STATUSES.map do |status|
      filing = by_status.fetch(status)
      schedules = SCHEDULES.to_h do |schedule|
        rows = filing.fetch("schedules").fetch(schedule)
        [ schedule, validate_schedule!(status, schedule, rows) ]
      end
      {
        "filing_status" => status,
        "standard_deduction" => exact_decimal(filing.fetch("standard_deduction"), 2),
        "schedules" => schedules
      }
    end

    dataset = { "tax_year" => year, "fica" => fica, "filings" => dataset_filings }
    dataset_sha256 = canonical_digest(dataset)

    archived_url = "https://www.irs.gov/pub/irs-prior/p15t--#{year}.pdf"
    if source["url"] != archived_url
      warnings << "Prefer the year-specific IRS archive URL when available: #{archived_url}"
    end

    matches_2026_standard = FILING_STATUSES.all? do |status|
      filing = dataset_filings.find { |entry| entry["filing_status"] == status }
      actual = filing.dig("schedules", "standard").map do |row|
        [ BigDecimal(row["min_income"]), row["max_income"]&.to_d, BigDecimal(row["rate"]) ]
      end
      expected = OFFICIAL_2026_STANDARD.fetch(status).map { |min, max, rate| [ BigDecimal(min), max&.to_d, BigDecimal(rate) ] }
      actual == expected
    end
    if matches_2026_standard
      warnings << "Standard schedules match official 2026 bands; Worksheet1aImport will block unless ALLOW_UNCHANGED_STANDARD_SCHEDULES=1"
    end

    row_audit = []
    dataset_filings.each do |filing|
      status = filing["filing_status"]
      SCHEDULES.each do |schedule|
        cumulative = BigDecimal("0")
        filing["schedules"][schedule].each_with_index do |row, idx|
          min_a = BigDecimal(row["min_income"])
          max_b = row["max_income"] ? BigDecimal(row["max_income"]) : nil
          base_c = BigDecimal(row["base_tax"])
          rate_d = BigDecimal(row["rate"])
          excess_e = BigDecimal(row["excess_threshold"])
          base_delta = (base_c - cumulative).round(2)
          excess_delta = (excess_e - min_a).round(2)
          loc = "#{status} #{schedule} row #{row['order']}"
          warnings << "#{loc}: excess threshold differs from lower bound (#{excess_e.to_s('F')} vs #{min_a.to_s('F')})" if excess_delta != 0
          warnings << "#{loc}: base tax differs from cumulative sum by more than $1 (#{base_c.to_s('F')} vs #{cumulative.round(2).to_s('F')})" if base_delta.abs > 1

          prior = (OFFICIAL_2026_STANDARD.fetch(status)[idx] if schedule == "standard" && idx < OFFICIAL_2026_STANDARD.fetch(status).size)
          matches_prior =
            if prior
              BigDecimal(prior[0]) == min_a &&
                (prior[1].nil? ? max_b.nil? : (!max_b.nil? && BigDecimal(prior[1]) == max_b)) &&
                BigDecimal(prior[2]) == rate_d
            end

          row_audit << {
            filing_status: status,
            schedule: schedule,
            order: row["order"],
            standard_deduction: schedule == "standard" ? filing["standard_deduction"] : "0",
            min_income_a: min_a.to_s("F"),
            max_income_b: max_b ? max_b.to_s("F") : "",
            base_tax_c: base_c.to_s("F"),
            rate_d: rate_d.to_s("F"),
            excess_threshold_e: excess_e.to_s("F"),
            expected_cumulative_c: cumulative.round(2).to_s("F"),
            base_tax_delta: base_delta.to_s("F"),
            excess_delta: excess_delta.to_s("F"),
            same_as_2026_standard: matches_prior,
            pdf_pages: Array(source["pages"]).join(", ")
          }

          cumulative += (max_b - min_a) * rate_d if max_b
        end
      end
    end

    {
      tax_year: year,
      source: source,
      source_pdf_matched: pdf_matched,
      manifest_sha256: manifest_sha256,
      dataset_sha256: dataset_sha256,
      fica: fica,
      adjustments: dataset_filings.to_h { |f| [ f["filing_status"], f["standard_deduction"] ] },
      row_counts: dataset_filings.to_h { |f| [ f["filing_status"], f["schedules"].transform_values(&:size) ] },
      matches_2026_standard: matches_2026_standard,
      warnings: warnings,
      dataset: dataset,
      row_audit: row_audit
    }
  end

  def self.validate_schedule!(status, schedule, rows)
    raise ArgumentError, "#{status} #{schedule}: expected non-empty array" unless rows.is_a?(Array) && rows.size.between?(1, 100)

    parsed = rows.each_with_index.map do |row, index|
      raise ArgumentError, "#{status} #{schedule}: row order mismatch at #{index + 1}" unless row["order"].eql?(index + 1)

      ROW_FIELDS.to_h do |field|
        value = row.fetch(field)
        [ field, (field == "max_income" && value.nil?) ? nil : exact_decimal(value, field == "rate" ? 5 : 2) ]
      end.merge("order" => row.fetch("order"))
    end

    raise ArgumentError, "#{status} #{schedule}: first row must start at 0" unless BigDecimal(parsed.first["min_income"]) == 0
    raise ArgumentError, "#{status} #{schedule}: last row max_income must be null" unless parsed.last["max_income"].nil?

    parsed.each_cons(2).with_index(1) do |(left, right), idx|
      raise ArgumentError, "#{status} #{schedule} row #{idx}: gap/overlap between #{left['max_income']} and #{right['min_income']}" unless BigDecimal(left["max_income"]) == BigDecimal(right["min_income"])
    end

    parsed
  end

  def self.write_rows_csv(path, result)
    CSV.open(path, "w") do |csv|
      csv << %w[
        filing_status schedule order line_1g_adjustment
        min_income_A max_income_B base_tax_C rate_D excess_threshold_E
        expected_cumulative_C base_tax_delta excess_delta
        same_as_2026_standard pdf_pages benjo_pdf_verified benjo_notes
      ]
      result.fetch(:row_audit).each do |row|
        csv << [
          row[:filing_status], row[:schedule], row[:order], row[:standard_deduction],
          row[:min_income_a], row[:max_income_b], row[:base_tax_c], row[:rate_d], row[:excess_threshold_e],
          row[:expected_cumulative_c], row[:base_tax_delta], row[:excess_delta],
          row[:same_as_2026_standard].nil? ? "" : row[:same_as_2026_standard].to_s,
          row[:pdf_pages], "", ""
        ]
      end
    end
  end

  def self.evaluate_case(dataset, input)
    status = input.fetch("filing_status")
    periods = Integer(input.fetch("periods").to_s, 10)
    checked = input.fetch("checked") == true
    wages = BigDecimal(input.fetch("wages").to_s)
    credit = BigDecimal(input.fetch("credit").to_s)
    other_income = BigDecimal(input.fetch("other_income").to_s)
    deductions = BigDecimal(input.fetch("deductions").to_s)
    extra = BigDecimal(input.fetch("extra").to_s)

    filing = dataset.fetch("filings").find { |entry| entry["filing_status"] == status }
    schedule = checked ? "step2" : "standard"
    adjustment = checked ? BigDecimal("0") : BigDecimal(filing.fetch("standard_deduction"))
    adjusted = [ wages * periods + other_income - deductions - adjustment, BigDecimal("0") ].max
    rows = filing.fetch("schedules").fetch(schedule)
    band = rows.find do |row|
      adjusted >= BigDecimal(row["min_income"]) &&
        (row["max_income"].nil? || adjusted < BigDecimal(row["max_income"]))
    end
    raise ArgumentError, "No bracket covers adjusted wages #{adjusted.to_s('F')} for #{status}/#{schedule}" unless band

    base_c = BigDecimal(band["base_tax"])
    rate_d = BigDecimal(band["rate"])
    excess_e = BigDecimal(band["excess_threshold"])
    tentative_annual = base_c + rate_d * (adjusted - excess_e)
    base_period = [ tentative_annual - credit, BigDecimal("0") ].max.div(periods, 32).round(2, BigDecimal::ROUND_HALF_UP)
    total_period = (base_period + extra).round(2, BigDecimal::ROUND_HALF_UP)

    {
      case_number: input["case"],
      filing_status: status,
      periods: periods,
      step2_checked: checked,
      period_wages: wages.to_s("F"),
      step3_credit: credit.to_s("F"),
      step4a_other_income: other_income.to_s("F"),
      step4b_deductions: deductions.to_s("F"),
      step4c_extra: extra.to_s("F"),
      line_1g_adjustment: adjustment.to_s("F"),
      matched_row_order: band["order"],
      band_min_a: band["min_income"],
      band_max_b: band["max_income"] || "",
      band_base_c: base_c.to_s("F"),
      band_rate_d: rate_d.to_s("F"),
      band_excess_e: excess_e.to_s("F"),
      adjusted_annual_wages: adjusted.round(2, BigDecimal::ROUND_HALF_UP).to_s("F"),
      tentative_annual_tax: tentative_annual.round(2, BigDecimal::ROUND_HALF_UP).to_s("F"),
      base_period_withholding: base_period.to_s("F"),
      total_period_withholding: total_period.to_s("F")
    }
  end

  def self.write_golden_csv(path, dataset, cases)
    CSV.open(path, "w") do |csv|
      csv << %w[
        case filing_status periods step2_checked period_wages step3_credit
        step4a_other_income step4b_deductions step4c_extra line_1g_adjustment
        matched_row_order band_base_C band_rate_D band_excess_E
        formula_adjusted_X formula_tentative_T formula_total_withholding
        independent_adjusted_X independent_tentative_T independent_total_withholding
        cornerstone_observed_withholding diff_vs_cornerstone benjo_checked
      ]
      cases.each_with_index do |input, index|
        row_num = index + 2
        ev = evaluate_case(dataset, input)
        # Columns: C=periods, E=period_wages, F=step3_credit, G=step4a, H=step4b, I=step4c,
        # J=line_1g_adjustment, L=band_base_C, M=band_rate_D, N=band_excess_E,
        # O=formula_adjusted_X, P=formula_tentative_T, Q=formula_total_withholding,
        # U=cornerstone_observed_withholding
        formula_x = "=MAX(0,E#{row_num}*C#{row_num}+G#{row_num}-H#{row_num}-J#{row_num})"
        formula_t = "=L#{row_num}+M#{row_num}*(O#{row_num}-N#{row_num})"
        formula_w = "=ROUND(MAX(0,(P#{row_num}-F#{row_num})/C#{row_num}),2)+I#{row_num}"
        formula_diff = "=IF(U#{row_num}=\"\",\"\",ROUND(U#{row_num}-Q#{row_num},2))"

        csv << [
          ev[:case_number], ev[:filing_status], ev[:periods], ev[:step2_checked],
          ev[:period_wages], ev[:step3_credit], ev[:step4a_other_income], ev[:step4b_deductions],
          ev[:step4c_extra], ev[:line_1g_adjustment], ev[:matched_row_order],
          ev[:band_base_c], ev[:band_rate_d], ev[:band_excess_e],
          formula_x, formula_t, formula_w,
          ev[:adjusted_annual_wages], ev[:tentative_annual_tax], ev[:total_period_withholding],
          "", formula_diff, ""
        ]
      end
    end
  end
end

if $PROGRAM_NAME == __FILE__
  options = { allow_draft: false }
  OptionParser.new do |opts|
    opts.banner = "Usage: ruby scripts/tax/audit_worksheet_1a_manifest.rb --manifest PATH [options]"
    opts.on("--manifest PATH", "Path to Worksheet 1A manifest JSON (required)") { |v| options[:manifest] = v }
    opts.on("--source-pdf PATH", "Path to IRS Pub 15-T PDF to verify SHA-256") { |v| options[:source_pdf] = v }
    opts.on("--rows-csv PATH", "Write Benjo 48-row PDF audit CSV") { |v| options[:rows_csv] = v }
    opts.on("--golden-csv PATH", "Write Benjo 30-case independent formula CSV") { |v| options[:golden_csv] = v }
    opts.on("--cases PATH", "Path to golden case inputs JSON (default: projected_2027_golden.json)") { |v| options[:cases] = v }
    opts.on("--allow-draft", "Allow draft/projection sources for local dry runs ONLY") { options[:allow_draft] = true }
  end.parse!

  abort("ERROR: --manifest is required") unless options[:manifest]

  manifest_bytes = File.binread(options[:manifest])
  pdf_bytes = options[:source_pdf] ? File.binread(options[:source_pdf]) : nil
  result = Worksheet1aManifestAudit.audit(
    manifest_bytes: manifest_bytes,
    source_pdf_bytes: pdf_bytes,
    allow_draft: options[:allow_draft]
  )

  if options[:rows_csv]
    Worksheet1aManifestAudit.write_rows_csv(options[:rows_csv], result)
  end

  if options[:golden_csv]
    default_cases = File.expand_path("../../api/spec/fixtures/worksheet_1a/projected_2027_golden.json", __dir__)
    cases_path = options[:cases] || default_cases
    cases = JSON.parse(File.read(cases_path))
    Worksheet1aManifestAudit.write_golden_csv(options[:golden_csv], result.fetch(:dataset), cases)
  end

  summary = result.slice(
    :tax_year, :source, :source_pdf_matched, :manifest_sha256, :dataset_sha256,
    :fica, :adjustments, :row_counts, :matches_2026_standard, :warnings
  )
  puts JSON.pretty_generate(summary)
end
