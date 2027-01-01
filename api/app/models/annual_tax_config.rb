# frozen_string_literal: true

require "digest"

# Stores tax configuration for a specific tax year.
# Each year has one config with SS wage base, rates, and filing status configs.
class AnnualTaxConfig < ApplicationRecord
  # Legacy withholding must never be used for a later year.
  LAST_LEGACY_WITHHOLDING_YEAR = 2026
  OFFICIAL_2026_PAYROLL_TAX_SOURCE = {
    "name" => "IRS Publication 15 (2026), Employer's Tax Guide",
    "url" => "https://www.irs.gov/publications/p15",
    "effective_year" => 2026
  }.freeze
  OFFICIAL_2026_WITHHOLDING_SOURCE = {
    "name" => "IRS Publication 15-T (2026), Percentage Method Tables for Automated Payroll Systems",
    "url" => "https://www.irs.gov/publications/p15t",
    "effective_year" => 2026
  }.freeze
  OFFICIAL_2026_PAYROLL_TAXES = {
    ss_wage_base: 184_500.to_d,
    ss_rate: 0.062.to_d,
    medicare_rate: 0.0145.to_d,
    additional_medicare_rate: 0.009.to_d,
    additional_medicare_threshold: 200_000.to_d
  }.freeze
  OFFICIAL_2026_WITHHOLDING = {
    "single" => {
      adjustment: 8_600,
      standard: [
        [ 0, 7_500, 0.00 ], [ 7_500, 19_900, 0.10 ], [ 19_900, 57_900, 0.12 ],
        [ 57_900, 113_200, 0.22 ], [ 113_200, 209_275, 0.24 ], [ 209_275, 263_725, 0.32 ],
        [ 263_725, 648_100, 0.35 ], [ 648_100, nil, 0.37 ]
      ],
      step2: [
        [ 0, 8_050, 0.00 ], [ 8_050, 14_250, 0.10 ], [ 14_250, 33_250, 0.12 ],
        [ 33_250, 60_900, 0.22 ], [ 60_900, 108_938, 0.24 ], [ 108_938, 136_163, 0.32 ],
        [ 136_163, 328_350, 0.35 ], [ 328_350, nil, 0.37 ]
      ]
    },
    "married" => {
      adjustment: 12_900,
      standard: [
        [ 0, 19_300, 0.00 ], [ 19_300, 44_100, 0.10 ], [ 44_100, 120_100, 0.12 ],
        [ 120_100, 230_700, 0.22 ], [ 230_700, 422_850, 0.24 ], [ 422_850, 531_750, 0.32 ],
        [ 531_750, 788_000, 0.35 ], [ 788_000, nil, 0.37 ]
      ],
      step2: [
        [ 0, 16_100, 0.00 ], [ 16_100, 28_500, 0.10 ], [ 28_500, 66_500, 0.12 ],
        [ 66_500, 121_800, 0.22 ], [ 121_800, 217_875, 0.24 ], [ 217_875, 272_325, 0.32 ],
        [ 272_325, 400_450, 0.35 ], [ 400_450, nil, 0.37 ]
      ]
    },
    "head_of_household" => {
      adjustment: 8_600,
      standard: [
        [ 0, 15_550, 0.00 ], [ 15_550, 33_250, 0.10 ], [ 33_250, 83_000, 0.12 ],
        [ 83_000, 121_250, 0.22 ], [ 121_250, 217_300, 0.24 ], [ 217_300, 271_750, 0.32 ],
        [ 271_750, 656_150, 0.35 ], [ 656_150, nil, 0.37 ]
      ],
      step2: [
        [ 0, 12_075, 0.00 ], [ 12_075, 20_925, 0.10 ], [ 20_925, 45_800, 0.12 ],
        [ 45_800, 64_925, 0.22 ], [ 64_925, 112_950, 0.24 ], [ 112_950, 140_175, 0.32 ],
        [ 140_175, 332_375, 0.35 ], [ 332_375, nil, 0.37 ]
      ]
    }
  }.freeze
  HISTORICAL_SS_WAGE_BASES = {
    2018 => 128_400,
    2019 => 132_900,
    2020 => 137_700,
    2021 => 142_800,
    2022 => 147_000,
    2023 => 160_200,
    2024 => 168_600,
    2025 => 176_100,
    2026 => 184_500,
    2027 => 192_300
  }.freeze

  has_many :filing_status_configs, dependent: :destroy
  has_many :tax_brackets, through: :filing_status_configs
  has_many :audit_logs, class_name: "TaxConfigAuditLog", dependent: :destroy

  validates :tax_year, presence: true, uniqueness: true
  validates :ss_wage_base, presence: true, numericality: { greater_than: 0 }
  validates :ss_rate, presence: true, numericality: { greater_than_or_equal_to: 0, less_than: 1 }
  validates :medicare_rate, presence: true, numericality: { greater_than_or_equal_to: 0, less_than: 1 }
  validates :additional_medicare_rate, presence: true, numericality: { greater_than_or_equal_to: 0, less_than: 1 }
  validates :additional_medicare_threshold, presence: true, numericality: { greater_than: 0 }

  validates :supplemental_flat_rate, :supplemental_mandatory_rate, presence: true,
    numericality: { greater_than_or_equal_to: 0, less_than: 1 }
  validates :supplemental_mandatory_threshold, presence: true, numericality: { greater_than: 0 }

  RULE_ATTRIBUTES = %w[tax_year ss_wage_base ss_rate medicare_rate additional_medicare_rate additional_medicare_threshold].freeze
  # Supplemental wage rates (Pub 15 section 7). They stay out of
  # rules_digest so regular-run evidence keeps its digest; changing one
  # still clears verification, and the new verification time makes
  # earlier calculations stale.
  SUPPLEMENTAL_ATTRIBUTES = %w[supplemental_flat_rate supplemental_mandatory_rate supplemental_mandatory_threshold].freeze
  validates :verification_status, inclusion: { in: %w[draft verified] }
  validate :supported_withholding_for_verification, if: -> { will_save_change_to_verification_status? || will_save_change_to_tax_year? }
  before_update :invalidate_changed_rules

  def verified?
    verification_status == "verified"
  end

  # Enable a later year here only after its final rules and release are approved.
  # A supported year still calculates only from a verified, final Worksheet 1A
  # config (`usable_withholding?`), so this switch alone never enables payroll.
  def self.supported_withholding_year?(year)
    year.to_i <= 2027
  end

  def self.unverified_message(year)
    unless supported_withholding_year?(year)
      return "#{year} withholding can't be verified yet. The official IRS Pub. 15-T Worksheet 1A method for #{year} is unavailable. Contact Shimizu Technology."
    end

    "#{year} tax tables have not been verified. An administrator must verify them before #{year} payroll can be calculated."
  end

  def self.verified_for_year?(year, lock: false)
    return false unless supported_withholding_year?(year)

    config = for_year(year, lock: lock)
    return config.usable_withholding? if config
    return false if year.to_i > LAST_LEGACY_WITHHOLDING_YEAR

    legacy = TaxTable.where(tax_year: year, verification_status: "verified")
    lock ? legacy.lock("FOR SHARE").first.present? : legacy.exists?
  end

  def self.require_verified!(year, lock: false)
    raise UnverifiedTaxYearError, unverified_message(year) unless verified_for_year?(year, lock: lock)
  end

  def invalidate_verification!
    update_columns(verification_status: "draft", verified_by: nil, verified_at: nil) if persisted? && verified?
  end

  class UnverifiedTaxYearError < ArgumentError; end
  class StaleReviewError < ArgumentError; end

  def review_digest
    Digest::SHA256.hexdigest([ id, rules_digest, *FilingStatusConfig::FILING_STATUSES.map { |status| rules_digest(status) },
      *SUPPLEMENTAL_ATTRIBUTES.map { |attribute| public_send(attribute).to_d.to_s("F") } ].to_json)
  end

  def verify!(actor:, source_note:, reviewed_digest: nil)
    raise ArgumentError, "Admin access required" unless actor&.organization_admin?
    raise ArgumentError, "A source note is required to verify tax tables" if source_note.to_s.strip.blank?

    with_lock do
      unless self.class.supported_withholding_year?(tax_year)
        raise UnverifiedTaxYearError, self.class.unverified_message(tax_year)
      end

      if worksheet_1a_year?
        raise ArgumentError, "Import complete standard and Step 2 schedules from the final Worksheet 1A manifest before verification" unless final_worksheet_1a?
      elsif !FilingStatusConfig::FILING_STATUSES.all? { |status| complete_withholding?(config_for(status)) }
        raise ArgumentError, "Complete withholding tables for every filing status before verification"
      end
      unless reviewed_digest.present? && reviewed_digest == review_digest
        raise StaleReviewError, "These tax tables changed after you opened the review. Reload them and review the current values before verifying."
      end
      update!(verification_status: "verified", verified_by: actor.id.to_s,
              verified_at: Time.current, source_references: source_note.strip)
    end
  end

  def complete_withholding?(filing)
    return false unless filing

    brackets = filing.tax_brackets.order(:bracket_order).to_a
    return false if brackets.empty? || brackets.first.min_income != 0 || brackets.last.max_income.present?

    return false unless brackets.all? { |bracket| bracket.max_income.nil? || bracket.max_income > bracket.min_income }

    brackets.each_cons(2).all? { |left, right| left.max_income == right.min_income }
  end

  # Include rule contents as well as the verification time: a frozen or adjusted
  # clock must not allow old calculated amounts to pass a later verification.
  def rules_digest(filing_status = nil)
    return Worksheet1a.digest(worksheet_evidence(filing_status)) if worksheet_1a_year?

    values = RULE_ATTRIBUTES.map do |attribute|
      attribute == "tax_year" ? tax_year : public_send(attribute).to_d.to_s("F")
    end
    if filing_status
      filing = config_for(filing_status)
      return nil unless filing

      values << filing.filing_status << filing.standard_deduction.to_d.to_s("F")
      values << filing.tax_brackets.order(:bracket_order).map do |bracket|
        [ bracket.min_income.to_d.to_s("F"), bracket.max_income&.to_d&.to_s("F"), bracket.rate.to_d.to_s("F") ]
      end
    end
    Digest::SHA256.hexdigest(values.to_json)
  end

  def worksheet_1a_year?
    tax_year.to_i > LAST_LEGACY_WITHHOLDING_YEAR
  end

  def worksheet_dataset(filing_status = nil)
    statuses = filing_status ? [ FilingStatusConfig.normalize(filing_status) ] : FilingStatusConfig::FILING_STATUSES
    filings = filing_status_configs.where(filing_status: statuses).includes(:tax_brackets, :step2_tax_brackets).index_by(&:filing_status)
    {
      "tax_year" => tax_year,
      "fica" => Worksheet1a::FICA_FIELDS.index_with { |field| public_send(field).to_s("F") },
      "filings" => statuses.filter_map { |status| Worksheet1a.filing_inputs(filings[status]) if filings.key?(status) }
    }
  end

  def worksheet_evidence(filing_status)
    dataset = worksheet_dataset(filing_status)
    dataset.merge(
      "withholding_method" => Worksheet1a::METHOD,
      "rounding" => Worksheet1a::ROUNDING,
      "source" => withholding_source
    )
  end

  def final_worksheet_1a?
    return false unless Worksheet1a.final_source?(withholding_source, tax_year) &&
                        Worksheet1a.sha256?(withholding_source["manifest_sha256"])

    dataset = worksheet_dataset
    dataset.fetch("filings").size == FilingStatusConfig::FILING_STATUSES.size &&
      dataset.fetch("filings").all? { |filing| Worksheet1a.complete_filing?(filing) } &&
      Worksheet1a.digest(dataset) == withholding_source["dataset_sha256"]
  end

  # The supported-year check repeats `.verified_for_year?`'s guard so a row
  # forced to "verified" for an unsupported year still can't run payroll.
  def usable_withholding?
    self.class.supported_withholding_year?(tax_year) && verified? &&
      (!worksheet_1a_year? || (verified_at.present? && verified_by.present? && final_worksheet_1a?))
  end

  def withholding_hold_reason
    return if usable_withholding?

    return "The official withholding rules for #{tax_year} are not available in Payroll yet." unless self.class.supported_withholding_year?(tax_year)
    return "Import the final IRS withholding tables for #{tax_year}." if worksheet_1a_year? && !final_worksheet_1a?

    "An administrator needs to verify the #{tax_year} tables."
  end

  def invalidate_changed_rules
    return unless (RULE_ATTRIBUTES + SUPPLEMENTAL_ATTRIBUTES + [ "withholding_source" ]).any? { |attribute| will_save_change_to_attribute?(attribute) }

    self.verification_status = "draft"
    self.verified_by = nil
    self.verified_at = nil
  end

  scope :active, -> { where(is_active: true) }

  # Get config for a specific year (returns single record or nil)
  # Financial callers hold a shared rules lock for their payroll transaction.
  def self.for_year(year, lock: false)
    lock ? where(tax_year: year).lock("FOR SHARE").first : find_by(tax_year: year)
  end

  # Select rules strictly by the requested tax year, independent of the
  # legacy active flag.
  def self.current(year = Date.current.year, lock: false)
    return unless supported_withholding_year?(year)

    for_year(year, lock: lock)&.then { |config| config if config.usable_withholding? }
  end

  # The importer must reproduce retained history before a client's tax setup
  # exists. Keep that deliberately narrow fallback beside the annual tax model.
  def self.historical_ss_wage_base(year)
    for_year(year)&.ss_wage_base&.to_d || HISTORICAL_SS_WAGE_BASES[year.to_i]&.to_d
  end

  def self.official_2026_payroll_tax_config?(config = for_year(2026))
    config.present? && OFFICIAL_2026_PAYROLL_TAXES.all? do |attribute, expected|
      config.public_send(attribute).to_d == expected
    end
  end

  def self.official_2026_configuration?(config = for_year(2026))
    official_2026_payroll_tax_config?(config) &&
      OFFICIAL_2026_WITHHOLDING.keys.all? do |filing_status|
        config.official_2026_withholding_config?(config.config_for(filing_status))
      end
  end

  def official_2026_withholding_config?(filing_config)
    return false unless tax_year == 2026 && filing_config.present?

    expected = OFFICIAL_2026_WITHHOLDING[filing_config.filing_status]
    return false unless expected
    return false unless filing_config.standard_deduction.to_d == expected.fetch(:adjustment).to_d

    actual_brackets = filing_config.tax_brackets.order(:bracket_order).map do |bracket|
      [ bracket.min_income.to_d, bracket.max_income&.to_d, bracket.rate.to_d ]
    end
    expected_brackets = expected.fetch(:standard).map do |minimum, maximum, rate|
      [ minimum.to_d, maximum&.to_d, rate.to_d ]
    end
    actual_brackets == expected_brackets
  end

  # Create a new year's config by copying from a previous year
  def self.create_from_previous(new_year, source_year: new_year - 1)
    transaction do
      source = lock("FOR SHARE").find_by!(tax_year: source_year)
      new_config = create!(
        tax_year: new_year,
        ss_wage_base: source.ss_wage_base,
        ss_rate: source.ss_rate,
        medicare_rate: source.medicare_rate,
        additional_medicare_rate: source.additional_medicare_rate,
        additional_medicare_threshold: source.additional_medicare_threshold,
        supplemental_flat_rate: source.supplemental_flat_rate,
        supplemental_mandatory_rate: source.supplemental_mandatory_rate,
        supplemental_mandatory_threshold: source.supplemental_mandatory_threshold,
        is_active: false,
        verification_status: "draft",
        source_references: "Copied from #{source_year}. All copied values require independent review for #{new_year}."
      )

      source.filing_status_configs.each do |fsc|
        new_fsc = new_config.filing_status_configs.create!(
          filing_status: fsc.filing_status,
          standard_deduction: fsc.standard_deduction
        )

        Worksheet1a::SCHEDULES.each do |schedule|
          new_fsc.replace_schedule!(schedule, fsc.withholding_brackets(schedule).map { |bracket| Worksheet1a.row(bracket) })
        end
      end

      new_config
    end
  end

  # Activate this config (and deactivate others)
  def activate!
    transaction do
      AnnualTaxConfig.where(is_active: true).update_all(is_active: false)
      update!(is_active: true)
    end
  end

  # Get filing status config
  def config_for(filing_status)
    filing_status_configs.find_by(filing_status: FilingStatusConfig.normalize(filing_status))
  end

  private

  def supported_withholding_for_verification
    return unless verified?

    if !self.class.supported_withholding_year?(tax_year)
      errors.add(:base, self.class.unverified_message(tax_year))
    elsif worksheet_1a_year? && !final_worksheet_1a?
      errors.add(:base, "Complete final Worksheet 1A schedules are required")
    end
  end
end
