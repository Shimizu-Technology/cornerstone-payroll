#!/usr/bin/env ruby
# frozen_string_literal: true

# Day-of IRS Publication 15-T final-edition checker and diff script.
# Downloads the final IRS Pub 15-T PDF (or inspects a local --pdf copy),
# checks that it is the final target-year edition (no draft marks, right year),
# extracts Worksheet 1A line 1g and all 48 Annual Percentage Method table rows,
# and diffs them against the prepared draft manifest.
#
# Uses Ruby stdlib + `pdftotext` + `curl` only (no Rails dependency).

require "bigdecimal"
require "bigdecimal/util"
require "digest"
require "fileutils"
require "json"
require "open3"
require "optparse"

module Pub15tFinalDiff
  FILING_STATUSES = %w[married single head_of_household].freeze
  SCHEDULES = %w[standard step2].freeze
  ROW_FIELDS = %w[min_income max_income base_tax rate excess_threshold].freeze
  SECTION_HEADERS = {
    "married" => /\bMarried Filing Jointly\b/i,
    "single" => /\bSingle or Married Filing Separately\b/i,
    "head_of_household" => /\bHead of Household\b/i
  }.freeze
  DRAFT_PATTERN = /\bDRAFT\b|NOT FOR FILING|EARLY RELEASE|DO NOT USE|USE ONLY DRAFT/i
  TOKEN_PATTERN = /\$[\d,]+(?:\.\d+)?|\d+(?:\.\d+)?%/

  def self.final_url_for?(url, tax_year)
    url.to_s.match?(%r{\Ahttps://www\.irs\.gov/(?:pub/irs-pdf/p15t\.pdf|pub/irs-prior/p15t--#{tax_year}\.pdf)\z})
  end

  def self.candidate_urls(tax_year)
    [
      "https://www.irs.gov/pub/irs-prior/p15t--#{tax_year}.pdf",
      "https://www.irs.gov/pub/irs-pdf/p15t.pdf"
    ]
  end

  def self.download_pdf(urls:, destination:)
    FileUtils.mkdir_p(File.dirname(destination))
    errors = []

    urls.each do |url|
      temp = "#{destination}.tmp.#{Process.pid}"
      stdout, stderr, status = Open3.capture3("curl", "-fsSL", "-o", temp, url)
      if status.success? && File.exist?(temp) && File.size(temp).positive?
        File.rename(temp, destination)
        return url
      end
      FileUtils.rm_f(temp)
      errors << "#{url}: #{stderr.strip.empty? ? stdout.strip : stderr.strip}"
    end

    raise "Failed to download Pub 15-T PDF from candidate URLs:\n  #{errors.join("\n  ")}"
  end

  def self.extract_pdf_pages(pdf_path, max_page: 20)
    stdout, stderr, status = Open3.capture3("pdftotext", "-enc", "UTF-8", "-layout", "-f", "1", "-l", max_page.to_s, pdf_path, "-")
    raise "pdftotext failed: #{stderr.strip}" unless status.success?

    stdout.force_encoding(Encoding::UTF_8).scrub.split("\f", -1)
  end

  def self.parse_money_token(token)
    cleaned = token.delete("$,")
    decimal = BigDecimal(cleaned)
    if decimal == decimal.to_i
      decimal.to_i.to_s
    else
      format("%.2f", decimal)
    end
  end

  def self.parse_rate_token(token)
    pct = BigDecimal(token.delete("%"))
    rate = pct / BigDecimal("100")
    return "0" if rate.zero?

    formatted = rate.to_s("F")
    formatted = "#{formatted}0" if formatted.match?(/\A0\.\d\z/)
    formatted
  end

  def self.parse_side_tokens(tokens, order:)
    case tokens.size
    when 5
      {
        "order" => order,
        "min_income" => parse_money_token(tokens[0]),
        "max_income" => parse_money_token(tokens[1]),
        "base_tax" => parse_money_token(tokens[2]),
        "rate" => parse_rate_token(tokens[3]),
        "excess_threshold" => parse_money_token(tokens[4])
      }
    when 4
      {
        "order" => order,
        "min_income" => parse_money_token(tokens[0]),
        "max_income" => nil,
        "base_tax" => parse_money_token(tokens[1]),
        "rate" => parse_rate_token(tokens[2]),
        "excess_threshold" => parse_money_token(tokens[3])
      }
    else
      raise ArgumentError, "Unexpected token count (#{tokens.size}) in table row: #{tokens.inspect}"
    end
  end

  def self.extract_printed_page_number(page_text)
    footer = page_text.lines.reverse.find { |line| line.match?(/Publication 15-T/i) }
    return nil unless footer

    match = footer.match(/^\s*(\d+)\s+Publication 15-T/i) || footer.match(/Publication 15-T[^\n]*?\s(\d+)\s*$/i)
    match ? match[1].to_i : nil
  end

  def self.parse_cover(pages)
    cover_index = pages.index { |text| text.match?(/Publication 15-T/i) && text.match?(/For use in\s+\d{4}/i) }
    raise ArgumentError, "Could not locate Publication 15-T cover page in first #{pages.size} PDF pages" unless cover_index

    cover_text = pages[cover_index]
    year_match = cover_text.match(/For use in\s+(\d{4})/i)
    date_match = cover_text.match(/([A-Z][a-z]{2,8}\s+\d{1,2},\s+\d{4}|[A-Z][a-z]{2,8}\s+\d{4})\s+Department of the Treasury/)

    prelim_text = pages[0..cover_index].join("\n")
    draft_hits = prelim_text.scan(DRAFT_PATTERN).map(&:upcase).uniq

    {
      pdf_page: cover_index + 1,
      cover_year: year_match ? year_match[1].to_i : nil,
      cover_date: date_match ? date_match[1].strip : nil,
      draft_markers: draft_hits
    }
  end

  def self.parse_worksheet_1a(pages)
    ws_index = pages.index { |text| text.include?("Worksheet 1A.") && text.include?("Adjusted Annual Wage Amount") }
    raise ArgumentError, "Could not locate Worksheet 1A page in first #{pages.size} PDF pages" unless ws_index

    text = pages[ws_index]
    line_1g = text.match(/1g\b.*?\$([\d,]+(?:\.\d+)?)\s+if\s+the\s+taxpayer.*?married\s+filing\s+jointly\s+or\s+\$([\d,]+(?:\.\d+)?)\s+otherwise/im)
    raise ArgumentError, "Could not parse Worksheet 1A line 1g adjustments on PDF page #{ws_index + 1}" unless line_1g

    mfj = parse_money_token(line_1g[1])
    other = parse_money_token(line_1g[2])

    {
      pdf_page: ws_index + 1,
      printed_page: extract_printed_page_number(text),
      draft_markers: text.scan(DRAFT_PATTERN).map(&:upcase).uniq,
      line_1g: {
        "married" => mfj,
        "single" => other,
        "head_of_household" => other
      }
    }
  end

  def self.parse_percentage_tables(pages)
    table_index = pages.index do |text|
      text.match?(/Percentage Method Tables for Automated Payroll Systems/i) &&
        text.include?("STANDARD Withholding Rate Schedules") &&
        text.match?(/Step 2,\s*Checkbox/i)
    end
    raise ArgumentError, "Could not locate Automated Percentage Method tables page in first #{pages.size} PDF pages" unless table_index

    text = pages[table_index]
    header_year_match = text.match(/(\d{4})\s+Percentage Method Tables for Automated Payroll Systems/i)
    schedules_by_status = FILING_STATUSES.to_h { |status| [ status, { "standard" => [], "step2" => [] } ] }
    current_status = nil

    text.each_line do |line|
      matched_header = SECTION_HEADERS.find { |_status, pattern| line.match?(pattern) }
      if matched_header
        current_status = matched_header.first
        next
      end
      next unless current_status

      tokens = line.scan(TOKEN_PATTERN)
      next if tokens.empty?

      unless [ 8, 10 ].include?(tokens.size)
        raise ArgumentError, "Unexpected token count (#{tokens.size}) in #{current_status} table line: #{line.strip.inspect}"
      end

      half = tokens.size / 2
      order = schedules_by_status[current_status]["standard"].size + 1
      schedules_by_status[current_status]["standard"] << parse_side_tokens(tokens[0...half], order: order)
      schedules_by_status[current_status]["step2"] << parse_side_tokens(tokens[half..], order: order)
    end

    FILING_STATUSES.each do |status|
      SCHEDULES.each do |schedule|
        if schedules_by_status[status][schedule].empty?
          raise ArgumentError, "Parsed zero rows for #{status} #{schedule} on PDF page #{table_index + 1}"
        end
      end
    end

    {
      pdf_page: table_index + 1,
      printed_page: extract_printed_page_number(text),
      table_year: header_year_match ? header_year_match[1].to_i : nil,
      draft_markers: text.scan(DRAFT_PATTERN).map(&:upcase).uniq,
      schedules: schedules_by_status
    }
  end

  def self.extract_from_pages(pages, target_year:)
    cover = parse_cover(pages)
    worksheet = parse_worksheet_1a(pages)
    tables = parse_percentage_tables(pages)
    all_draft_markers = (cover[:draft_markers] + worksheet[:draft_markers] + tables[:draft_markers]).uniq

    printed_pages = [ worksheet[:printed_page], tables[:printed_page] ].compact.uniq.sort
    revision_parts = [ "IRS Publication 15-T (For use in #{cover[:cover_year]})" ]
    revision_parts << cover[:cover_date] if cover[:cover_date]
    revision_parts << "Early Release Draft" unless all_draft_markers.empty?

    {
      target_year: target_year,
      cover_year: cover[:cover_year],
      cover_date: cover[:cover_date],
      table_year: tables[:table_year],
      draft_markers: all_draft_markers,
      is_draft: !all_draft_markers.empty?,
      year_matches: cover[:cover_year] == target_year && tables[:table_year] == target_year,
      is_final: all_draft_markers.empty? && cover[:cover_year] == target_year && tables[:table_year] == target_year,
      revision: revision_parts.join(", "),
      pdf_pages: { worksheet_1a: worksheet[:pdf_page], tables: tables[:pdf_page] },
      printed_pages: printed_pages,
      line_1g: worksheet[:line_1g],
      schedules: tables[:schedules]
    }
  end

  def self.decimal_equal?(left, right)
    return left.nil? && right.nil? if left.nil? || right.nil?

    BigDecimal(left.to_s) == BigDecimal(right.to_s)
  end

  def self.diff_against_manifest(manifest, extracted)
    by_status = manifest.fetch("filings").to_h { |entry| [ entry.fetch("filing_status"), entry ] }
    diffs = []

    FILING_STATUSES.each do |status|
      draft_filing = by_status.fetch(status)
      draft_1g = draft_filing.fetch("standard_deduction")
      pdf_1g = extracted.fetch(:line_1g).fetch(status)
      unless decimal_equal?(draft_1g, pdf_1g)
        diffs << {
          type: "line_1g",
          filing_status: status,
          draft: draft_1g,
          pdf: pdf_1g
        }
      end

      SCHEDULES.each do |schedule|
        draft_rows = draft_filing.fetch("schedules").fetch(schedule)
        pdf_rows = extracted.fetch(:schedules).fetch(status).fetch(schedule)

        if draft_rows.size != pdf_rows.size
          diffs << {
            type: "row_count",
            filing_status: status,
            schedule: schedule,
            draft: draft_rows.size,
            pdf: pdf_rows.size
          }
        end

        [ draft_rows.size, pdf_rows.size ].max.times do |idx|
          draft_row = draft_rows[idx]
          pdf_row = pdf_rows[idx]
          if draft_row.nil? || pdf_row.nil?
            diffs << {
              type: "row_presence",
              filing_status: status,
              schedule: schedule,
              order: idx + 1,
              draft: draft_row,
              pdf: pdf_row
            }
            next
          end

          ROW_FIELDS.each do |field|
            next if decimal_equal?(draft_row[field], pdf_row[field])

            diffs << {
              type: "cell",
              filing_status: status,
              schedule: schedule,
              order: idx + 1,
              field: field,
              draft: draft_row[field],
              pdf: pdf_row[field]
            }
          end
        end
      end
    end

    diffs
  end

  def self.build_final_manifest(draft_manifest, extracted, url:, sha256:)
    year = extracted.fetch(:target_year)
    raise ArgumentError, "Refusing to write final manifest: PDF has draft markers (#{extracted[:draft_markers].join(', ')})" if extracted[:is_draft]
    raise ArgumentError, "Refusing to write final manifest: PDF year mismatch (cover=#{extracted[:cover_year]}, tables=#{extracted[:table_year]}, expected=#{year})" unless extracted[:year_matches]
    raise ArgumentError, "Refusing to write final manifest: URL is not an official final IRS Pub 15-T PDF URL (#{url.inspect})" unless final_url_for?(url, year)
    raise ArgumentError, "Refusing to write final manifest: missing printed page numbers" if extracted[:printed_pages].empty?

    final = JSON.parse(JSON.generate(draft_manifest))
    final["tax_year"] = year
    final["source"] = {
      "status" => "final",
      "tax_year" => year,
      "revision" => extracted.fetch(:revision),
      "url" => url,
      "pages" => extracted.fetch(:printed_pages),
      "sha256" => sha256
    }
    final["filings"] = final.fetch("filings").map do |filing|
      status = filing.fetch("filing_status")
      {
        "filing_status" => status,
        "standard_deduction" => extracted.fetch(:line_1g).fetch(status),
        "schedules" => {
          "step2" => extracted.fetch(:schedules).fetch(status).fetch("step2"),
          "standard" => extracted.fetch(:schedules).fetch(status).fetch("standard")
        }
      }
    end
    final
  end
end

if $PROGRAM_NAME == __FILE__
  options = {
    tax_year: 2027,
    draft_manifest: "tmp/tax-2027/manifest_2027_draft.json",
    out_pdf: "tmp/tax-2027/p15t--2027.pdf",
    allow_draft: false,
    json: false
  }

  OptionParser.new do |opts|
    opts.banner = "Usage: ruby scripts/tax/diff_final_pub15t.rb [options]"
    opts.on("--tax-year YEAR", Integer, "Target tax year (default: 2027)") { |v| options[:tax_year] = v }
    opts.on("--draft-manifest PATH", "Draft manifest JSON to diff against (default: tmp/tax-2027/manifest_2027_draft.json)") { |v| options[:draft_manifest] = v }
    opts.on("--pdf PATH", "Use a local PDF instead of downloading from irs.gov") { |v| options[:pdf] = v }
    opts.on("--url URL", "Download PDF from a specific URL instead of default final IRS URLs") { |v| options[:url] = v }
    opts.on("--out-pdf PATH", "Where to save downloaded PDF (default: tmp/tax-2027/p15t--2027.pdf)") { |v| options[:out_pdf] = v }
    opts.on("--write-final-manifest PATH", "Write final manifest JSON if PDF is verified final (never writes for drafts)") { |v| options[:write_final_manifest] = v }
    opts.on("--allow-draft", "Exit 0 when testing against a draft PDF with 0 row diffs (still blocks --write-final-manifest)") { options[:allow_draft] = true }
    opts.on("--json", "Emit machine-readable JSON summary to stdout") { options[:json] = true }
  end.parse!

  unless File.exist?(options[:draft_manifest])
    warn "ERROR: Draft manifest not found at #{options[:draft_manifest]}"
    exit 2
  end

  begin
    draft_manifest = JSON.parse(File.read(options[:draft_manifest]))

    if options[:pdf]
      pdf_path = options[:pdf]
      source_url = options[:url]
      unless File.exist?(pdf_path)
        warn "ERROR: PDF not found at #{pdf_path}"
        exit 2
      end
    else
      pdf_path = options[:out_pdf]
      urls = options[:url] ? [ options[:url] ] : Pub15tFinalDiff.candidate_urls(options[:tax_year])
      source_url = Pub15tFinalDiff.download_pdf(urls: urls, destination: pdf_path)
    end

    pdf_sha256 = Digest::SHA256.file(pdf_path).hexdigest
    pages = Pub15tFinalDiff.extract_pdf_pages(pdf_path)
    extracted = Pub15tFinalDiff.extract_from_pages(pages, target_year: options[:tax_year])
    diffs = Pub15tFinalDiff.diff_against_manifest(draft_manifest, extracted)
    row_counts = extracted[:schedules].transform_values { |s| s.transform_values(&:size) }
    total_rows = row_counts.values.sum { |s| s.values.sum }

    wrote_final_manifest = nil
    if options[:write_final_manifest]
      final_manifest = Pub15tFinalDiff.build_final_manifest(
        draft_manifest,
        extracted,
        url: source_url,
        sha256: pdf_sha256
      )
      FileUtils.mkdir_p(File.dirname(options[:write_final_manifest]))
      File.write(options[:write_final_manifest], "#{JSON.pretty_generate(final_manifest)}\n")
      wrote_final_manifest = options[:write_final_manifest]
    end

    report = {
      target_year: options[:tax_year],
      pdf_path: pdf_path,
      source_url: source_url,
      pdf_sha256: pdf_sha256,
      cover_year: extracted[:cover_year],
      cover_date: extracted[:cover_date],
      table_year: extracted[:table_year],
      revision: extracted[:revision],
      printed_pages: extracted[:printed_pages],
      pdf_pages: extracted[:pdf_pages],
      is_draft: extracted[:is_draft],
      draft_markers: extracted[:draft_markers],
      year_matches: extracted[:year_matches],
      is_final: extracted[:is_final],
      total_rows_parsed: total_rows,
      row_counts: row_counts,
      line_1g: extracted[:line_1g],
      diff_count: diffs.size,
      diffs: diffs,
      wrote_final_manifest: wrote_final_manifest
    }

    if options[:json]
      puts JSON.pretty_generate(report)
    else
      puts "IRS Pub 15-T Day-Of Diff Check (target year: #{options[:tax_year]})"
      puts "  PDF path:       #{pdf_path}"
      puts "  Source URL:     #{source_url || '(local file)'}"
      puts "  PDF SHA-256:    #{pdf_sha256}"
      puts "  Cover edition:  For use in #{extracted[:cover_year]} (#{extracted[:cover_date] || 'date not detected'})"
      puts "  Table header:   #{extracted[:table_year]} Percentage Method Tables"
      puts "  Printed pages:  #{extracted[:printed_pages].join(', ')} (PDF pages: Worksheet 1A=#{extracted[:pdf_pages][:worksheet_1a]}, Tables=#{extracted[:pdf_pages][:tables]})"
      puts "  Draft status:   #{extracted[:is_draft] ? "DRAFT (#{extracted[:draft_markers].join(', ')})" : 'FINAL (no draft markers)'}"
      puts "  Rows parsed:    #{total_rows} (married #{row_counts['married']['standard']}/#{row_counts['married']['step2']}, single #{row_counts['single']['standard']}/#{row_counts['single']['step2']}, hoh #{row_counts['head_of_household']['standard']}/#{row_counts['head_of_household']['step2']})"
      puts "  Line 1g:        MFJ=$#{extracted[:line_1g]['married']}, Single/HoH=$#{extracted[:line_1g]['single']}"
      puts "  Diffs vs draft: #{diffs.size}"
      diffs.each do |diff|
        case diff[:type]
        when "line_1g"
          puts "    - [line_1g] #{diff[:filing_status]}: draft=#{diff[:draft]} vs pdf=#{diff[:pdf]}"
        when "cell"
          puts "    - [cell] #{diff[:filing_status]} #{diff[:schedule]} row #{diff[:order]} #{diff[:field]}: draft=#{diff[:draft].inspect} vs pdf=#{diff[:pdf].inspect}"
        else
          puts "    - [#{diff[:type]}] #{diff.inspect}"
        end
      end
      puts "  Final manifest: wrote #{wrote_final_manifest}" if wrote_final_manifest
    end

    if !extracted[:year_matches]
      warn "STOP: PDF is for #{extracted[:cover_year]} (tables: #{extracted[:table_year]}), not #{options[:tax_year]}."
      exit 1
    elsif extracted[:is_draft] && !options[:allow_draft]
      warn "STOP: PDF still carries draft markers (#{extracted[:draft_markers].join(', ')}). Do not treat as final."
      exit 1
    elsif !diffs.empty?
      warn "STOP: Found #{diffs.size} difference(s) between PDF and #{options[:draft_manifest]}. Review before proceeding."
      exit 1
    end
  rescue StandardError => e
    warn "ERROR: #{e.message}"
    exit 2
  end
end
