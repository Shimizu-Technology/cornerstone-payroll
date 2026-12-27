# frozen_string_literal: true

require "rails_helper"

# The number step (W9TinCheck) and the W-9's own check (W9PayloadBuilder) must
# agree on every number: one passes exactly when the other does. Fictional
# numbers only.
RSpec.describe W9TinCheck do
  include W9SpecHelpers

  before { stub_w9_fingerprint_key! }

  numbers = [
    "", "899-43-1010", "899431010", "899 43 1010", "899.43.1010", "899-43-101", "8994310101", "abc-de-fghi",
    "000-43-1010", "666-43-1010", "900-43-1010", "900-70-3030", "900-49-3030", "900-66-3030", "900-93-3030",
    "900-99-3030", "900-70-0000", "899-00-1010", "899-43-0000", "99-1234567", "00-1234567", "99-0000000",
    "12-3456789", "999-99-9999"
  ]
  types = %w[ssn itin ein applied_for bogus]
  classifications = W9Digital::TAX_CLASSIFICATIONS + [ "" ]

  def builder_accepts?(tin_type, tin, classification, demo)
    entries = synthetic_w9_entries("tin_type" => tin_type, "tin" => tin, "line3a_tax_classification" => classification,
      "line3a_llc_tax_code" => (classification == "llc" ? "C" : nil),
      "line3a_other_description" => (classification == "other" ? "Fictional cooperative" : nil))
    W9PayloadBuilder.new(entries, demo: demo).call!
    true
  rescue W9PayloadBuilder::Invalid => error
    raise unless %i[tin tin_type line3a_tax_classification].include?(error.field)

    false
  end

  [ false, true ].each do |demo|
    it "agrees with W9PayloadBuilder on every number, type and classification#{' in a demo company' if demo}" do
      disagreements = numbers.product(types, classifications).reject do |tin, tin_type, classification|
        problem = described_class.problem(tin_type: tin_type, tin: tin, classification: classification, demo: demo)
        problem.nil? == builder_accepts?(tin_type, tin, classification, demo)
      end
      expect(disagreements).to be_empty
    end
  end

  it "names the rule in plain words, never the number" do
    numbers.product(%w[ssn itin ein]).each do |tin, tin_type|
      problem = described_class.problem(tin_type: tin_type, tin: tin, classification: "individual_sole_proprietor")
      next unless problem

      expect(problem.code).to start_with("w9_")
      expect(W9TinCheck::REASONS.values).to include(problem.message)
      digits = tin.gsub(/\D/, "")
      expect(problem.message).not_to include(digits) if digits.length >= 4
    end
  end

  it "keeps W9TinFingerprint.valid_for_type? the same as having no problem" do
    numbers.product(%w[ssn itin ein bogus], [ false, true ]).each do |tin, tin_type, demo|
      expect(W9TinFingerprint.valid_for_type?(tin_type, tin, demo: demo)).to eq(W9TinFingerprint.tin_problem(tin_type, tin, demo: demo).nil?)
    end
  end
end

# The employee app filters its choices with this table (web/src/employee/w9-contracts.ts,
# checked against the same file by w9-contracts.test.ts).
RSpec.describe W9Digital do
  contract = JSON.parse(Rails.root.join("../docs/contracts/fixtures/w9_number_kinds.v1.json").read)

  it "allows the kinds of number the app offers for each classification" do
    expect(contract.fetch("allowed_tin_types").keys).to match_array(W9Digital::TAX_CLASSIFICATIONS)
    contract.fetch("allowed_tin_types").each do |classification, kinds|
      expect(W9Digital.allowed_tin_types(classification)).to match_array(kinds), classification
    end
  end

  it "applies line 3b where the app shows it" do
    contract.fetch("line3b_applies").each do |row|
      expect(W9Digital.line3b_applicable?(row.fetch("classification"), row.fetch("llc_tax_code"))).to eq(row.fetch("applies")), row.inspect
    end
  end
end
