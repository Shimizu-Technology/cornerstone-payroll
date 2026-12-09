# frozen_string_literal: true

require "rails_helper"

RSpec.describe AccountingHandoffMeasurement, type: :model do
  let!(:organization) { create(:organization) }
  let!(:company) { create(:company, organization: organization) }
  let!(:other_company) { create(:company, organization: organization) }
  let!(:staff) { create(:user, role: :accountant, organization: organization, company: company) }
  let!(:committed_run) { create(:pay_period, :committed, company: company) }

  def build_measurement(**attributes)
    described_class.new({
      company: company,
      minutes_spent: 45,
      error_count: 0,
      recorded_by: staff,
      recorded_at: Time.current
    }.merge(attributes))
  end

  def insert_row(**overrides)
    now = Time.current
    described_class.insert_all!([ {
      company_id: company.id,
      minutes_spent: 30,
      error_count: 0,
      target_system: "quickbooks",
      recorded_by_id: staff.id,
      recorded_at: now,
      created_at: now,
      updated_at: now
    }.merge(overrides) ])
  end

  describe "validations" do
    it "accepts a session with defaults and normalizes the target system and notes" do
      measurement = build_measurement(target_system: "  QuickBooks ", error_notes: "   ")

      expect(measurement).to be_valid
      expect(measurement.target_system).to eq("quickbooks")
      expect(measurement.target_system_label).to eq("QuickBooks")
      expect(measurement.error_notes).to be_nil
    end

    it "defaults a blank target system to QuickBooks" do
      measurement = build_measurement(target_system: "")

      expect(measurement).to be_valid
      expect(measurement.target_system).to eq("quickbooks")
    end

    it "rejects zero, negative, fractional and oversized minutes" do
      [ 0, -5, "12.5", "abc", nil, AccountingHandoffMeasurement::MAX_MINUTES + 1 ].each do |minutes|
        measurement = build_measurement(minutes_spent: minutes)

        expect(measurement).not_to be_valid, "expected #{minutes.inspect} to be rejected"
        expect(measurement.errors[:minutes_spent]).to be_present
      end
      expect(build_measurement(minutes_spent: AccountingHandoffMeasurement::MAX_MINUTES)).to be_valid
    end

    it "rejects negative, fractional and oversized error counts" do
      [ -1, "1.5", AccountingHandoffMeasurement::MAX_ERRORS + 1 ].each do |count|
        measurement = build_measurement(error_count: count)

        expect(measurement).not_to be_valid, "expected #{count.inspect} to be rejected"
        expect(measurement.errors[:error_count]).to be_present
      end
      expect(build_measurement(error_count: 0)).to be_valid
    end

    it "rejects an unknown target system and over-long notes" do
      expect(build_measurement(target_system: "sage")).not_to be_valid
      expect(build_measurement(error_notes: "x" * (AccountingHandoffMeasurement::MAX_NOTES_LENGTH + 1))).not_to be_valid
    end

    it "requires recorded_at" do
      measurement = build_measurement(recorded_at: nil)

      expect(measurement).not_to be_valid
      expect(measurement.errors[:recorded_at]).to be_present
    end

    it "accepts a committed run of the same client and rejects another client's or an uncommitted run" do
      expect(build_measurement(pay_period: committed_run)).to be_valid

      foreign_run = create(:pay_period, :committed, company: other_company)
      cross_company = build_measurement(pay_period: foreign_run)
      expect(cross_company).not_to be_valid
      expect(cross_company.errors[:pay_period]).to include("must belong to the same client")

      draft_run = create(:pay_period, company: company, status: "draft")
      draft = build_measurement(pay_period: draft_run)
      expect(draft).not_to be_valid
      expect(draft.errors[:pay_period]).to include("must be a committed payroll")
    end

    it "rejects a practice copy" do
      practice = create(:company, organization: organization, payroll_environment: "migration_rehearsal",
        migration_source_company: company, migration_rehearsal_status: "ready",
        test_workspace_purpose: "sandbox", test_workspace_expires_at: 7.days.from_now)
      measurement = build_measurement(company: practice)

      expect(measurement).not_to be_valid
      expect(measurement.errors[:company]).to include("cannot be a practice copy")
    end

    it "rejects a recorder from another organization" do
      outside_org = create(:organization)
      outsider = create(:user, role: :org_admin, organization: outside_org, company: create(:company, organization: outside_org))
      measurement = build_measurement(recorded_by: outsider)

      expect(measurement).not_to be_valid
      expect(measurement.errors[:recorded_by]).to be_present
    end
  end

  describe "database constraints" do
    it "rejects zero and negative minutes and negative or oversized error counts below the model" do
      [
        { minutes_spent: 0 },
        { minutes_spent: -10 },
        { minutes_spent: 10_081 },
        { error_count: -1 },
        { error_count: 10_001 },
        { target_system: "   " },
        { target_system: "q" * 65 },
        { error_notes: "x" * 2_001 }
      ].each do |overrides|
        expect do
          described_class.transaction(requires_new: true) { insert_row(**overrides) }
        end.to raise_error(ActiveRecord::StatementInvalid) { |error| expect(error.cause).to be_a(PG::CheckViolation) }
      end
    end

    it "requires company, minutes, recorder and recorded_at" do
      %i[company_id minutes_spent recorded_by_id recorded_at].each do |column|
        expect do
          described_class.transaction(requires_new: true) { insert_row(column => nil) }
        end.to raise_error(ActiveRecord::NotNullViolation)
      end
    end

    it "enforces the composite tenant foreign key to pay_periods" do
      foreign_run = create(:pay_period, :committed, company: other_company)

      expect do
        described_class.transaction(requires_new: true) { insert_row(pay_period_id: foreign_run.id) }
      end.to raise_error(ActiveRecord::InvalidForeignKey, /fk_accounting_handoff_measurements_pay_period_tenant/)

      expect { insert_row(pay_period_id: committed_run.id) }.to change(described_class, :count).by(1)
      expect { insert_row(pay_period_id: nil) }.to change(described_class, :count).by(1)
    end

    it "keeps logged sessions when the company or run would be deleted" do
      measurement = build_measurement(pay_period: committed_run).tap(&:save!)

      expect(company.destroy).to be(false)
      expect do
        PayPeriod.transaction(requires_new: true) { PayPeriod.where(id: committed_run.id).delete_all }
      end.to raise_error(ActiveRecord::InvalidForeignKey)
      expect(measurement.reload).to be_persisted
    end
  end
end
