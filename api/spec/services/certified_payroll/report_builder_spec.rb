# frozen_string_literal: true

require "rails_helper"

# docs/certified-payroll/BUILD_PLAN.md CP-1.5: two ReportBuilder details that
# only show with uncommon data. Synthetic data only.
RSpec.describe CertifiedPayroll::ReportBuilder do
  let(:builder) { described_class.allocate }

  describe "itemized Other deductions" do
    let(:deduction) do
      Struct.new(:label, :amount, :employer_contribution, keyword_init: true) do
        def employer_contribution? = employer_contribution
      end
    end
    let(:item_class) { Struct.new(:retirement_payment, :roth_retirement_payment, :payroll_item_deductions, keyword_init: true) }

    def other(items, total)
      builder.send(:other_deductions, items, BigDecimal(total))
    end

    it "puts an unitemized remainder (a loan, custom deduction or adjustment) under one line instead of failing" do
      item = item_class.new(retirement_payment: 0, roth_retirement_payment: 0, payroll_item_deductions: [])
      expect(other([ item ], "25.00")).to eq([ { "label" => "Other deductions", "amount" => "25.00" } ])
    end

    it "adds the remainder beside the typed rows, adds to a typed row already called Other deductions, and drops zero lines" do
      rows = [
        deduction.new(label: "Medical premium", amount: "14.01", employer_contribution: false),
        deduction.new(label: "Employer match", amount: "50.00", employer_contribution: true),
        deduction.new(label: "Other deductions", amount: "5.00", employer_contribution: false)
      ]
      item = item_class.new(retirement_payment: "10.00", roth_retirement_payment: 0, payroll_item_deductions: rows)
      expect(other([ item ], "39.01")).to eq([
        { "label" => "Medical premium", "amount" => "14.01" },
        { "label" => "Other deductions", "amount" => "15.00" },
        { "label" => "Retirement", "amount" => "10.00" }
      ])
      # A remainder that cancels the typed Other row leaves no zero line behind.
      expect(other([ item ], "24.01").map { |entry| entry.fetch("label") }).to eq([ "Medical premium", "Retirement" ])
    end
  end

  describe "splitting a row by overtime premium" do
    let(:line_class) { Struct.new(:id, :overtime_hours, :ot_premium_rate, keyword_init: true) }

    it "compares premiums as numbers, so a premium of 10 or more sorts after one under 10" do
      straight = line_class.new(id: 1, overtime_hours: BigDecimal("0"), ot_premium_rate: nil)
      low = line_class.new(id: 2, overtime_hours: BigDecimal("2"), ot_premium_rate: BigDecimal("8.74"))
      high = line_class.new(id: 3, overtime_hours: BigDecimal("3"), ot_premium_rate: BigDecimal("10"))
      groups = builder.send(:split_by_premium, [ high, straight, low ])
      # Straight-time-only lines join the lowest premium's row ("10.0000" < "8.7400" as strings would pick 10).
      expect(groups.map { |group| group.map(&:id) }).to eq([ [ 1, 2 ], [ 3 ] ])
    end

    it "keeps one row when every overtime line has the same premium" do
      lines = [ line_class.new(id: 1, overtime_hours: BigDecimal("1"), ot_premium_rate: BigDecimal("12.5")),
                line_class.new(id: 2, overtime_hours: BigDecimal("2"), ot_premium_rate: BigDecimal("12.50")) ]
      expect(builder.send(:split_by_premium, lines)).to eq([ lines ])
    end
  end

  # CP-1.8b: a non-money revision proves its amounts didn't move by this digest, so every figure a row prints or derives
  # pay from is in it, and the corrections list (provenance) isn't.
  describe "the tie-out money digest" do
    let(:row) do
      { "employee_id" => 1, "st_hours" => "32.0000", "ot_hours" => "0.0000", "basic_rate" => "30.0000", "ot_rate" => "45.0000",
        "st_basic_amount" => "960.00", "ot_premium_amount" => "0.00", "fringe_credit_total" => "0.00",
        "applied_wd_fringe_credit_total" => "0.00", "cash_in_lieu_rates" => [ "5.0000" ], "cash_in_lieu_total" => "160.00",
        "apprentice" => false, "apprentice_level" => nil, "project_gross" => "1120.00", "daily" => [], "classification_code" => "CARP" }
    end
    let(:worker) { { "employee_id" => 1, "all_work" => { "gross" => "1120.00" } } }

    def money(rows, workers = [ worker ])
      allow(builder).to receive(:lines).and_return([])
      builder.send(:tie_out, rows, workers).fetch("money_sha256")
    end

    it "moves with a cent on any row figure or the apprentice status, and not with a label or the corrections list" do
      base = money([ row ])
      { "st_basic_amount" => "960.01", "ot_premium_amount" => "0.01", "applied_wd_fringe_credit_total" => "0.01",
        "cash_in_lieu_rates" => [ "5.0100" ], "apprentice" => true, "apprentice_level" => "Level 1" }.each do |field, value|
        expect(money([ row.merge(field => value) ])).not_to eq(base), field
      end
      expect(money([ row.merge("classification_code" => "CARP-F") ])).to eq(base)
      expect(money([ row ], [ worker.deep_merge("all_work" => { "corrections" => [ { "payroll_item_id" => 9 } ] }) ])).to eq(base)
    end

    it "gives the same digest for rows and workers whose keys come back from jsonb in another order" do
      reordered = row.to_a.reverse.to_h.merge("daily" => [ { "st_hours" => "8.0000", "date" => "2026-06-08" } ])
      in_order = row.merge("daily" => [ { "date" => "2026-06-08", "st_hours" => "8.0000" } ])
      expect(described_class.money_digest([ reordered ], [ worker ])).to eq(described_class.money_digest([ in_order ], [ worker ]))
      expect(money([ in_order ])).to eq(described_class.money_digest([ in_order ], [ worker ]))
    end
  end
end
