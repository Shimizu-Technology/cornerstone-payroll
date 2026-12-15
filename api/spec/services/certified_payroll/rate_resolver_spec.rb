# frozen_string_literal: true

require "rails_helper"

RSpec.describe CertifiedPayroll::RateResolver do
  before { load Rails.root.join("db/seeds/certified_payroll_rule_sets.rb") }

  let(:company) { create(:company) }
  let(:actor) { create(:user, company: company) }
  let(:employee) { create(:employee, company: company, pay_rate: "11") }
  let(:project) do
    CertifiedPayrollProject.create!(company: company, code: "P1", name: "Construction", contractor_role: "prime", created_by: actor)
  end
  let(:carpenter) { classification("CARP") }
  let(:laborer) { classification("LAB") }
  let(:date) { Date.new(2026, 5, 18) }
  let(:inputs) do
    { company: company, employee: employee, project: project, classification: carpenter, work_date: date, employee_base_rate: "11" }
  end

  def classification(code)
    CertifiedPayrollClassification.create!(company: company, code: code, name: code, created_by: actor)
  end

  def layer(key = "federal_dbra", **dates)
    CertifiedPayrollProjectRegime.create!(company: company, project: project, created_by: actor,
      regime_key: key, effective_on: Date.new(2026, 1, 1), **dates)
  end

  def revision(regime, number: "GU20260010", mod: "1", from: date, to: nil)
    CertifiedPayrollWageDetermination.create!(company: company, project: project, project_regime: regime,
      wd_number: number, modification_number: mod, effective_on: from, ends_on: to, created_by: actor,
      wd_source_type: CertifiedPayrollWageDetermination::SOURCE_BY_REGIME.fetch(regime.regime_key))
  end

  def rate(wd, base, fringe, trade: carpenter)
    CertifiedPayrollWdRate.create!(company: company, wage_determination: wd, classification: trade,
      basic_hourly_rate: base, fringe_hourly_rate: fringe, created_by: actor)
  end

  def resolve(**options)
    described_class.resolve(**inputs.merge(options))
  end

  YAML.safe_load_file(Rails.root.join("spec/fixtures/certified_payroll/resolver_cases.yml")).each do |row|
    it row.fetch("name") do
      layers = row.fetch("layers")
      credit = BigDecimal(row.fetch("credit", "0"))
      resolver = described_class.new(**inputs, employee_base_rate: row.fetch("employee"), hours: row["hours"], plan_credit: credit)
      if layers.map(&:first).uniq.length != layers.length
        # CP-0.3 excludes concurrent rows of the same regime. Exercise the
        # two-DBRA arithmetic in §5.1 without weakening that constraint.
        wd = revision(layer)
        rate(wd, "16", "0")
        template = resolve.regime_floors.sole
        floors = layers.map { |_, base, fringe| template.with(base: BigDecimal(base), fringe: BigDecimal(fringe)) }
        allow(resolver).to receive(:floors_on_date).and_return(floors)
      else
        layers.each { |key, base, fringe| rate(revision(layer(key)), base, fringe) }
      end

      result = resolver.resolve
      expect(result.applied_basic_rate).to eq(BigDecimal(row.fetch("basic")))
      expect(result.applied_cash_fringe_rate).to eq(BigDecimal(row.fetch("cash")))
      expect(result.applied_wd_fringe_credit).to eq(BigDecimal(row.fetch("applied", "0")))
      expect(result.actual_plan_fringe_credit).to eq(layers.empty? ? BigDecimal("0") : credit)
      expect(result.binding_regime_keys).to match_array(row.fetch("binding"))
      expect(result.unrounded_cash_fringe_amount).to eq(BigDecimal(row["cash_amount"])) if row["cash_amount"]
      expect(resolver.resolve).to eq(result)
    end
  end

  it "records J1 layer, WD, rate and rule identities and each layer's shortfall, without writes" do
    federal = revision(layer, number: "GU20260001")
    guam = revision(layer("govguam_5gca_5801"), number: "2015-5693", mod: "Rev 27")
    trade = rate(federal, "15.48", "0")
    rate(guam, "15", "4.50")
    inputs
    result = TenantScope.with_company(company.id) do
      RlsSpecContext.strict { ActiveRecord::Base.while_preventing_writes { resolve(employee_base_rate: "18") } }
    end
    expect(result.rule_set_versions).to eq("federal_dbra" => 1, "govguam_5gca_5801" => 1)
    expect(result.regime_floors.first).to have_attributes(project_regime_id: federal.project_regime_id,
      wage_determination_id: federal.id, wd_rate_id: trade.id, rule_set_id: CertifiedPayroll::Rules.for(:federal_dbra, on: date).rule_set_id,
      base: BigDecimal("15.48"), fringe: BigDecimal("0"), excess_cash_offsets_fringe_allowed: true, cash_fringe_required: BigDecimal("0"))
    expect(result.regime_floors.last).to have_attributes(wage_determination_id: guam.id, wd_number: "2015-5693",
      modification_number: "Rev 27", excess_cash_offsets_fringe_allowed: false, cash_fringe_required: BigDecimal("4.50"))
    expect(result.trace.join(" ")).to include("GU20260001 Mod 1", "2015-5693", "cash required 4.5")
    expect(result).to be_frozen
    expect(result.to_h.values).to all(be_frozen)
    expect(result.regime_floors.flat_map { |floor| floor.to_h.values }).to all(be_frozen)
    expect(result.trace).to all(be_frozen)
  end

  {
    "2026-01-01" => nil, "2026-01-02" => "0", "2026-05-17" => "0",
    "2026-05-18" => "1", "2029-12-31" => "1"
  }.each do |day, mod|
    it "resolves J1 GU20260002 on #{day} to #{mod ? "Mod #{mod}" : 'a WD gap'}" do
      regime = layer
      old = revision(regime, number: "GU20260002", mod: "0", from: Date.new(2026, 1, 2), to: date - 1)
      current = revision(regime, number: "GU20260002")
      rate(old, "17", "0") # Synthetic earlier rate to make the boundary observable.
      rate(current, "18.03", "0")
      work_date = Date.iso8601(day)
      if mod
        result = resolve(work_date: work_date)
        expect(result.regime_floors.sole.modification_number).to eq(mod)
        expect(result.applied_basic_rate).to eq(BigDecimal(mod == "0" ? "17" : "18.03"))
      else
        expect { resolve(work_date: work_date) }.to raise_error(described_class::MissingRate, /WD.*federal_dbra.*2026-01-01/)
      end
    end
  end

  it "bounds an open WD by its layer, including a single-day layer" do
    rate(revision(layer(effective_on: date, ends_on: date)), "17.48", "1.25")
    expect(resolve.regime_floors.size).to eq(1)
    [ date - 1, date + 1 ].each do |day|
      expect(resolve(work_date: day, classification: nil).regime_floors).to be_empty
    end
  end

  it "selects the rule version independently of the WD and refuses a gap" do
    rate(revision(layer, from: date - 1), "16", "2")
    v1 = CertifiedPayrollRuleSet.find_by!(regime_key: "federal_dbra", version: 1)
    v1.update!(effective_to: date - 1)
    expect { resolve }.to raise_error(described_class::MissingRule, /federal_dbra.*2026-05-18/)
    v2 = CertifiedPayrollRuleSet.create!(regime_key: v1.regime_key, version: 2, effective_from: date,
      params: v1.params.merge("excess_cash_offsets_fringe_allowed" => false), source_citations: v1.source_citations,
      review_refs: v1.review_refs, approved_at: Time.current)
    first = resolve(work_date: date - 1, employee_base_rate: "18")
    second = resolve(employee_base_rate: "18")
    expect(first.regime_floors.sole.rule_set_id).to eq(v1.id)
    expect(first.applied_cash_fringe_rate).to eq(BigDecimal("0"))
    expect(second.regime_floors.sole.rule_set_id).to eq(v2.id)
    expect(second.rule_set_versions).to eq("federal_dbra" => 2)
    expect(second.applied_cash_fringe_rate).to eq(BigDecimal("2"))
  end

  it "uses each J2 trade's own floor, keeps fringe out of the premium and defers weekly rounding" do
    wd = revision(layer)
    rate(wd, "17.48", "1.25")
    rate(wd, "11.45", "0", trade: laborer)
    result = resolve(hours: 16)
    expect(result.weighted_ot_floor).to eq(BigDecimal("17.48"))
    expect(result.excess_cash_fringe_ot_treatment).to eq("include_full_cash_rate")
    expect(result.applied_basic_rate + result.applied_cash_fringe_rate).to eq(BigDecimal("18.73"))
    expect(result.applied_basic_rate * BigDecimal("1.5") + result.applied_cash_fringe_rate).to eq(BigDecimal("27.47"))
    expect(resolve(classification: laborer, hours: 20).weighted_ot_floor).to eq(BigDecimal("11.45"))
    project.update!(weighted_ot_floor_mode: "weekly_weighted_only", excess_cash_fringe_ot_treatment: "exclude_up_to_wd_fringe")
    expect(resolve).to have_attributes(weighted_ot_floor: nil, classification_floor: BigDecimal("17.48"),
      excess_cash_fringe_ot_treatment: "exclude_up_to_wd_fringe")
  end

  it "leaves half cents intact until the workweek totals are rounded once" do
    rate(revision(layer), "17.01", "1.01")
    line = resolve(hours: "0.5")
    expect(line.unrounded_basic_amount).to eq(BigDecimal("8.505"))
    expect(line.unrounded_cash_fringe_amount).to eq(BigDecimal("0.505"))
    expect((line.unrounded_cash_fringe_amount * 2).round(2, BigDecimal::ROUND_HALF_UP)).to eq(BigDecimal("1.01"))
  end

  it "accepts nil future inputs and records the H-2B rule without inventing a WD or an offset" do
    layer("guam_h2b_ccpwr")
    rate(revision(layer), "17.48", "1.25")
    result = resolve(overrides: { apprentice: nil, ccpwr_floor: nil, parity_floor: nil })
    expect(result.regime_floors.last).to have_attributes(regime_key: "guam_h2b_ccpwr", wage_determination_id: nil,
      base: nil, fringe: nil, excess_cash_offsets_fringe_allowed: false)
    expect(result.ccpwr_offsets_fringe).to be(false)
    expect(result.applied_cash_fringe_rate).to eq(BigDecimal("1.25"))
    expect { resolve(overrides: { ccpwr_floor: "19.10" }) }.to raise_error(described_class::InvalidInput)
  end

  it "flags covered hours for Copeland review and fails closed on deduction overrides" do
    rate(revision(layer), "17.48", "1.25")
    expect(resolve(hours: 8)).to be_copeland_review_required
    expect(resolve).to be_copeland_review_required
    expect(resolve(hours: 0)).not_to be_copeland_review_required
    %w[unclassified restricted].each do |category|
      expect { resolve(overrides: { deductions: [ { copeland_category: category } ] }) }
        .to raise_error(described_class::InvalidInput, /deductions/)
    end
  end

  it "pays private work at employee base and reports the advisory minimum without requiring a trade" do
    result = resolve(project: nil, classification: nil, employee_base_rate: "9", plan_credit: "5")
    expect(result.trace.join(" ")).to include("Guam minimum wage 9.25", "below")
    expect(result).to have_attributes(applied_basic_rate: BigDecimal("9"), actual_plan_fringe_credit: BigDecimal("0"),
      applied_cash_fringe_rate: BigDecimal("0"), weighted_ot_floor: nil)
    expect(result).not_to be_copeland_review_required
  end

  it "never borrows a missing classification rate from another layer, trade or revision" do
    regime = layer
    rate(revision(regime, mod: "0", from: date - 2, to: date - 1), "16", "2", trade: laborer)
    rate(revision(regime, number: "GU20260001"), "15.48", "0")
    rate(revision(layer("govguam_ch55")), "18", "0", trade: laborer)
    expect { resolve(classification: laborer) }.to raise_error(described_class::MissingRate, /LAB.*GU20260001 Mod 1.*2026-05-18/)
    expect { resolve(classification: nil) }.to raise_error(described_class::InvalidInput, /classification/)
  end

  it "retains a pending SF-1444 for review and refuses a denied conformance" do
    wd = revision(layer, number: "GU20260001")
    proposed = rate(wd, "14", "1", trade: laborer)
    proposed.update!(is_conformance: true, conformance_sf1444_status: "pending_dol")
    expect(resolve(classification: laborer).regime_floors.sole).to have_attributes(
      is_conformance: true, conformance_sf1444_status: "pending_dol", wd_rate_id: proposed.id)
    proposed.update!(conformance_sf1444_status: "denied")
    expect { resolve(classification: laborer) }.to raise_error(described_class::MissingRate, /denied.*LAB.*GU20260001 Mod 1/)
  end

  it "fails closed if the offset rule is absent or not a boolean" do
    rate(revision(layer), "16", "2")
    rules = CertifiedPayroll::Rules.for(:federal_dbra, on: date)
    [ {}, { "excess_cash_offsets_fringe_allowed" => "false" } ].each do |params|
      allow(CertifiedPayroll::Rules).to receive(:for).and_return(rules.with(params: params))
      expect { resolve(employee_base_rate: "18") }.to raise_error(described_class::MissingRule, /offset.*federal_dbra/)
    end
  end

  it "reports an ambiguous WD even if the database exclusion constraint is absent" do
    regime = layer
    revision(regime, mod: "0", from: date - 2, to: date - 1)
    revision(regime)
    resolver = described_class.new(**inputs)
    allow(resolver).to receive(:active_on_date).and_call_original
    allow(resolver).to receive(:active_on_date).with(a_kind_of(ActiveRecord::Associations::CollectionProxy)).and_return(regime.wage_determinations)
    expect { resolver.resolve }.to raise_error(described_class::AmbiguousRate, /Multiple.*WD.*federal_dbra/)
  end

  it "does not mistake layers hidden by the wrong tenant scope for private work" do
    rate(revision(layer), "17.48", "1.25")
    inputs
    TenantScope.with_company(create(:company).id) do
      expect { resolve }.to raise_error(described_class::InvalidInput, /tenant scope/)
    end
  end

  it "rejects cross-company inputs even before looking up layers" do
    other = create(:company)
    expect { resolve(company: other) }.to raise_error(described_class::InvalidInput, /employee/)
    other_actor = create(:user, company: other)
    foreign_project = CertifiedPayrollProject.create!(company: other, code: "P1", name: "Other", contractor_role: "prime", created_by: other_actor)
    foreign_trade = CertifiedPayrollClassification.create!(company: other, code: "CARP", name: "CARP", created_by: other_actor)
    expect { resolve(project: foreign_project) }.to raise_error(described_class::InvalidInput, /project/)
    expect { resolve(classification: foreign_trade) }.to raise_error(described_class::InvalidInput, /classification/)
  end

  it "rejects missing, negative, non-finite, Float and over-precision inputs without coercing to zero" do
    [ nil, "-1", "NaN", "Infinity", "abc", 12.5, "1.00001" ].each do |bad|
      expect { resolve(employee_base_rate: bad) }.to raise_error(described_class::InvalidInput, /employee_base_rate/)
      expect { resolve(plan_credit: bad) }.to raise_error(described_class::InvalidInput, /plan_credit/)
      expect { resolve(hours: bad) }.to raise_error(described_class::InvalidInput, /hours/) unless bad.nil?
    end
    expect { resolve(work_date: nil) }.to raise_error(described_class::InvalidInput, /work date/)
  end

  it "satisfies every floor with the least cash for seeded four-decimal inputs (BUILD_PLAN §6.2)" do
    random = Random.new(505)
    amount = -> { BigDecimal(random.rand(1..250_000)) / 10_000 }
    %w[federal_dbra govguam_5gca_5801 govguam_ch55].each { |key| rate(revision(layer(key)), "15", "1") }
    templates = resolve.regime_floors
    100.times do
      floors = templates.map { |floor| floor.with(base: amount.call, fringe: amount.call) }
      credit = amount.call
      employee_base = amount.call
      resolver = described_class.new(**inputs, employee_base_rate: employee_base, plan_credit: credit)
      allow(resolver).to receive(:floors_on_date).and_return(floors)
      result = resolver.resolve
      basic = result.applied_basic_rate
      cash = result.applied_cash_fringe_rate
      expect(basic).to eq([ employee_base, *floors.map(&:base) ].max)
      expect(cash).to be_a(BigDecimal).and be >= 0
      margins = floors.map do |floor|
        excess = floor.excess_cash_offsets_fringe_allowed ? basic - floor.base : BigDecimal("0")
        excess + credit + cash - floor.fringe
      end
      expect(margins.min).to be >= 0
      expect(margins.min).to be_zero if cash.positive?
    end
  end
end
