# frozen_string_literal: true

require "rails_helper"

RSpec.describe ExternalWorkforceHistory::IdentityMapper do
  include ExternalWorkforceHistoryHelpers

  let(:company) { aire_demo_company }
  let(:admin) { create(:user, role: :org_admin, organization: company.organization, company: company) }
  let(:authorize) { ->(_locked) { admin } }
  let(:mapper) { described_class.new }
  let(:bundle_dir) { Dir.mktmpdir("ewh-mapper") }

  let!(:ana) { create(:employee, company: company, first_name: "Ana", last_name: "Cruz", email: "ana@harborfinch.test") }
  let!(:ben) { create(:employee, company: company, first_name: "Ben", last_name: "Santos", email: "ben@harborfinch.test", status: "terminated") }
  let!(:lina_one) { create(:employee, company: company, first_name: "Lina", last_name: "Reyes") }
  let!(:lina_two) { create(:employee, company: company, first_name: "Lina", last_name: "Reyes") }

  before do
    enable_phone_clock_for!(company, admin)
    write_bundle(bundle_dir, records: [
      bundle_record("worker", aire_worker(11, first_name: "Ana", last_name: "Cruz", email: "ANA@harborfinch.test ")),
      bundle_record("worker", aire_worker(12, first_name: "Ben", last_name: "Santos", email: "ben@harborfinch.test",
        is_active: false, terminated_at: "2026-06-30T17:00:00.000Z")),
      bundle_record("worker", aire_worker(13, first_name: "Lina", last_name: "Reyes")),
      bundle_record("worker", aire_worker(14, first_name: "Toby", last_name: "Mesa", email: "toby@harborfinch.test")),
      bundle_record("worker", aire_worker(15, first_name: "Ana", last_name: "Cruz", email: "other@harborfinch.test"))
    ])
    TenantScope.with_company(company.id) do
      ExternalWorkforceHistory::SnapshotImporter.new.import!(company: company,
        reader: ExternalWorkforceHistory::BundleReader.new(bundle_dir), authorize: authorize)
    end
  end

  after { FileUtils.remove_entry(bundle_dir) }

  def mapping(worker_id)
    TenantScope.with_company(company.id) { ExternalWorkforceIdentityMapping.find_by!(source_worker_id: worker_id.to_s) }
  end

  def in_company(&)
    TenantScope.with_company(company.id, &)
  end

  it "maps current and former workers, proposing only unambiguous matches and never auto-matching" do
    expect(mapping(12)).to have_attributes(worker_status: "former", disposition: "proposed", proposed_employee_id: ben.id,
      proposal_basis: "email_and_name")
    expect(mapping(13)).to have_attributes(disposition: "ambiguous", proposed_employee_id: nil,
      candidate_employee_ids: [ lina_one.id, lina_two.id ].sort)
    expect(mapping(14)).to have_attributes(disposition: "unmatched", candidate_employee_ids: [])
    # Ana's name now matches two external workers' names but one email: the
    # second Ana (different email) is ambiguous, never merged into the first.
    expect(mapping(11)).to have_attributes(disposition: "proposed", proposed_employee_id: ana.id, source_email: "ana@harborfinch.test")
    expect(mapping(15)).to have_attributes(disposition: "ambiguous", candidate_employee_ids: [ ana.id ])
    expect(in_company { ExternalWorkforceIdentityMapping.where.not(employee_id: nil).count }).to eq(0)
    expect(in_company { ExternalWorkforceIdentityMapping.where(disposition_source: "operator").count }).to eq(0)
  end

  # Demo companies cannot hold a time-tracking source, so this basis is shown
  # on a live company's rows, written directly as a later live import would.
  it "proposes the employee an earlier live AIRE time-tracking link already names" do
    live = create(:company, organization: company.organization, name: "Live AIRE Client")
    kai = create(:employee, company: live, first_name: "Kai", last_name: "Ada")
    kai_uuid = "6f1c2f5e-8d0a-4a7e-9a55-2b1d3c4e5f60"
    TenantScope.with_company(live.id) do
      source = create(:time_tracking_source, company: live, source_type: "aire_services", cutoff_enforcement_starts_on: Date.new(2026, 10, 16))
      TimeTrackingEmployeeMapping.create!(company: live, time_tracking_source: source, employee: kai, source_user_id: "4040",
        source_user_uuid: kai_uuid)
      record = bundle_record("worker", aire_worker(99, first_name: "Kai", last_name: "Adams", uuid: kai_uuid))
      canonical = ExternalWorkforceHistory::Contract.canonical_json(record["payload"])
      manifest = ExternalWorkforceHistory::Contract.canonical_json({ "snapshot_key" => "live-check", "record_counts" => { "worker" => 1 } })
      snapshot = ExternalWorkforceSnapshot.create!(company: live, source_system: "aire", snapshot_key: "live-check", contract_version: 1,
        bundle_sha256: ExternalWorkforceHistory::Contract.bundle_sha256([ [ "worker", "99", record["payload_sha256"] ] ]),
        manifest_canonical: manifest, manifest_sha256: ExternalWorkforceHistory::Contract.sha256(manifest), expected_record_count: 1,
        started_by_user: admin, last_attempt_at: Time.current)
      ExternalWorkforceSnapshotRecord.create!(company: live, snapshot: snapshot, source_system: "aire", record_type: "worker",
        source_id: "99", canonical_payload: canonical, payload_sha256: record["payload_sha256"], payload_bytesize: canonical.bytesize,
        chunk_index: 0)

      expect(mapper.propose_for_snapshot!(company: live, snapshot: snapshot)).to eq(1)
      expect(ExternalWorkforceIdentityMapping.where(company_id: live.id).sole).to have_attributes(disposition: "proposed", proposed_employee_id: kai.id,
        proposal_basis: "existing_time_tracking_mapping", employee_id: nil, worker_status: "current")
    end
  end

  it "records operator dispositions with actor, time and required reason" do
    expect do
      in_company { mapper.record_disposition!(company: company, mapping_id: mapping(13).id, disposition: "matched", employee_id: lina_one.id, reason: " ", authorize: authorize) }
    end.to raise_error(ExternalWorkforceHistory::Error) { |error| expect(error.code).to eq("reason_required") }

    other_company = aire_demo_company(name: "Other Demo")
    stranger = create(:employee, company: other_company, first_name: "Lina", last_name: "Reyes")
    expect do
      in_company { mapper.record_disposition!(company: company, mapping_id: mapping(13).id, disposition: "matched", employee_id: stranger.id, reason: "Looks right", authorize: authorize) }
    end.to raise_error(ExternalWorkforceHistory::Error) { |error| expect(error.code).to eq("employee_invalid") }

    expect do
      in_company { mapper.record_disposition!(company: company, mapping_id: mapping(14).id, disposition: "former_worker_archive_only", reason: "Gone", authorize: authorize) }
    end.to raise_error(ExternalWorkforceHistory::Error) { |error| expect(error.code).to eq("worker_not_former") }

    in_company do
      mapper.record_disposition!(company: company, mapping_id: mapping(13).id, disposition: "matched", employee_id: lina_one.id,
        reason: "Hire date and phone match the older Lina", authorize: authorize)
      mapper.record_disposition!(company: company, mapping_id: mapping(14).id, disposition: "deferred_for_resolution",
        reason: "Ask AIRE office manager", authorize: authorize)
      mapper.record_disposition!(company: company, mapping_id: mapping(12).id, disposition: "former_worker_archive_only",
        reason: "Separated before move", authorize: authorize)
    end

    expect(mapping(13)).to have_attributes(disposition: "matched", disposition_source: "operator", employee_id: lina_one.id,
      decided_by_user_id: admin.id, decision_reason: "Hire date and phone match the older Lina")
    expect(mapping(13).decided_at).to be_present
    expect(mapping(14)).to have_attributes(disposition: "deferred_for_resolution", employee_id: nil)
    expect(mapping(12)).to have_attributes(disposition: "former_worker_archive_only")
    expect(in_company { AuditLog.where(action: "external_workforce_history#identity_disposition_recorded").count }).to eq(3)

    expect do
      in_company { mapper.record_disposition!(company: company, mapping_id: mapping(15).id, disposition: "matched", employee_id: lina_one.id, reason: "Same?", authorize: authorize) }
    end.to raise_error(ExternalWorkforceHistory::Error) { |error| expect(error.code).to eq("employee_already_mapped") }

    expect do
      in_company { mapper.record_disposition!(company: company, mapping_id: mapping(13).id, disposition: "unmatched", reason: "Undo", lock_version: 0, authorize: authorize) }
    end.to raise_error(ExternalWorkforceHistory::Error) { |error| expect(error.code).to eq("mapping_changed") }

    # The database keeps an operator decision from becoming a system proposal again.
    expect do
      in_company do
        ActiveRecord::Base.transaction(requires_new: true) do
          ExternalWorkforceIdentityMapping.where(id: mapping(13).id).update_all(disposition: "proposed", disposition_source: "system",
            employee_id: nil, decided_by_user_id: nil, decided_at: nil, decision_reason: nil)
        end
      end
    end.to raise_error(ActiveRecord::StatementInvalid, /cannot be replaced by a system proposal/)
  end

  it "verifies login links separately and never creates or binds a sign-in" do
    users_before = User.count
    links_before = in_company { EmployeeAccountLink.count }

    expect do
      in_company { mapper.record_login_link!(company: company, mapping_id: mapping(11).id, status: "verified", authorize: authorize) }
    end.to raise_error(ExternalWorkforceHistory::Error) { |error| expect(error.code).to eq("login_link_needs_match") }

    in_company do
      mapper.record_disposition!(company: company, mapping_id: mapping(11).id, disposition: "matched", employee_id: ana.id,
        reason: "Email and name match", authorize: authorize)
    end
    expect do
      in_company { mapper.record_login_link!(company: company, mapping_id: mapping(11).id, status: "verified", authorize: authorize) }
    end.to raise_error(ExternalWorkforceHistory::Error) { |error| expect(error.code).to eq("payroll_login_missing") }
    # Matching by email granted nothing.
    expect(User.count).to eq(users_before)
    expect(in_company { EmployeeAccountLink.count }).to eq(links_before)
    expect(mapping(11).login_link_status).to eq("unverified")

    allow(DemoOutbound).to receive(:allowed?).and_call_original
    allow(DemoOutbound).to receive(:allowed?).with("ana.login@harborfinch.test").and_return(true)
    login = create(:user, role: :portal_employee, company: company, organization: company.organization, email: "ana.login@harborfinch.test")
    in_company { EmployeeAccountLink.create!(company: company, employee: ana, user: login, status: "active") }
    in_company { mapper.record_login_link!(company: company, mapping_id: mapping(11).id, status: "verified", note: "Checked with Ana", authorize: authorize) }
    expect(mapping(11)).to have_attributes(login_link_status: "verified", login_link_verified_by_user_id: admin.id,
      login_link_note: "Checked with Ana")

    expect do
      in_company { mapper.record_login_link!(company: company, mapping_id: mapping(14).id, status: "not_applicable_former", authorize: authorize) }
    end.to raise_error(ExternalWorkforceHistory::Error) { |error| expect(error.code).to eq("worker_not_former") }
    in_company { mapper.record_login_link!(company: company, mapping_id: mapping(12).id, status: "not_applicable_former", authorize: authorize) }
    expect(mapping(12).login_link_status).to eq("not_applicable_former")

    expect do
      in_company { mapper.record_login_link!(company: company, mapping_id: mapping(14).id, status: "mismatch_flagged", authorize: authorize) }
    end.to raise_error(ExternalWorkforceHistory::Error) { |error| expect(error.code).to eq("note_required") }
    in_company do
      mapper.record_login_link!(company: company, mapping_id: mapping(14).id, status: "mismatch_flagged",
        note: "AIRE login email belongs to a manager", authorize: authorize)
    end
    expect(mapping(14).login_link_status).to eq("mismatch_flagged")

    # Changing the match clears an earlier verification.
    in_company do
      mapper.record_disposition!(company: company, mapping_id: mapping(11).id, disposition: "deferred_for_resolution",
        reason: "Second Ana found", authorize: authorize)
    end
    expect(mapping(11)).to have_attributes(login_link_status: "unverified", login_link_verified_by_user_id: nil)
    expect(User.count).to eq(users_before + 1)
  end
end
