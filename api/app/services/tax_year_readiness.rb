# frozen_string_literal: true

# Read-only, shared by the operator warning and the production release gate.
class TaxYearReadiness
  def initialize(today: Date.current, pay_dates: nil)
    @today = today
    @pay_dates = pay_dates || PayPeriod.where.not(status: "committed").distinct.pluck(:pay_date)
  end

  def as_json(*)
    years = ([ @today.year, (@today + 60.days).year ] + @pay_dates.compact.map(&:year)).uniq.sort
    verified_years = AnnualTaxConfig.where(verification_status: "verified").filter_map do |config|
      config.tax_year if AnnualTaxConfig.supported_withholding_year?(config.tax_year) && config.usable_withholding?
    end
    legacy_years = TaxTable.where(verification_status: "verified", tax_year: ..AnnualTaxConfig::LAST_LEGACY_WITHHOLDING_YEAR)
                           .distinct.pluck(:tax_year)
    draft_years = AnnualTaxConfig.where(verification_status: "draft").pluck(:tax_year)
    verified_years |= legacy_years - draft_years
    {
      verified_years: verified_years.sort,
      warnings: (years - verified_years).map do |year|
        { tax_year: year, message: AnnualTaxConfig.unverified_message(year) }
      end
    }
  end
end
