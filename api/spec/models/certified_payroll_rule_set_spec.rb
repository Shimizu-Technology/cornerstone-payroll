# frozen_string_literal: true

require "rails_helper"
require "open3"
require Rails.root.join("db/migrate/support/certified_payroll_rule_set_seeds")

RSpec.describe CertifiedPayrollRuleSet do
  let(:seeds) { CertifiedPayrollRuleSetSeeds::ROWS.index_by { |row| row.fetch(:regime_key) } }

  def build_from(row, **overrides)
    described_class.new(
      regime_key: row.fetch(:regime_key), version: row.fetch(:version), effective_from: row.fetch(:effective_from),
      params: row.fetch(:params).dup, source_citations: row.fetch(:source_citations).dup,
      review_refs: row.fetch(:review_refs), approved_at: Time.current, **overrides
    )
  end

  it "seeds version 1 of all four regimes, each valid, with every key cited" do
    expect(seeds.keys).to eq(described_class::REGIME_KEYS)
    expect(described_class::REGIME_KEYS).to eq(%w[federal_dbra govguam_5gca_5801 govguam_ch55 guam_h2b_ccpwr])
    seeds.each_value do |row|
      record = build_from(row)
      expect(record).to be_valid, -> { "#{row[:regime_key]}: #{record.errors.full_messages}" }
      expect(row.fetch(:source_citations).keys).to match_array(described_class::PARAM_TYPES.keys)
      expect(row.fetch(:source_citations).values).to all(be_present)
      expect(row.fetch(:review_refs)).to all(match(/\ASR-\d+\z/))
    end
  end

  it "freezes every constant list, inner arrays included, so no caller can widen a regime's keys" do
    expect(described_class::OPTIONAL_BY_REGIME).to be_frozen
    expect(described_class::OPTIONAL_BY_REGIME.values).to all(be_frozen)
    expect(described_class::REGIMES.values).to all(be_frozen)
    expect(described_class::REGIME_KEYS).to be_frozen
    expect { described_class::OPTIONAL_BY_REGIME.fetch("federal_dbra") << "ot_multiplier" }.to raise_error(FrozenError)
  end

  it "loads its guards without Rails or an earlier require of pg" do
    script = 'require "./db/migrate/support/certified_payroll_guards"; puts CertifiedPayrollGuards.schema_sql("public").include?("certified_payroll_rule_sets")'
    output, status = Open3.capture2e(RbConfig.ruby, "-e", script, chdir: Rails.root.to_s)
    expect(status).to be_success, output
    expect(output.strip).to eq("true")
  end

  it "seeds the BUILD_PLAN §4 values" do
    params = seeds.transform_values { |row| row.fetch(:params) }
    expect(params.transform_values { |p| p["requires_weekly_pay"] })
      .to eq("federal_dbra" => true, "govguam_5gca_5801" => false, "govguam_ch55" => true, "guam_h2b_ccpwr" => nil)
    expect(params.transform_values { |p| p["excess_cash_offsets_fringe_allowed"] })
      .to eq("federal_dbra" => true, "govguam_5gca_5801" => false, "govguam_ch55" => true, "guam_h2b_ccpwr" => false)
    params.each_value do |p|
      expect(p.values_at("weekly_ot_threshold_hours", "ot_multiplier", "daily_ot_threshold_hours")).to eq([ 40, "1.5", nil ])
    end
    expect(params.transform_values { |p| p["paid_holidays_per_year"] })
      .to eq("federal_dbra" => 0, "govguam_5gca_5801" => 10, "govguam_ch55" => 0, "guam_h2b_ccpwr" => 0)
    expect(params.fetch("federal_dbra").values_at("apprentice_probation_max_days", "certified_report_due_days_after_payday",
      "retention_years_after_prime_completion", "liquidated_damages_per_day")).to eq([ 90, 7, 3, "33.00" ])
    expect(params.fetch("guam_h2b_ccpwr").values_at("board_lodging_weekly_cap", "monthly_report_due_day",
      "exit_clearance_notice_days")).to eq([ "80.00", 7, 15 ])
  end

  it "seeds the Guam 6-year pay-date retention floor on every Guam regime, and lets federal_dbra carry one" do
    expect(seeds.transform_values { |row| row.dig(:params, "retention_years_after_pay_date") })
      .to eq("federal_dbra" => nil, "govguam_5gca_5801" => 6, "govguam_ch55" => 6, "guam_h2b_ccpwr" => 6)
    %w[govguam_5gca_5801 govguam_ch55 guam_h2b_ccpwr].each do |regime|
      expect(seeds.dig(regime, :source_citations, "retention_years_after_pay_date")).to include("22 GCA § 3110")
      expect(seeds.dig(regime, :source_citations, "weekly_ot_threshold_hours")).to include("22 GCA § 3107(a)")

      without = build_from(seeds.fetch(regime))
      without.params = without.params.merge("retention_years_after_pay_date" => nil)
      expect(without).not_to be_valid
      expect(without.errors[:params]).to include("retention_years_after_pay_date is required for #{regime}")
    end

    with_floor = build_from(seeds.fetch("federal_dbra"))
    with_floor.params = with_floor.params.merge("retention_years_after_pay_date" => 6)
    expect(with_floor).to be_valid
  end

  it "carries no minimum wage in any rule set" do
    seeds.each_value { |row| expect(row.fetch(:params).keys.grep(/minimum_wage/)).to be_empty }
    record = build_from(seeds.fetch("federal_dbra"))
    record.params = record.params.merge("minimum_wage" => "9.25")
    expect(record).not_to be_valid
    expect(record.errors[:params]).to include("has unknown keys minimum_wage")
  end

  it "validates params against the regime's schema" do
    dbra = seeds.fetch("federal_dbra")

    missing = build_from(dbra)
    missing.params = missing.params.except("ot_multiplier")
    expect(missing).not_to be_valid
    expect(missing.errors[:params]).to include("is missing ot_multiplier")

    not_applicable = build_from(dbra)
    not_applicable.params = not_applicable.params.merge("board_lodging_weekly_cap" => "80.00")
    expect(not_applicable).not_to be_valid
    expect(not_applicable.errors[:params]).to include("board_lodging_weekly_cap doesn't apply to federal_dbra and must be null")

    required = build_from(dbra)
    required.params = required.params.merge("requires_weekly_pay" => nil)
    expect(required).not_to be_valid
    expect(required.errors[:params]).to include("requires_weekly_pay is required for federal_dbra")

    { "ot_multiplier" => 1.5, "weekly_ot_threshold_hours" => "40", "requires_weekly_pay" => "true",
      "liquidated_damages_per_day" => "-1" }.each do |key, value|
      wrong = build_from(dbra)
      wrong.params = wrong.params.merge(key => value)
      expect(wrong).not_to be_valid, key
    end

    uncited = build_from(dbra)
    uncited.source_citations = uncited.source_citations.merge("ot_multiplier" => " ")
    expect(uncited).not_to be_valid
    expect(uncited.errors[:source_citations]).to include("must cite ot_multiplier")

    expect(build_from(dbra, review_refs: [ "counsel" ])).not_to be_valid
    expect(build_from(dbra, effective_to: Date.new(2025, 12, 31))).not_to be_valid
    expect(build_from(dbra, regime_key: "federal_sca")).not_to be_valid
  end
end
