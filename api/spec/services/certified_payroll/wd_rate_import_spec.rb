# frozen_string_literal: true

require "rails_helper"

# docs/certified-payroll/BUILD_PLAN.md CP-0.4: pasted or uploaded rates for one
# wage determination revision, with a preview and a row number on every error.
RSpec.describe CertifiedPayroll::WdRateImport do
  let(:company) { create(:company) }
  let(:actor) { create(:user, company: company, role: "org_admin") }
  let(:project) { CertifiedPayrollProject.create!(company: company, code: "GU20260010", name: "NDAA Heavy", contractor_role: "prime", created_by: actor) }
  let(:layer) { CertifiedPayrollProjectRegime.create!(company: company, project: project, regime_key: "federal_dbra", effective_on: Date.new(2026, 1, 1), created_by: actor) }
  let(:wd) do
    CertifiedPayrollWageDetermination.create!(company: company, project: project, project_regime: layer, wd_number: "GU20260010",
      modification_number: "1", wd_source_type: "sam_dba", effective_on: Date.new(2026, 5, 18), created_by: actor)
  end
  let!(:laborer) { CertifiedPayrollClassification.create!(company: company, code: "LAB", name: "Laborer: Common or General", created_by: actor) }
  let!(:carpenter) { CertifiedPayrollClassification.create!(company: company, code: "CARP", name: "Carpenter (Form Work Only)", created_by: actor) }
  let!(:operator) { CertifiedPayrollClassification.create!(company: company, code: "OPR", name: "Operator: Backhoe/Excavator/Trackhoe", created_by: actor) }

  def import(text)
    described_class.new(wage_determination: wd, text: text)
  end

  describe "reading the rows" do
    it "reads a header row with classifications by name or code, in any column order" do
      result = import(<<~CSV)
        Fringe,Classification,Basic Hourly Rate
        0.00,Laborer: Common or General,11.45
        1.25,CARP,17.48
      CSV

      expect(result).to be_valid
      expect(result.rows.map { |row| [ row.line, row.classification_code, row.basic_hourly_rate, row.fringe_hourly_rate, row.action ] }).to eq([
        [ 2, "LAB", BigDecimal("11.45"), BigDecimal("0"), "add" ],
        [ 3, "CARP", BigDecimal("17.48"), BigDecimal("1.25"), "add" ]
      ])
    end

    it "reads headerless rows as classification, basic, fringe, with the fringe optional" do
      result = import("LAB,11.45\nCARP,17.48,1.25\n")
      expect(result).to be_valid
      expect(result.rows.map { |row| [ row.line, row.fringe_hourly_rate ] }).to eq([ [ 1, BigDecimal("0") ], [ 2, BigDecimal("1.25") ] ])
    end

    it "reads tab-separated paste, dollar signs, quoted names with commas, blank lines and a byte order mark" do
      text = "﻿trade\tbasic\tfringe\r\n\"Operator: Backhoe/Excavator/Trackhoe\"\t$21.25\t$4.80\r\n\r\nLAB\t11.45\t\r\n"
      result = import(text)
      expect(result).to be_valid
      expect(result.rows.map(&:classification_code)).to eq(%w[OPR LAB])
      expect(result.rows.first).to have_attributes(basic_hourly_rate: BigDecimal("21.25"), fringe_hourly_rate: BigDecimal("4.80"), line: 2)

      quoted = import("classification,basic,fringe\n\"Carpenter (Form Work Only)\",\"1,017.48\",1.25\n")
      expect(quoted.rows.first.basic_hourly_rate).to eq(BigDecimal("1017.48"))
    end

    it "marks each row as an add, an update or unchanged against the revision's existing rates" do
      CertifiedPayrollWdRate.create!(company: company, wage_determination: wd, classification: laborer, basic_hourly_rate: "11.45", fringe_hourly_rate: "0", created_by: actor)
      CertifiedPayrollWdRate.create!(company: company, wage_determination: wd, classification: carpenter, basic_hourly_rate: "17.00", fringe_hourly_rate: "1.00", created_by: actor)
      result = import("LAB,11.45,0\nCARP,17.48,1.25\nOPR,21.25,4.80\n")

      expect(result.rows.map(&:action)).to eq(%w[unchanged update add])
      expect(result.rows[1]).to have_attributes(previous_basic_hourly_rate: BigDecimal("17.00"), previous_fringe_hourly_rate: BigDecimal("1.00"))
      expect(result.counts).to eq("unchanged" => 1, "update" => 1, "add" => 1)
    end
  end

  describe "rejecting rows" do
    it "names the line of every problem and applies nothing" do
      result = import(<<~CSV)
        classification,basic,fringe
        LAB,11.45,0
        Electrician,30.00,5.00
        CARP,abc,1.25
        OPR,21.25,
        OPR,22.00,1
        ,10,1
        LAB,12.00,0
      CSV

      expect(result).not_to be_valid
      expect(result.errors.map { |error| error[:line] }).to eq([ 3, 4, 6, 7, 8 ])
      messages = result.errors.to_h { |error| [ error[:line], error[:message] ] }
      expect(messages[3]).to include("doesn't match any classification: “Electrician”")
      expect(messages[4]).to include("basic hourly rate that isn't a dollar amount: “abc”")
      expect(messages[6]).to include("repeats Operator: Backhoe/Excavator/Trackhoe, already on line 5")
      expect(messages[7]).to include("has no classification")
      expect(messages[8]).to include("repeats Laborer: Common or General, already on line 2")
      expect { result.apply!(actor: actor) }.to raise_error(described_class::Invalid)
      expect(CertifiedPayrollWdRate.count).to eq(0)
    end

    it "reports the physical line of a row after blank lines" do
      result = import("classification,basic\nLAB,11\n\nOPR,oops\n")
      expect(result.errors.sole).to include(line: 4)
      expect(result.rows.map(&:line)).to eq([ 2, 4 ])
      expect(import("LAB,11\n\n\n\nOPR,oops").errors.sole).to include(line: 5)
    end

    it "reports the line a row starts on when an earlier quoted cell spans lines" do
      result = import("classification,basic\nLAB,\"11\n45\"\nOPR,oops\n")
      expect(result.errors.map { |error| error[:line] }).to eq([ 2, 4 ])
    end

    it "treats a lone dollar sign as a missing amount, not as zero" do
      expect(import("LAB,11.45,$").errors.sole[:message]).to include("isn't a dollar amount")
      expect(import("LAB,$,1").errors.sole[:message]).to include("isn't a dollar amount")
      expect(import("LAB,11.45,").rows.sole.fringe_hourly_rate).to eq(BigDecimal("0"))
    end

    it "treats a row with an amount as data even when the classification code reads like a header name" do
      CertifiedPayrollClassification.create!(company: company, code: "TRADE", name: "General trade", created_by: actor)
      result = import("TRADE,11.45\n")
      expect(result).to be_valid
      expect(result.rows.sole).to have_attributes(classification_code: "TRADE", basic_hourly_rate: BigDecimal("11.45"), line: 1)
      expect { import("Fringe,Trade\n1.25,LAB\n") }.to raise_error(described_class::Invalid, /header needs a classification column and a basic rate column/)
    end

    it "rejects extra cells that would shift the amounts, but keeps a quoted thousands amount and the two-cell form" do
      expect(import("LAB,1,017.48,1.25").errors.sole[:message]).to include("has 4 values but the rows take 3", "Put an amount that contains a comma in quotes")
      expect(import("classification,basic\nLAB,11.45,0.50\n").errors.sole[:message]).to include("has 3 values but the rows take 2")
      expect(import("LAB,\"1,017.48\",1.25")).to be_valid
      expect(import("LAB,\"1,017.48\"").rows.sole.basic_hourly_rate).to eq(BigDecimal("1017.48"))
      expect(import("LAB,11.45")).to be_valid
    end

    it "rejects an amount whose commas aren't thousands separators" do
      [ "\"11,45\"", "\"1,01,748\"", "\"1,0174\"", "\",5\"", "\"1.234,56\"" ].each do |amount|
        result = import("LAB,#{amount},1")
        expect(result).not_to be_valid, -> { "expected #{amount} to be refused" }
        expect(result.errors.sole[:message]).to include("isn't a dollar amount")
      end
      expect(import("LAB,\"1,017.48\",\"$1,000\"")).to be_valid
      expect(import("LAB,$11.45,$0.50").rows.sole.fringe_hourly_rate).to eq(BigDecimal("0.5"))
    end

    it "rejects negative, zero, oversized and over-precise amounts, naming the problem" do
      {
        "LAB,0,0" => "must be more than 0",
        "LAB,-3,0" => "isn't a dollar amount",
        "LAB,10001,0" => "above 10000",
        "LAB,11.45678,0" => "more than 4 decimal places",
        "LAB,11,-1" => "fringe hourly rate that isn't a dollar amount",
        "LAB,11,12345.5" => "fringe hourly rate above 10000",
        "LAB,,1" => "has no basic hourly rate"
      }.each do |text, message|
        result = import(text)
        expect(result).not_to be_valid, -> { "expected #{text.inspect} to be rejected" }
        expect(result.errors.sole).to include(line: 1, message: a_string_including(message))
      end
    end

    it "refuses an archived classification and one that matches two different classifications" do
      laborer.update!(status: "archived", archived_at: Time.current, archived_by: actor)
      CertifiedPayrollClassification.create!(company: company, code: "Carpenter (Form Work Only)", name: "Other trade", created_by: actor)

      result = import("LAB,11.45\nCarpenter (Form Work Only),17.48\n")
      messages = result.errors.to_h { |error| [ error[:line], error[:message] ] }
      expect(messages[1]).to include("is archived. Restore it on the Classifications page first")
      expect(messages[2]).to include("matches two classifications")
    end

    it "doesn't see another company's classifications" do
      other = create(:company)
      CertifiedPayrollClassification.create!(company: other, code: "ELEC", name: "Electrician", created_by: create(:user, company: other))
      result = import("ELEC,30.00,5.00\n")
      expect(result.errors.first[:message]).to include("doesn't match any classification")
    end

    it "needs a classification and a basic rate column when there is a header, and reports malformed quotes with their line" do
      expect { import("Fringe,Trade\n1.25,LAB\n") }.to raise_error(described_class::Invalid, /header needs a classification column and a basic rate column/)
      expect { import("classification,basic\nLAB,\"11.45\nCARP,17.48") }.to raise_error(described_class::Invalid, /Line \d+:.*quote/i)
    end

    it "rejects empty, oversized and over-long input" do
      expect { import("   \n\n") }.to raise_error(described_class::Invalid, /Paste the rates/)
      expect { import("LAB,11\n" * 100_000) }.to raise_error(described_class::Invalid, /too large/)
      expect { import("LAB,11\n" * (described_class::MAX_ROWS + 1)) }.to raise_error(described_class::Invalid, /at most #{described_class::MAX_ROWS} rows/)
    end
  end

  describe "#apply!" do
    it "adds new rates, replaces changed ones keeping their conformance, and reports what changed" do
      conformed = CertifiedPayrollWdRate.create!(company: company, wage_determination: wd, classification: carpenter, basic_hourly_rate: "17.00",
        fringe_hourly_rate: "1.00", is_conformance: true, conformance_sf1444_status: "pending_dol", created_by: actor)
      CertifiedPayrollWdRate.create!(company: company, wage_determination: wd, classification: laborer, basic_hourly_rate: "11.45", fringe_hourly_rate: "0", created_by: actor)

      result = import("LAB,11.45,0\nCARP,17.48,1.25\nOPR,21.25,4.80\n").apply!(actor: actor)

      expect(result[:added].pluck(:classification_code)).to eq([ "OPR" ])
      expect(result[:updated].sole).to include(classification_code: "CARP", previous_basic_hourly_rate: "17.0", basic_hourly_rate: "17.48")
      expect(result[:unchanged]).to eq(1)
      expect(conformed.reload).to have_attributes(basic_hourly_rate: BigDecimal("17.48"), fringe_hourly_rate: BigDecimal("1.25"),
        is_conformance: true, conformance_sf1444_status: "pending_dol")
      expect(wd.rates.count).to eq(3)
    end

    it "leaves classifications the file doesn't mention as they are" do
      CertifiedPayrollWdRate.create!(company: company, wage_determination: wd, classification: operator, basic_hourly_rate: "21.25", fringe_hourly_rate: "4.80", created_by: actor)
      import("LAB,11.45\n").apply!(actor: actor)
      expect(wd.rates.map { |rate| rate.classification.code }).to contain_exactly("LAB", "OPR")
    end
  end
end
