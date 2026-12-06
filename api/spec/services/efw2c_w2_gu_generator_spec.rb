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

  it "generates strictly 1,024-byte CRLF records with RCO/RCU, exact totals, RCE pos 226 blank, and Guam Box 1/2 exclusion" do
    # Employee 1: changes Guam Box 1/2 AND Box 3-7, Box 11, Box 12 D/AA (RCW) and EE/TA/TP/TT (RCO), SSN, Name, Box 13, Box 14b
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
        nonqualified_plans: "250.00",
        box12: { "D" => "1500.00", "AA" => "400.00", "EE" => "100.00", "TA" => "50.00", "TP" => "120.00", "TT" => "300.00" },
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
        nonqualified_plans: "350.00",
        box12: { "D" => "2000.00", "AA" => "600.00", "EE" => "150.50", "TA" => "75.25", "TP" => "220.40", "TT" => "450.75" },
        box13: { "statutory_employee" => false, "retirement_plan" => true, "third_party_sick_pay" => false },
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

    # RCE checks (pos 226 MUST be strictly blank, never "G")
    expect(slice(rce, 4, 7)).to eq("2026")
    expect(slice(rce, 17, 25)).to eq("661234567")
    expect(slice(rce, 44, 100).strip).to eq("HARBOR SUPPLY CO")
    expect(slice(rce, 223, 223)).to eq("R")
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
    expect(slice(rcw1, 640, 650)).to eq("00000025000") # Box 11 orig
    expect(slice(rcw1, 651, 661)).to eq("00000035000") # Box 11 corr
    expect(slice(rcw1, 772, 782)).to eq("00000040000") # Box 12 AA orig
    expect(slice(rcw1, 783, 793)).to eq("00000060000") # Box 12 AA corr
    expect(slice(rcw1, 1001, 1001)).to eq("0")        # Box 13 retirement_plan orig
    expect(slice(rcw1, 1006, 1006)).to eq("1")        # Box 13 retirement_plan corr
    expect(slice(rcw1, 1009, 1020)).to eq("101   101202") # Box 14b orig + corr

    # RCO1 checks at exact Pub. 42-014 2026 positions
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
    expect(slice(rct, 731, 745)).to eq("000000000040000") # Code AA orig: 400
    expect(slice(rct, 746, 760)).to eq("000000000060000") # Code AA corr: 600

    # RCU totals match exact sums of RCO1
    expect(slice(rcu, 4, 10)).to eq("0000001")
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
end
