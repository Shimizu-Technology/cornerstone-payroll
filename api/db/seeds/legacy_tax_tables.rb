# frozen_string_literal: true

# The legacy 2026 biweekly tax tables. Loaded by db/seeds.rb and by the local
# production copy's synthetic seed (ops/local-prod/fixtures.lock).

puts "\nSeeding legacy tax tables (for backward compatibility)..."

# =============================================================================
# 2026 Biweekly Tax Tables
# Source: IRS Publication 15-T (2026), Tax Foundation 2026 brackets
# Guam follows federal IRS withholding rates
# =============================================================================

# The percentage method uses: tax = base_tax + (wages - threshold) * rate
# Wages here are the biweekly amount AFTER subtracting (standard_deduction / 26)

# 2026 Annual Tax Brackets (from IRS/Tax Foundation):
# Single: 10% ($0-$12,400), 12% ($12,401-$50,400), 22% ($50,401-$105,700),
#         24% ($105,701-$201,775), 32% ($201,776-$256,225), 35% ($256,226-$640,600), 37% ($640,601+)
# Married: 10% ($0-$24,800), 12% ($24,801-$100,800), 22% ($100,801-$211,400),
#          24% ($211,401-$403,550), 32% ($403,551-$512,450), 35% ($512,451-$768,700), 37% ($768,701+)

# Standard Deductions 2026: Single $16,100, Married $32,200, HoH $24,150

# Single Filing Status - Biweekly (Annual ÷ 26)
TaxTable.find_or_create_by!(
  tax_year: 2026,
  filing_status: "single",
  pay_frequency: "biweekly"
) do |t|
  # Biweekly standard deduction: $16,100 / 26 = $619.23
  t.standard_deduction = 619.23
  t.bracket_data = [
    { min_income: 0, max_income: 476.92, base_tax: 0.00, rate: 0.10, threshold: 0 },
    { min_income: 476.93, max_income: 1938.46, base_tax: 47.69, rate: 0.12, threshold: 476.93 },
    { min_income: 1938.47, max_income: 4065.38, base_tax: 223.07, rate: 0.22, threshold: 1938.47 },
    { min_income: 4065.39, max_income: 7760.58, base_tax: 691.00, rate: 0.24, threshold: 4065.39 },
    { min_income: 7760.59, max_income: 9854.81, base_tax: 1577.84, rate: 0.32, threshold: 7760.59 },
    { min_income: 9854.82, max_income: 24638.46, base_tax: 2247.99, rate: 0.35, threshold: 9854.82 },
    { min_income: 24638.47, max_income: Float::INFINITY, base_tax: 7422.27, rate: 0.37, threshold: 24638.47 }
  ]
  t.ss_rate = 0.062
  t.ss_wage_base = 184_500  # 2026 wage base (up from $176,100 in 2025)
  t.medicare_rate = 0.0145
  t.additional_medicare_rate = 0.009
  t.additional_medicare_threshold = 200_000
  t.allowance_amount = 192.31  # Per allowance deduction (deprecated but kept for compatibility)
end

# Married Filing Status - Biweekly
TaxTable.find_or_create_by!(
  tax_year: 2026,
  filing_status: "married",
  pay_frequency: "biweekly"
) do |t|
  # Biweekly standard deduction: $32,200 / 26 = $1,238.46
  t.standard_deduction = 1238.46
  t.bracket_data = [
    { min_income: 0, max_income: 953.85, base_tax: 0.00, rate: 0.10, threshold: 0 },
    { min_income: 953.86, max_income: 3876.92, base_tax: 95.39, rate: 0.12, threshold: 953.86 },
    { min_income: 3876.93, max_income: 8130.77, base_tax: 446.06, rate: 0.22, threshold: 3876.93 },
    { min_income: 8130.78, max_income: 15521.15, base_tax: 1381.90, rate: 0.24, threshold: 8130.78 },
    { min_income: 15521.16, max_income: 19709.62, base_tax: 3155.59, rate: 0.32, threshold: 15521.16 },
    { min_income: 19709.63, max_income: 29565.38, base_tax: 4495.90, rate: 0.35, threshold: 19709.63 },
    { min_income: 29565.39, max_income: Float::INFINITY, base_tax: 7945.42, rate: 0.37, threshold: 29565.39 }
  ]
  t.ss_rate = 0.062
  t.ss_wage_base = 184_500
  t.medicare_rate = 0.0145
  t.additional_medicare_rate = 0.009
  t.additional_medicare_threshold = 200_000  # Employer withholding threshold regardless of filing status
  t.allowance_amount = 192.31
end

# Head of Household Filing Status - Biweekly
TaxTable.find_or_create_by!(
  tax_year: 2026,
  filing_status: "head_of_household",
  pay_frequency: "biweekly"
) do |t|
  # Biweekly standard deduction: $24,150 / 26 = $928.85
  t.standard_deduction = 928.85
  t.bracket_data = [
    { min_income: 0, max_income: 680.77, base_tax: 0.00, rate: 0.10, threshold: 0 },
    { min_income: 680.78, max_income: 2594.23, base_tax: 68.08, rate: 0.12, threshold: 680.78 },
    { min_income: 2594.24, max_income: 4065.38, base_tax: 297.69, rate: 0.22, threshold: 2594.24 },
    { min_income: 4065.39, max_income: 7760.58, base_tax: 621.34, rate: 0.24, threshold: 4065.39 },
    { min_income: 7760.59, max_income: 9853.85, base_tax: 1508.19, rate: 0.32, threshold: 7760.59 },
    { min_income: 9853.86, max_income: 24638.46, base_tax: 2178.03, rate: 0.35, threshold: 9853.86 },
    { min_income: 24638.47, max_income: Float::INFINITY, base_tax: 7352.64, rate: 0.37, threshold: 24638.47 }
  ]
  t.ss_rate = 0.062
  t.ss_wage_base = 184_500
  t.medicare_rate = 0.0145
  t.additional_medicare_rate = 0.009
  t.additional_medicare_threshold = 200_000
  t.allowance_amount = 192.31
end

puts "Created #{TaxTable.count} tax tables for 2026"
