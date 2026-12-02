# frozen_string_literal: true

require "rails_helper"

# Digital W-4 slice W4-1: receipt evidence, exempt and nonresident-alien
# elections, the new sources, and the database append-only guard.
RSpec.describe EmployeeW4Election, "digital W-4 foundations" do
  let(:company) { create(:company) }
  let(:actor) { create(:user, company: company, role: "admin") }
  let(:employee) { create(:employee, company: company) }

  def attributes(**overrides)
    { company: company, employee: employee, effective_on: Date.new(2026, 3, 1), filing_status: "single", w4_form_version: 2026,
      w4_signed_on: Date.new(2026, 3, 1), source: "staff", reason: "Synthetic W-4", created_by: actor }.merge(overrides)
  end

  def database_refuses(constraint, **overrides)
    election = described_class.new(attributes(**overrides))
    expect { described_class.transaction(requires_new: true) { election.save!(validate: false) } }
      .to raise_error(ActiveRecord::StatementInvalid, /#{constraint}/)
    expect(election.valid?).to be(false)
  end

  it "accepts the new sources and receipt methods" do
    expect(described_class::SOURCES).to include("employee_esigned", "paper", "agency_lock_in", "agency_release", "system_exempt_lapse")
    expect(described_class.create!(attributes(source: "paper", received_on: Date.new(2026, 3, 4), effective_on: Date.new(2026, 3, 4), receipt_method: "paper"))).to be_persisted
    expect(described_class.create!(attributes(source: "system_exempt_lapse", w4_signed_on: nil, receipt_method: "system",
      effective_on: Date.new(2026, 4, 1)))).to be_persisted
  end

  describe "check constraints" do
    it "refuses an exempt claim with any entry other than the Step 1(c) placeholder" do
      database_refuses("employee_w4_elections_exempt_check", withholding_exempt: true, exempt_tax_year: 2026, filing_status: "married")
      database_refuses("employee_w4_elections_exempt_check", withholding_exempt: true, exempt_tax_year: 2026, w4_step2_multiple_jobs: true)
      %i[w4_dependent_credit w4_step4a_other_income w4_step4b_deductions additional_withholding].each do |field|
        database_refuses("employee_w4_elections_exempt_check", withholding_exempt: true, exempt_tax_year: 2026, field => 1)
      end
      database_refuses("employee_w4_elections_exempt_check", withholding_exempt: true)
      expect(described_class.create!(attributes(withholding_exempt: true, exempt_tax_year: 2026))).to be_persisted
    end

    it "keeps the exempt year with exempt claims only" do
      database_refuses("employee_w4_elections_exempt_year_check", exempt_tax_year: 2026)
      database_refuses("employee_w4_elections_exempt_year_check", withholding_exempt: true, exempt_tax_year: 2019)
    end

    it "refuses a nonresident alien who claims exempt or another filing status" do
      database_refuses("employee_w4_elections_exempt_check", nonresident_alien: true, withholding_exempt: true, exempt_tax_year: 2026)
      database_refuses("employee_w4_elections_nonresident_alien_check", nonresident_alien: true, filing_status: "head_of_household")
      expect(described_class.create!(attributes(nonresident_alien: true, filing_status: "married_separate"))).to be_persisted
    end

    it "requires the receipt date for signed and paper forms, on or after the signed date" do
      database_refuses("employee_w4_elections_received_on_check", source: "paper")
      database_refuses("employee_w4_elections_received_on_check", source: "employee_esigned", received_on: nil)
      database_refuses("employee_w4_elections_received_on_check", received_on: Date.new(2026, 2, 28))
      # Signed Jan 5, received Feb 1: it can't govern the Jan 20 paycheck.
      database_refuses("employee_w4_elections_received_on_check", source: "paper", w4_signed_on: Date.new(2026, 1, 5),
        received_on: Date.new(2026, 2, 1), effective_on: Date.new(2026, 1, 6))
      database_refuses("employee_w4_elections_received_on_check", source: "employee_esigned", w4_signed_on: Date.new(2026, 1, 5),
        received_on: Date.new(2026, 1, 7), effective_on: Date.new(2026, 1, 6))
      expect(described_class.create!(attributes(source: "paper", w4_signed_on: Date.new(2026, 1, 5), received_on: Date.new(2026, 2, 1),
        effective_on: Date.new(2026, 2, 1)))).to be_persisted
      database_refuses("employee_w4_elections_receipt_method_check", receipt_method: "fax")
    end

    it "refuses a signed date on agency and lapse rows" do
      %w[agency_lock_in agency_release system_exempt_lapse].each do |source|
        database_refuses("employee_w4_elections_unsigned_sources_check", source: source)
      end
    end
  end

  describe "append-only guard" do
    let!(:election) { described_class.create!(attributes) }

    it "refuses updates, deletes and truncation that bypass the model" do
      expect { described_class.transaction(requires_new: true) { election.update_columns(reason: "Rewritten") } }
        .to raise_error(ActiveRecord::StatementInvalid, /append-only/)
      expect { described_class.transaction(requires_new: true) { described_class.where(id: election.id).delete_all } }
        .to raise_error(ActiveRecord::StatementInvalid, /append-only/)
      expect { described_class.transaction(requires_new: true) { described_class.connection.execute("TRUNCATE employee_w4_elections CASCADE") } }
        .to raise_error(ActiveRecord::StatementInvalid, /append-only/)
      expect(election.reload.reason).to eq("Synthetic W-4")
    end

    it "keeps a user who recorded an election instead of rewriting the election" do
      expect { described_class.transaction(requires_new: true) { User.where(id: actor.id).delete_all } }
        .to raise_error(ActiveRecord::InvalidForeignKey)
    end

    it "has no session setting that lets the runtime role delete an election, even for an employee never paid" do
      connection = described_class.connection
      described_class.transaction(requires_new: true) do
        connection.select_value("SELECT set_config('app.w4_election_promotion_purge', 'on', true)")
        expect { described_class.transaction(requires_new: true) { described_class.where(id: election.id).delete_all } }
          .to raise_error(ActiveRecord::StatementInvalid, /append-only/)
      end
      expect(described_class.exists?(election.id)).to be(true)
      expect(connection.select_value("SELECT prosrc FROM pg_proc WHERE proname = 'prevent_employee_w4_election_mutation'")).not_to include("current_setting")
    end
  end

  it "reports engine flags only when they are true" do
    expect(described_class.new(attributes).engine_flags).to eq({})
    expect(described_class.new(attributes(withholding_exempt: true, exempt_tax_year: 2026)).engine_flags).to eq("withholding_exempt" => true)
    expect(described_class.new(attributes(nonresident_alien: true)).engine_flags).to eq("nonresident_alien" => true)
  end

  it "treats paper and e-signed forms as signed forms that can't take effect before signing" do
    early = described_class.new(attributes(source: "paper", received_on: Date.new(2026, 3, 5), w4_signed_on: Date.new(2026, 3, 5)))
    expect(early).not_to be_valid
    expect(early.errors[:w4_effective_on]).to include(described_class::EFFECTIVE_BEFORE_SIGNATURE_MESSAGE)
    unsigned = described_class.new(attributes(source: "agency_lock_in", w4_signed_on: nil, effective_on: Date.new(2026, 1, 1)))
    expect(unsigned.effective_before_signature?).to be(false)
  end
end
