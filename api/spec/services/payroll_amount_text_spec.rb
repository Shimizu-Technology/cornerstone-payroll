# frozen_string_literal: true

require "rails_helper"

# Issue #1407. The rule every typed or imported custom amount goes through.
RSpec.describe PayrollAmountText do
  def words(text, whose)
    "#{whose}: \u201C#{text}\u201D isn't an amount of money. Type only the number, like 1000.00."
  end

  it "refuses text that isn't a plain number, naming the person, the line and the text" do
    expect(described_class.message([ { "label" => "Bonus", "amount" => "500abc" } ], person: "Theo Sample"))
      .to eq(words("500abc", "Theo Sample's Bonus"))
    [ "1,000", "$25", "12.5.0", "25 dollars", "abc", "Infinity", "NaN", true ].each do |text|
      expect(described_class.message([ { label: "Bonus", amount: text } ], person: "Theo Sample")).to be_present, text.inspect
    end
  end

  it "accepts numbers, numbers as text and a blank amount, which stays 0 as before" do
    [ 500, 500.25, BigDecimal("500.25"), "500", " 500.25 ", "-12.50", ".5", "", nil ].each do |amount|
      expect(described_class.message([ { label: "Bonus", amount: amount } ], person: "Theo Sample")).to be_nil, amount.inspect
    end
    expect(described_class.message(nil, person: "Theo Sample")).to be_nil
  end

  it "reads only the lists a request sends, in order" do
    params = { "custom_deductions" => [ { "label" => "Uniform", "amount" => "1,000" } ],
               "payroll_adjustments" => [ { "label" => "Phone", "amount" => "x" } ] }
    expect(described_class.first_message(params, described_class::PAYCHECK_LISTS, person: "Ana Example"))
      .to eq(words("1,000", "Ana Example's Uniform"))
    expect(described_class.first_message(params, %w[custom_earnings], person: "Ana Example")).to be_nil
  end

  # Amounts saved before this check are read as they always were, so no
  # payroll that was already calculated changes or stops (see the PR).
  it "leaves a saved unreadable earning paying what it paid before" do
    expect(PayrollEarningsRounding.line_amount("500abc")).to eq(BigDecimal("500.00"))
    expect(PayrollEarningsRounding.line_amount("1,000")).to eq(BigDecimal("1.00"))
    expect(PayrollItem.normalize_custom_deduction_entries([ { "label" => "Uniform", "amount" => "1,000" } ])).to eq([])
  end

  describe "an imported one-time line" do
    let(:company) { create(:company) }
    let(:period) { create(:pay_period, company: company, pay_date: Date.new(2026, 12, 31)) }
    let(:component) do
      { label: "Bonus", amount: "1,000", kind: "addition", tax_treatment: "taxable_addition", category: "other",
        component_type: "BONUS", source: "workbook", effective_pay_date: "2026-12-31" }
    end

    it "says the amount isn't a number, instead of that it isn't positive" do
      applier = PayrollIntake::ComponentApplier.new(pay_period: period)
      expect { applier.validate!(component, person: "Theo Sample") }.to raise_error(ArgumentError, words("1,000", "Theo Sample's Bonus"))
      expect(applier.validate!(component.merge(amount: BigDecimal("1000")))).to include(amount: BigDecimal("1000"))
    end
  end
end
