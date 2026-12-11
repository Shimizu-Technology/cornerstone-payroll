# frozen_string_literal: true

require "rails_helper"

RSpec.describe WebsiteSensitivePatternRedactor do
  def redact(text) = described_class.redact(text)
  def redact_phone(text) = described_class.redact_phone(text)

  it "redacts SSN, ITIN, and EIN shapes, bare 9-17 digit runs, bank numbers in context, and Luhn-valid cards" do
    {
      "SSN 123-45-6789" => "SSN [REDACTED]",
      "ITIN 900 70 3030" => "ITIN [REDACTED]",
      "SSN 123.45.6789" => "SSN [REDACTED]",
      "SSN 123–45–6789" => "SSN [REDACTED]",
      "SSN 123—45—6789" => "SSN [REDACTED]",
      "SSN (123) 45-6789" => "SSN [REDACTED]",
      "EIN 98-7654321" => "EIN [REDACTED]",
      "EIN 98 7654321" => "EIN [REDACTED]",
      "EIN 98–7654321" => "EIN [REDACTED]",
      "ssn123456789" => "ssn[REDACTED]",
      "acct no. 1234-5678" => "acct no. [REDACTED]",
      "Routing #: 021000021" => "Routing #: [REDACTED]",
      "my account number is 1234-5678" => "my account number is [REDACTED]",
      "the account is 55 66 77" => "the account is [REDACTED]",
      "card 4111-1111-1111-1111 ok" => "card [REDACTED] ok"
    }.each { |input, output| expect(redact(input)).to eq([ output, true ]), input }
  end

  it "leaves phone numbers, years, amounts, and ordinary text alone" do
    [
      "Call 671-555-0142 or +1 (671) 555-0142 or 671.555.0142 or 6715550",
      "Tax years 2024 and 2025, about $12,500.00",
      "Suite 200, 123 Marine Corps Dr",
      "1234 5678 9012 3456 is not a valid card",
      "/contact"
    ].each { |input| expect(redact(input)).to eq([ input, false ]), input }
    expect(redact(nil)).to eq([ nil, false ])
  end

  it "keeps a phone field that holds a phone number" do
    [ "671-555-0142", "+1 (671) 555-0142", "6715550142", "16715550142", "555-0142", "+44 20 7946 0958", "671.555.0142" ].each do |phone|
      expect(redact_phone(phone)).to eq([ phone, false ]), phone
    end
  end

  it "replaces a phone field that holds an SSN, EIN, bare long digit run, or card number" do
    [
      " 123-45-6789 ", "123.45.6789", "123 45 6789", "(123) 45-6789", "123–45–6789",
      "98-7654321", "98 7654321", "123456789", "123456789012", "1234567890123456789", "4111 1111 1111 1111"
    ].each { |value| expect(redact_phone(value)).to eq([ "[REDACTED]", true ]), value }
  end
end
