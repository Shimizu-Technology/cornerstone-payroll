# frozen_string_literal: true

require "rails_helper"

# Synthetic taxpayer IDs only: 000-area SSNs and 00-prefix EINs are never issued.
RSpec.describe EmployeeTaxIdHistory, "replaced contractor taxpayer IDs" do
  include W9SpecHelpers

  let(:company) { create(:company) }
  let(:connection) { ActiveRecord::Base.connection }

  before { stub_w9_fingerprint_key! }

  def history_for(employee)
    described_class.where(company_id: employee.company_id, employee_id: employee.id).order(:id)
  end

  def fingerprint(digits)
    W9TinFingerprint.compute(digits, version: W9TinFingerprint::CURRENT_VERSION)
  end

  def raw_column(row, column)
    connection.select_value("SELECT #{column} FROM employee_tax_id_history WHERE id = #{Integer(row.id)}")
  end

  it "keeps a contractor's replaced SSN as a keyed version without storing plaintext" do
    contractor = create(:employee, :contractor, company: company, ssn_encrypted: "000-12-0001")

    expect { contractor.update!(ssn_encrypted: "000-12-0002") }.to change { history_for(contractor).count }.by(1)

    row = history_for(contractor).sole
    expect(row).to have_attributes(tin_type: "ssn", tin_fingerprint_key_version: 1, tin_encrypted: "000-12-0001")
    expect(row.tin_fingerprint).to eq(fingerprint("000120001"))
    expect(row.w9_tin_key).to eq("ssn:1:#{row.tin_fingerprint}")
    expect(raw_column(row, :tin_encrypted)).not_to include("000-12-0001", "000120001")
    expect(contractor.reload.ssn_encrypted).to eq("000-12-0002")
  end

  it "classifies a replaced contractor ITIN as an ITIN" do
    contractor = create(:employee, :contractor, company: company, ssn_encrypted: W9SpecHelpers::SYNTHETIC_ITIN)

    contractor.update!(ssn_encrypted: "000-12-0003")

    expect(history_for(contractor).sole).to have_attributes(tin_type: "itin", tin_encrypted: W9SpecHelpers::SYNTHETIC_ITIN)
  end

  it "keeps a business contractor's replaced EIN" do
    contractor = create(:employee, :business_contractor, company: company, contractor_ein: "00-0000101")

    expect { contractor.update!(contractor_ein: "00-0000202") }.to change { history_for(contractor).count }.by(1)

    row = history_for(contractor).sole
    expect(row).to have_attributes(tin_type: "ein", tin_encrypted: "00-0000101", tin_fingerprint: fingerprint("000000101"))
    expect(row.w9_tin_key).to eq("ein:1:#{row.tin_fingerprint}")
    expect(raw_column(row, :tin_encrypted)).not_to include("00-0000101", "000000101")
  end

  it "keeps both IDs when a contractor moves from an individual SSN to a business EIN and back" do
    contractor = create(:employee, :contractor, company: company, ssn_encrypted: "000-12-0004")

    contractor.update!(contractor_type: "business", business_name: "Synthetic Works LLC", contractor_ein: "00-0000303",
      ssn_encrypted: nil)
    contractor.update!(contractor_type: "individual", contractor_ein: nil, ssn_encrypted: "000-12-0005")

    expect(history_for(contractor).pluck(:tin_type, :tin_encrypted))
      .to eq([ %w[ssn 000-12-0004], %w[ein 00-0000303] ])
  end

  it "writes no row when the taxpayer ID is unchanged or only reformatted" do
    contractor = create(:employee, :contractor, company: company, ssn_encrypted: "000-12-0006")
    business = create(:employee, :business_contractor, company: company, contractor_ein: "00-0000404")

    expect do
      contractor.update!(first_name: "Renamed")
      contractor.update!(ssn_encrypted: "000120006")
      business.update!(business_name: "Synthetic Renamed LLC")
      business.update!(contractor_ein: "000000404")
      contractor.update!(ssn_encrypted: "000120006")
    end.not_to change(described_class, :count)
  end

  it "writes no row when a first taxpayer ID is added" do
    contractor = create(:employee, :contractor, company: company, ssn_encrypted: "000-12-0007", contractor_ein: nil)

    expect { contractor.update!(contractor_ein: "00-0000909") }.not_to change(described_class, :count)
  end

  it "passes the fingerprint check for every retained row" do
    contractor = create(:employee, :contractor, company: company, ssn_encrypted: "000-12-0008")
    contractor.update!(ssn_encrypted: "000-12-0009")
    contractor.update!(contractor_type: "business", business_name: "Synthetic Works LLC", contractor_ein: "00-0000505",
      ssn_encrypted: nil)
    contractor.update!(contractor_ein: "00-0000606")

    expect(history_for(contractor).count).to eq(3)
    constraint = connection.select_value(<<~SQL)
      SELECT pg_get_constraintdef(oid) FROM pg_constraint
      WHERE conname = 'employee_tax_id_history_fingerprint_check' AND convalidated
    SQL
    expect(constraint).to be_present
    failing = connection.select_value(<<~SQL)
      SELECT count(*) FROM employee_tax_id_history
      WHERE employee_id = #{Integer(contractor.id)} AND NOT (#{constraint.delete_prefix("CHECK ")})
    SQL
    expect(failing).to eq(0)
  end

  it "never updates or deletes a retained row, even when an earlier ID comes back" do
    contractor = create(:employee, :contractor, company: company, ssn_encrypted: "000-12-0010")
    contractor.update!(ssn_encrypted: "000-12-0011")
    first = history_for(contractor).sole
    before = first.attributes.except("tin_encrypted").merge("raw" => raw_column(first, :tin_encrypted))

    statements = []
    subscriber = ActiveSupport::Notifications.subscribe("sql.active_record") do |*, payload|
      statements << payload[:sql] if payload[:sql].match?(/\A\s*(UPDATE|DELETE)\b.*employee_tax_id_history/im)
    end
    begin
      contractor.update!(ssn_encrypted: "000-12-0010")
      contractor.update!(ssn_encrypted: "000-12-0011")
    ensure
      ActiveSupport::Notifications.unsubscribe(subscriber)
    end

    expect(statements).to be_empty
    expect(history_for(contractor).pluck(:tin_encrypted)).to eq(%w[000-12-0010 000-12-0011])
    reloaded = history_for(contractor).first
    expect(reloaded.attributes.except("tin_encrypted").merge("raw" => raw_column(reloaded, :tin_encrypted))).to eq(before)
  end

  it "leaves an existing W-9 captured version untouched" do
    contractor = create(:employee, :contractor, company: company, ssn_encrypted: W9SpecHelpers::SYNTHETIC_SSN)
    built = W9PayloadBuilder.new(synthetic_w9_entries("tin" => W9SpecHelpers::SYNTHETIC_SSN)).call!
    key = described_class.capture_w9_version!(contractor, built)
    captured = history_for(contractor).sole

    expect { contractor.update!(ssn_encrypted: "000-12-0012") }.not_to change(described_class, :count)
    expect(history_for(contractor).sole).to have_attributes(id: captured.id, w9_tin_key: key, recorded_at: captured.recorded_at)
  end

  it "skips a legacy prior value that is not 9 digits, saving and logging without the value" do
    contractor = create(:employee, :contractor, company: company, ssn_encrypted: "000-12-0017")
    contractor.update_column(:ssn_encrypted, "000-12-001")
    logged = []
    allow(Rails.logger).to receive(:warn) { |message| logged << message }

    expect { contractor.reload.update!(ssn_encrypted: "000-12-0018") }.not_to change(described_class, :count)
    expect(contractor.reload.ssn_encrypted).to eq("000-12-0018")
    expect(logged.join).to include("ssn_encrypted", contractor.id.to_s)
    expect(logged.join).not_to include("000-12-001", "00012001")
  end

  it "reuses a retained version when a W-9 is later signed with that same ID" do
    contractor = create(:employee, :contractor, company: company, ssn_encrypted: W9SpecHelpers::SYNTHETIC_SSN)
    contractor.update!(ssn_encrypted: "000-12-0019")
    retained = history_for(contractor).sole

    built = W9PayloadBuilder.new(synthetic_w9_entries("tin" => W9SpecHelpers::SYNTHETIC_SSN)).call!
    expect { expect(described_class.capture_w9_version!(contractor, built)).to eq(retained.w9_tin_key) }
      .not_to change(described_class, :count)
    expect(retained.tin_encrypted).to eq(built.formatted_tin)
    expect(W9TinFingerprint.matches?(retained.tin_encrypted, fingerprint: built.payload.fetch("tin_fingerprint"),
      version: built.payload.fetch("tin_fingerprint_key_version"))).to be(true)
  end

  it "does not retain the other ID when only one is written and a concurrent save changed the other" do
    contractor = create(:employee, :contractor, company: company, ssn_encrypted: "000-12-0020", contractor_ein: nil)
    Employee.find(contractor.id).update!(contractor_ein: "00-0001001")

    expect { contractor.update!(ssn_encrypted: "000-12-0021") }.to change(described_class, :count).by(1)
    expect(history_for(contractor).pluck(:tin_type, :tin_encrypted)).to eq([ %w[ssn 000-12-0020] ])
    expect(contractor.reload.contractor_ein).to eq("00-0001001")
  end

  it "does not change W-2 employee history, which stays tied to signed W-4s" do
    employee = create(:employee, company: company, ssn_encrypted: "000-12-0013")

    expect { employee.update!(ssn_encrypted: "000-12-0014") }.not_to change(described_class, :count)
  end

  it "rolls the contractor save back when the fingerprint key is unavailable (hosted production)" do
    contractor = create(:employee, :contractor, company: company, ssn_encrypted: "000-12-0015")
    allow(W9TinFingerprint).to receive(:key).and_raise(KeyError, "W-9 TIN fingerprint key version 1 is unavailable")

    expect { contractor.update!(ssn_encrypted: "000-12-0016") }.to raise_error(KeyError)
    expect(contractor.reload.ssn_encrypted).to eq("000-12-0015")
    expect(history_for(contractor)).to be_empty
  end

  describe "under row-level security", :rls do
    include EnforcedRlsHelpers

    it "inserts through the tenant's W-9 capture gate and stays unreadable without a read purpose" do
      allow(RlsContextGuard).to receive(:mode).and_return("raise")
      contractor = TenantScope.with_company(company.id) do
        create(:employee, :business_contractor, company: company, contractor_ein: "00-0000707")
      end
      connection.execute("SET CONSTRAINTS ALL IMMEDIATE")
      enforce_as_runtime_role!

      TenantScope.with_company(company.id) do
        contractor.update!(contractor_ein: "00-0000808")
        expect(history_for(contractor)).to be_empty
      end
      TenantScope.as_system(reason: "Read retained contractor TIN in spec") do
        connection.execute("RESET ROLE")
        expect(history_for(contractor).pluck(:tin_type, :tin_encrypted)).to eq([ %w[ein 00-0000707] ])
      end
    end
  end
end
