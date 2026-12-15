# frozen_string_literal: true

require "rails_helper"
require "open3"
require Rails.root.join("db/migrate/support/guam_ccpwr_schedule_seeds")

RSpec.describe GuamCcpwrSchedule do
  before { load Rails.root.join("db/seeds/guam_ccpwr_schedules.rb") }

  let(:carpenters_v1) { described_class.find_by!(occupation_key: "carpenters", version: 1) }
  let(:append_only) { /guam_ccpwr_schedules are append-only; add a new version instead/ }
  let(:approver) { create(:user) }

  def build_schedule(occupation_key: "carpenters", occupation_name: "Carpenters", version: 2,
                     hourly_rate: BigDecimal("20.50"), effective_from: Date.new(2028, 8, 24), effective_to: nil, **overrides)
    described_class.new(
      occupation_key: occupation_key,
      occupation_name: occupation_name,
      version: version,
      hourly_rate: hourly_rate,
      effective_from: effective_from,
      effective_to: effective_to,
      source_url: GuamCcpwrScheduleSeeds::SOURCE_URL,
      source_document_date: Date.new(2028, 8, 20),
      source_sha256: GuamCcpwrScheduleSeeds::SOURCE_SHA256,
      source_reference: GuamCcpwrScheduleSeeds::SOURCE_REFERENCE,
      approved_at: Time.current,
      **overrides
    )
  end

  def close_version!(record, effective_to:)
    described_class.where(id: record.id).update_all(effective_to: effective_to, updated_at: Time.current)
    record.reload
  end

  def statement_error(message, &block)
    expect { ApplicationRecord.transaction(requires_new: true, &block) }.to raise_error(ActiveRecord::StatementInvalid, message)
  end

  describe "seed integrity" do
    it "seeds all 14 official GDOL 2026-08-24 CCPWR trades with verified source metadata" do
      rows = described_class.where(version: 1).order(:occupation_key)
      expect(rows.size).to eq(14)
      expect(GuamCcpwrScheduleSeeds::ROWS.size).to eq(14)
      expect(rows).to all(be_valid)

      expect(rows.map(&:source_url).uniq).to eq([ "https://dol.guam.gov/wp-content/uploads/CCPWR-Public-Notice-2026.pdf" ])
      expect(rows.map { |r| r.source_document_date.iso8601 }.uniq).to eq([ "2026-08-20" ])
      expect(rows.map(&:source_sha256).uniq).to eq([ "c76e0d0c5e967f5a8da4003d534c1ddbd10db6981a32318ddc5cb11713fcb744" ])
      expect(rows.map { |r| r.effective_from.iso8601 }.uniq).to eq([ "2026-08-24" ])
      expect(rows.map(&:effective_to).uniq).to eq([ nil ])

      expected_rates = {
        "camp_cook" => BigDecimal("15.41"),
        "carpenters" => BigDecimal("19.10"),
        "cement_masons" => BigDecimal("17.38"),
        "construction_equipment_mechanics" => BigDecimal("23.44"),
        "electricians" => BigDecimal("21.36"),
        "heavy_equipment_operators" => BigDecimal("20.62"),
        "hvac_and_refrigeration_mechanics" => BigDecimal("21.75"),
        "painters" => BigDecimal("16.70"),
        "pipefitters" => BigDecimal("19.04"),
        "plumbers" => BigDecimal("19.04"),
        "reinforcing_metal_workers" => BigDecimal("17.87"),
        "sheet_metal_workers" => BigDecimal("18.77"),
        "structural_steel_workers" => BigDecimal("17.51"),
        "welders" => BigDecimal("21.16")
      }
      expect(rows.to_h { |row| [ row.occupation_key, row.hourly_rate ] }).to eq(expected_rates)
    end

    it "loads its guards without Rails or an earlier require of pg" do
      script = 'require "./db/migrate/support/certified_payroll_guards"; puts CertifiedPayrollGuards.ccpwr_schema_sql("public").include?("guam_ccpwr_schedules")'
      output, status = Open3.capture2e(RbConfig.ruby, "-e", script, chdir: Rails.root.to_s)
      expect(status).to be_success, output
      expect(output.strip).to eq("true")
    end
  end

  describe "validations" do
    it "validates key format, name shape, positive rate, effective range, and source metadata" do
      valid = build_schedule(occupation_key: "test_trade", version: 1)
      expect(valid).to be_valid

      bad_key = build_schedule(occupation_key: "Carpenters")
      expect(bad_key).not_to be_valid
      expect(bad_key.errors[:occupation_key]).to be_present

      bad_hyphen = build_schedule(occupation_key: "camp-cook")
      expect(bad_hyphen).not_to be_valid
      expect(bad_hyphen.errors[:occupation_key]).to be_present

      padded_name = build_schedule(occupation_key: "test_trade", occupation_name: " Carpenters")
      expect(padded_name).not_to be_valid
      expect(padded_name.errors[:occupation_name]).to be_present

      ctrl_name = build_schedule(occupation_key: "test_trade", occupation_name: "Carpenters\n")
      expect(ctrl_name).not_to be_valid
      expect(ctrl_name.errors[:occupation_name]).to be_present

      zero_version = build_schedule(occupation_key: "test_trade", version: 0)
      expect(zero_version).not_to be_valid
      expect(zero_version.errors[:version]).to be_present

      zero_rate = build_schedule(occupation_key: "test_trade", hourly_rate: BigDecimal("0"))
      expect(zero_rate).not_to be_valid
      expect(zero_rate.errors[:hourly_rate]).to be_present

      neg_rate = build_schedule(occupation_key: "test_trade", hourly_rate: BigDecimal("-1.00"))
      expect(neg_rate).not_to be_valid
      expect(neg_rate.errors[:hourly_rate]).to be_present

      inverted_range = build_schedule(occupation_key: "test_trade", effective_to: Date.new(2028, 8, 23))
      expect(inverted_range).not_to be_valid
      expect(inverted_range.errors[:effective_to]).to be_present

      http_url = build_schedule(occupation_key: "test_trade", source_url: "http://dol.guam.gov/notice.pdf")
      expect(http_url).not_to be_valid
      expect(http_url.errors[:source_url]).to be_present

      bad_sha = build_schedule(occupation_key: "test_trade", source_sha256: "not-a-sha")
      expect(bad_sha).not_to be_valid
      expect(bad_sha.errors[:source_sha256]).to be_present

      padded_ref = build_schedule(occupation_key: "test_trade", source_reference: " padded ")
      expect(padded_ref).not_to be_valid
      expect(padded_ref.errors[:source_reference]).to be_present
    end
  end

  describe "lookup and effective dating" do
    it "looks up by trade key and date and returns the read-only row and BigDecimal rate" do
      row = described_class.for(:carpenters, on: Date.new(2026, 8, 24))
      expect(row).to have_attributes(
        id: carpenters_v1.id,
        occupation_key: "carpenters",
        occupation_name: "Carpenters",
        version: 1,
        hourly_rate: BigDecimal("19.10"),
        effective_from: Date.new(2026, 8, 24),
        effective_to: nil
      )
      expect(row).to be_readonly
      expect(described_class.rate_for("electricians", on: Time.zone.parse("2026-12-14 08:00"))).to eq(BigDecimal("21.36"))
      expect(described_class.effective_schedule(on: Date.new(2026, 8, 24)).size).to eq(14)
      expect(described_class.effective_schedule(on: Date.new(2026, 8, 23))).to be_empty
    end

    it "looks up by CertifiedPayrollClassification using guam_ccpwr_occupation_key" do
      company = create(:company)
      actor = create(:user, company: company)
      classification = CertifiedPayrollClassification.create!(
        company: company, code: "HVAC", name: "HVAC Mechanic",
        guam_ccpwr_occupation_key: "hvac_and_refrigeration_mechanics", created_by: actor
      )

      row = described_class.for(classification, on: Date.new(2026, 9, 1))
      expect(row.occupation_key).to eq("hvac_and_refrigeration_mechanics")
      expect(row.hourly_rate).to eq(BigDecimal("21.75"))
      expect(described_class.rate_for(classification, on: Date.new(2026, 9, 1))).to eq(BigDecimal("21.75"))
    end

    it "selects the version covering the date once an earlier version is closed and replaced" do
      close_version!(carpenters_v1, effective_to: Date.new(2028, 8, 23))
      v2 = build_schedule(occupation_key: "carpenters", version: 2, hourly_rate: BigDecimal("20.25"),
        effective_from: Date.new(2028, 8, 24))
      v2.save!

      expect(described_class.for("carpenters", on: Date.new(2028, 8, 23))).to have_attributes(
        id: carpenters_v1.id, version: 1, hourly_rate: BigDecimal("19.10")
      )
      expect(described_class.for("carpenters", on: Date.new(2028, 8, 24))).to have_attributes(
        id: v2.id, version: 2, hourly_rate: BigDecimal("20.25")
      )
    end

    it "raises MissingTradeError for unknown keys, blank keys, and unmapped classifications" do
      company = create(:company)
      actor = create(:user, company: company)
      unmapped = CertifiedPayrollClassification.create!(
        company: company, code: "LAB", name: "Laborer: Common or General",
        guam_ccpwr_occupation_key: nil, created_by: actor
      )

      expect { described_class.for("common_laborer", on: Date.new(2026, 8, 24)) }
        .to raise_error(described_class::MissingTradeError, /Unknown Guam CCPWR occupation: common_laborer/)
      expect { described_class.for(" ", on: Date.new(2026, 8, 24)) }
        .to raise_error(described_class::MissingTradeError, /occupation key is required/)
      expect { described_class.for(unmapped, on: Date.new(2026, 8, 24)) }
        .to raise_error(described_class::MissingTradeError, /not mapped to a Guam CCPWR occupation/)
    end

    it "raises NotFound when a known trade has no schedule in effect on the date, and ArgumentError for bad dates" do
      expect { described_class.for("carpenters", on: Date.new(2026, 8, 23)) }
        .to raise_error(described_class::NotFound, "No Guam CCPWR rate for carpenters is in effect on 2026-08-23")
      expect { described_class.for("carpenters", on: nil) }.to raise_error(ArgumentError)
      expect { described_class.for("carpenters", on: "not-a-date") }.to raise_error(ArgumentError)
    end
  end

  describe "non-overlapping effective dates" do
    it "rejects overlapping ranges in both model validation and PostgreSQL" do
      overlap_open = build_schedule(occupation_key: "carpenters", version: 2, effective_from: Date.new(2028, 8, 24))
      expect(overlap_open).not_to be_valid
      expect(overlap_open.errors[:base]).to include(/overlaps an existing Guam CCPWR schedule/)
      statement_error(/guam_ccpwr_schedules_no_overlap/) { overlap_open.save!(validate: false) }

      close_version!(carpenters_v1, effective_to: Date.new(2028, 8, 23))

      boundary_overlap = build_schedule(occupation_key: "carpenters", version: 2, effective_from: Date.new(2028, 8, 23))
      expect(boundary_overlap).not_to be_valid
      statement_error(/guam_ccpwr_schedules_no_overlap/) { boundary_overlap.save!(validate: false) }

      adjacent = build_schedule(occupation_key: "carpenters", version: 2, effective_from: Date.new(2028, 8, 24))
      expect(adjacent).to be_valid
      expect { adjacent.save! }.not_to raise_error
    end
  end

  describe "immutability" do
    it "is read-only in ActiveRecord once persisted" do
      expect(carpenters_v1).to be_readonly
      expect { carpenters_v1.update!(hourly_rate: BigDecimal("20.00")) }.to raise_error(ActiveRecord::ReadOnlyRecord)
      expect { carpenters_v1.destroy! }.to raise_error(ActiveRecord::ReadOnlyRecord)
    end

    it "is append-only in PostgreSQL: columns cannot change, rows cannot be deleted or truncated, and a version closes once" do
      approver
      statement_error(append_only) { described_class.where(id: carpenters_v1.id).update_all(hourly_rate: BigDecimal("20.00")) }
      statement_error(append_only) { described_class.where(id: carpenters_v1.id).update_all(occupation_name: "Changed") }
      statement_error(append_only) { described_class.where(id: carpenters_v1.id).update_all(effective_from: Date.new(2026, 1, 1)) }
      statement_error(append_only) { described_class.where(id: carpenters_v1.id).update_all(source_sha256: "0" * 64) }
      statement_error(append_only) { described_class.where(id: carpenters_v1.id).update_all(approved_by_id: approver.id) }
      statement_error(append_only) do
        described_class.where(id: carpenters_v1.id).update_all(hourly_rate: BigDecimal("20.00"), effective_to: Date.new(2028, 8, 23))
      end
      statement_error(append_only) { described_class.where(id: carpenters_v1.id).delete_all }
      statement_error(append_only) { ApplicationRecord.connection.execute("TRUNCATE guam_ccpwr_schedules") }

      close_version!(carpenters_v1, effective_to: Date.new(2028, 8, 23))
      statement_error(append_only) { described_class.where(id: carpenters_v1.id).update_all(effective_to: Date.new(2028, 12, 31)) }
      statement_error(append_only) { described_class.where(id: carpenters_v1.id).update_all(effective_to: nil) }
      expect(carpenters_v1.reload.effective_to).to eq(Date.new(2028, 8, 23))
    end
  end

  it "is classified as global reference data" do
    expect(RlsTables::RLS_GLOBAL_TABLES).to include("guam_ccpwr_schedules")
    expect(RlsTables::PROTECTED_TABLES).not_to include("guam_ccpwr_schedules")
  end
end
