# frozen_string_literal: true

require "rails_helper"

RSpec.describe EmployeeProfiles::TaxFormsDue do
  let(:company) { create(:company) }
  let(:employee) { create(:employee, company: company) }
  let(:contractor) { create(:employee, :contractor, company: company) }

  def pay(worker, date, gross: 500, withheld: 0, type: worker.employment_type, status: :committed, **period)
    run = status == :committed ? create(:pay_period, :committed, company: company, pay_date: date, **period) : create(:pay_period, company: company, pay_date: date, **period)
    create(:payroll_item, pay_period: run, employee: worker, company: company, employment_type: type, gross_pay: gross, net_pay: gross - withheld, withholding_tax: withheld)
  end

  def due(worker, date)
    described_class.for(worker, date)
  end

  # IRS Instructions for Forms W-2 and W-3 (2026): furnish by February 1, 2027,
  # since January 31, 2027 is a Sunday. The 1099-NEC has the same rule.
  it "gives the 2026 forms' date, moved off Sunday, January 31, 2027" do
    pay(employee, Date.new(2026, 11, 20))
    [ Date.new(2026, 12, 27), Date.new(2027, 1, 31), Date.new(2027, 2, 1) ].each do |date|
      expect(due(employee, date)).to eq(tax_year: 2026, due_on: "2027-02-01")
    end
  end

  it "turns to the next year once the date has passed, for someone paid in it" do
    pay(employee, Date.new(2026, 11, 20))
    expect(due(employee, Date.new(2027, 2, 2))).to be_nil
    pay(employee, Date.new(2027, 1, 15))
    expect(due(employee, Date.new(2027, 2, 2))).to eq(tax_year: 2027, due_on: "2028-01-31")
  end

  it "uses the year-end checklist's own date, so the two never disagree" do
    pay(employee, Date.new(2025, 11, 20))
    expect(due(employee, Date.new(2026, 1, 10))).to eq(tax_year: 2025, due_on: YearEnd::FilingProgress.due_date(2025).iso8601)
    expect(YearEnd::FilingProgress.due_date(2025)).to eq(Date.new(2026, 2, 2))
  end

  it "promises nothing to someone not paid that year: a past worker, a draft, a voided run, or pay as a contractor only" do
    date = Date.new(2026, 12, 27)
    pay(employee, Date.new(2025, 11, 20))
    pay(employee, Date.new(2026, 11, 20), status: :draft)
    pay(employee, Date.new(2026, 10, 20), correction_status: "voided")
    pay(employee, Date.new(2026, 9, 20), gross: 9_000, type: "contractor")
    other = create(:employee, company: company)
    pay(other, Date.new(2026, 11, 20))
    expect(due(employee, date)).to be_nil
    expect(due(other, date)).to be_present
  end

  describe "a contractor's 1099-NEC" do
    before do
      InformationReturnThreshold.find_or_initialize_by(form_type: "1099_nec", tax_year: 2026)
        .update!(threshold_amount: 2_000, source_url: "https://www.irs.gov/instructions/i1099mec", effective_on: Date.new(2026, 1, 1))
    end

    it "is promised only once the year's pay reaches the threshold" do
      date = Date.new(2026, 12, 27)
      pay(contractor, Date.new(2026, 10, 20), gross: 1_999.99)
      expect(due(contractor, date)).to be_nil
      pay(contractor, Date.new(2026, 11, 20), gross: 0.01)
      expect(due(contractor, date)).to eq(tax_year: 2026, due_on: "2027-02-01")
      expect(Form1099NecAggregator.new(company, 2026).generate[:all_contractors].find { |row| row[:employee_id] == contractor.id }[:requires_filing]).to be(true)
    end

    it "is promised below the threshold when tax was withheld, and never without the year's threshold" do
      pay(contractor, Date.new(2026, 10, 20), gross: 300, withheld: 30)
      expect(due(contractor, Date.new(2026, 12, 27))).to be_present

      InformationReturnThreshold.where(tax_year: 2026).delete_all
      other = create(:employee, :contractor, company: company)
      pay(other, Date.new(2026, 10, 20), gross: 9_000)
      expect(due(other, Date.new(2026, 12, 27))).to be_nil
    end
  end
end
