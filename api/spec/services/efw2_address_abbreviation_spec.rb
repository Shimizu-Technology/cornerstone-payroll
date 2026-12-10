# frozen_string_literal: true

require "rails_helper"

RSpec.describe Efw2AddressAbbreviation do
  def abbreviate(line)
    described_class.abbreviate(Efw2Formatting.clean(line), width: 22)
  end

  it "leaves a line that already fits exactly as cleaned" do
    expect(abbreviate("1234 Marine Corps Drive")).to eq("1234 MARINE CORPS DR")
    expect(abbreviate("123 Main Street")).to eq("123 MAIN STREET")
    expect(abbreviate("39.2 Road Apartment 7")).to eq("39.2 ROAD APARTMENT 7")
    twenty_two = "1234 CHALAN SAN ANTONI"
    expect(abbreviate(twenty_two)).to eq(twenty_two)
  end

  it "applies the Publication 28 rules only to a line over the width" do
    {
      "1234 Marine Corps Drive Suite 201" => "1234 MARINE CORPS DR STE 201",
      "123 North Marine Corps Drive" => "123 N MARINE CORPS DR",
      "456 Hill Road Apartment 4B" => "456 HILL RD APT 4B",
      "123 Main Street North Building 5" => "123 MAIN ST N BLDG 5",
      "1 East West Highway Suite 1200" => "1 E WEST HWY STE 1200",
      "P.O. Box 12345, Hagatna Main" => "PO BOX 12345 HAGATNA MAIN",
      "Post Office Box 999999 Tamuning" => "PO BOX 999999 TAMUNING",
      "777 Pale San Vitores Road #305" => "777 PALE SAN VITORES RD #305",
      "123 North Street Suite 1234567" => "123 NORTH ST STE 1234567",
      "2nd Floor, Suite 234, Bank Building" => "2ND FLOOR STE 234 BANK BUILDING",
      "12 Gov. Carlos G. Camacho Road" => "12 GOV CARLOS G CAMACHO RD",
      "1234 Marine Corps Drive 4B Tamuning" => "1234 MARINE CORPS DRIVE 4B TAMUNING"
    }.each do |input, expected|
      expect(abbreviate(input)).to eq(expected), "#{input} => #{abbreviate(input)}"
    end
  end

  it "never abbreviates words inside the street name" do
    expect(abbreviate("1234 Avenue of the Americas")).to eq("1234 AVENUE OF THE AMERICAS")
    expect(abbreviate("123 Park Avenue Apartment 12")).to eq("123 PARK AVE APT 12")
    expect(abbreviate("123 Chalan Pale Duenas Tamuning")).to eq("123 CHALAN PALE DUENAS TAMUNING")
  end

  it "shortens ROUTE and HIGHWAY before a number only when the standard form still does not fit" do
    expect(abbreviate("123 Route 16 Unit 4 Barrigada")).to eq("123 RTE 16 UNIT 4 BARRIGADA")
    expect(abbreviate("12345 Route 16 Suite 2001")).to eq("12345 RTE 16 STE 2001")
    expect(abbreviate("1234 Highway 1 Building 200")).to eq("1234 HWY 1 BLDG 200")
    # The standard form fits, so the route stays spelled out (Pub 28 Appendix F).
    expect(abbreviate("1 Route 16 Apartment 12")).to eq("1 ROUTE 16 APT 12")
  end

  it "abbreviates every Appendix C1 suffix in the suffix position" do
    described_class::STREET_SUFFIXES.each do |name, abbreviation|
      expect(abbreviate("1234567 CHALAN TASI #{name}")).to eq("1234567 CHALAN TASI #{abbreviation}")
    end
  end

  it "abbreviates every Appendix C2 designator followed by a unit number" do
    described_class::UNIT_DESIGNATORS.each do |name, abbreviation|
      expect(abbreviate("1234567 CHALAN TASI #{name} 12")).to eq("1234567 CHALAN TASI #{abbreviation} 12")
    end
    expect(abbreviate("1234567 CHALAN TASI SUITE")).to eq("1234567 CHALAN TASI SUITE")
  end

  it "abbreviates every directional before and after the street name" do
    described_class::DIRECTIONALS.each do |name, abbreviation|
      expect(abbreviate("1234567 #{name} CHALAN TASI ROAD")).to eq("1234567 #{abbreviation} CHALAN TASI RD")
      expect(abbreviate("1234567 CHALAN TASI ROAD #{name}")).to eq("1234567 CHALAN TASI RD #{abbreviation}")
    end
  end

  it "is deterministic and never truncates" do
    long = "1234 CHALAN PALE DUENAS TAMUNING GUAM"
    expect(abbreviate(long)).to eq(long)
    expect(Array.new(3) { abbreviate("1234 Marine Corps Drive Suite 201") }.uniq.length).to eq(1)
  end
end
