# frozen_string_literal: true

require "rails_helper"

RSpec.describe WebsiteSensitivePatternRedactor do
  def redact(text) = described_class.redact(text)

  it "redacts SSN, ITIN, and EIN shapes, bare 9-17 digit runs, bank numbers in context, and Luhn-valid cards" do
    {
      "SSN 123-45-6789" => "SSN [REDACTED]",
      "ITIN 900 70 3030" => "ITIN [REDACTED]",
      "EIN 98-7654321" => "EIN [REDACTED]",
      "ssn123456789" => "ssn[REDACTED]",
      "acct no. 1234-5678" => "acct no. [REDACTED]",
      "Routing #: 021000021" => "Routing #: [REDACTED]",
      "card 4111-1111-1111-1111 ok" => "card [REDACTED] ok"
    }.each { |input, output| expect(redact(input)).to eq([ output, true ]) }
  end

  it "leaves phone numbers, years, amounts, and ordinary text alone" do
    [
      "Call 671-555-0142 or +1 (671) 555-0142 or 6715550",
      "Tax years 2024 and 2025, about $12,500.00",
      "Suite 200, 123 Marine Corps Dr",
      "1234 5678 9012 3456 is not a valid card"
    ].each { |input| expect(redact(input)).to eq([ input, false ]) }
    expect(redact(nil)).to eq([ nil, false ])
  end

  it "keeps a phone field unless the whole value is shaped like an SSN or EIN" do
    expect(described_class.redact_phone("671-555-0142")).to eq([ "671-555-0142", false ])
    expect(described_class.redact_phone(" 123-45-6789 ")).to eq([ "[REDACTED]", true ])
    expect(described_class.redact_phone("98-7654321")).to eq([ "[REDACTED]", true ])
  end
end
