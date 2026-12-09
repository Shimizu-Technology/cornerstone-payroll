# frozen_string_literal: true

require "rails_helper"

RSpec.describe LoanSchedules::StatementText do
  let(:company) { create(:company, name: "Synthetic Payroll Co") }
  let(:actor) { create(:user, company: company, name: "Synthetic Admin") }
  let(:employee) { create(:employee, company: company, first_name: "Alex", last_name: "Rivera", pay_rate: 25) }
  let(:period) { create(:pay_period, company: company, start_date: Date.new(2026, 12, 16), end_date: Date.new(2026, 12, 31), pay_date: Date.new(2026, 12, 31)) }
  let(:item) { create(:payroll_item, company: company, employee: employee, pay_period: period, hours_worked: 80, pay_rate: 25, gross_pay: 2000, net_pay: 1500) }
  let(:activation) { schedule_activation!(company, actor) }
  let(:loan) { scheduled_loan!(employee, actor: actor, name: "Truck loan", payment_amount: 100) }

  def build_line(**attrs)
    PayrollItemLoanScheduleLine.new({
      payroll_item: item, pay_period: period, employee_loan: loan, switch_activation: activation,
      slot_status: "scheduled", slot_basis: "schedule", slot_month: Date.new(2026, 12, 1),
      scheduled_amount: 100, missed_amount: 0, carried_in: 0, target: 100, taken: 100,
      carried_from: [], missed: [], balance_capped: false
    }.merge(attrs))
  end

  describe ".for_line" do
    it "returns no notes for a plain full scheduled payment with no carry" do
      expect(described_class.for_line(build_line)).to eq([])
      expect(described_class.compact_for_line(build_line)).to eq([])
    end

    it "returns no notes when target is zero" do
      line = build_line(slot_status: "not_scheduled", scheduled_amount: 0, target: 0, taken: 0)
      expect(described_class.for_line(line)).to eq([])
    end

    it "formats a single carried origin" do
      line = build_line(
        scheduled_amount: 100, carried_in: 50, target: 150, taken: 150,
        carried_from: [ { "pay_date" => "2026-11-25", "amount" => "50.00" } ]
      )
      expect(described_class.for_line(line)).to eq([ "Includes $50.00 carried from Nov 25, 2026" ])
      expect(described_class.compact_for_line(line)).to eq([ "incl. $50.00 carried" ])
    end

    it "formats two carried origins in the same year and across years" do
      same_year = build_line(
        scheduled_amount: 100, carried_in: 150, target: 250, taken: 250,
        carried_from: [
          { "pay_date" => "2026-10-23", "amount" => "100.00" },
          { "pay_date" => "2026-11-25", "amount" => "50.00" }
        ]
      )
      expect(described_class.for_line(same_year)).to eq([ "Includes $150.00 carried from Oct 23 and Nov 25, 2026" ])

      cross_year = build_line(
        scheduled_amount: 100, carried_in: 150, target: 250, taken: 250,
        carried_from: [
          { "pay_date" => "2025-12-31", "amount" => "100.00" },
          { "pay_date" => "2026-01-31", "amount" => "50.00" }
        ]
      )
      expect(described_class.for_line(cross_year)).to eq([ "Includes $150.00 carried from Dec 31, 2025 and Jan 31, 2026" ])
    end

    it "formats three origins and condenses more than three origins" do
      three_dates = build_line(
        scheduled_amount: 100, carried_in: 150, target: 250, taken: 250,
        carried_from: [
          { "pay_date" => "2026-09-25", "amount" => "50.00" },
          { "pay_date" => "2026-10-23", "amount" => "50.00" },
          { "pay_date" => "2026-11-25", "amount" => "50.00" }
        ]
      )
      expect(described_class.for_line(three_dates)).to eq([ "Includes $150.00 carried from Sep 25, Oct 23 and Nov 25, 2026" ])

      four_dates = build_line(
        scheduled_amount: 100, carried_in: 200, target: 300, taken: 300,
        carried_from: [
          { "pay_date" => "2026-06-25", "amount" => "50.00" },
          { "pay_date" => "2026-07-24", "amount" => "50.00" },
          { "pay_date" => "2026-08-25", "amount" => "50.00" },
          { "pay_date" => "2026-09-24", "amount" => "50.00" }
        ]
      )
      expect(described_class.for_line(four_dates)).to eq([ "Includes $200.00 carried from Sep 24, 2026 and 3 earlier paydays" ])
    end

    it "formats short deductions alongside carry info" do
      line = build_line(
        scheduled_amount: 100, carried_in: 50, target: 150, taken: 90,
        carried_from: [ { "pay_date" => "2026-11-25", "amount" => "50.00" } ]
      )
      expect(described_class.for_line(line)).to eq([
        "Includes $50.00 carried from Nov 25, 2026",
        "$90.00 of $150.00 taken; $60.00 carries to your next scheduled payday"
      ])
      expect(described_class.compact_for_line(line)).to eq([
        "incl. $50.00 carried",
        "$60.00 short, carries"
      ])
    end

    it "formats skipped scheduled payments" do
      line = build_line(scheduled_amount: 100, target: 100, taken: 0)
      expect(described_class.for_line(line)).to eq([
        "Truck loan: $100.00 scheduled for this payday was not taken and carries to your next scheduled payday."
      ])
      expect(described_class.compact_for_line(line)).to eq([ "not taken, carries" ])
    end

    it "formats final balance-capped payments only when the full target is taken" do
      paid_off = build_line(scheduled_amount: 30, target: 30, taken: 30, balance_capped: true)
      expect(described_class.for_line(paid_off)).to eq([ "Final payment; loan paid off" ])
      expect(described_class.compact_for_line(paid_off)).to eq([ "final payment" ])

      still_short = build_line(scheduled_amount: 30, target: 30, taken: 20, balance_capped: true)
      expect(described_class.for_line(still_short)).to eq([
        "$20.00 of $30.00 taken; $10.00 carries to your next scheduled payday"
      ])
    end

    it "formats off-cycle collect runs and emits nothing when skipped on a collect run" do
      collected = build_line(
        slot_status: "collect_only", slot_basis: "run_override",
        scheduled_amount: 0, carried_in: 50, target: 50, taken: 50,
        carried_from: [ { "pay_date" => "2026-11-25", "amount" => "50.00" } ]
      )
      expect(described_class.for_line(collected)).to eq([
        "Carried amount from Nov 25, 2026 collected on this payroll"
      ])
      expect(described_class.compact_for_line(collected)).to eq([ "incl. $50.00 carried" ])

      skipped_collect = build_line(
        slot_status: "collect_only", slot_basis: "run_override",
        scheduled_amount: 0, carried_in: 50, target: 50, taken: 0,
        carried_from: [ { "pay_date" => "2026-11-25", "amount" => "50.00" } ]
      )
      expect(described_class.for_line(skipped_collect)).to eq([])
    end

    it "formats covered missed-month installments" do
      line = build_line(
        scheduled_amount: 100, missed_amount: 100, target: 200, taken: 200,
        missed: [ { "month" => "2026-11-01", "slot_pay_date" => "2026-11-15", "amount" => "100.00", "covered" => true, "decision_id" => 12 } ]
      )
      expect(described_class.for_line(line)).to eq([
        "Includes $100.00 for November 2026, not taken on Nov 15, 2026"
      ])
      expect(described_class.compact_for_line(line)).to eq([ "incl. $100.00 prior mo." ])
    end
  end
end
