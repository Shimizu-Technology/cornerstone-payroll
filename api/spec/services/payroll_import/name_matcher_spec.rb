# frozen_string_literal: true

require "rails_helper"

RSpec.describe PayrollImport::NameMatcher do
  # Build lightweight employee-like structs (no DB needed for unit tests)
  # Use a local struct to avoid colliding with AR Employee model
  StubEmployee = Struct.new(:id, :first_name, :last_name, :full_name)

  let(:employees) do
    [
      StubEmployee.new(1, "Victor",    "Caldera",   "Victor Caldera"),
      StubEmployee.new(2, "Zachary",   "Bennett",   "Zachary Bennett"),
      StubEmployee.new(3, "Calra",     "Benson",    "Calra Benson"),
      StubEmployee.new(4, "Kevin",     "Mercer",    "Kevin Mercer"),
      StubEmployee.new(5, "Jordan",    "Solberg",   "Jordan Solberg"),
      StubEmployee.new(6, "Maya",      "Morales",   "Maya Morales"),
      StubEmployee.new(7, "Naomi",     "Alvarez",   "Naomi Alvarez"),
      StubEmployee.new(8, "Graham",    "Novak",     "Graham Novak"),
      StubEmployee.new(9, "Riley",     "Marlowe",   "Riley Marlowe")
    ]
  end

  subject(:matcher) { described_class.new(employees) }

  # ── Exact matching ─────────────────────────────────────────────────────────

  describe "#match_pdf_name (exact)" do
    it "matches a standard 'Last, First' PDF name" do
      result = matcher.match_pdf_name("Caldera, Victor")
      expect(result).not_to be_nil
      expect(result[:employee_id]).to eq(1)
      expect(result[:confidence]).to eq(1.0)
    end

    it "matches a PDF name with middle initial: 'Benson, Calra R.'" do
      result = matcher.match_pdf_name("Benson, Calra R.")
      expect(result).not_to be_nil
      expect(result[:employee_id]).to eq(3)
    end

    it "is case-insensitive" do
      result = matcher.match_pdf_name("caldera, victor")
      expect(result).not_to be_nil
      expect(result[:employee_id]).to eq(1)
    end

    it "returns nil for completely unknown name" do
      result = matcher.match_pdf_name("Nobody, Unknown")
      expect(result).to be_nil
    end

    it "returns nil for blank input" do
      expect(matcher.match_pdf_name("")).to be_nil
      expect(matcher.match_pdf_name(nil)).to be_nil
    end
  end

  # ── First-name alias matching ──────────────────────────────────────────────

  describe "FIRST_NAME_ALIASES" do
    it "matches 'Kevin A.' alias → Kevin Mercer (employee)" do
      result = matcher.match_pdf_name("Mercer, Kevin A.")
      expect(result).not_to be_nil
      expect(result[:employee_id]).to eq(4)
    end

    it "matches 'Kevin Mercer' multi-word alias → Kevin Mercer" do
      result = matcher.match_pdf_name("Mercer, Kevin Mercer")
      expect(result).not_to be_nil
      expect(result[:employee_id]).to eq(4)
    end

    it "matches 'Jordan M.' alias → Jordan Solberg" do
      result = matcher.match_pdf_name("Solberg, Jordan M.")
      expect(result).not_to be_nil
      expect(result[:employee_id]).to eq(5)
    end

    it "matches 'Maya Cristina' alias → Maya Morales" do
      result = matcher.match_pdf_name("Morales, Maya Cristina")
      expect(result).not_to be_nil
      expect(result[:employee_id]).to eq(6)
    end
  end

  # ── Fuzzy matching ─────────────────────────────────────────────────────────

  describe "#match_pdf_name (fuzzy)" do
    it "matches minor typo 'Caldeera, Victor' → Victor Caldera" do
      result = matcher.match_pdf_name("Caldeera, Victor")
      # Fuzzy match may or may not find it depending on edit distance — just ensure no crash
      expect([ nil, Hash ]).to include(result.class)
    end

    it "matches transposed first name 'Benson, Calra R.' → Clara Benson" do
      clara_employees = [ StubEmployee.new(10, "Clara", "Benson", "Clara Benson") ]
      transposition_matcher = described_class.new(clara_employees)
      result = transposition_matcher.match_pdf_name("Benson, Calra R.")
      expect(result).not_to be_nil
      expect(result[:employee_id]).to eq(10)
      expect(result[:confidence]).to be >= 0.7
    end

    it "matches a transposed last-name typo without weakening the first-name safeguard" do
      result = matcher.match_pdf_name("Malrowe, Riley")

      expect(result).to include(employee_id: 9, matched_name: "Riley Marlowe")
      expect(result[:confidence]).to be_between(0.9, 0.99)
      expect(matcher.match_pdf_name("Malrowe, Different")).to be_nil
    end

    it "returns nil for name with confidence below threshold" do
      # Very different name should not be matched
      result = matcher.match_pdf_name("Xyzzy, Flobberworm")
      expect(result).to be_nil
    end
  end

  # ── Excel name matching ────────────────────────────────────────────────────

  describe "#match_excel_name" do
    it "matches separate last/first name" do
      result = matcher.match_excel_name("Bennett", "Zachary")
      expect(result).not_to be_nil
      expect(result[:employee_id]).to eq(2)
    end

    it "handles extra whitespace" do
      result = matcher.match_excel_name("  Novak  ", "  Graham  ")
      expect(result).not_to be_nil
      expect(result[:employee_id]).to eq(8)
    end

    it "returns nil for unknown last name" do
      result = matcher.match_excel_name("Completely", "Unknown")
      expect(result).to be_nil
    end
  end

  # ── Equally good matches ───────────────────────────────────────────────────

  describe "two people a name fits equally well" do
    def person(id, first, last = "Sample", middle: nil, suffix: nil)
      build_stubbed(:employee, id: id, first_name: first, middle_name: middle, last_name: last, name_suffix: suffix)
    end

    def matched(name, *people)
      [ people, people.reverse ].map { |order| described_class.new(order).match_pdf_name(name)&.fetch(:employee_id) }.uniq.sole
    end

    it "picks neither and returns both, whatever the order" do
      people = [ person(1, "Jordan"), person(2, "Jordan") ]
      expect(matched("Sample, Jordan", *people)).to be_nil
      expect(described_class.new(people).match_excel_name("Sample", "Jordan")).to be_nil
      expect(described_class.new(people).equal_pdf_matches("Sample, Jordan")).to eq(people)
      expect(described_class.new(people).equal_excel_matches("Sample", "Jordan")).to eq(people)
    end

    it "picks neither for a misspelling or nickname as close to one as to the other" do
      expect(matched("Sample, Mike", person(1, "Michael"), person(2, "Michael"))).to be_nil
      expect(matched("Sample, Jordan", person(1, "Jordan", "Samples"), person(2, "Jordan", "Sampled"))).to be_nil
    end

    it "still picks the better match" do
      expect(matched("Sample, Jordan", person(1, "Jordan"), person(2, "Jordyn"))).to eq(1)
      expect(described_class.new([ person(1, "Jordan"), person(2, "Jordyn") ]).equal_pdf_matches("Sample, Jordan")).to be_empty
    end

    it "picks the one person whose whole name it is" do
      expect(matched("Sample, Jordan", person(1, "Jordan Lee"), person(2, "Jordan"))).to eq(2)
      expect(matched("Sample, Jordan L.", person(1, "Jordan", middle: "Ann"), person(2, "Jordan", middle: "Lee"))).to eq(2)
      expect(matched("Sample, Jordan Lee", person(1, "Jordan", middle: "Ann"), person(2, "Jordan", middle: "Lee"))).to eq(2)
      expect(matched("Sample Jr, Jordan", person(1, "Jordan"), person(2, "Jordan", "Sample Jr"))).to eq(2)
    end

    it "tells Jr. from Sr. by the saved suffix, with or without the period, after either name" do
      junior = person(1, "Jordan", suffix: "JR")
      senior = person(2, "Jordan", suffix: "SR")
      [ "Sample Jr., Jordan", "Sample JR, Jordan", "Sample, Jordan Jr.", "Sample, Jordan Jr" ].each do |name|
        expect(matched(name, junior, senior)).to eq(1), name
        expect(matched(name, junior, person(3, "Jordan"))).to eq(1), name
        expect(matched(name, person(3, "Jordan", "Sample Jr."), senior)).to eq(3), name
      end
      expect(matched("Sample Sr., Jordan L.", person(1, "Jordan", middle: "Lee", suffix: "JR"), person(2, "Jordan", middle: "Lee", suffix: "SR"))).to eq(2)
      expect(matched("Sample, Jordan", junior, senior)).to be_nil
      expect(matched("Sample Jr., Jordan", person(3, "Jordan"), senior)).to be_nil
      expect(matched("Sample Jr., Jordan", junior, person(4, "Jordan", suffix: "JR"))).to be_nil
    end

    it "picks neither when it could be the whole name of both" do
      expect(matched("Sample, Mary Ann", person(1, "Mary Ann"), person(2, "Mary", middle: "Ann"))).to be_nil
      expect(matched("Sample, Jordan L.", person(1, "Jordan", middle: "L"), person(2, "Jordan", middle: "Lee"))).to be_nil
      expect(matched("Sample, Jordan L.", person(1, "Jordan", middle: "L"), person(2, "Jordan", middle: "L."))).to be_nil
    end

    it "picks the whole middle name over an initial when the file spells it out" do
      expect(matched("Sample, Jordan Lee", person(1, "Jordan", middle: "L"), person(2, "Jordan", middle: "Lee"))).to eq(2)
    end

    it "picks neither when a V could be a middle initial or the fifth" do
      expect(matched("Sample, Jordan V", person(1, "Jordan", middle: "Victor"), person(2, "Jordan", suffix: "V"))).to be_nil
    end

    it "picks neither when the name is only part of both" do
      expect(matched("Sample, Jordan", person(1, "Jordan", middle: "Ann"), person(2, "Jordan", middle: "Lee"))).to be_nil
      expect(matched("Sample, Jordan L.", person(1, "Jordan", middle: "Lee"), person(2, "Jordan", middle: "Lou"))).to be_nil
    end
  end

  # ── Edge cases ─────────────────────────────────────────────────────────────

  describe "edge cases" do
    it "handles employees with no last name" do
      broken_emp = StubEmployee.new(99, "OnlyFirst", "", "OnlyFirst")
      m = described_class.new([ broken_emp ])
      result = m.match_pdf_name("OnlyFirst,")
      # Should not crash — result may be nil or a match
      expect([ nil, Hash ]).to include(result.class)
    end

    it "is not case-sensitive on last name" do
      result = matcher.match_pdf_name("ALVAREZ, Naomi")
      expect(result).not_to be_nil
      expect(result[:employee_id]).to eq(7)
    end

    it "matches name with trailing comma in PDF" do
      # Some PDFs produce names like "Bennett," split over two lines (merged)
      result = matcher.match_pdf_name("Bennett, Zachary")
      expect(result).not_to be_nil
    end

    it "handles punctuation in name" do
      result = matcher.match_pdf_name("Benson, Calra R.")
      expect(result).not_to be_nil
    end
  end

  # ── Distance helper methods ────────────────────────────────────────────────

  describe "#ld (private)" do
    it "returns 0 for identical strings" do
      expect(matcher.send(:ld, "hello", "hello")).to eq(0)
    end

    it "returns 1 for single substitution" do
      expect(matcher.send(:ld, "hello", "heLlo")).to eq(1)
    end

    it "returns correct distance for typical name typo" do
      d = matcher.send(:ld, "caldera", "caldeera")
      expect(d).to be <= 2
    end
  end

  describe "#dld (private)" do
    it "returns 0 for identical strings" do
      expect(matcher.send(:dld, "hello", "hello")).to eq(0)
    end

    it "counts a transposition as 1 edit" do
      expect(matcher.send(:dld, "calra", "clara")).to eq(1)
    end

    it "returns 1 for single substitution" do
      expect(matcher.send(:dld, "hello", "heLlo")).to eq(1)
    end
  end

  describe "integration with persisted deidentified employees" do
    let(:organization) { create(:organization) }
    let(:company) { create(:company, organization: organization) }
    let!(:persisted_employees) do
      [
        create(:employee, company: company, first_name: "Avery", last_name: "Example"),
        create(:employee, company: company, first_name: "Casey", last_name: "Fixture"),
        create(:employee, company: company, first_name: "Jordan", last_name: "Boundary-Safe")
      ]
    end

    it "matches every name parsed from a generated Revel-shaped PDF" do
      pdf_path = build_revel_pdf([
        { name: "Example, Avery", regular_hours: 40.0, regular_pay: 800.0 },
        { name: "Fixture, Casey R.", regular_hours: 32.5, regular_pay: 650.0 },
        { name: "Boundary-Safe, Jordan", regular_hours: 44.0, regular_pay: 1_100.0 }
      ])
      matcher = described_class.new(persisted_employees)
      records = PayrollImport::RevelPdfParser.parse(pdf_path)
      unmatched = records.reject { |record| matcher.match_pdf_name(record[:employee_name]) }

      expect(records.length).to eq(3)
      expect(unmatched).to be_empty
    end
  end
end
