# frozen_string_literal: true

require "rails_helper"

RSpec.describe Efw2W2GuGenerator do
  let(:company) { create(:company, ein: "66-1234567", establishment_number: "A001", filing_contact_name: "Employer Contact", phone: "6715554321", email: "employer@example.com") }
  let(:employee) { create(:employee, company: company, first_name: "José!", middle_name: "A.", last_name: "O'Neil", name_suffix: "Jr.", ssn_encrypted: "123-45-6789", address_line1: "123 Main St", city: "Hagatna", state: "GU", zip: "96910-1234") }
  let(:submitter) { FilingSubmitter.create!(organization: company.organization, ein: "66-7654321", name: "Practice", address_line1: "1 Main", city: "Hagatna", state: "GU", zip: "96910", contact_name: "Dafne", contact_phone: "6715551234", contact_email: "filing@example.com", bso_user_id: "ABCDEFGH") }
  let(:row) do
    described_class::BOXES.zip([ 200_000, 1234.56, 184_400, 11_439, 200_000, 2900, 100 ]).to_h.merge(employee_id: employee.id,
      box12: [ { code: "D", amount: 100 }, { code: "AA", amount: 50 }, { code: "TA", amount: 20 }, { code: "TP", amount: 30 }, { code: "TT", amount: 40 } ],
      box13_retirement_plan: true, box14b_tipped_occupation_codes: [ "101", "102" ])
  end
  let(:report) { { meta: { year: 2026 }, employees: [ row ], totals: row.slice(*described_class::BOXES).merge(box12_code_d_total: 100, box12_code_aa_total: 50, box12_code_tp_total: 30, box12_code_tt_total: 40) } }
  subject(:generator) { described_class.new(company: company, year: 2026, submitter: submitter, report: report) }

  it "reports a name-format issue for both live and demo companies" do
    employee.update_columns(first_name: "Employee", last_name: "01")
    expect(generator.structured_problems).to include(hash_including(code: :employee_name_invalid, message: /name format is invalid/))

    allow(company).to receive(:demo?).and_return(true)
    expect(generator.structured_problems).to include(hash_including(code: :employee_name_invalid))
  end

  it "preserves Vietnamese and other Latin letters" do
    { "Nguyễn Văn Trần" => "NGUYEN VAN TRAN", "Huỳnh" => "HUYNH", "Phạm" => "PHAM", "Đặng" => "DANG", "Phở Saigon" => "PHO SAIGON", "Ma’lia" => "MA'LIA", "Ñaña" => "NANA", "Åguon" => "AGUON" }.each do |input, expected|
      expect(Efw2Formatting.clean(input)).to eq(expected)
    end
  end

  it "reports unsupported letters with the employee ID and field" do
    employee.update_columns(first_name: "李")
    expect(generator.structured_problems).to include(hash_including(employee_id: employee.id, message: /first name contains letters/))
  end

  it "writes only the first two occupation codes and rejects missing Box 14b when Box 12 TP is positive" do
    row[:excess_box14b_tipped_occupation_codes] = true
    row[:box14b_tipped_occupation_codes] = %w[101 102 103]
    expect(generator.problems).to be_empty
    expect(field(generator.generate.split("\r\n"), "RW", 490, 495)).to eq("101102")
    row[:box14b_tipped_occupation_codes] = %w[101 102 000]
    expect(field(generator.generate.split("\r\n"), "RW", 490, 495)).to eq("000101")
    row[:box14b_tipped_occupation_codes] = %w[101 000]
    expect(field(generator.generate.split("\r\n"), "RW", 490, 495)).to eq("101000")
    row[:box14b_tipped_occupation_codes] = []
    expect(generator.structured_problems).to include(hash_including(code: :occupation_code_missing))
    expect { generator.generate }.to raise_error(described_class::InvalidFile, /Box 14b/)
    row[:box12].reject! { |entry| entry[:code] == "TP" }
    report[:totals][:box12_code_tp_total] = 0
    expect(generator.problems).to be_empty
  end

  it "refuses to generate a wage file with unresolved TP/TT, negative annual TP/TT, wage/tip misclassification, or missing 14b coverage" do
    row[:missing_tip_classification] = true
    expect { generator.generate }.to raise_error(described_class::InvalidFile, /Box 12 TP.*unresolved/i)
    row[:missing_tip_classification] = false

    row[:missing_qualified_overtime] = true
    expect { generator.generate }.to raise_error(described_class::InvalidFile, /Box 12 TT.*unresolved/i)
    row[:missing_qualified_overtime] = false

    row[:negative_box12_tp] = true
    expect { generator.generate }.to raise_error(described_class::InvalidFile, /Box 12 TP.*negative/i)
    row[:negative_box12_tp] = false

    row[:negative_box12_tt] = true
    expect { generator.generate }.to raise_error(described_class::InvalidFile, /Box 12 TT.*negative/i)
    row[:negative_box12_tt] = false

    row[:tip_wage_misclassification] = true
    expect { generator.generate }.to raise_error(described_class::InvalidFile, /wage vs tip correction/i)
    row[:tip_wage_misclassification] = false

    row[:missing_box14b_occupation_code] = true
    expect { generator.generate }.to raise_error(described_class::InvalidFile, /Box 14b/i)
  end

  it "does not treat blank SSNs as duplicates and names actual duplicates" do
    other = create(:employee, company: company, first_name: employee.first_name, last_name: employee.last_name, ssn_encrypted: employee.ssn_encrypted)
    report[:employees] << row.merge(employee_id: other.id)
    expect(generator.structured_problems.select { |problem| problem[:message].include?("duplicate SSN") }.pluck(:employee_id)).to contain_exactly(employee.id, other.id)
    [ employee, other ].each { |worker| worker.update_columns(ssn_encrypted: nil) }
    fresh = described_class.new(company: company, year: 2026, submitter: submitter, report: report)
    expect(fresh.problems.join).not_to include("duplicate SSN")
  end

  it "uses case-insensitive IANA TLDs for both filing email fields" do
    %w[filing@example.com filing@example.COM filing@agency.gu filing@example.co.uk filing@example.technology].each do |email|
      company.email = email
      submitter.contact_email = email
      expect(generator.problems.grep(/email/)).to be_empty
    end
    %w[filing@example.con filing@example.guam].each do |email|
      company.email = email
      submitter.contact_email = email
      expect(generator.structured_problems).to include(
        hash_including(scope: :employer, employee_id: nil, message: /email/),
        hash_including(scope: :submitter, employee_id: nil, message: /email/)
      )
    end
  end

  it "rejects every over-width text field by name and accepts its exact cleaned width" do
    groups = [
      [ company, :employer, { name: 57, filing_contact_name: 27, establishment_number: 4, city: 22 } ],
      [ submitter, :submitter, { name: 57, contact_name: 27, city: 22 } ],
      [ employee, :employee, { first_name: 15, middle_name: 15, last_name: 20, name_suffix: 4, city: 22 } ]
    ]
    groups.each do |object, scope, widths|
      widths.each do |field, width|
        original = object.public_send(field)
        object.update_columns(field => "A" * (width + 1))
        fresh = described_class.new(company: company.reload, year: 2026, submitter: submitter.reload, report: report)
        expect(fresh.structured_problems).to include(hash_including(scope: scope, employee_id: scope == :employee ? employee.id : nil, message: /#{field.to_s.humanize.downcase} exceeds the #{width}-character/))
        expect { fresh.generate }.to raise_error(described_class::InvalidFile, /exceeds/)
        object.update_columns(field => "A" * width)
        fresh = described_class.new(company: company.reload, year: 2026, submitter: submitter.reload, report: report)
        expect(fresh.problems.grep(/#{field.to_s.humanize.downcase} exceeds/)).to be_empty
        object.update_columns(field => original)
      end
    end
  end

  describe "addresses over the 22-character Location and Delivery Address fields" do
    def generate_records(for_report = report)
      described_class.new(company: company.reload, year: 2026, submitter: submitter.reload, report: for_report).generate.split("\r\n")
    end

    it "writes the USPS-abbreviated lines at the SSA v4 positions and leaves the stored address unchanged" do
      employee.update!(address_line1: "1234 Marine Corps Drive", address_line2: "Apartment 12, Building 400")
      company.update!(address_line1: "1600 Army Drive Northwest", address_line2: "Building 4000, Suite 2010")
      submitter.update!(address_line1: "414 West Soledad Avenue", address_line2: "Suite 1200 GCIC Building")
      records = generate_records

      expect(field(records, "RA", 95, 116)).to eq("STE 1200 GCIC BUILDING")
      expect(field(records, "RA", 117, 138)).to eq("414 W SOLEDAD AVE".ljust(22))
      expect(field(records, "RA", 139, 160)).to eq("HAGATNA".ljust(22))
      expect(field(records, "RA", 274, 295)).to eq("STE 1200 GCIC BUILDING")
      expect(field(records, "RA", 296, 317)).to eq("414 W SOLEDAD AVE".ljust(22))
      expect(field(records, "RE", 97, 118)).to eq("BLDG 4000 STE 2010".ljust(22))
      expect(field(records, "RE", 119, 140)).to eq("1600 ARMY DR NW".ljust(22))
      expect(field(records, "RE", 141, 162)).to eq(Efw2Formatting.clean(company.city).ljust(22))
      expect(field(records, "RW", 66, 87)).to eq("APT 12 BLDG 400".ljust(22))
      expect(field(records, "RW", 88, 109)).to eq("1234 MARINE CORPS DR".ljust(22))
      expect(field(records, "RW", 110, 131)).to eq("HAGATNA".ljust(22))
      expect(field(records, "RW", 132, 142)).to eq("GU969101234")

      expect(employee.reload.attributes.slice("address_line1", "address_line2")).to eq("address_line1" => "1234 Marine Corps Drive", "address_line2" => "Apartment 12, Building 400")
      expect(company.reload.attributes.slice("address_line1", "address_line2")).to eq("address_line1" => "1600 Army Drive Northwest", "address_line2" => "Building 4000, Suite 2010")
      expect(Efw2Formatting.filing_address_changes(employee)).to eq([
        { field: "address_line1", before: "1234 Marine Corps Drive", after: "1234 MARINE CORPS DR", source: "abbreviated" },
        { field: "address_line2", before: "Apartment 12, Building 400", after: "APT 12 BLDG 400", source: "abbreviated" }
      ])
    end

    it "blocks the file and names each record whose line still does not fit" do
      employee.update!(address_line1: "777 Pale San Vitores Road #305")
      company.update!(address_line2: "Attention Payroll Office Suite 201")
      # The submitter profile refuses this on save (FilingSubmitter#ssa_format); the preflight still names it.
      expect { submitter.update!(address_line1: "777 Pale San Vitores Road") }.to raise_error(ActiveRecord::RecordInvalid, /Submitter: the street address/)
      submitter.reload.update_columns(address_line1: "777 Pale San Vitores Road")
      fresh = described_class.new(company: company.reload, year: 2026, submitter: submitter.reload, report: report)

      expect(fresh.structured_problems).to include(
        { scope: :employee, employee_id: employee.id, code: :address_too_long, address_line: "address_line1",
          message: "José! A. O'Neil JR: the street address \"777 PALE SAN VITORES RD #305\" is 28 characters even after USPS abbreviation; " \
                   "the SSA e-file allows 22. Enter a shorter street address under Address for SSA filing" },
        { scope: :employer, employee_id: nil, code: :address_too_long, address_line: "address_line2",
          message: "Employer: the address line 2 \"ATTENTION PAYROLL OFFICE STE 201\" is 32 characters even after USPS abbreviation; " \
                   "the SSA e-file allows 22. Enter a shorter address line 2 under Address for SSA filing" },
        { scope: :submitter, employee_id: nil, code: :address_too_long, address_line: "address_line1",
          message: "Submitter: the street address \"777 PALE SAN VITORES RD\" is 23 characters even after USPS abbreviation; the SSA e-file allows 22. Shorten the street address" }
      )
      expect { fresh.generate }.to raise_error(described_class::InvalidFile, /José! A\. O'Neil JR: the street address.*Address for SSA filing/)

      # A line abbreviation cannot shorten is still listed for review.
      employee.update!(address_line1: "1234 Chalan Pale Duenas Tamuning")
      expect(Efw2Formatting.filing_address_changes(employee)).to eq([
        { field: "address_line1", before: "1234 Chalan Pale Duenas Tamuning", after: "1234 CHALAN PALE DUENAS TAMUNING", source: "abbreviated" }
      ])
    end

    it "uses the Address for SSA filing line in place of its stored line" do
      employee.update!(address_line1: "777 Pale San Vitores Road #305", address_line2: "Apt 4", ssa_address_line1: "777 PSV Rd #305")
      company.update!(address_line1: "1234 Chalan Pale Duenas Tamuning", address_line2: nil, ssa_address_line1: "1234 Chalan P Duenas", ssa_address_line2: "Attn Payroll")
      records = generate_records

      expect(field(records, "RW", 66, 87)).to eq("APT 4".ljust(22))
      expect(field(records, "RW", 88, 109)).to eq("777 PSV RD #305".ljust(22))
      expect(field(records, "RE", 97, 118)).to eq("ATTN PAYROLL".ljust(22))
      expect(field(records, "RE", 119, 140)).to eq("1234 CHALAN P DUENAS".ljust(22))
      expect(employee.reload.address_line1).to eq("777 Pale San Vitores Road #305")
      expect(company.reload.address_line1).to eq("1234 Chalan Pale Duenas Tamuning")
      expect(Efw2Formatting.filing_address_changes(company)).to eq([
        { field: "address_line1", before: "1234 Chalan Pale Duenas Tamuning", after: "1234 CHALAN P DUENAS", source: "ssa_address" },
        { field: "address_line2", before: "", after: "ATTN PAYROLL", source: "ssa_address" }
      ])
    end

    it "checks the letters of the line the e-file writes: the Address for SSA filing line when entered" do
      employee.update_columns(address_line1: "123 Chalan 李")
      problems = -> { described_class.new(company: company.reload, year: 2026, submitter: submitter, report: report).structured_problems }
      expect(problems.call).to include(hash_including(code: :text_unsupported, employee_id: employee.id, message: /address line1 contains letters/))

      employee.update!(ssa_address_line1: "123 Chalan Lujan")
      expect(problems.call.pluck(:code)).not_to include(:text_unsupported)
      expect(field(generate_records, "RW", 88, 109)).to eq("123 CHALAN LUJAN".ljust(22))

      employee.update_columns(ssa_address_line1: "123 Chalan 李")
      expect(problems.call).to include(hash_including(code: :text_unsupported, message: /Address for SSA filing street address contains letters/))
    end

    it "lists an Address for SSA filing line even when it matches the stored line" do
      employee.update!(address_line1: "123 Main St", ssa_address_line1: "123 MAIN ST")
      expect(Efw2Formatting.filing_address_changes(employee)).to eq([
        { field: "address_line1", before: "123 Main St", after: "123 MAIN ST", source: "ssa_address" }
      ])
    end

    it "writes a line that already fits exactly as cleaned, including repeated spaces" do
      employee.update_columns(address_line1: "123  Main St")
      expect(field(generate_records, "RW", 88, 109)).to eq("123  MAIN ST".ljust(22))
      expect(Efw2Formatting.filing_address_changes(employee.reload)).to eq([])
    end

    it "refuses to save an Address for SSA filing line that cannot be written in 22 characters" do
      employee.ssa_address_line1 = "777 Pale San Vitores Rd #305"
      expect(employee).not_to be_valid
      expect(employee.errors.full_messages).to include("Address for SSA filing street address must be 22 characters or fewer for the SSA e-file")
      company.ssa_address_line2 = "李"
      expect(company).not_to be_valid
      expect(company.errors[:ssa_address_line2]).to include("contains letters that cannot be written in the e-file")
      company.ssa_address_line2 = "   "
      company.valid?
      expect(company.ssa_address_line2).to be_nil
      company.ssa_address_line2 = "\u0001"
      expect(company).not_to be_valid
      expect(company.errors[:ssa_address_line2]).to include("has no characters that can be written in the e-file")
      company.ssa_address_line2 = "Ste 2"
      company.valid?
      expect(company.errors[:ssa_address_line2]).to be_empty
    end

    it "round-trips a full file with abbreviated, overridden and unchanged addresses through the self-check" do
      company.update!(address_line1: "1270 North Marine Corps Drive", address_line2: nil, city: "Tamuning", zip: "96913")
      others = [
        create(:employee, company: company, first_name: "Ana", last_name: "Cruz", ssn_encrypted: "123-45-6780", address_line1: "590 South Marine Corps Drive",
               address_line2: "Apartment 12", city: "Tamuning", state: "GU", zip: "96913"),
        create(:employee, company: company, first_name: "Ben", last_name: "Santos", ssn_encrypted: "123-45-6781", address_line1: "1234 Chalan Pale Duenas Tamuning",
               ssa_address_line1: "1234 Chalan P Duenas", city: "Tamuning", state: "GU", zip: "96913")
      ]
      rows = [ row, *others.map { |other| row.merge(employee_id: other.id) } ]
      totals = described_class::BOXES.to_h { |box| [ box, rows.sum { |entry| entry[box] } ] }
      full_report = { meta: { year: 2026, employee_count: 3 }, employees: rows,
                      totals: totals.merge(box12_code_d_total: 300, box12_code_aa_total: 150, box12_code_tp_total: 90, box12_code_tt_total: 120) }

      file = described_class.new(company: company.reload, year: 2026, submitter: submitter.reload, report: full_report).generate
      records = file.split("\r\n")
      expect(file.end_with?("\r\n")).to be(true)
      expect(records.map { |r| r[0, 2] }).to eq(%w[RA RE RW RO RW RO RW RO RT RU RF])
      expect(records).to all(satisfy { |r| r.bytesize == 512 && r.ascii_only? })
      expect(field(records, "RE", 119, 140)).to eq("1270 N MARINE CORPS DR")
      employee_addresses = records.select { |r| r.start_with?("RW") }.map { |r| [ r.byteslice(65, 22), r.byteslice(87, 22), r.byteslice(109, 22).strip, r.byteslice(131, 7) ] }
      expect(employee_addresses).to eq([
        [ " " * 22, "123 MAIN ST".ljust(22), "HAGATNA", "GU96910" ],
        [ "APARTMENT 12".ljust(22), "590 S MARINE CORPS DR".ljust(22), "TAMUNING", "GU96913" ],
        [ " " * 22, "1234 CHALAN P DUENAS".ljust(22), "TAMUNING", "GU96913" ]
      ])
      # Every address field is uppercase, left-justified and blank-filled; the delivery address is present.
      records.select { |r| r.start_with?("RW") }.each do |r|
        expect(r.byteslice(87, 22)).to match(/\A[A-Z0-9][ -~&&[^a-z]]*\z/)
      end
      expect(field(records, "RT", 3, 9)).to eq("0000003")
      expect(field(records, "RF", 8, 16)).to eq("000000003")
    end
  end

  it "keeps scope and employee identity independent of employee name prefixes" do
    %w[Employer Submitter].each do |first_name|
      employee.update_columns(first_name: first_name, last_name: "Jones", state: "ZZ")
      fresh = described_class.new(company: company, year: 2026, submitter: nil, report: report)
      expect(fresh.structured_problems).to include(hash_including(scope: :employee, employee_id: employee.id, message: /#{first_name}.*Jones.*valid US/))
      expect(fresh.structured_problems).to all(include(:scope, :employee_id, :code, :message))
    end
  end

  # Independent positional reader: one-based inclusive fields, no generator map.
  def field(records, type, first, last)
    records.find { |r| r[0, 2] == type }.byteslice(first - 1, last - first + 1)
  end

  it "matches literal 512-byte golden records transcribed from the SSA v4 tables" do
    company.update!(name: "Island Bakery", address_line1: "2 Palm St", address_line2: nil, city: "Tamuning", state: "GU", zip: "96913")
    expected = Rails.root.join("spec/fixtures/efw2_2026_golden.txt").read.lines(chomp: true)
    expect(expected.map(&:bytesize)).to eq([ 512 ] * 7)
    expect(generator.generate.split("\r\n")).to eq(expected)
  end

  it "normalizes apostrophes before transliterating employer and employee names" do
    company.update!(filing_contact_name: "Ma’lia ‘Cruzʼ")
    employee.update!(first_name: "Ma’lia")
    records = generator.generate.split("\r\n")
    expect(field(records, "RE", 222, 248).strip).to eq("MA'LIA 'CRUZ'")
    expect(field(records, "RW", 12, 26).strip).to eq("MA'LIA")
  end

  it "returns named box problems without raising or exposing identifiers" do
    row[:box2_federal_income_tax_withheld] = -1
    expect(generator.problems).to include("José! A. O'Neil JR: Box 2 is negative")
    expect(generator.problems.join).not_to include(employee.id.to_s + ":", "123456789")
  end

  it "checks the three SSA relational edits and omits occupation codes without TP" do
    row[:box3_social_security_wages] = 0
    row[:box7_social_security_tips] = 0
    row[:box5_medicare_wages_tips] = 0
    expect(generator.problems.join).to include("Box 4", "Box 6")
    row[:box3_social_security_wages] = 100
    expect(generator.problems.join).to include("Box 5 Medicare wages must")
    row[:box5_medicare_wages_tips] = 100
    row[:box12].reject! { |entry| entry[:code] == "TP" }
    report[:totals] = row.slice(*described_class::BOXES)
    expect(field(generator.generate.split("\r\n"), "RW", 490, 495)).to eq(" " * 6)
  end

  it "writes ASCII 512-byte records, CRLF, Guam jurisdiction, zero federal fields and numeric totals" do
    file = generator.generate
    records = file.split("\r\n")
    expect(file.end_with?("\r\n")).to be true
    expect(records.map(&:bytesize)).to eq([ 512 ] * 7)
    expect(records.map { |r| r[0, 2] }).to eq(%w[RA RE RW RO RT RU RF])
    expect(file.ascii_only?).to be true
    expect(field(records, "RA", 12, 19)).to eq("ABCDEFGH")
    expect(field(records, "RA", 36, 37)).to eq("98")
    expect(field(records, "RE", 26, 30)).to eq("0A001")
    expect(field(records, "RE", 222, 248).strip).to eq("EMPLOYER CONTACT")
    expect(field(records, "RE", 249, 263).strip).to eq("6715554321")
    expect(field(records, "RE", 279, 318).strip).to eq("employer@example.com")
    expect(field(records, "RE", 174, 174)).to eq("N")
    expect(field(records, "RE", 219, 220)).to eq("RG")
    expect(field(records, "RE", 319, 328)).to eq(" " * 10)
    expect(field(records, "RW", 188, 209)).to eq("0" * 22)
    expect(field(records, "RO", 363, 373)).to eq("00020000000")
    expect(field(records, "RO", 374, 384)).to eq("00000123456")
    expect(field(records, "RU", 460, 474)).to eq("000000020000000")
    expect(field(records, "RU", 475, 489)).to eq("000000000123456")
    expect(field(records, "RT", 40, 54).to_i).to eq(18_440_000)
    expect(field(records, "RW", 12, 26).strip).to eq("JOSE")
    expect(field(records, "RW", 42, 61).strip).to eq("O'NEIL")
    expect(field(records, "RW", 62, 65)).to eq("JR  ")
    expect(field(records, "RW", 488, 488)).to eq("1")
    expect(field(records, "RW", 490, 495)).to eq("101102")
    expect(field(records, "RW", 287, 297).to_i).to eq(10_000)
    expect(field(records, "RW", 441, 451).to_i).to eq(5000)
    expect(field(records, "RO", 221, 253)).to eq("000000020000000000300000000004000")
    expect(field(records, "RU", 295, 309).to_i).to eq(2000)
    expect(field(records, "RU", 310, 324).to_i).to eq(3000)
    expect(field(records, "RU", 325, 339).to_i).to eq(4000)
    expect(field(records, "RF", 8, 16)).to eq("000000001")
  end

  it "rejects totals which disagree with the aggregator" do
    report[:totals][:box1_wages_tips_other_comp] += 1
    expect { generator.generate }.to raise_error(described_class::InvalidFile, /Aggregator total mismatch/)
  end

  it "rejects wages beyond the Social Security base rather than recomputing wages" do
    row[:box7_social_security_tips] = 101
    expect { generator.generate }.to raise_error(described_class::InvalidFile, /wage base/)
  end

  it "returns a list of missing identities without returning a partial file" do
    employee.update_columns(ssn_encrypted: nil, city: nil)
    expect { generator.generate }.to raise_error(described_class::InvalidFile) { |e| expect(e.problems.length).to be >= 2 }
  end

  it "rejects negative and overflowing monetary fields" do
    row[:box1_wages_tips_other_comp] = -1
    expect { generator.generate }.to raise_error(described_class::InvalidFile, /negative/)
    row[:box1_wages_tips_other_comp] = 1_000_000_000
    expect { generator.generate }.to raise_error(described_class::InvalidFile, /exceeds/)
  end

  it "rejects missing submitter, unsupported codes, invalid SSNs and invalid address" do
    row[:box12] << { code: "ZZ", amount: 1 }
    employee.update_columns(ssn_encrypted: "666-12-1234", state: "ZZ")
    expect { generator.generate }.to raise_error(described_class::InvalidFile, /valid SSN.*state.*unsupported/)
    expect { described_class.new(company: company, year: 2026, submitter: nil, report: report).generate }.to raise_error(described_class::InvalidFile, /submitter profile/)
  end
  it "uses actual aggregated wages, including the annual Social Security cap" do
    period = create(:pay_period, :committed, company: company, start_date: Date.new(2026, 1, 1), end_date: Date.new(2026, 1, 14), pay_date: Date.new(2026, 1, 18))
    create(:payroll_item, company: company, employee: employee, pay_period: period,
      gross_pay: 200_000, fit_taxable_wages: 200_000, social_security_taxable_wages: 200_000,
      social_security_taxable_tips: 0, medicare_taxable_wages: 200_000,
      social_security_tax: 11_439, medicare_tax: 2900, cash_tips_reported: 0, qualified_overtime_compensation: 0)
    file = described_class.new(company: company, year: 2026, submitter: submitter).generate
    records = file.split("\r\n")
    expect(field(records, "RW", 210, 220).to_i).to eq(18_450_000)
    expect(field(records, "RO", 363, 373).to_i).to eq(20_000_000)
  end

  it "rejects Social Security tax above Version 4's maximum" do
    row[:box4_social_security_tax_withheld] = 11_439.01
    expect { generator.generate }.to raise_error(described_class::InvalidFile, /11,439/)
  end
  it "rejects malformed required employer and submitter email fields" do
    company.update_columns(email: "filing@example..com")
    submitter.update_columns(contact_email: "filing.@example.com")
    expect { generator.generate }.to raise_error(described_class::InvalidFile, /Submitter contact email.*Employer contact email/)
  end
end
