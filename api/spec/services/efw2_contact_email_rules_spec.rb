require "rails_helper"

# The W-2 e-file contact email check says which SSA rule failed, in words
# staff can act on, and never repeats the address itself.
RSpec.describe Efw2Formatting do
  {
    "" => [ :missing, "is missing" ],
    "   " => [ :missing, "is missing" ],
    "pay\u00e9@example.com" => [ :not_plain_text, "outside plain English text" ],
    "#{'a' * 30}@example.com" => [ :too_long, "40 characters" ],
    "payroll.example.com" => [ :at_sign, "exactly one @" ],
    "pay@roll@example.com" => [ :at_sign, "exactly one @" ],
    "filing.@example.com" => [ :dots, "dot in the wrong place" ],
    "filing@example..com" => [ :dots, "dot in the wrong place" ],
    ".filing@example.com" => [ :dots, "dot in the wrong place" ],
    "pay roll@example.com" => [ :characters, "space or a symbol" ],
    "payroll@exa_mple.com" => [ :characters, "space or a symbol" ],
    "payroll@example.zzzz" => [ :unknown_ending, "known domain ending" ],
    "payroll@example" => [ :malformed, "complete address" ],
    "@example.com" => [ :malformed, "complete address" ]
  }.each do |email, (rule, words)|
    it "names the #{rule} rule for #{email.inspect}" do
      expect(described_class.email_issue_rule(email)).to eq(rule)
      expect(described_class.contact_email_issue(email)).to include(words)
      expect(described_class.valid_contact_email?(email)).to be(false)
    end
  end

  it "passes a valid address with no message" do
    expect(described_class.email_issue_rule("payroll@example.com")).to be_nil
    expect(described_class.contact_email_issue("payroll@example.com")).to be_nil
  end

  it "reports the employer rule with a code and never the address" do
    company = build(:company, email: "filing.@example.com")
    problem = described_class.employer_problems(company, structured: true).find { |item| item[:code] == :email_invalid }

    expect(problem).to include(rule: :dots, message: "Employer contact email has a dot in the wrong place: two dots in a row, or a dot right before or after the @")
    expect(problem.to_s).not_to include("filing.@example.com")
  end
end
