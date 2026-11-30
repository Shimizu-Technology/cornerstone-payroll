# frozen_string_literal: true

# Imports a reviewed transcription of a final IRS publication as a draft.
# Verification and supported-year activation are separate from importing.
class Worksheet1aImport
  def initialize(manifest_json, source_pdf: nil)
    @manifest_sha256 = Digest::SHA256.hexdigest(manifest_json)
    manifest = JSON.parse(manifest_json)
    unless manifest.is_a?(Hash) && manifest["schema_version"].eql?(1) &&
        manifest["tax_year"].is_a?(Integer) && manifest["tax_year"] > AnnualTaxConfig::LAST_LEGACY_WITHHOLDING_YEAR
      raise ArgumentError, "Expected a version 1 Worksheet 1A manifest for 2027 or later"
    end

    @year = manifest.fetch("tax_year")
    @source = manifest.fetch("source").slice("url", "status", "pages", "sha256", "revision", "tax_year")
      .merge("schema_version" => 1)
    raise ArgumentError, "Expected a final IRS Pub. 15-T source" unless Worksheet1a.final_source?(@source, @year)

    @source_matches = source_pdf && Digest::SHA256.hexdigest(source_pdf) == @source["sha256"]
    raise ArgumentError, "Source PDF SHA-256 does not match the manifest" if source_pdf && !@source_matches

    @dataset = { "tax_year" => @year, "fica" => parse_fica(manifest.fetch("fica")), "filings" => parse_filings(manifest.fetch("filings")) }
    @source.merge!("manifest_sha256" => @manifest_sha256, "dataset_sha256" => Worksheet1a.digest(@dataset))
  rescue JSON::ParserError, KeyError, NoMethodError, TypeError => error
    raise ArgumentError, "Invalid Worksheet 1A manifest: #{error.message}"
  end

  def dry_run
    AnnualTaxConfig.transaction do
      config = AnnualTaxConfig.for_year(@year, lock: true)
      {
        tax_year: @year,
        action: import_action(config),
        current_status: config&.verification_status,
        current_review_digest: config&.review_digest,
        review_diff: diff(config),
        row_counts: @dataset["filings"].to_h { |filing| [ filing["filing_status"], filing["schedules"].transform_values(&:size) ] },
        source_sha256: @source["sha256"],
        source_pdf_matched: @source_matches == true,
        manifest_sha256: @manifest_sha256,
        dataset_sha256: @source["dataset_sha256"]
      }
    end
  end

  def apply!(approved_manifest_sha256:, replace_review_digest: nil, replacement_approval: nil)
    unless approved_manifest_sha256 == @manifest_sha256 && @source_matches
      raise ArgumentError, "Apply requires the reviewed manifest SHA-256 and matching source PDF"
    end

    AnnualTaxConfig.transaction do
      config = AnnualTaxConfig.lock.find_by(tax_year: @year)
      action = import_action(config)
      next config if action == "unchanged"

      if action == "replace" && (replace_review_digest != config.review_digest || replacement_approval.to_s.strip.blank?)
        raise ArgumentError, "Replacement requires the current review digest and a revised approval reference"
      end

      config ||= AnnualTaxConfig.new(tax_year: @year)
      previous_manifest = config.withholding_source&.fetch("manifest_sha256", nil)
      config.update!(@dataset.fetch("fica").merge(
        "withholding_source" => @source, "verification_status" => "draft", "verified_at" => nil, "verified_by" => nil,
        "source_references" => "Final IRS Pub. 15-T transcription imported. Awaiting verification."
      ))
      @dataset.fetch("filings").each do |inputs|
        filing = config.filing_status_configs.find_or_initialize_by(filing_status: inputs.fetch("filing_status"))
        filing.update!(standard_deduction: inputs.fetch("standard_deduction"))
        inputs.fetch("schedules").each { |schedule, rows| filing.replace_schedule!(schedule, rows) }
      end
      raise ArgumentError, "Saved data does not match the exact manifest rules" unless config.reload.final_worksheet_1a?

      TaxConfigAuditLog.log_updated(config, field_name: "worksheet_1a_manifest", old_value: previous_manifest,
        new_value: [ @manifest_sha256, replacement_approval.presence ].compact.join(" / "))
      config
    end
  end

  private

  def import_action(config)
    return "create" unless config

    dataset = config.worksheet_dataset
    return "unchanged" if dataset == @dataset && config.withholding_source == @source
    return "populate" if !config.verified? && config.withholding_source.nil? && dataset["filings"].empty? && dataset["fica"] == @dataset["fica"]

    "replace"
  end

  def diff(config)
    previous = config&.worksheet_dataset || {}
    fica = @dataset["fica"].filter_map do |field, amount|
      old = previous.dig("fica", field)
      [ field, [ old, amount ] ] if old != amount
    end.to_h
    old_filings = Array(previous["filings"]).index_by { |filing| filing["filing_status"] }
    filings = @dataset["filings"].filter_map do |filing|
      status = filing["filing_status"]
      [ status, { before: old_filings[status], after: filing } ] if old_filings[status] != filing
    end.to_h
    { fica: fica, filings: filings, source: config&.withholding_source == @source ? nil : [ config&.withholding_source, @source ] }
  end

  def parse_fica(fica)
    Worksheet1a::FICA_FIELDS.index_with do |field|
      rate = field.end_with?("_rate")
      value = exact_decimal(fica.fetch(field), rate ? 5 : 2)
      valid = rate ? value.to_d < 1 : value.to_d.positive?
      raise ArgumentError, "Invalid FICA value for #{field}" unless valid

      value
    end
  end

  def parse_filings(filings)
    statuses = FilingStatusConfig::FILING_STATUSES
    unless filings.is_a?(Array) && filings.size == statuses.size && filings.map { |filing| filing.fetch("filing_status") }.sort == statuses.sort
      raise ArgumentError, "Manifest must include each of the three filing statuses once"
    end

    by_status = filings.index_by { |filing| filing.fetch("filing_status") }
    statuses.map do |status|
      filing = by_status.fetch(status)
      schedules = filing.fetch("schedules")
      raise ArgumentError, "Manifest must include standard and Step 2 schedules" unless schedules.keys.sort == Worksheet1a::SCHEDULES.sort

      parsed = {
        "filing_status" => status,
        "standard_deduction" => exact_decimal(filing.fetch("standard_deduction"), 2),
        "schedules" => schedules.transform_values { |rows| rows.map { |row| parse_row(row) } }
      }
      raise ArgumentError, "Invalid or incomplete Worksheet 1A schedules for #{status}" unless Worksheet1a.complete_filing?(parsed)
      parsed
    end
  end

  def parse_row(row)
    TaxBracket::WORKSHEET_FIELDS.index_with do |field|
      value = row.fetch(field)
      next if field == "max_income" && value.nil?

      exact_decimal(value, field == "rate" ? 5 : 2)
    end.merge("order" => row.fetch("order"))
  end

  def exact_decimal(value, scale)
    number = Worksheet1a.decimal(value) if value.is_a?(String) && value.match?(/\A\d+(?:\.\d+)?\z/)
    unless number && number < 10**10 && number == number.round(scale)
      raise ArgumentError, "Expected an exact nonnegative decimal string with at most #{scale} fractional digits"
    end

    number.to_s("F")
  end
end
