# frozen_string_literal: true

require "rails_helper"

RSpec.describe "External workforce history RLS isolation", :rls, type: :model do
  include EnforcedRlsHelpers
  include ExternalWorkforceHistoryHelpers

  let(:connection) { ActiveRecord::Base.connection }
  let!(:company_a) { aire_demo_company(name: "History RLS A") }
  let!(:company_b) { aire_demo_company(name: "History RLS B") }
  let!(:admin_a) { create(:user, role: :org_admin, organization: company_a.organization, company: company_a) }
  let!(:employee_a) { TenantScope.as_system(reason: "Fixture") { create(:employee, company: company_a, first_name: "Ana", last_name: "Cruz") } }
  let(:bundle_dir) { Dir.mktmpdir("ewh-rls") }
  let(:tables) { %w[external_workforce_snapshots external_workforce_snapshot_records external_workforce_identity_mappings] }

  before do
    allow(RlsContextGuard).to receive(:mode).and_return("raise")
    allow(EmployeeAppSwitch::Enforcement).to receive(:database_state)
      .and_return({ phase: "enforced", enforced: true, kill_switch_bypass: false, enforced_tables: 1, protected_tables: 1 })
    EmployeeAppSwitch::Enforcement.reset_cache!
    enforce_as_runtime_role!
  end

  after { FileUtils.remove_entry(bundle_dir) }

  it "registers every snapshot table as direct-protected" do
    tables.each do |table|
      expect(RlsTables::RLS_PROTECTED_TABLES).to include(table)
      expect(RlsTables::RLS_PARENT_PROTECTED_TABLES).not_to have_key(table)
    end
  end

  it "isolates snapshots, records and mappings by company and keeps evidence append-only for the runtime role" do
    write_bundle(bundle_dir, records: [
      bundle_record("worker", aire_worker(11, first_name: "Ana", last_name: "Cruz")),
      bundle_record("leave_request", aire_leave_request(71, user_id: 11))
    ])
    ids = TenantScope.with_company(company_a.id) do
      enable_phone_clock_for!(company_a, admin_a)
      result = ExternalWorkforceHistory::SnapshotImporter.new.import!(company: company_a,
        reader: ExternalWorkforceHistory::BundleReader.new(bundle_dir), authorize: ->(_locked) { admin_a })
      record = ExternalWorkforceSnapshotRecord.find_by!(record_type: "leave_request")
      expect(record).to be_checksum_verified
      expect do
        ActiveRecord::Base.transaction(requires_new: true) { ExternalWorkforceSnapshotRecord.where(id: record.id).delete_all }
      end.to raise_error(ActiveRecord::StatementInvalid, /append-only/)
      { snapshot: result[:snapshot_id], record: record.id, mapping: ExternalWorkforceIdentityMapping.sole.id }
    end

    TenantScope.with_company(company_b.id) do
      expect(ExternalWorkforceSnapshot.where(id: ids[:snapshot])).to be_empty
      expect(ExternalWorkforceSnapshotRecord.where(id: ids[:record])).to be_empty
      expect(ExternalWorkforceIdentityMapping.where(id: ids[:mapping])).to be_empty
      expect(ExternalWorkforceIdentityMapping.where(id: ids[:mapping]).update_all(disposition: "unmatched")).to eq(0)
      expect do
        ActiveRecord::Base.transaction(requires_new: true) do
          ExternalWorkforceSnapshot.create!(company_id: company_a.id, source_system: "aire", snapshot_key: "cross-tenant",
            contract_version: 1, bundle_sha256: "0" * 64, manifest_canonical: "{}", manifest_sha256: Digest::SHA256.hexdigest("{}"),
            expected_record_count: 0, started_by_user_id: admin_a.id, last_attempt_at: Time.current)
        end
      end.to raise_error(ActiveRecord::StatementInvalid, /row-level security/)
    end

    expect { ExternalWorkforceSnapshot.limit(1).load }.to raise_error(TenantScope::MissingContextError, /external_workforce_snapshots/)
    expect { ExternalWorkforceSnapshotRecord.limit(1).load }.to raise_error(TenantScope::MissingContextError, /external_workforce_snapshot_records/)
    expect { ExternalWorkforceIdentityMapping.limit(1).load }.to raise_error(TenantScope::MissingContextError, /external_workforce_identity_mappings/)
  end
end
