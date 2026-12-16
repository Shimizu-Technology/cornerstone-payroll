# frozen_string_literal: true

require "rails_helper"

# docs/certified-payroll/CALCULATION_DESIGN.md §4 and §10 I2: every consumer
# that branches on the prevailing_wage_cash_fringe category, the tax rule's
# visibility, and cash fringe as taxable wages through posting and filing.
RSpec.describe "Certified payroll earning consumers (CP-1.3a §4, §10 I2)" do
  let(:setup) { certified_setup! }
  let(:company) { setup.fetch(:company) }
  let(:admin) { setup.fetch(:admin) }
  let(:j2) { j2_setup!(company, admin) }
  let(:worker) { joaquin!(company) }
  let(:run) { weekly_run!(company) }
  let(:fringe_key) { "prevailing_wage_cash_fringe" }
  let(:item) do
    open_certified_switch!(company, admin)
    certified_entries!(run, worker, admin, (8..12).map { |day| [ format("2026-06-%02d", day), 8, j2.fetch(:project), j2.fetch(:carpenter) ] })
    certified_calculate!(run, worker)
  end

  it "keeps the category out of the non-taxable list and adds it to the earning categories" do
    expect(PayrollItemEarning::CATEGORIES).to include(fringe_key)
    expect(PayrollEarningsRounding::NON_TAXABLE_CATEGORIES).not_to include(fringe_key)
  end

  it "gives the cash fringe its own stub kind on the statement path" do
    kinds = PayStubGenerator.new(item).send(:statement_earnings).to_h { |line| [ line[:label], line[:kind] ] }
    expect(kinds).to eq("PROJ-A Carpenter (Form Work Only)" => "regular", "PROJ-A Carpenter (Form Work Only) cash fringe" => fringe_key)
  end

  it "reads the category explicitly for YTD, so a classification name never reads as overtime or PTO" do
    breakdown = PayrollEarningsYtdBreakdown.allocate
    expect(breakdown.send(:semantic_for, fringe_key, "PROJ-A Sick Leave OT Helper cash fringe")).to eq(:prevailing_wage_cash_fringe)
  end

  it "counts worked hours, never fringe units, in QuickBooks-style lines, even when labels share a group, and prints per hour" do
    item
    lines = QuickbooksPayrollReportData.new(run.reload).earnings_lines_for(item.reload)
    expect(lines.first.hours).to eq(40) # Gross line: item hours worked.
    expect(lines.to_h { |line| [ line.label, line.hours ] }).to include("PROJ-A Carpenter (Form Work Only)" => 40,
      "PROJ-A Carpenter (Form Work Only) cash fringe" => nil)
    shared = item.payroll_item_earnings.find_by!(category: fringe_key)
    shared.update_columns(label: "PROJ-A Carpenter (Form Work Only)")
    lines = QuickbooksPayrollReportData.new(run.reload).earnings_lines_for(item.reload)
    expect(lines.find { |line| line.label == "PROJ-A Carpenter (Form Work Only)" }.hours).to eq(40)

    generator = PayrollSummaryByEmployeePdfGenerator.allocate
    generator.instance_variable_set(:@data, QuickbooksPayrollReportData.new(run.reload))
    allow(generator).to receive(:data).and_return(QuickbooksPayrollReportData.new(run.reload))
    label = generator.send(:employee_earnings_lines, item.reload).map(&:label).find { |text| text.include?("Carpenter") }
    expect(label).to include("$17.48/hour", "$1.25/hour")
  end

  it "shows the global rule only with the switch on, and always keeps a company override" do
    load Rails.root.join("db/seeds/prevailing_wage_cash_fringe_tax_rule.rb")
    keys = ->(include) { PayComponentRuleSnapshotBuilder.new(company: company, effective_on: Date.new(2026, 6, 19), include_certified_payroll: include).call["rules"].map { |rule| rule["component_key"] } }
    expect(keys.call(false)).not_to include(fringe_key)
    expect(keys.call(true)).to include(fringe_key)

    PayComponentTaxRule.create!(PrevailingWageCashFringeTaxRuleSeed::ATTRIBUTES.merge(company: company, display_name: "Company cash fringe",
      source_name: "Company override", approved_by: admin, approved_at: Time.current))
    rule = PayComponentRuleSnapshotBuilder.new(company: company, effective_on: Date.new(2026, 6, 19)).rule_for(fringe_key)
    expect(rule.fetch("display_name")).to eq("Company cash fringe")
  end

  it "I2: is taxable wages through posting and filing (7.2): FIT, SS and Medicare wages, W-2GU boxes 1, 3 and 5, 941-GU lines 5a and 5c" do
    item
    certified_commit!(run, admin)
    item.reload
    expect([ item.fit_taxable_wages, item.social_security_taxable_wages, item.medicare_taxable_wages ].map(&:to_d))
      .to eq([ BigDecimal("749.20") ] * 3)
    expect(W2GuTaxableWages.for_item(item).values_at(:box1, :ss_wages, :medicare)).to eq([ BigDecimal("749.20") ] * 3)

    posting = PayrollLiabilityPosting.find_by!(pay_period: run)
    expect(posting.component_rule_snapshot["rules"].map { |rule| rule["component_key"] }).to include(fringe_key)

    w2 = W2GuAggregator.new(company, 2026).generate
    expect(w2.fetch(:totals).values_at(:box1_wages_tips_other_comp, :box3_social_security_wages, :box5_medicare_wages_tips).map(&:to_d))
      .to eq([ BigDecimal("749.20") ] * 3)
    form = Form941GuAggregator.new(company, 2026, 2).generate
    # Form 941-GU has no line 2 (no federal income tax withholding on Guam); 5a and 5c carry the cash fringe.
    expect(form.fetch(:lines)[:line2_wages_tips_other]).to be_nil
    expect(form.fetch(:lines).values_at(:line5a_ss_wages, :line5c_medicare_wages).map { |value| BigDecimal(value.to_s) })
      .to eq([ BigDecimal("749.20") ] * 2)
    row = QuarterlyCompliancePacketBuilder.new(company, 2026, 2).send(:component_taxability).find { |entry| entry[:category] == fringe_key }
    expect(row).to include(guam_withholding_wages: true, swica_wages: true, social_security_wages: true, medicare_wages_tips: true,
      non_taxable: false)
  end
end
