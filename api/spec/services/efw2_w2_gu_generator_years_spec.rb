# frozen_string_literal: true

require "rails_helper"

# Year-keyed behaviour of the EFW2 W-2GU generator (#815). Everything here is synthetic.
#
# The TY2027 SSA edition of Pub 42-007 is not published yet, so the 2027 layout is the TY2026 v4
# layout, unchanged. These examples pin that assumption byte for byte, so a later SSA change shows
# up as a failing spec instead of a silently wrong filing.
RSpec.describe Efw2W2GuGenerator, "tax years" do
  let(:company) do
    create(:company, name: "Island Bakery", ein: "66-1234567", establishment_number: "A001",
      filing_contact_name: "Employer Contact", phone: "6715554321", email: "employer@example.com",
      address_line1: "2 Palm St", address_line2: nil, city: "Tamuning", state: "GU", zip: "96913")
  end
  let(:employee) do
    create(:employee, company: company, first_name: "Jordan", middle_name: "A", last_name: "Cruz", name_suffix: nil,
      ssn_encrypted: "123-45-6789", address_line1: "123 Main St", city: "Hagatna", state: "GU", zip: "96910")
  end
  let(:submitter) do
    FilingSubmitter.create!(organization: company.organization, ein: "66-7654321", name: "Practice", address_line1: "1 Main",
      city: "Hagatna", state: "GU", zip: "96910", contact_name: "Dafne", contact_phone: "6715551234",
      contact_email: "filing@example.com", bso_user_id: "ABCDEFGH")
  end
  let(:reviewer) { create(:user, company: company, organization: company.organization, role: "accountant", name: "Alex Reviewer", email: "alex@example.com") }

  # Independent positional reader: one-based inclusive fields, no generator map.
  def field(records, type, first, last)
    records.find { |r| r[0, 2] == type }.byteslice(first - 1, last - first + 1)
  end

  def commit_paycheck(year, **attrs)
    period = create(:pay_period, :committed, company: company, start_date: Date.new(year, 9, 1), end_date: Date.new(year, 9, 14), pay_date: Date.new(year, 9, 18))
    create(:payroll_item, company: company, employee: employee, pay_period: period, **attrs)
  end

  def classify(item, year, cash_tips:, overtime:)
    YearEndBox12Classification.create!(
      company: company, employee: employee, tax_year: year, source_scope: "payroll_item", payroll_item: item,
      classification_method: "pos_tender_reconciliation", evidence_reference: "Synthetic POS tender summary #{year}",
      cash_tips_reported: cash_tips, qualified_overtime_compensation: overtime,
      reviewed_by: reviewer, reviewed_by_name: reviewer.name, reviewed_by_email: reviewer.email,
      reviewed_by_role: reviewer.role, reviewed_at: Time.current
    )
  end

  # $52,000 gross: $50,000 Social Security wages plus $2,000 reported tips, TP $1,500.00 and TT $850.25 once classified.
  def tipped_paycheck(year)
    commit_paycheck(year, gross_pay: 52_000, reported_tips: 2000, cash_tips_reported: nil, overtime_hours: 10, qualified_overtime_compensation: nil,
      withholding_tax: 4000, fit_taxable_wages: 52_000, social_security_taxable_wages: 50_000, social_security_taxable_tips: 2000,
      medicare_taxable_wages: 52_000, social_security_tax: 3224, medicare_tax: 754)
  end

  def untipped_paycheck(year)
    commit_paycheck(year, gross_pay: 52_000, reported_tips: 0, cash_tips_reported: 0, qualified_overtime_compensation: 0,
      withholding_tax: 4000, fit_taxable_wages: 52_000, social_security_taxable_wages: 52_000, social_security_taxable_tips: 0,
      medicare_taxable_wages: 52_000, social_security_tax: 3224, medicare_tax: 754)
  end

  def generated(year)
    described_class.new(company: company, year: year, submitter: submitter).generate
  end

  [ 2026, 2027 ].each do |year|
    describe "tax year #{year} from the aggregator and Box 12 classification records" do
      it "writes reviewed TP and TT amounts and the Box 14b code at the SSA positions" do
        create(:employee_tipped_occupation, employee: employee, occupation_code: "101", effective_from: Date.new(year, 1, 1))
        classify(tipped_paycheck(year), year, cash_tips: 1500, overtime: 850.25)

        file = generated(year)
        records = file.split("\r\n")
        expect(records.map { |r| r[0, 2] }).to eq(%w[RA RE RW RO RT RU RF])
        expect(records.map(&:bytesize)).to eq([ 512 ] * 7)
        expect(file).to end_with("\r\n")
        expect(field(records, "RE", 3, 6)).to eq(year.to_s)
        expect(field(records, "RW", 210, 220)).to eq("00005000000") # Box 3
        expect(field(records, "RW", 221, 231)).to eq("00000322400") # Box 4
        expect(field(records, "RW", 232, 242)).to eq("00005200000") # Box 5
        expect(field(records, "RW", 254, 264)).to eq("00000200000") # Box 7
        expect(field(records, "RO", 363, 373)).to eq("00005200000") # Box 1 (RO)
        expect(field(records, "RO", 374, 384)).to eq("00000400000") # Box 2 (RO)
        expect(field(records, "RO", 232, 242)).to eq("00000150000") # Box 12 TP
        expect(field(records, "RO", 243, 253)).to eq("00000085025") # Box 12 TT
        expect(field(records, "RU", 310, 324)).to eq("000000000150000")
        expect(field(records, "RU", 325, 339)).to eq("000000000085025")
        expect(field(records, "RW", 490, 495)).to eq("101   ") # Box 14b
        expect(field(records, "RF", 8, 16)).to eq("000000001")
      end

      it "writes zero TP/TT and blank Box 14b when the employee has neither" do
        untipped_paycheck(year)

        records = generated(year).split("\r\n")
        expect(field(records, "RW", 210, 220)).to eq("00005200000")
        expect(field(records, "RO", 232, 242)).to eq("0" * 11)
        expect(field(records, "RO", 243, 253)).to eq("0" * 11)
        expect(field(records, "RU", 310, 324)).to eq("0" * 15)
        expect(field(records, "RU", 325, 339)).to eq("0" * 15)
        expect(field(records, "RW", 490, 495)).to eq(" " * 6)
      end

      it "refuses to write an unreviewed TP/TT estimate" do
        create(:employee_tipped_occupation, employee: employee, occupation_code: "101", effective_from: Date.new(year, 1, 1))
        tipped_paycheck(year)

        expect { generated(year) }.to raise_error(described_class::InvalidFile, /Box 12 TP.*unresolved.*Box 12 TT.*unresolved/m)
      end
    end
  end

  describe "literal 512-byte golden records for the same synthetic filing" do
    [ 2026, 2027 ].each do |year|
      it "matches spec/fixtures/efw2_#{year}_aggregated_golden.txt" do
        create(:employee_tipped_occupation, employee: employee, occupation_code: "101", effective_from: Date.new(year, 1, 1))
        classify(tipped_paycheck(year), year, cash_tips: 1500, overtime: 850.25)

        path = Rails.root.join("spec/fixtures/efw2_#{year}_aggregated_golden.txt")
        expected = path.read.lines(chomp: true)
        expect(expected.map(&:bytesize)).to eq([ 512 ] * 7)
        expect(generated(year).split("\r\n")).to eq(expected)
      end
    end

    # The 2026 golden was written by the generator as it stood before 2027 support; it must never need regeneration.
    it "differs between 2026 and 2027 only in the RE tax year" do
      goldens = %w[2026 2027].map { |y| Rails.root.join("spec/fixtures/efw2_#{y}_aggregated_golden.txt").read.lines(chomp: true) }
      diff = goldens.transpose.each_with_index.reject { |(a, b), _| a == b }
      expect(diff.map { |_, index| index }).to eq([ 1 ])
      re2026, re2027 = diff.first.first
      expect([ re2026[2, 4], re2027[2, 4] ]).to eq(%w[2026 2027])
      # Everything else in the RE record (the RE identifier and bytes 7-512) is identical.
      expect(re2026[0, 2]).to eq(re2027[0, 2])
      expect(re2026[6..]).to eq(re2027[6..])
      expect(re2026[6..].bytesize).to eq(506)
    end
  end

  describe "year-keyed Social Security limits" do
    let(:row) do
      described_class::BOXES.zip([ 300_000, 4000, 100_000, 6200, 300_000, 4350, 0 ]).to_h.merge(employee_id: employee.id, box12: [])
    end
    let(:report) { { meta: { year: 2027 }, employees: [ row ], totals: row.slice(*described_class::BOXES) } }

    def problems_for(year)
      described_class.new(company: company, year: year, submitter: submitter, report: report).structured_problems
    end

    it "uses the published SSA wage base and maximum tax for each supported year" do
      expect(described_class.published_wage_base_cents(2026)).to eq(18_450_000)
      expect(described_class.published_wage_base_cents(2027)).to eq(19_230_000)
      expect(described_class.ss_tax_max_cents_for(18_450_000)).to eq(1_143_900) # $11,439.00
      expect(described_class.ss_tax_max_cents_for(19_230_000)).to eq(1_192_260) # $11,922.60
    end

    it "accepts wages up to the 2027 base and blocks one cent over, with the 2027 maximum tax" do
      row[:box3_social_security_wages] = 192_300
      row[:box4_social_security_tax_withheld] = 11_922.60
      expect(problems_for(2027)).to be_empty

      row[:box3_social_security_wages] = 192_300.01
      row[:box4_social_security_tax_withheld] = 11_922.61
      expect(problems_for(2027)).to include(
        hash_including(code: :ss_wage_base_exceeded, message: /exceed 2027 wage base/),
        hash_including(code: :ss_tax_max_exceeded, message: /exceeds \$11,922\.60/)
      )
    end

    it "keeps the 2026 base and maximum tax exact" do
      row[:box3_social_security_wages] = 184_500
      row[:box4_social_security_tax_withheld] = 11_439
      expect(problems_for(2026)).to be_empty

      row[:box3_social_security_wages] = 184_500.01
      row[:box4_social_security_tax_withheld] = 11_439.01
      expect(problems_for(2026)).to include(
        hash_including(code: :ss_wage_base_exceeded, message: /exceed 2026 wage base/),
        hash_including(code: :ss_tax_max_exceeded, message: /exceeds \$11,439\.00/)
      )
    end

    it "applies the 2027 base to 2027 only: wages between the two bases pass in 2027 and block in 2026" do
      row[:box3_social_security_wages] = 190_000
      row[:box4_social_security_tax_withheld] = 11_780
      expect(problems_for(2027)).to be_empty
      expect(problems_for(2026).pluck(:code)).to include(:ss_wage_base_exceeded, :ss_tax_max_exceeded)
    end

    it "rounds the maximum tax half up, never truncating, for a wage base that is not a $5 multiple" do
      # 6.2% of $192,303 is $11,922.786, which rounds to $11,922.79 (truncation would give $11,922.78).
      expect(described_class.ss_tax_max_cents_for(19_230_300)).to eq(1_192_279)
      expect(described_class.ss_tax_max_cents_for(19_230_001)).to eq(1_192_260) # 1192260.062 rounds down
      expect(described_class.ss_tax_max_cents_for(19_230_009)).to eq(1_192_261) # 1192260.558 rounds up
    end

    describe "with a stored AnnualTaxConfig base that differs from the published value" do
      def store_wage_base(year, amount)
        config = AnnualTaxConfig.find_by(tax_year: year) || create(:annual_tax_config, tax_year: year)
        config.update_columns(ss_wage_base: amount)
        config
      end

      it "does not loosen the 2026 checks when the stored base is higher" do
        store_wage_base(2026, 200_000)
        row[:box3_social_security_wages] = 190_000
        row[:box4_social_security_tax_withheld] = 11_780

        expect(problems_for(2026)).to include(
          hash_including(code: :ss_wage_base_exceeded, message: /exceed 2026 wage base/),
          hash_including(code: :ss_tax_max_exceeded, message: /exceeds \$11,439\.00/)
        )
        expect { described_class.new(company: company, year: 2026, submitter: submitter, report: report).generate }
          .to raise_error(described_class::InvalidFile, /wage base/)
      end

      it "does not reject a valid file when the stored base is lower" do
        [ 2026, 2027 ].each do |year|
          store_wage_base(year, 150_000)
          row[:box3_social_security_wages] = year == 2026 ? 184_500 : 192_300
          row[:box4_social_security_tax_withheld] = year == 2026 ? 11_439 : 11_922.60

          expect(problems_for(year)).to be_empty
        end
      end

      it "reports the difference as an employer readiness problem and nothing when the stored value matches" do
        store_wage_base(2026, 200_000)
        problem = described_class.stored_wage_base_problem(2026)
        expect(problem).to include(scope: :employer, employee_id: nil, code: :ss_wage_base_config_mismatch)
        expect(problem[:message]).to include("$200,000.00", "$184,500.00")

        store_wage_base(2026, 184_500)
        expect(described_class.stored_wage_base_problem(2026)).to be_nil
        expect(described_class.stored_wage_base_problem(2025)).to be_nil
      end
    end

    it "blocks years the layout does not cover" do
      [ 2025, 2028 ].each do |year|
        expect(problems_for(year)).to include(hash_including(code: :year_unsupported, message: "Only tax years 2026 and 2027 are supported by this EFW2 layout"))
      end
    end

    it "marks 2027 as a provisional layout and 2026 as published" do
      expect(described_class.provisional_layout?(2026)).to be(false)
      expect(described_class.provisional_layout?(2027)).to be(true)
      expect(described_class::LAYOUT_SOURCES.fetch(2026)).to include("Version 4")
      expect(described_class::LAYOUT_SOURCES.fetch(2027)).to include("not yet published")
    end
  end

  describe "cutover overlap blockers for tax year 2027" do
    let(:row) do
      described_class::BOXES.zip([ 300_000, 4000, 100_000, 6200, 300_000, 4350, 0 ]).to_h.merge(employee_id: employee.id, box12: [])
    end
    let(:report) { { meta: { year: 2027 }, employees: [ row ], totals: row.slice(*described_class::BOXES) } }
    let(:generator) { described_class.new(company: company, year: 2027, submitter: submitter, report: report) }

    def decide_prior_provider(year, through)
      create(:payroll_filing_responsibility, :annual, company: company, tax_year: year, prior_provider_through: through)
    end

    it "blocks a 2027 paycheck on or before the prior provider's through date" do
      commit_paycheck(2027, gross_pay: 1000, withholding_tax: 0, fit_taxable_wages: 1000, social_security_taxable_wages: 1000,
        social_security_taxable_tips: 0, medicare_taxable_wages: 1000, social_security_tax: 62, medicare_tax: 14.5)
      decide_prior_provider(2027, Date.new(2027, 9, 30))

      expect(generator.structured_problems).to include(
        hash_including(scope: :employer, code: :prior_provider_overlap_unresolved, message: /on or before 2027-09-30/)
      )
      expect { generator.generate }.to raise_error(described_class::InvalidFile, /prior provider's filing period/)
    end

    it "does not block when the 2027 paycheck is after the through date" do
      commit_paycheck(2027, gross_pay: 1000, withholding_tax: 0, fit_taxable_wages: 1000, social_security_taxable_wages: 1000,
        social_security_taxable_tips: 0, medicare_taxable_wages: 1000, social_security_tax: 62, medicare_tax: 14.5)
      decide_prior_provider(2027, Date.new(2027, 3, 31))

      expect(generator.structured_problems.pluck(:code)).not_to include(:prior_provider_overlap_unresolved)
    end

    it "blocks on an unresolved 2027 bridge overlap and queries it for the report year" do
      item = commit_paycheck(2027, gross_pay: 1000, withholding_tax: 0, fit_taxable_wages: 1000, social_security_taxable_wages: 1000,
        social_security_taxable_tips: 0, medicare_taxable_wages: 1000, social_security_tax: 62, medicare_tax: 14.5)
      overlap = instance_double(PayrollBridgeOverlap::Overlap, payroll_item: item)
      bridge = instance_double(PayrollBridgeOverlap, w2_blocking: [ overlap ])
      allow(PayrollBridgeOverlap).to receive(:new).and_return(bridge)

      expect(generator.structured_problems).to include(
        hash_including(scope: :employee, employee_id: employee.id, code: :cutover_overlap_unresolved, message: /overlaps an imported historical balance cutover/)
      )
      expect { generator.generate }.to raise_error(described_class::InvalidFile, /resolve the cutover overlap/)
      expect(PayrollBridgeOverlap).to have_received(:new).with(company_id: company.id, year: 2027).at_least(:once)
    end
  end
end
