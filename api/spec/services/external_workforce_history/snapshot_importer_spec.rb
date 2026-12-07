# frozen_string_literal: true

require "rails_helper"

RSpec.describe ExternalWorkforceHistory::SnapshotImporter do
  include ExternalWorkforceHistoryHelpers

  let(:company) { aire_demo_company }
  let(:admin) { create(:user, role: :org_admin, organization: company.organization, company: company) }
  let(:authorize) { ->(_locked) { admin } }
  let(:importer) { described_class.new }
  let(:mapper) { ExternalWorkforceHistory::IdentityMapper.new }
  let(:bundle_dir) { Dir.mktmpdir("ewh-bundle") }

  let(:records) do
    [
      bundle_record("worker", aire_worker(11, first_name: "Ana", last_name: "Cruz", email: "ana@harborfinch.test")),
      bundle_record("worker", aire_worker(12, first_name: "Ben", last_name: "Santos", email: "ben@harborfinch.test",
        is_active: false, terminated_at: "2026-06-30T17:00:00.000Z")),
      bundle_record("worker", aire_worker(13, first_name: "Lina", last_name: "Reyes")),
      bundle_record("time_entry", aire_time_entry(501, user_id: 11)),
      bundle_record("time_entry", aire_time_entry(502, user_id: 12, hours: "7.75")),
      bundle_record("leave_request", aire_leave_request(71, user_id: 11))
    ]
  end

  before { enable_phone_clock_for!(company, admin) }
  after { FileUtils.remove_entry(bundle_dir) if File.directory?(bundle_dir) }

  def in_company(&)
    TenantScope.with_company(company.id, &)
  end

  def import!(dir = bundle_dir)
    in_company { importer.import!(company: company, reader: ExternalWorkforceHistory::BundleReader.new(dir), authorize: authorize) }
  end

  def stored_evidence(snapshot_id)
    in_company do
      ExternalWorkforceSnapshotRecord.where(snapshot_id: snapshot_id).order(:record_type, :source_id)
        .pluck(:id, :record_type, :source_id, :canonical_payload, :payload_sha256, :payload_bytesize)
    end
  end

  # Raises on one chunk the first time it is read, like a dropped connection.
  def interrupting_reader(dir, fail_on:)
    reader = ExternalWorkforceHistory::BundleReader.new(dir)
    allow(reader).to receive(:chunk).and_wrap_original do |original, path|
      raise IOError, "connection reset while reading #{path}" if path == fail_on

      original.call(path)
    end
    reader
  end

  it "stores every source record's exact canonical bytes, checksum and source identity, then completes" do
    write_bundle(bundle_dir, records: records)
    result = import!

    expect(result).to include(apply: true, status: "completed", state: :started, inserted: 6, already_present: 0,
      stored_record_count: 6, proposed_mappings: 3)
    in_company do
      snapshot = ExternalWorkforceSnapshot.find(result[:snapshot_id])
      expect(snapshot).to have_attributes(source_system: "aire", contract_version: 1, attempt_count: 1, expected_record_count: 6)
      records.each do |record|
        stored = snapshot.records.find_by!(record_type: record["record_type"], source_id: record["source_id"])
        canonical = ExternalWorkforceHistory::Contract.canonical_json(record["payload"])
        expect(stored.canonical_payload).to eq(canonical)
        expect(stored.canonical_payload.bytes).to eq(canonical.bytes)
        expect(stored.payload_sha256).to eq(record["payload_sha256"])
        expect(stored.payload_bytesize).to eq(canonical.bytesize)
        expect(stored.source_system).to eq("aire")
        expect(stored).to be_checksum_verified
      end
      # Decimals arrive as strings and keep their exact digits.
      expect(snapshot.records.find_by!(record_type: "time_entry", source_id: "502").payload["hours"]).to eq("7.75")
      expect(ExternalWorkforceHistory::Inventory.for(snapshot)[:bundle_sha256]).to eq(snapshot.bundle_sha256)
    end
  end

  it "previews without writing anything" do
    write_bundle(bundle_dir, records: records)
    preview = in_company { importer.preview(company: company, reader: ExternalWorkforceHistory::BundleReader.new(bundle_dir)) }

    expect(preview).to include(apply: false, record_total: 6, bundle_matches: true, existing_snapshot: nil)
    expect(in_company { ExternalWorkforceSnapshot.count }).to eq(0)
  end

  describe "interrupted snapshot and retry" do
    it "keeps committed chunks, resumes with the same bundle and ends with identical counts, bytes and checksums" do
      write_bundle(bundle_dir, records: records, chunk_size: 2)

      expect do
        in_company do
          importer.import!(company: company, reader: interrupting_reader(bundle_dir, fail_on: "chunk-0002.json"), authorize: authorize)
        end
      end.to raise_error(IOError, /connection reset/)

      snapshot = in_company { ExternalWorkforceSnapshot.sole }
      expect(snapshot).to have_attributes(status: "failed", failure_code: "interrupted", attempt_count: 1)
      partial = stored_evidence(snapshot.id)
      expect(partial.size).to eq(4)

      result = import!
      expect(result).to include(status: "completed", state: :resumed, attempt_count: 2, inserted: 2, already_present: 4,
        stored_record_count: 6)

      final = stored_evidence(snapshot.id)
      expect(final.size).to eq(6)
      expect(final.map { |row| row[1..2] }.uniq.size).to eq(6)
      # Rows written before the interruption are the same rows, byte for byte.
      expect(final.select { |row| partial.map(&:first).include?(row.first) }).to eq(partial)
      expected = records.map do |record|
        canonical = ExternalWorkforceHistory::Contract.canonical_json(record["payload"])
        [ record["record_type"], record["source_id"], canonical, record["payload_sha256"], canonical.bytesize ]
      end.sort_by { |row| row[0..1] }
      expect(final.map { |row| row[1..] }).to eq(expected)

      in_company do
        snapshot.reload
        expect(snapshot.completed_at).to be_present
        # The interruption stays on record next to the completed snapshot.
        expect(snapshot.failure_code).to eq("interrupted")
        expect(ExternalWorkforceHistory::SnapshotVerifier.new.check(snapshot)).to include(verified: true, record_total: 6)
      end

      # A third run of the same bundle is a no-op.
      again = import!
      expect(again).to include(state: :already_finished, inserted: 0, stored_record_count: 6)
      expect(stored_evidence(snapshot.id)).to eq(final)
    end

    it "fails closed when a retried chunk carries different bytes for a stored record, keeping the original" do
      write_bundle(bundle_dir, records: records, chunk_size: 2)
      expect do
        in_company do
          importer.import!(company: company, reader: interrupting_reader(bundle_dir, fail_on: "chunk-0001.json"), authorize: authorize)
        end
      end.to raise_error(IOError)
      snapshot = in_company { ExternalWorkforceSnapshot.sole }
      original = stored_evidence(snapshot.id)

      tampered = records.dup
      tampered[0] = bundle_record("worker", aire_worker(11, first_name: "Anna", last_name: "Cruz", email: "ana@harborfinch.test"))
      File.write(File.join(bundle_dir, "chunk-0000.json"),
        JSON.generate({ "chunk_index" => 0, "records" => tampered.first(2) }))

      expect { import! }.to raise_error(ExternalWorkforceHistory::Error) { |error|
        expect(error.code).to eq("payload_conflict")
        expect(error.details[:conflicts]).to contain_exactly(include(record_type: "worker", source_id: "11",
          stored_payload_sha256: records[0]["payload_sha256"], offered_payload_sha256: tampered[0]["payload_sha256"]))
      }
      expect(stored_evidence(snapshot.id)).to eq(original)
      expect(in_company { snapshot.reload }).to have_attributes(status: "failed", failure_code: "payload_conflict")
    end

    it "refuses a different manifest under the same snapshot key" do
      write_bundle(bundle_dir, records: records)
      import!
      write_bundle(bundle_dir, records: records.first(5))

      expect { import! }.to raise_error(ExternalWorkforceHistory::Error) { |error| expect(error.code).to eq("manifest_conflict") }
      expect(in_company { ExternalWorkforceSnapshotRecord.count }).to eq(6)
    end

    it "marks the snapshot failed when the stored inventory does not match the declared bundle checksum" do
      write_bundle(bundle_dir, records: records, overrides: { "bundle_sha256" => "0" * 64 })

      expect { import! }.to raise_error(ExternalWorkforceHistory::Error) { |error|
        expect(error.code).to eq("inventory_mismatch")
        expect(error.details).to include(expected_bundle_sha256: "0" * 64)
      }
      expect(in_company { ExternalWorkforceSnapshot.sole }).to have_attributes(status: "failed", failure_code: "inventory_mismatch")
      expect(in_company { ExternalWorkforceIdentityMapping.count }).to eq(0)
    end

    it "keeps operator mappings and decisions intact across a later interrupted and retried snapshot" do
      ana = create(:employee, company: company, first_name: "Ana", last_name: "Cruz", email: "ana@harborfinch.test")
      write_bundle(bundle_dir, records: records)
      import!

      ana_mapping = in_company { ExternalWorkforceIdentityMapping.find_by!(source_worker_id: "11") }
      expect(ana_mapping).to have_attributes(disposition: "proposed", proposed_employee_id: ana.id, proposal_basis: "email_and_name")
      in_company do
        mapper.record_disposition!(company: company, mapping_id: ana_mapping.id, disposition: "matched", employee_id: ana.id,
          reason: "Same person; HR roster confirms", authorize: authorize)
        allow(DemoOutbound).to receive(:allowed?).and_call_original
        allow(DemoOutbound).to receive(:allowed?).with("ana.login@harborfinch.test").and_return(true)
        EmployeeAccountLink.create!(company: company, employee: ana, user: create(:user, role: :portal_employee, company: company,
          organization: company.organization, email: "ana.login@harborfinch.test"), status: "active")
        mapper.record_login_link!(company: company, mapping_id: ana_mapping.id, status: "verified", authorize: authorize)
        ben = ExternalWorkforceIdentityMapping.find_by!(source_worker_id: "12")
        mapper.record_disposition!(company: company, mapping_id: ben.id, disposition: "former_worker_archive_only",
          reason: "Left before Payroll; archive only", authorize: authorize)
      end
      before = in_company { ExternalWorkforceIdentityMapping.order(:id).map(&:attributes) }

      second_dir = Dir.mktmpdir("ewh-bundle-2")
      second = [
        bundle_record("worker", aire_worker(11, first_name: "Ana", last_name: "Cruz", email: "ana.new@harborfinch.test")),
        bundle_record("worker", aire_worker(12, first_name: "Ben", last_name: "Santos", is_active: false,
          terminated_at: "2026-06-30T17:00:00.000Z")),
        bundle_record("worker", aire_worker(14, first_name: "Toby", last_name: "Mesa")),
        bundle_record("time_entry", aire_time_entry(601, user_id: 14))
      ]
      write_bundle(second_dir, records: second, snapshot_key: "aire-delta-2026-12-08", chunk_size: 1)
      expect do
        in_company do
          importer.import!(company: company, reader: interrupting_reader(second_dir, fail_on: "chunk-0002.json"), authorize: authorize)
        end
      end.to raise_error(IOError)
      expect(import!(second_dir)).to include(status: "completed", state: :resumed, proposed_mappings: 1)

      in_company do
        expect(ExternalWorkforceIdentityMapping.where(id: before.map { |row| row["id"] }).order(:id).map(&:attributes)).to eq(before)
        expect(ExternalWorkforceIdentityMapping.find_by!(source_worker_id: "11")).to have_attributes(
          disposition: "matched", employee_id: ana.id, decided_by_user_id: admin.id, login_link_status: "verified"
        )
        expect(ExternalWorkforceIdentityMapping.find_by!(source_worker_id: "14")).to have_attributes(disposition: "unmatched",
          disposition_source: "system", worker_status: "current")
        expect(ExternalWorkforceIdentityMapping.count).to eq(4)
      end
    ensure
      FileUtils.remove_entry(second_dir) if second_dir && File.directory?(second_dir)
    end
  end

  describe "bundle contract" do
    it "refuses a float, a checksum mismatch and a payload id that differs from its source id" do
      payload = aire_time_entry(9, user_id: 11).merge("hours" => 8.5)
      expect { ExternalWorkforceHistory::Contract.canonical_json(payload) }
        .to raise_error(ExternalWorkforceHistory::Error) { |error| expect(error.code).to eq("payload_float") }

      wrong_sha = bundle_record("worker", aire_worker(15, first_name: "Kai", last_name: "Ada")).merge("payload_sha256" => "a" * 64)
      write_bundle(bundle_dir, records: [ wrong_sha ])
      expect { import! }.to raise_error(ExternalWorkforceHistory::Error) { |error| expect(error.code).to eq("payload_checksum_mismatch") }

      with_pin = bundle_record("worker", aire_worker(18, first_name: "Kai", last_name: "Ada").merge("kiosk_pin_digest" => "$2a$secret"))
      expect { ExternalWorkforceHistory::Contract.validate_record!(with_pin, 0, 0) }
        .to raise_error(ExternalWorkforceHistory::Error) { |error| expect(error.code).to eq("payload_secret_field") }

      mismatched = bundle_record("worker", aire_worker(16, first_name: "Kai", last_name: "Ada")).merge("source_id" => "17")
      expect { ExternalWorkforceHistory::Contract.validate_record!(mismatched, 0, 0) }
        .to raise_error(ExternalWorkforceHistory::Error) { |error| expect(error.code).to eq("payload_invalid") }
    end

    it "computes the same bundle checksum however records are chunked" do
      triples = records.map { |record| [ record["record_type"], record["source_id"], record["payload_sha256"] ] }
      expect(ExternalWorkforceHistory::Contract.bundle_sha256(triples.reverse)).to eq(ExternalWorkforceHistory::Contract.bundle_sha256(triples))
      expect(ExternalWorkforceHistory::Contract.canonical_json({ "b" => 1, "a" => { "d" => nil, "c" => [ true ] } }))
        .to eq('{"a":{"c":[true],"d":null},"b":1}')
    end
  end

  describe "database guards" do
    it "rejects a mismatched checksum, edits, deletes and records added after completion" do
      write_bundle(bundle_dir, records: records)
      result = import!
      in_company do
        record = ExternalWorkforceSnapshotRecord.where(snapshot_id: result[:snapshot_id]).first
        expect do
          ActiveRecord::Base.transaction(requires_new: true) do
            ExternalWorkforceSnapshotRecord.where(id: record.id).update_all(canonical_payload: '{"id":1}')
          end
        end.to raise_error(ActiveRecord::StatementInvalid, /append-only/)
        expect do
          ActiveRecord::Base.transaction(requires_new: true) { ExternalWorkforceSnapshotRecord.where(id: record.id).delete_all }
        end.to raise_error(ActiveRecord::StatementInvalid, /append-only/)
        expect do
          ActiveRecord::Base.transaction(requires_new: true) do
            ExternalWorkforceSnapshotRecord.insert_all!([ { company_id: company.id, snapshot_id: result[:snapshot_id], source_system: "aire",
              record_type: "worker", source_id: "99", canonical_payload: '{"id":99}', payload_sha256: Digest::SHA256.hexdigest('{"id":99}'),
              payload_bytesize: 9, chunk_index: 0, created_at: Time.current } ])
          end
        end.to raise_error(ActiveRecord::StatementInvalid, /only while the snapshot is in progress/)
        expect do
          ActiveRecord::Base.transaction(requires_new: true) do
            ExternalWorkforceSnapshot.where(id: result[:snapshot_id]).update_all(bundle_sha256: "0" * 64)
          end
        end.to raise_error(ActiveRecord::StatementInvalid, /identity and manifest are immutable/)
        expect do
          ActiveRecord::Base.transaction(requires_new: true) do
            ExternalWorkforceSnapshot.where(id: result[:snapshot_id]).update_all(status: "in_progress")
          end
        end.to raise_error(ActiveRecord::StatementInvalid, /cannot move from completed to in_progress/)
        expect do
          ActiveRecord::Base.transaction(requires_new: true) { ExternalWorkforceSnapshot.where(id: result[:snapshot_id]).delete_all }
        end.to raise_error(ActiveRecord::StatementInvalid, /cannot be deleted/)
      end
    end
  end

  describe "phone clock gate" do
    it "refuses writes when the phone clock is off" do
      latest = in_company { CompanyModuleSwitch.open.find_by!(company: company, key: Timekeeping::PhoneClock::SWITCH_KEY) }
      in_company do
        ModuleSwitch.turn_off!(company, Timekeeping::PhoneClock::SWITCH_KEY, actor: admin, expected_id: latest.id, reason: "Pause")
      end
      write_bundle(bundle_dir, records: records)

      expect { import! }.to raise_error(ModuleSwitch::Off)
      expect(in_company { ExternalWorkforceSnapshot.count }).to eq(0)
    end
  end
end
