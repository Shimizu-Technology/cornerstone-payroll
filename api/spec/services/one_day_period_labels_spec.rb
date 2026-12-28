# frozen_string_literal: true

require "rails_helper"
require "pdf/reader"

# A one-day bonus run prints its one date, not "12/24/2026 - 12/24/2026".
RSpec.describe "One-day period labels" do
  let(:company) { create(:company, name: "One Day Label Company") }
  let(:one_day) { Date.new(2026, 12, 24) }
  let(:bonus_run) do
    PayPeriod.create!(company: company, run_purpose: "bonus", includes_base_salary: false, includes_recurring_items: false,
      start_date: one_day, end_date: one_day, pay_date: one_day, status: "committed", committed_at: Time.current)
  end
  let(:employee) { create(:employee, company: company, first_name: "Casey", last_name: "Example", employment_type: "hourly", pay_rate: 12) }
  let(:payroll_item) do
    create(:payroll_item, :with_check, pay_period: bonus_run, employee: employee, check_number: "2001", pay_rate: 12,
      hours_worked: 0, bonus: 100, gross_pay: 100, net_pay: 85, withholding_tax: 7.35, social_security_tax: 6.2,
      medicare_tax: 1.45, total_deductions: 15)
  end

  def pdf_text(pdf)
    PDF::Reader.new(StringIO.new(pdf)).pages.map(&:text).join("\n")
  end

  it "joins two dates, or prints one when they are the same" do
    expect(DateRangeLabel.join("12/14/2026", "12/27/2026")).to eq("12/14/2026 - 12/27/2026")
    expect(DateRangeLabel.join("Dec 14, 2026", "Dec 27, 2026", " – ")).to eq("Dec 14, 2026 – Dec 27, 2026")
    expect(DateRangeLabel.join("12/24/2026", "12/24/2026")).to eq("12/24/2026")
  end

  it "labels the run and its pay period file with one date" do
    expect(bonus_run.period_description).to eq("12/24/2026")
    expect(PayrollSubmissions::PeriodLabel.call(one_day, one_day)).to eq("Dec 24, 2026")
    expect(PayrollSubmissions::PeriodLabel.call(Date.new(2026, 12, 14), Date.new(2026, 12, 27))).to eq("Dec 14–27, 2026")
  end

  it "prints one date on the pay stub" do
    text = pdf_text(PayStubGenerator.new(payroll_item).generate)
    expect(text).to include("12/24/2026")
    expect(text).not_to include("12/24/2026 - 12/24/2026")
  end

  it "prints one date on the check and its default memo" do
    generator = CheckGenerator.new(payroll_item)
    expect(generator.send(:resolve_memo_text)).to eq("Payroll 12/24/2026")
    expect(pdf_text(generator.generate)).not_to include("12/24/2026 - 12/24/2026")
  end

  it "keeps two dates for a regular run" do
    regular = create(:pay_period, :committed, company: company, start_date: Date.new(2026, 12, 14),
      end_date: Date.new(2026, 12, 27), pay_date: Date.new(2026, 12, 31))
    expect(regular.period_description).to eq("12/14/2026 - 12/27/2026")
  end
end
