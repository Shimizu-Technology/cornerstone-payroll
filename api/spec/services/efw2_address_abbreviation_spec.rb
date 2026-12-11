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

  it "keeps ROUTE and HIGHWAY with their number as the street name" do
    expect(abbreviate("1234 North Route 16 Apartment 12")).to eq("1234 N ROUTE 16 APT 12")
    expect(abbreviate("1 Old Highway 16 Suite 5")).to eq("1 OLD HIGHWAY 16 STE 5")
    expect(abbreviate("12345 South Highway 1 #2")).to eq("12345 S HIGHWAY 1 #2")
  end

  it "treats an abbreviated directional like the full word in NORTH SOUTH pairs" do
    expect(abbreviate("12345678901234567 North South")).to eq("12345678901234567 N SOUTH")
    expect(abbreviate("12345678901234567 N South")).to eq("12345678901234567 N SOUTH")
    expect(abbreviate("123 North Street North Apt 12345")).to eq("123 NORTH ST N APT 12345")
  end

  it "keeps ordinal street names and leading LOT or # numbers as part of the street" do
    expect(abbreviate("1234 5th Avenue Suite 100")).to eq("1234 5TH AVE STE 100")
    expect(abbreviate("12345 10th Street North")).to eq("12345 10TH ST N")
    expect(abbreviate("Lot 5, Marine Corps Drive")).to eq("LOT 5 MARINE CORPS DR")
    expect(abbreviate("#123 Marine Corps Drive")).to eq("#123 MARINE CORPS DR")
  end

  it "recognizes a unit whose letter is a full directional on the first pass, keeping the letter as entered" do
    {
      "1234 Main Street, Building West" => "1234 MAIN ST BLDG WEST",
      "1234 Main Street, Floor West" => "1234 MAIN ST FL WEST",
      "1234 Main Street, Room North" => "1234 MAIN ST RM NORTH",
      "1234 Main Street, Department East" => "1234 MAIN ST DEPT EAST",
      "1234 Marine Corps Drive, Building North" => "1234 MARINE CORPS DR BLDG NORTH",
      "1234 Chalan San Antonio, Suite East" => "1234 CHALAN SAN ANTONIO STE EAST",
      "1234 Marine Corps Drive Apartment South" => "1234 MARINE CORPS DR APT SOUTH"
    }.each do |input, expected|
      once = abbreviate(input)
      expect(once).to eq(expected), "#{input} => #{once}"
      expect(described_class.abbreviate(once, width: 22)).to eq(once)
    end
  end

  it "reads dotted compound directionals as one directional" do
    expect(abbreviate("123456 Main Street N.W.")).to eq("123456 MAIN ST NW")
    expect(abbreviate("1234 N.W. 23rd Street, Apt. #4")).to eq("1234 NW 23RD ST APT #4")
    expect(abbreviate("1234 S.E. Boulevard, Suite 100")).to eq("1234 SE BLVD STE 100")
    expect(abbreviate("1234 Main Street, N. E. Wing 22")).to eq("1234 MAIN STREET NE WING 22")
    expect(abbreviate("P.O. Box 12345, Hagatna Main")).to eq("PO BOX 12345 HAGATNA MAIN")
    expect(abbreviate("39.2 Road Apartment 7 Upper Unit")).to eq("39.2 ROAD APT 7 UPPER UNIT")
  end

  it "knows MALL and BYPASS as suffixes (Appendix C1), so the street name stays whole" do
    expect(abbreviate("12345 North Mall Apartment 1")).to eq("12345 NORTH MALL APT 1")
    expect(abbreviate("12345 Long Meadow Bypass")).to eq("12345 LONG MEADOW BYP")
  end

  it "keeps a leading decimal point in an address number" do
    expect(abbreviate(".5 Main Street Apartment 12")).to eq(".5 MAIN ST APT 12")
    expect(abbreviate("12 St.John Street Apartment 12")).to eq("12 ST JOHN ST APT 12")
  end

  it "returns a line that fits byte for byte, without normalizing spaces" do
    expect(described_class.abbreviate("123  MAIN ST", width: 22)).to eq("123  MAIN ST")
    expect(described_class.abbreviate("P.O. BOX 1", width: 22)).to eq("P.O. BOX 1")
  end

  # Real-world Guam and US street lines, including forms staff type by hand.
  let(:addresses) do
    [
    "1270 North Marine Corps Drive, Suite 101", "590 South Marine Corps Drive", "1024 North Marine Corps Drive",
    "777 Route 4, Sinajana", "Route 16, Barrigada Heights", "1234 North Route 16 Apartment 12", "1 Old Highway 16 Suite 5",
    "12345 South Highway 1 #2", "238 Archbishop Flores Street, Suite 801", "414 West Soledad Avenue, Suite 600",
    "143 Chalan Pasaheru Suite 1", "1246 Pale San Vitores Road", "777 Pale San Vitores Road #305",
    "Tumon Sands Plaza, 1082 Pale San Vitores Road, Suite 201", "Gov. Carlos G. Camacho Road, Tamuning", "Army Drive, Building 3",
    "Ypao Road, Unit 4B", "Lot 5, Marine Corps Drive", "#123 Marine Corps Drive", "Lot 10 Block 3 Tract 1234 Dededo",
    "8th Floor, Bank of Guam Building", "Hengi Building 2nd Floor", "P.O. Box 24688 GMF", "Post Office Box 315 Hagatna",
    "PO Box 1234, Station A", "1600 Pennsylvania Avenue Northwest", "350 Fifth Avenue, 34th Floor", "1 Infinite Loop",
    "1234 East West Highway Apartment 1200", "123 North Street North Apt 12345", "12345678901234567 North South",
    "12345678901234567 N South", "4059 Mt. Lee Drive", "2211 N. First Street, Building 3", "100 Avenue of the Americas",
    "33 1/2 Avenue, Suite 200", "39.2 Road Apartment 7", "1234 5th Avenue Suite 100", "12345 10th Street North",
    "500 Northeast Multnomah Street Suite 1000", "123  Main St", "1234 Chalan Pale Duenas Tamuning",
    "1 Hill Road Apartment 4B Northwest Side", "1234 Main Street, Building West", "1234 Main Street, Floor West",
    "1234 Main Street, Room North", "1234 Main Street, Department East", "1234 Marine Corps Drive, Building North",
    "1234 Chalan San Antonio, Suite East", "1234 Marine Corps Drive Apartment South", "123456 Main Street N.W.",
    "1234 N.W. 23rd Street, Apt. #4", "1234 S.E. Boulevard, Suite 100", "1234 S.W. Marine Corps Drive Suite 2001",
    "1234 Northwest Marine Corps Drive Building Northwest"
    ]
  end

  it "is idempotent, never lengthens a line, and leaves fitting lines alone over real-world addresses" do
    addresses.each do |address|
      cleaned = Efw2Formatting.clean(address)
      once = described_class.abbreviate(cleaned, width: 22)
      expect(described_class.abbreviate(once, width: 22)).to eq(once), "#{address}: #{once.inspect}"
      expect(once.length).to be <= cleaned.length
      expect(once).to eq(cleaned) if cleaned.length <= 22
    end
  end

  it "is deterministic and never truncates" do
    long = "1234 CHALAN PALE DUENAS TAMUNING GUAM"
    expect(abbreviate(long)).to eq(long)
    expect(Array.new(3) { abbreviate("1234 Marine Corps Drive Suite 201") }.uniq.length).to eq(1)
  end
end
