# frozen_string_literal: true

require "rails_helper"

RSpec.describe Efw2cW2GuGenerator do
  let(:company) do
    create(
      :company,
      name: "Harbor Supply Co",
      ein: "66-1234567",
      establishment_number: "A001",
      filing_contact_name: "Employer Contact",
      phone: "6715554321",
      email: "employer@example.com",
      address_line1: "100 Marine Corps Dr",
      address_line2: "Suite 200",
      city: "Hagatna",
      state: "GU",
      zip: "96910-1234",
      kind_of_employer: "N",
      employment_code: "R"
    )
  end

  let(:submitter) do
    FilingSubmitter.create!(
      organization: company.organization,
      ein: "66-7654321",
      name: "Pacific Practice",
      address_line1: "200 Chalan Santo Papa",
      address_line2: "Floor 3",
      city: "Hagatna",
      state: "GU",
      zip: "96910-4321",
      contact_name: "Filing Contact",
      contact_phone: "6715551234",
      contact_email: "filing@example.com",
      bso_user_id: "ABCDEFGH"
    )
  end

  let(:employee_one) do
    create(
      :employee,
      company: company,
      first_name: "Ana",
      middle_name: "M",
      last_name: "Reyes",
      ssn_encrypted: "123-45-6789",
      address_line1: "123 Main St",
      address_line2: "Apt 4B",
      city: "Tamuning",
      state: "GU",
      zip: "96913-1111"
    )
  end

  let(:employee_two) do
    create(
      :employee,
      company: company,
      first_name: "Marco",
      middle_name: "",
      last_name: "Cruz",
      ssn_encrypted: "234-56-7890",
      address_line1: "456 Marine Dr",
      city: "Dededo",
      state: "GU",
      zip: "96929"
    )
  end

  let(:employee_guam_only) do
    create(
      :employee,
      company: company,
      first_name: "Elena",
      last_name: "Santos",
      ssn_encrypted: "345-67-8901",
      address_line1: "789 Bay Rd",
      city: "Hagatna",
      state: "GU",
      zip: "96910"
    )
  end

  let(:batch) do
    W2cCorrectionBatch.create!(
      company: company,
      tax_year: 2026,
      sequence_number: 1,
      target_agencies: %w[ssa drt],
      status: "draft",
      reason_summary: "FICA and Box 12 corrections",
      ssa_submission_channel: "efw2c_upload",
      ssa_external_original_reference: w2c_external_reference
    )
  end

  def slice(record, from_pos, to_pos)
    record[from_pos - 1, to_pos - from_pos + 1]
  end

  def lines_from(output)
    raw = output.split("\r\n", -1)
    expect(raw.last).to eq("")
    raw[0...-1]
  end

  it "generates strictly 1,024-byte CRLF records with RCO/RCU, exact totals, RCE pos 224-226 blank, and Guam Box 1/2 exclusion" do
    # Employee 1: changes Guam Box 1/2 AND Box 3-7, Box 12 D/AA/W (RCW) and S/EE/TA/TP/TT (RCO), SSN, Name, Box 13, Box 14b
    W2cCorrectionItem.create!(
      company: company,
      w2c_correction_batch: batch,
      employee: employee_one,
      before_ssn: "111223333",
      after_ssn: "123456789",
      before_values: w2c_values(
        first_name: "Anna",
        middle_name: "M",
        last_name: "Reyes",
        wages_tips_other_comp: "50000.00",
        guam_income_tax_withheld: "4000.00",
        social_security_wages: "50000.00",
        social_security_tax_withheld: "3100.00",
        medicare_wages_tips: "50000.00",
        medicare_tax_withheld: "725.00",
        social_security_tips: "100.00",
        box12: { "D" => "1500.00", "W" => "250.00", "AA" => "400.00", "S" => "90.00", "EE" => "100.00", "TA" => "50.00", "TP" => "120.00", "TT" => "300.00" },
        box13: { "statutory_employee" => false, "retirement_plan" => false, "third_party_sick_pay" => false },
        box14b: [ "101" ]
      ),
      after_values: w2c_values(
        first_name: "Ana",
        middle_name: "M",
        last_name: "Reyes",
        wages_tips_other_comp: "52500.00",
        guam_income_tax_withheld: "4500.00",
        social_security_wages: "52000.50",
        social_security_tax_withheld: "3224.03",
        medicare_wages_tips: "52000.50",
        medicare_tax_withheld: "754.01",
        social_security_tips: "200.25",
        box12: { "D" => "2000.00", "W" => "350.00", "AA" => "600.00", "S" => "140.00", "EE" => "150.50", "TA" => "75.25", "TP" => "220.40", "TT" => "450.75" },
        box13: { "statutory_employee" => false, "retirement_plan" => true, "third_party_sick_pay" => true },
        box14b: %w[101 202]
      )
    )

    # Employee 2: changes ONLY Box 3 + Box 12 D (no RCO codes -> no RCO record emitted for this employee!)
    W2cCorrectionItem.create!(
      company: company,
      w2c_correction_batch: batch,
      employee: employee_two,
      before_ssn: "234567890",
      before_values: w2c_values(
        first_name: "Marco",
        last_name: "Cruz",
        social_security_wages: "30000.00",
        box12: { "D" => "500.00" }
      ),
      after_values: w2c_values(
        first_name: "Marco",
        last_name: "Cruz",
        social_security_wages: "31000.00",
        box12: { "D" => "700.00" }
      )
    )

    # Employee 3: Guam-only Box 1/2 change -> MUST be completely omitted from SSA EFW2C!
    W2cCorrectionItem.create!(
      company: company,
      w2c_correction_batch: batch,
      employee: employee_guam_only,
      before_ssn: "345678901",
      before_values: w2c_values(first_name: "Elena", last_name: "Santos", wages_tips_other_comp: "40000.00", guam_income_tax_withheld: "3000.00"),
      after_values: w2c_values(first_name: "Elena", last_name: "Santos", wages_tips_other_comp: "41500.00", guam_income_tax_withheld: "3250.00")
    )

    generator = described_class.new(batch: batch.reload, submitter: submitter)
    output = generator.generate

    expect(output.encoding).to eq(Encoding::UTF_8).or eq(Encoding::US_ASCII)
    expect(output.ascii_only?).to be(true)
    expect(output.end_with?("\r\n")).to be(true)

    lines = lines_from(output)
    # RCA, RCE, RCW(emp1), RCO(emp1), RCW(emp2), RCT, RCU, RCF = 8 lines
    expect(lines.map { |l| l[0, 3] }).to eq(%w[RCA RCE RCW RCO RCW RCT RCU RCF])
    expect(output.bytesize).to eq(lines.size * 1026)
    lines.each do |line|
      expect(line.bytesize).to eq(1024)
      expect(line).to match(/\A[\x20-\x7E]{1024}\z/)
    end

    rca, rce, rcw1, rco1, rcw2, rct, rcu, rcf = lines

    # RCA checks
    expect(slice(rca, 4, 12)).to eq("667654321")
    expect(slice(rca, 13, 20)).to eq("ABCDEFGH")
    expect(slice(rca, 30, 31)).to eq("98")
    expect(slice(rca, 32, 88).strip).to eq("PACIFIC PRACTICE")
    expect(slice(rca, 212, 238).strip).to eq("FILING CONTACT")
    expect(slice(rca, 239, 253).strip).to eq("6715551234")
    expect(slice(rca, 262, 301).strip).to eq("filing@example.com")
    expect(slice(rca, 316, 316)).to eq("A")
    expect(slice(rca, 317, 317)).to eq("0")

    # RCE checks (pos 224-225 stay strictly blank even when an employee has Box 13 sick pay; pos 226 strictly blank, never "G")
    expect(slice(rce, 4, 7)).to eq("2026")
    expect(slice(rce, 17, 25)).to eq("661234567")
    expect(slice(rce, 44, 100).strip).to eq("HARBOR SUPPLY CO")
    expect(slice(rce, 223, 223)).to eq("R")
    expect(slice(rce, 224, 225)).to eq("  ")
    expect(slice(rce, 226, 226)).to eq(" ")
    expect(slice(rce, 227, 227)).to eq("N")
    expect(slice(rce, 228, 254).strip).to eq("EMPLOYER CONTACT")

    # RCW1 checks: SSN changed, Name changed, Guam Box 1/2 strictly blank!
    expect(slice(rcw1, 4, 12)).to eq("111223333")
    expect(slice(rcw1, 13, 21)).to eq("123456789")
    expect(slice(rcw1, 22, 36).strip).to eq("ANNA")
    expect(slice(rcw1, 72, 86).strip).to eq("ANA")
    expect(slice(rcw1, 244, 287)).to eq(" " * 44) # Federal/Guam Box 1 & Box 2 strictly blank!
    expect(slice(rcw1, 288, 298)).to eq("00005000000") # Box 3 orig
    expect(slice(rcw1, 299, 309)).to eq("00005200050") # Box 3 corr
    expect(slice(rcw1, 310, 320)).to eq("00000310000") # Box 4 orig
    expect(slice(rcw1, 321, 331)).to eq("00000322403") # Box 4 corr
    expect(slice(rcw1, 332, 342)).to eq("00005000000") # Box 5 orig
    expect(slice(rcw1, 343, 353)).to eq("00005200050") # Box 5 corr
    expect(slice(rcw1, 354, 364)).to eq("00000072500") # Box 6 orig
    expect(slice(rcw1, 365, 375)).to eq("00000075401") # Box 6 corr
    expect(slice(rcw1, 376, 386)).to eq("00000010000") # Box 7 orig
    expect(slice(rcw1, 387, 397)).to eq("00000020025") # Box 7 corr
    expect(slice(rcw1, 442, 452)).to eq("00000150000") # Box 12 D orig
    expect(slice(rcw1, 453, 463)).to eq("00000200000") # Box 12 D corr
    expect(slice(rcw1, 574, 595)).to eq(" " * 22)      # Reserved blank slot (Code S moved to RCO)
    expect(slice(rcw1, 618, 628)).to eq("00000025000") # Box 12 W orig
    expect(slice(rcw1, 629, 639)).to eq("00000035000") # Box 12 W corr
    expect(slice(rcw1, 772, 782)).to eq("00000040000") # Box 12 AA orig
    expect(slice(rcw1, 783, 793)).to eq("00000060000") # Box 12 AA corr
    expect(slice(rcw1, 1000, 1002)).to eq("   ")       # Reserved blank before Box 13
    expect(slice(rcw1, 1003, 1004)).to eq("  ")        # Box 13 statutory_employee unchanged
    expect(slice(rcw1, 1005, 1006)).to eq("01")        # Box 13 retirement_plan orig=0, corr=1
    expect(slice(rcw1, 1007, 1008)).to eq("01")        # Box 13 third_party_sick_pay orig=0, corr=1
    expect(slice(rcw1, 1009, 1014)).to eq("      ")    # Box 14b primary unchanged ("101") stays blank
    expect(slice(rcw1, 1015, 1020)).to eq("   202")    # Box 14b secondary added ("" -> "202")

    # RCO1 checks at exact Pub. 42-014 2026 positions
    expect(slice(rco1, 79, 89)).to eq("00000009000")   # S orig
    expect(slice(rco1, 90, 100)).to eq("00000014000")  # S corr
    expect(slice(rco1, 211, 221)).to eq("00000010000") # EE orig
    expect(slice(rco1, 222, 232)).to eq("00000015050") # EE corr
    expect(slice(rco1, 431, 441)).to eq("00000005000") # TA orig
    expect(slice(rco1, 442, 452)).to eq("00000007525") # TA corr
    expect(slice(rco1, 453, 463)).to eq("00000012000") # TP orig
    expect(slice(rco1, 464, 474)).to eq("00000022040") # TP corr
    expect(slice(rco1, 475, 485)).to eq("00000030000") # TT orig
    expect(slice(rco1, 486, 496)).to eq("00000045075") # TT corr

    # RCW2 checks: unchanged SSN leaves 4-12 blank; Guam-only employee omitted entirely
    expect(slice(rcw2, 4, 12)).to eq(" " * 9)
    expect(slice(rcw2, 13, 21)).to eq("234567890")
    expect(output).not_to include("345678901")
    expect(output).not_to include("ELENA")

    # RCT totals match exact sums of RCW1 + RCW2
    expect(slice(rct, 4, 10)).to eq("0000002")
    expect(slice(rct, 11, 70)).to eq(" " * 60) # Box 1/2 totals strictly blank!
    expect(slice(rct, 71, 85)).to eq("000000008000000")   # Box 3 orig: 50,000 + 30,000
    expect(slice(rct, 86, 100)).to eq("000000008300050")  # Box 3 corr: 52,000.50 + 31,000
    expect(slice(rct, 281, 295)).to eq("000000000200000") # Code D orig: 1,500 + 500
    expect(slice(rct, 296, 310)).to eq("000000000270000") # Code D corr: 2,000 + 700
    expect(slice(rct, 461, 490)).to eq(" " * 30)          # Reserved blank slot on RCT
    expect(slice(rct, 521, 535)).to eq("000000000025000") # Code W orig: 250
    expect(slice(rct, 536, 550)).to eq("000000000035000") # Code W corr: 350
    expect(slice(rct, 731, 745)).to eq("000000000040000") # Code AA orig: 400
    expect(slice(rct, 746, 760)).to eq("000000000060000") # Code AA corr: 600

    # RCU totals match exact sums of RCO1
    expect(slice(rcu, 4, 10)).to eq("0000001")
    expect(slice(rcu, 101, 115)).to eq("000000000009000") # S orig
    expect(slice(rcu, 116, 130)).to eq("000000000014000") # S corr
    expect(slice(rcu, 281, 295)).to eq("000000000010000") # EE orig
    expect(slice(rcu, 296, 310)).to eq("000000000015050") # EE corr
    expect(slice(rcu, 581, 595)).to eq("000000000005000") # TA orig
    expect(slice(rcu, 596, 610)).to eq("000000000007525") # TA corr
    expect(slice(rcu, 611, 625)).to eq("000000000012000") # TP orig
    expect(slice(rcu, 626, 640)).to eq("000000000022040") # TP corr
    expect(slice(rcu, 641, 655)).to eq("000000000030000") # TT orig
    expect(slice(rcu, 656, 670)).to eq("000000000045075") # TT corr

    # RCF final record count matches RCW count
    expect(slice(rcf, 4, 12)).to eq("000000002")
    expect(generator.rcw_count).to eq(2)
    expect(generator.rco_count).to eq(1)
  end

  it "omits RCO and RCU completely when no employee touches an RCO-mapped Box 12 code" do
    W2cCorrectionItem.create!(
      company: company,
      w2c_correction_batch: batch,
      employee: employee_two,
      before_ssn: "234567890",
      before_values: w2c_values(first_name: "Marco", last_name: "Cruz", social_security_wages: "30000.00"),
      after_values: w2c_values(first_name: "Marco", last_name: "Cruz", social_security_wages: "31000.00")
    )

    generator = described_class.new(batch: batch.reload, submitter: submitter)
    lines = lines_from(generator.generate)

    expect(lines.map { |l| l[0, 3] }).to eq(%w[RCA RCE RCW RCT RCF])
    expect(generator.rcw_count).to eq(1)
    expect(generator.rco_count).to eq(0)
  end

  it "refuses demo companies outside DEPLOYMENT_ENV=local and succeeds inside DEPLOYMENT_ENV=local" do
    demo_company = create(
      :company,
      organization: company.organization,
      name: "Demo Harbor Co",
      demo: true,
      ein: "66-1234567",
      establishment_number: "A001",
      filing_contact_name: "Demo Contact",
      phone: "6715554321",
      email: "demo@example.com",
      address_line1: "100 Marine Corps Dr",
      city: "Hagatna",
      state: "GU",
      zip: "96910",
      kind_of_employer: "N",
      employment_code: "R"
    )
    demo_employee = create(:employee, company: demo_company, first_name: "Marco", last_name: "Cruz", ssn_encrypted: "234-56-7890", address_line1: "456 Marine Dr", city: "Dededo", state: "GU", zip: "96929")
    demo_batch = W2cCorrectionBatch.create!(
      company: demo_company,
      tax_year: 2026,
      sequence_number: 1,
      target_agencies: %w[ssa],
      status: "draft",
      reason_summary: "Demo correction",
      ssa_submission_channel: "efw2c_upload",
      ssa_external_original_reference: w2c_external_reference
    )
    W2cCorrectionItem.create!(
      company: demo_company,
      w2c_correction_batch: demo_batch,
      employee: demo_employee,
      before_ssn: "234567890",
      before_values: w2c_values(first_name: "Marco", last_name: "Cruz", social_security_wages: "30000.00"),
      after_values: w2c_values(first_name: "Marco", last_name: "Cruz", social_security_wages: "31000.00")
    )

    allow(LocalDeployment).to receive(:local?).and_return(false)
    expect { described_class.new(batch: demo_batch.reload, submitter: submitter).generate }
      .to raise_error(ReportValidationError, Company::DEMO_UNAVAILABLE_MESSAGE)

    allow(LocalDeployment).to receive(:local?).and_return(true)
    output = described_class.new(batch: demo_batch.reload, submitter: submitter).generate
    expect(lines_from(output).map { |l| l[0, 3] }).to eq(%w[RCA RCE RCW RCT RCF])
  end

  it "maps every verified 2026 Pub. 42-014 Box 12 code on RCW/RCT and RCO/RCU and keeps reserved slots blank" do
    rcw_expected = {
      "D" => [ 442, 453, 281, 296, 10_000, 15_000 ],
      "E" => [ 464, 475, 311, 326, 20_000, 25_000 ],
      "F" => [ 486, 497, 341, 356, 30_000, 35_000 ],
      "G" => [ 508, 519, 371, 386, 40_000, 45_000 ],
      "H" => [ 530, 541, 401, 416, 50_000, 55_000 ],
      "W" => [ 618, 629, 521, 536, 60_000, 65_000 ],
      "Q" => [ 662, 673, 581, 596, 70_000, 75_000 ],
      "C" => [ 706, 717, 641, 656, 80_000, 85_000 ],
      "V" => [ 728, 739, 671, 686, 90_000, 95_000 ],
      "Y" => [ 750, 761, 701, 716, 100_000, 105_000 ],
      "AA" => [ 772, 783, 731, 746, 110_000, 115_000 ],
      "BB" => [ 794, 805, 761, 776, 120_000, 125_000 ],
      "DD" => [ 816, 827, 791, 806, 130_000, 135_000 ]
    }
    rco_expected = {
      "S" => [ 79, 90, 101, 116, 140_000, 145_000 ],
      "EE" => [ 211, 222, 281, 296, 150_000, 155_000 ],
      "TA" => [ 431, 442, 581, 596, 160_000, 165_000 ],
      "TP" => [ 453, 464, 611, 626, 170_000, 175_000 ],
      "TT" => [ 475, 486, 641, 656, 180_000, 185_000 ]
    }

    before_12 = {}
    after_12 = {}
    rcw_expected.merge(rco_expected).each do |code, (_, _, _, _, orig_cents, corr_cents)|
      before_12[code] = format("%.2f", orig_cents / 100.0)
      after_12[code] = format("%.2f", corr_cents / 100.0)
    end

    W2cCorrectionItem.create!(
      company: company,
      w2c_correction_batch: batch,
      employee: employee_one,
      before_ssn: "123456789",
      before_values: w2c_values(box12: before_12),
      after_values: w2c_values(box12: after_12)
    )

    lines = lines_from(described_class.new(batch: batch.reload, submitter: submitter).generate)
    expect(lines.map { |l| l[0, 3] }).to eq(%w[RCA RCE RCW RCO RCT RCU RCF])
    _rca, rce, rcw, rco, rct, rcu, _rcf = lines

    expect(slice(rce, 224, 225)).to eq("  ")
    expect(slice(rcw, 574, 595)).to eq(" " * 22)
    expect(slice(rct, 461, 490)).to eq(" " * 30)

    rcw_expected.each do |code, (rcw_orig, rcw_corr, rct_orig, rct_corr, orig_cents, corr_cents)|
      expect(slice(rcw, rcw_orig, rcw_orig + 10)).to eq(orig_cents.to_s.rjust(11, "0")), "RCW #{code} orig"
      expect(slice(rcw, rcw_corr, rcw_corr + 10)).to eq(corr_cents.to_s.rjust(11, "0")), "RCW #{code} corr"
      expect(slice(rct, rct_orig, rct_orig + 14)).to eq(orig_cents.to_s.rjust(15, "0")), "RCT #{code} orig"
      expect(slice(rct, rct_corr, rct_corr + 14)).to eq(corr_cents.to_s.rjust(15, "0")), "RCT #{code} corr"
    end

    rco_expected.each do |code, (rco_orig, rco_corr, rcu_orig, rcu_corr, orig_cents, corr_cents)|
      expect(slice(rco, rco_orig, rco_orig + 10)).to eq(orig_cents.to_s.rjust(11, "0")), "RCO #{code} orig"
      expect(slice(rco, rco_corr, rco_corr + 10)).to eq(corr_cents.to_s.rjust(11, "0")), "RCO #{code} corr"
      expect(slice(rcu, rcu_orig, rcu_orig + 14)).to eq(orig_cents.to_s.rjust(15, "0")), "RCU #{code} orig"
      expect(slice(rcu, rcu_corr, rcu_corr + 14)).to eq(corr_cents.to_s.rjust(15, "0")), "RCU #{code} corr"
    end
  end

  it "writes Box 14b Tipped Occupation Codes as paired primary (1009-1014) and secondary (1015-1020) slots" do
    # Primary unchanged ("101"), secondary added ("202") -> 1009-1014 blank, 1015-1020 = "   202"
    W2cCorrectionItem.create!(
      company: company,
      w2c_correction_batch: batch,
      employee: employee_one,
      before_ssn: "123456789",
      before_values: w2c_values(box14b: [ "101" ]),
      after_values: w2c_values(box14b: %w[101 202])
    )
    # Primary changed ("101" -> "303"), secondary unchanged -> 1009-1014 = "101303", 1015-1020 blank
    W2cCorrectionItem.create!(
      company: company,
      w2c_correction_batch: batch,
      employee: employee_two,
      before_ssn: "234567890",
      before_values: w2c_values(first_name: "Marco", last_name: "Cruz", box14b: [ "101" ]),
      after_values: w2c_values(first_name: "Marco", last_name: "Cruz", box14b: [ "303" ])
    )

    lines = lines_from(described_class.new(batch: batch.reload, submitter: submitter).generate)
    expect(lines.map { |l| l[0, 3] }).to eq(%w[RCA RCE RCW RCW RCT RCF])
    rcw_secondary, rcw_primary = lines[2], lines[3]

    expect(slice(rcw_secondary, 1009, 1014)).to eq("      ")
    expect(slice(rcw_secondary, 1015, 1020)).to eq("   202")

    expect(slice(rcw_primary, 1009, 1014)).to eq("101303")
    expect(slice(rcw_primary, 1015, 1020)).to eq("      ")
  end

  it "emits an RCW with orig+corr SSN and blank money fields for an SSN-only correction" do
    W2cCorrectionItem.create!(
      company: company,
      w2c_correction_batch: batch,
      employee: employee_one,
      before_ssn: "111223333",
      after_ssn: "123456789",
      before_values: w2c_values,
      after_values: w2c_values
    )

    lines = lines_from(described_class.new(batch: batch.reload, submitter: submitter).generate)
    expect(lines.map { |l| l[0, 3] }).to eq(%w[RCA RCE RCW RCT RCF])
    _rca, _rce, rcw, rct, rcf = lines

    expect(slice(rcw, 4, 12)).to eq("111223333")
    expect(slice(rcw, 13, 21)).to eq("123456789")
    expect(slice(rcw, 22, 71)).to eq(" " * 50) # unchanged name leaves orig name blank
    expect(slice(rcw, 72, 86).strip).to eq("ANA")
    expect(slice(rcw, 244, 849)).to eq(" " * 606)
    expect(slice(rct, 4, 10)).to eq("0000001")
    expect(slice(rct, 11, 850)).to eq(" " * 840)
    expect(slice(rcf, 4, 12)).to eq("000000001")
  end

  it "emits an RCW with orig+corr name and blank orig SSN for a name-only correction" do
    W2cCorrectionItem.create!(
      company: company,
      w2c_correction_batch: batch,
      employee: employee_one,
      before_ssn: "123456789",
      before_values: w2c_values(first_name: "Anna", middle_name: "L", last_name: "Reyes"),
      after_values: w2c_values(first_name: "Ana", middle_name: "M", last_name: "Reyes-Cruz")
    )

    lines = lines_from(described_class.new(batch: batch.reload, submitter: submitter).generate)
    expect(lines.map { |l| l[0, 3] }).to eq(%w[RCA RCE RCW RCT RCF])
    _rca, _rce, rcw, rct, rcf = lines

    expect(slice(rcw, 4, 12)).to eq(" " * 9)
    expect(slice(rcw, 13, 21)).to eq("123456789")
    expect(slice(rcw, 22, 36).strip).to eq("ANNA")
    expect(slice(rcw, 37, 51).strip).to eq("L")
    expect(slice(rcw, 52, 71).strip).to eq("REYES")
    expect(slice(rcw, 72, 86).strip).to eq("ANA")
    expect(slice(rcw, 87, 101).strip).to eq("M")
    expect(slice(rcw, 102, 121).strip).to eq("REYES-CRUZ")
    expect(slice(rcw, 244, 849)).to eq(" " * 606)
    expect(slice(rct, 4, 10)).to eq("0000001")
    expect(slice(rcf, 4, 12)).to eq("000000001")
  end

  it "emits exact adjacent Box 13 pairs (1003-1008), keeps 1000-1002 blank, and keeps RCE 224-225 blank for Box 13-only changes" do
    W2cCorrectionItem.create!(
      company: company,
      w2c_correction_batch: batch,
      employee: employee_one,
      before_ssn: "123456789",
      before_values: w2c_values(box13: { "statutory_employee" => false, "retirement_plan" => true, "third_party_sick_pay" => false }),
      after_values: w2c_values(box13: { "statutory_employee" => true, "retirement_plan" => false, "third_party_sick_pay" => true })
    )

    lines = lines_from(described_class.new(batch: batch.reload, submitter: submitter).generate)
    expect(lines.map { |l| l[0, 3] }).to eq(%w[RCA RCE RCW RCT RCF])
    _rca, rce, rcw, _rct, _rcf = lines

    expect(slice(rce, 224, 225)).to eq("  ")
    expect(slice(rcw, 1000, 1002)).to eq("   ")
    expect(slice(rcw, 1003, 1004)).to eq("01") # statutory_employee: false -> true
    expect(slice(rcw, 1005, 1006)).to eq("10") # retirement_plan: true -> false
    expect(slice(rcw, 1007, 1008)).to eq("01") # third_party_sick_pay: false -> true
  end

  it "zero-pads both originally-reported and correct fields for Box 12 removal ($100.00 -> $0.00) on RCW and RCO" do
    W2cCorrectionItem.create!(
      company: company,
      w2c_correction_batch: batch,
      employee: employee_one,
      before_ssn: "123456789",
      before_values: w2c_values(box12: { "D" => "100.00", "S" => "100.00" }),
      after_values: w2c_values(box12: {})
    )

    lines = lines_from(described_class.new(batch: batch.reload, submitter: submitter).generate)
    expect(lines.map { |l| l[0, 3] }).to eq(%w[RCA RCE RCW RCO RCT RCU RCF])
    _rca, _rce, rcw, rco, rct, rcu, _rcf = lines

    expect(slice(rcw, 442, 452)).to eq("00000010000")
    expect(slice(rcw, 453, 463)).to eq("00000000000")
    expect(slice(rct, 281, 295)).to eq("000000000010000")
    expect(slice(rct, 296, 310)).to eq("000000000000000")

    expect(slice(rco, 79, 89)).to eq("00000010000")
    expect(slice(rco, 90, 100)).to eq("00000000000")
    expect(slice(rcu, 101, 115)).to eq("000000000010000")
    expect(slice(rcu, 116, 130)).to eq("000000000000000")
  end

  it "zero-pads both sides for zero-to-nonzero ($0.00 -> $250.00) corrections on RCW/RCT and RCO/RCU" do
    W2cCorrectionItem.create!(
      company: company,
      w2c_correction_batch: batch,
      employee: employee_one,
      before_ssn: "123456789",
      before_values: w2c_values(social_security_tips: "0.00", box12: {}),
      after_values: w2c_values(social_security_tips: "250.00", box12: { "W" => "250.00", "S" => "250.00" })
    )

    lines = lines_from(described_class.new(batch: batch.reload, submitter: submitter).generate)
    expect(lines.map { |l| l[0, 3] }).to eq(%w[RCA RCE RCW RCO RCT RCU RCF])
    _rca, _rce, rcw, rco, rct, rcu, _rcf = lines

    expect(slice(rcw, 376, 386)).to eq("00000000000")
    expect(slice(rcw, 387, 397)).to eq("00000025000")
    expect(slice(rct, 191, 205)).to eq("000000000000000")
    expect(slice(rct, 206, 220)).to eq("000000000025000")

    expect(slice(rcw, 618, 628)).to eq("00000000000")
    expect(slice(rcw, 629, 639)).to eq("00000025000")
    expect(slice(rct, 521, 535)).to eq("000000000000000")
    expect(slice(rct, 536, 550)).to eq("000000000025000")

    expect(slice(rco, 79, 89)).to eq("00000000000")
    expect(slice(rco, 90, 100)).to eq("00000025000")
    expect(slice(rcu, 101, 115)).to eq("000000000000000")
    expect(slice(rcu, 116, 130)).to eq("000000000025000")
  end

  it "refuses negative amounts and amounts exceeding 11 digits (> $999,999,999.99) with InvalidFile" do
    overflow_item = W2cCorrectionItem.create!(
      company: company,
      w2c_correction_batch: batch,
      employee: employee_one,
      before_ssn: "123456789",
      before_values: w2c_values(social_security_wages: "50000.00"),
      after_values: w2c_values(social_security_wages: "1000000000.00")
    )
    expect { described_class.new(batch: batch.reload, submitter: submitter).generate }
      .to raise_error(Efw2cW2GuGenerator::InvalidFile, /exceeds EFW2C 11-digit money bounds/)

    # Persisted negative value (bypassing item validations)
    overflow_item.update_column(:after_values, overflow_item.after_values.merge("social_security_wages" => "-100.00"))
    expect { described_class.new(batch: batch.reload, submitter: submitter).generate }
      .to raise_error(Efw2cW2GuGenerator::InvalidFile, /cannot be negative/)

    # Negative value reaching validate_money_bounds directly
    overflow_item.update_column(:after_values, overflow_item.after_values.merge("social_security_wages" => "51000.00"))
    allow(W2c::ChannelEligibility).to receive(:ssa_sanitized_values).and_wrap_original do |orig, values|
      res = orig.call(values)
      values == overflow_item.canonical_after ? res.merge("social_security_wages" => "-50.00") : res
    end
    expect { described_class.new(batch: batch.reload, submitter: submitter).generate }
      .to raise_error(Efw2cW2GuGenerator::InvalidFile, /cannot be negative/)
  end

  it "refuses unsupported Box 12 codes and undifferentiated Box 11 (nonqualified_plans) with InvalidFile" do
    item = W2cCorrectionItem.create!(
      company: company,
      w2c_correction_batch: batch,
      employee: employee_one,
      before_ssn: "123456789",
      before_values: w2c_values(box12: {}),
      after_values: w2c_values(box12: { "Z" => "500.00" })
    )
    expect { described_class.new(batch: batch.reload, submitter: submitter).generate }
      .to raise_error(Efw2cW2GuGenerator::InvalidFile, /Box 12 code Z is not mapped/)

    item.update!(
      before_values: w2c_values(nonqualified_plans: "0.00", box12: {}),
      after_values: w2c_values(nonqualified_plans: "250.00", box12: {})
    )
    expect { described_class.new(batch: batch.reload, submitter: submitter).generate }
      .to raise_error(
        Efw2cW2GuGenerator::InvalidFile,
        /Box 11 \(Nonqualified plans\) cannot be exported via automated EFW2C without separating Section 457 vs\. Non-Section 457 plans/
      )
  end

  describe "addresses over the 22-character Location and Delivery Address fields" do
    def ssn_only_item
      W2cCorrectionItem.create!(company: company, w2c_correction_batch: batch, employee: employee_one,
                                before_ssn: "111223333", after_ssn: "123456789", before_values: w2c_values, after_values: w2c_values)
    end

    it "writes USPS-abbreviated and Address for SSA filing lines at the RCA/RCE/RCW positions" do
      employee_one.update!(address_line1: "1234 Marine Corps Drive", address_line2: "Apartment 12, Building 400")
      company.update!(address_line1: "1600 Army Drive Northwest", address_line2: "Attention Payroll Office Suite 201", ssa_address_line2: "Attn Payroll Ste 201")
      submitter.update!(address_line1: "414 West Soledad Avenue")
      ssn_only_item

      rca, rce, rcw = lines_from(described_class.new(batch: batch.reload, submitter: submitter.reload).generate)
      expect(slice(rca, 89, 110)).to eq("FLOOR 3".ljust(22))
      expect(slice(rca, 111, 132)).to eq("414 W SOLEDAD AVE".ljust(22))
      expect(slice(rca, 133, 154)).to eq("HAGATNA".ljust(22))
      expect(slice(rce, 101, 122)).to eq("ATTN PAYROLL STE 201".ljust(22))
      expect(slice(rce, 123, 144)).to eq("1600 ARMY DR NW".ljust(22))
      expect(slice(rce, 145, 166)).to eq("HAGATNA".ljust(22))
      expect(slice(rcw, 122, 143)).to eq("APT 12 BLDG 400".ljust(22))
      expect(slice(rcw, 144, 165)).to eq("1234 MARINE CORPS DR".ljust(22))
      expect(slice(rcw, 166, 187)).to eq("TAMUNING".ljust(22))
      expect(company.reload.address_line2).to eq("Attention Payroll Office Suite 201")
      expect(employee_one.reload.address_line1).to eq("1234 Marine Corps Drive")
    end

    it "refuses the file and names each line that still does not fit" do
      employee_one.update!(address_line1: "777 Pale San Vitores Road #305")
      company.update!(address_line2: "Attention Payroll Office Suite 201")
      ssn_only_item

      expect { described_class.new(batch: batch.reload, submitter: submitter).generate }.to raise_error(described_class::InvalidFile) { |error|
        expect(error.problems).to include(
          a_string_including('Employer: the address line 2 "ATTENTION PAYROLL OFFICE STE 201" is 32 characters'),
          a_string_including('the street address "777 PALE SAN VITORES RD #305" is 28 characters', "Address for SSA filing")
        )
      }
    end
  end

  it "explains alphabetic SSA EFW2C name rules when a non-blank name contains only digits" do
    W2cCorrectionItem.create!(
      company: company,
      w2c_correction_batch: batch,
      employee: employee_one,
      before_ssn: "123456789",
      before_values: w2c_values(first_name: "Employee", last_name: "01"),
      after_values: w2c_values(first_name: "Employee", last_name: "01", social_security_wages: "51000.00")
    )

    problems = described_class.new(batch: batch.reload, submitter: submitter).item_problems
    expect(problems).to include(a_string_matching(/last name must contain letters \(A-Z\) for SSA EFW2C; numbers and symbols are not allowed/))
    expect(problems).not_to include(a_string_matching(/first and last name are required/))
  end
end
