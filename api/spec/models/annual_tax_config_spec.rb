# frozen_string_literal: true

require "rails_helper"

RSpec.describe AnnualTaxConfig, type: :model do
  describe "validations" do
    subject { build(:annual_tax_config) }

    it { is_expected.to be_valid }

    it "requires tax_year" do
      subject.tax_year = nil
      expect(subject).not_to be_valid
    end

    it "requires unique tax_year" do
      create(:annual_tax_config, tax_year: 2200)
      subject.tax_year = 2200
      expect(subject).not_to be_valid
    end

    it "requires ss_wage_base > 0" do
      subject.ss_wage_base = 0
      expect(subject).not_to be_valid
    end

    it "requires ss_rate between 0 and 1" do
      subject.ss_rate = 1.5
      expect(subject).not_to be_valid
    end
  end

  describe "verification" do
    let(:admin) { create(:user, role: "admin") }

    def standard_only_config(year)
      config = create(:annual_tax_config, tax_year: year)
      FilingStatusConfig::FILING_STATUSES.each do |status|
        filing = create(:filing_status_config, annual_tax_config: config, filing_status: status)
        create(:tax_bracket, filing_status_config: filing, bracket_order: 1, max_income: nil)
      end
      config.reload
    end

    context "with a year that is not supported yet" do
      it "refuses to verify 2028 with complete standard-only schedules" do
        config = standard_only_config(2028)

        expect {
          config.verify!(actor: admin, source_note: "Reviewed standard schedules", reviewed_digest: config.review_digest)
        }.to raise_error(ArgumentError, /2028 withholding can't be verified yet.*Worksheet 1A/)
        expect(config.reload).not_to be_verified
        expect(config.verified_at).to be_nil
      end

      it "refuses to create a 2028 row as verified" do
        attributes = attributes_for(:annual_tax_config, tax_year: 2028, verification_status: "verified")

        expect {
          described_class.create!(attributes)
        }.to raise_error(ActiveRecord::RecordInvalid, /2028 withholding can't be verified yet.*Worksheet 1A/)
        expect(described_class.for_year(2028)).to be_nil
      end

      it "refuses to mark a later year verified through a direct model write" do
        config = create(:annual_tax_config, tax_year: 2028)

        expect {
          config.update!(verification_status: "verified", verified_at: Time.current, verified_by: "seed")
        }.to raise_error(ActiveRecord::RecordInvalid, /2028 withholding can't be verified yet/)
        expect(config.reload).not_to be_verified
      end
    end

    # 2027 is a supported year, but only final, reviewed Worksheet 1A rules can be verified.
    context "with supported 2027 rules that are not final Worksheet 1A" do
      it "refuses to verify 2027 with complete standard-only schedules" do
        config = standard_only_config(2027)

        expect {
          config.verify!(actor: admin, source_note: "Reviewed standard schedules", reviewed_digest: config.review_digest)
        }.to raise_error(ArgumentError, /final Worksheet 1A manifest before verification/)
        expect(config.reload).not_to be_verified
        expect(config.verified_at).to be_nil
      end

      it "refuses to create a 2027 row as verified" do
        attributes = attributes_for(:annual_tax_config, tax_year: 2027, verification_status: "verified")

        expect {
          described_class.create!(attributes)
        }.to raise_error(ActiveRecord::RecordInvalid, /Complete final Worksheet 1A schedules are required/)
        expect(described_class.for_year(2027)).to be_nil
      end

      it "refuses to mark 2027 verified through a direct model write" do
        config = standard_only_config(2027)

        expect {
          config.update!(verification_status: "verified", verified_at: Time.current, verified_by: "seed")
        }.to raise_error(ActiveRecord::RecordInvalid, /Complete final Worksheet 1A schedules are required/)
        expect(config.reload).not_to be_verified
      end
    end
  end

  describe "associations" do
    it "has many filing_status_configs" do
      config = create(:annual_tax_config)
      fsc = create(:filing_status_config, annual_tax_config: config)
      expect(config.filing_status_configs).to include(fsc)
    end

    it "destroys associated filing_status_configs" do
      config = create(:annual_tax_config)
      create(:filing_status_config, annual_tax_config: config)
      expect { config.destroy }.to change(FilingStatusConfig, :count).by(-1)
    end
  end

  describe ".create_from_previous" do
    let!(:source) do
      config = create(:annual_tax_config, tax_year: 2300, ss_wage_base: 168_600)
      fsc = create(:filing_status_config, annual_tax_config: config, filing_status: "single", standard_deduction: 14_600)
      create(:tax_bracket, filing_status_config: fsc, bracket_order: 1, min_income: 0, max_income: 11_600, rate: 0.10)
      create(:tax_bracket, filing_status_config: fsc, bracket_order: 2, min_income: 11_600, max_income: nil, rate: 0.12)
      config
    end

    it "creates a new config from previous year" do
      new_config = described_class.create_from_previous(2301, source_year: 2300)

      expect(new_config.tax_year).to eq(2301)
      expect(new_config.ss_wage_base).to eq(168_600)
      expect(new_config.is_active).to be false
    end

    it "copies filing status configs" do
      new_config = described_class.create_from_previous(2301, source_year: 2300)

      expect(new_config.filing_status_configs.count).to eq(1)
      expect(new_config.config_for("single").standard_deduction).to eq(14_600)
    end

    it "copies tax brackets" do
      new_config = described_class.create_from_previous(2301, source_year: 2300)
      fsc = new_config.config_for("single")

      expect(fsc.tax_brackets.count).to eq(2)
      expect(fsc.tax_brackets.first.rate).to eq(0.10)
    end
  end

  describe ".current" do
    it "selects the requested year even when a different year is globally active" do
      requested = create(:annual_tax_config, tax_year: 2025, is_active: false)
      create(:annual_tax_config, tax_year: 2399, is_active: true)

      expect(described_class.current(2025)).to eq(requested)
    end

    it "does not substitute the active year when the requested year is unsupported" do
      create(:annual_tax_config, tax_year: 2399, is_active: true)

      expect(described_class.current(2397)).to be_nil
    end
  end

  describe ".historical_ss_wage_base" do
    it "returns $192,300 for 2027 while native 2027 withholding still needs a verified config" do
      expect(described_class.for_year(2027)).to be_nil
      expect(described_class.historical_ss_wage_base(2027)).to eq(BigDecimal("192300"))
      expect(described_class.supported_withholding_year?(2027)).to be(true)
      expect(described_class.verified_for_year?(2027)).to be(false)
      expect(described_class.current(2027)).to be_nil
    end

    it "keeps 2028 unsupported" do
      expect(described_class.supported_withholding_year?(2028)).to be(false)
      expect(described_class.verified_for_year?(2028)).to be(false)
      expect(described_class.current(2028)).to be_nil
    end

    it "never treats a forced verified 2028 row as usable, even with a final Worksheet 1A" do
      config = create(:annual_tax_config, tax_year: 2028)
      config.update_columns(verification_status: "verified", verified_at: Time.current, verified_by: "1")

      expect(config.reload).to be_verified
      allow(config).to receive(:final_worksheet_1a?).and_return(true)
      expect(config.usable_withholding?).to be(false)
      expect(described_class.verified_for_year?(2028)).to be(false)
      expect(described_class.current(2028)).to be_nil
    end

    it "prefers an explicit AnnualTaxConfig row over HISTORICAL_SS_WAGE_BASES" do
      create(:annual_tax_config, tax_year: 2027, ss_wage_base: 195_000, verification_status: "draft")

      expect(described_class.historical_ss_wage_base(2027)).to eq(BigDecimal("195000"))
      expect(described_class.verified_for_year?(2027)).to be(false)
      expect(described_class.current(2027)).to be_nil
    end

    it "returns nil for an unconfigured year" do
      expect(described_class.historical_ss_wage_base(2099)).to be_nil
    end
  end

  describe "#activate!" do
    it "activates the config and deactivates others" do
      old_active = create(:annual_tax_config, tax_year: 2401, is_active: true)
      new_config = create(:annual_tax_config, tax_year: 2402, is_active: false)

      new_config.activate!

      expect(new_config.reload.is_active).to be true
      expect(old_active.reload.is_active).to be false
    end
  end

  describe "#config_for" do
    it "returns the filing status config for the given status" do
      config = create(:annual_tax_config)
      fsc = create(:filing_status_config, annual_tax_config: config, filing_status: "married")

      expect(config.config_for("married")).to eq(fsc)
    end
  end
end
