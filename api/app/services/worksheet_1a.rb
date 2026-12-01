# frozen_string_literal: true

# Versioned rule and snapshot format for modern W-4 automated withholding.
module Worksheet1a
  METHOD = "irs_pub_15_t_worksheet_1a"
  ROUNDING = "period_cents_half_up"
  SCHEDULES = %w[standard step2].freeze
  FICA_FIELDS = %w[ss_wage_base ss_rate medicare_rate additional_medicare_rate additional_medicare_threshold].freeze

  def self.decimal(value)
    BigDecimal(value.to_s, exception: false)&.then { |number| number if number.finite? }
  end

  def self.row(bracket)
    TaxBracket::WORKSHEET_FIELDS.index_with { |field| bracket.public_send(field)&.to_s("F") }
      .merge("order" => bracket.schedule_order)
  end

  def self.filing_inputs(filing)
    {
      "filing_status" => filing.filing_status,
      "standard_deduction" => filing.standard_deduction.to_s("F"),
      "schedules" => SCHEDULES.index_with { |schedule| filing.withholding_brackets(schedule).map { |bracket| row(bracket) } }
    }
  end

  def self.complete_filing?(filing)
    adjustment = decimal(filing["standard_deduction"])
    return false unless adjustment && adjustment >= 0 && filing["schedules"].is_a?(Hash)

    SCHEDULES.all? { |schedule| complete_schedule?(filing.dig("schedules", schedule)) }
  end

  def self.complete_schedule?(rows)
    return false unless rows.is_a?(Array) && rows.size.between?(1, 100) && rows.all?(Hash)
    return false unless decimal(rows.first["min_income"]) == 0 && rows.last["max_income"].nil?

    rows.each_with_index.all? do |row, index|
      minimum, maximum, base, rate, excess = TaxBracket::WORKSHEET_FIELDS.map { |key| decimal(row[key]) }
      row["order"].eql?(index + 1) && minimum && minimum >= 0 &&
        (index == rows.size - 1 || (maximum && maximum > minimum && maximum == decimal(rows[index + 1]["min_income"]))) &&
        base && base >= 0 && rate && rate >= 0 && rate < 1 && excess && excess >= 0
    end
  end

  def self.final_source?(source, year)
    source.is_a?(Hash) && source["status"] == "final" && source["tax_year"].eql?(year) &&
      source["schema_version"].eql?(1) && source["revision"].is_a?(String) && source["revision"].match?(/\b#{year}\b/) &&
      source["pages"].is_a?(Array) && source["pages"].present? &&
      source["pages"].all? { |page| page.is_a?(Integer) && page.positive? } &&
      source["url"].to_s.match?(%r{\Ahttps://www\.irs\.gov/(?:pub/irs-pdf/p15t\.pdf|pub/irs-prior/p15t--#{year}\.pdf)\z}) &&
      sha256?(source["sha256"])
  end

  def self.archived_url(year)
    "https://www.irs.gov/pub/irs-prior/p15t--#{year}.pdf"
  end

  def self.sha256?(value)
    value.is_a?(String) && value.match?(/\A[0-9a-f]{64}\z/)
  end

  # JSONB does not preserve object key order. Hash canonical content so it
  # remains identical across import, review, persistence and snapshot replay.
  def self.digest(payload)
    Digest::SHA256.hexdigest(canonicalize(payload).to_json)
  end

  def self.canonicalize(value)
    case value
    when Hash then value.sort.to_h.transform_values { |entry| canonicalize(entry) }
    when Array then value.map { |entry| canonicalize(entry) }
    else value
    end
  end

  def self.tentative_annual_tax(adjusted_wages, rows)
    row = rows.find do |band|
      adjusted_wages >= decimal(band.fetch("min_income")) &&
        (band.fetch("max_income").nil? || adjusted_wages < decimal(band.fetch("max_income")))
    end
    raise ArgumentError, "Worksheet 1A schedule does not cover adjusted wages" unless row

    decimal(row.fetch("base_tax")) + decimal(row.fetch("rate")) * (adjusted_wages - decimal(row.fetch("excess_threshold")))
  end
end
