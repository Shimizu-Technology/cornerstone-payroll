# frozen_string_literal: true

require "rails_helper"

# p3.06 (#987): the daily Tax quarantine cleanup. It fails closed without a
# verified isolated runtime, purges abandoned staged intake uploads past the
# organization's abandon window and leftover infected objects (unless held for
# an incident), and audits each purge in tax_audit_logs.
RSpec.describe TaxQuarantineCleanupJob, type: :job do
  let(:organization) { create(:organization) }
  let(:storage) { TaxDocumentStorage.new }
  let(:quarantine) { TaxDocumentStorage::QUARANTINE_PREFIX }

  after { FileUtils.rm_rf(TaxDocumentStorage::LOCAL_ROOT) }

  def submission!
    id = SecureRandom.uuid
    TenantScope.with_public_tax_intake(organization.id, id) do
      TaxIntakeSubmission.create!(id: id, organization: organization, payload: { "first_name" => "Sample" },
        upload_token_digest: SecureRandom.hex(32), upload_token_expires_at: 1.day.from_now, submitted_at: Time.current)
    end
  end

  # A staged upload whose bytes are in quarantine, settled (like the scan job)
  # to status and backdated in the Tax system scope.
  def staged!(submission, status: "pending", age: 3.days)
    key = TaxDocumentStorage.key_for(quarantine, organization_id: organization.id, tax_intake_submission_id: submission.id,
      filename: "w2.pdf")
    storage.put_quarantine(key, StringIO.new("%PDF-1.4"), content_type: "application/pdf", checksum: "a" * 64)
    document = TenantScope.with_public_tax_intake(organization.id, submission.id) do
      TaxReturnDocument.create!(organization: organization, tax_intake_submission: submission, category: "w2", filename: "w2.pdf",
        content_type: "application/pdf", byte_size: 8, checksum_sha256: "a" * 64, client_visible: true, scan_status: "pending",
        upload_source: "public_intake", quarantine_key: key)
    end
    TenantScope.as_tax_system(reason: "Backdate a spec upload", actor: "spec") do
      TaxReturnDocument.where(id: document.id).update_all(scan_status: status, created_at: age.ago,
        scanned_at: (Time.current unless status == "pending"))
    end
    document
  end

  def reload(document)
    TenantScope.as_tax_system(reason: "Read a spec upload", actor: "spec") { TaxReturnDocument.find(document.id) }
  end

  def on_disk?(key)
    File.exist?(TaxDocumentStorage::LOCAL_ROOT.join("quarantine", key))
  end

  it "fails closed when the isolated Tax runtime isn't verified" do
    allow(RlsDatabase).to receive(:verify_isolated_runtime!).and_raise(RlsDatabase::IsolatedRuntimeNotReadyError, "spec")
    expect { described_class.perform_now }.to raise_error(RlsDatabase::IsolatedRuntimeNotReadyError)
  end

  it "purges abandoned staged uploads and infected objects, keeps fresh ones, and audits each purge" do
    submission = submission!
    abandoned = staged!(submission, status: "error")
    fresh = staged!(submission, age: 1.hour)
    infected = staged!(submission, status: "infected", age: 1.hour)
    keys = [ abandoned, fresh, infected ].map(&:quarantine_key)

    results = described_class.perform_now
    expect(results).to include("abandoned" => 1, "infected" => 1)
    expect(reload(abandoned)).to have_attributes(quarantine_key: nil, client_visible: false, deleted_at: be_present)
    expect(reload(infected)).to have_attributes(quarantine_key: nil, deleted_at: nil, scan_status: "infected")
    expect(reload(fresh)).to have_attributes(quarantine_key: keys[1], deleted_at: nil)
    expect(keys.map { |key| on_disk?(key) }).to eq([ false, true, false ])

    purged = TenantScope.as_tax_system(reason: "Read spec purge entries", actor: "spec") do
      TaxAuditLog.where(action: "tax_quarantine_cleanup").to_a
    end
    expect(purged.map { |entry| entry.metadata["cleanup_reason"] }).to contain_exactly("abandoned", "infected")
    expect(purged).to all(have_attributes(organization_id: organization.id, actor_type: "system"))
    expect(purged.map(&:metadata).to_json).not_to include("w2.pdf")
  end

  it "never removes an upload attached since it was listed, and retries a failed removal as a leftover" do
    submission = submission!
    attached = staged!(submission)
    client, tax_return = TenantScope.with_tax_staff(organization.id) do
      created = TaxClient.create!(organization: organization, first_name: "Attached", last_name: "Filer")
      [ created, TaxReturn.create!(organization: organization, tax_client: created, tax_year: 2026) ]
    end
    # Listed as abandoned, then attached by staff review before the purge ran.
    row = { id: attached.id, organization_id: organization.id, scan_status: "pending", staged: true, intake: true, deleted_at: nil,
            created_at: 3.days.ago, quarantine_key: attached.quarantine_key, storage_key: nil }
    TenantScope.as_tax_system(reason: "Attach a spec upload", actor: "spec") do
      TaxReturnDocument.where(id: attached.id).update_all(tax_client_id: client.id, tax_return_id: tax_return.id)
    end
    expect(described_class.new.send(:purge!, storage, row, "abandoned", Time.current)).to be(false)
    expect(reload(attached)).to have_attributes(deleted_at: nil, quarantine_key: attached.quarantine_key)
    expect(on_disk?(attached.quarantine_key)).to be(true)

    abandoned = staged!(submission, status: "error")
    allow_any_instance_of(TaxDocumentStorage).to receive(:delete).and_raise(TaxDocumentStorage::StorageError, "spec outage")
    described_class.perform_now
    # Tombstoned first; the key stays on the tombstone for the retry.
    expect(reload(abandoned)).to have_attributes(deleted_at: be_present, quarantine_key: abandoned.quarantine_key)

    allow_any_instance_of(TaxDocumentStorage).to receive(:delete).and_call_original
    expect(described_class.perform_now).to include("leftover" => 1)
    expect(reload(abandoned).quarantine_key).to be_nil
    expect(on_disk?(abandoned.quarantine_key)).to be(false)
    expect(reload(attached)).to have_attributes(deleted_at: nil, quarantine_key: attached.quarantine_key)
  end

  it "pages past skipped rows by id and never lists an incident-hold organization's infected files" do
    stub_const("#{described_class}::BATCH_SIZE", 2)
    held = create(:organization)
    TenantScope.with_tax_staff(held.id) do
      TaxPracticeSetting.create!(organization: held, infected_file_policy: "quarantine_incident_hold")
    end
    held_submission = TenantScope.with_public_tax_intake(held.id, (held_id = SecureRandom.uuid)) do
      TaxIntakeSubmission.create!(id: held_id, organization: held, payload: { "first_name" => "Held" },
        upload_token_digest: SecureRandom.hex(32), upload_token_expires_at: 1.day.from_now, submitted_at: Time.current)
    end
    held_infected = Array.new(3) do
      key = TaxDocumentStorage.key_for(quarantine, organization_id: held.id, tax_intake_submission_id: held_id, filename: "w2.pdf")
      storage.put_quarantine(key, StringIO.new("%PDF-1.4"), content_type: "application/pdf", checksum: "a" * 64)
      document = TenantScope.with_public_tax_intake(held.id, held_id) do
        TaxReturnDocument.create!(organization: held, tax_intake_submission: held_submission, filename: "w2.pdf",
          content_type: "application/pdf", byte_size: 8, checksum_sha256: "a" * 64, client_visible: true, scan_status: "pending",
          upload_source: "public_intake", quarantine_key: key)
      end
      TenantScope.as_tax_system(reason: "Settle spec held upload", actor: "spec") do
        TaxReturnDocument.where(id: document.id).update_all(scan_status: "infected", scanned_at: Time.current)
      end
      document
    end
    submission = submission!
    3.times { staged!(submission, age: 2.hours) }
    abandoned = staged!(submission, status: "error")

    results = described_class.perform_now
    expect(results).to include("abandoned" => 1, "candidates" => 4)
    expect(reload(abandoned).deleted_at).to be_present
    expect(held_infected.map { |document| reload(document).quarantine_key }).to all(be_present)
  end

  it "honors the organization's abandon window and infected-file incident hold" do
    TenantScope.with_tax_staff(organization.id) do
      TaxPracticeSetting.create!(organization: organization, public_intake_abandon_hours: 168,
        infected_file_policy: "quarantine_incident_hold")
    end
    submission = submission!
    abandoned = staged!(submission, age: 3.days)
    infected = staged!(submission, status: "infected")
    # A rejected (deleted) infected upload whose object outlived it is held too.
    rejected_infected = staged!(submission, status: "infected")
    TenantScope.as_tax_system(reason: "Spec rejected infected upload", actor: "spec") do
      TaxReturnDocument.where(id: rejected_infected.id).update_all(deleted_at: Time.current, client_visible: false)
    end

    results = described_class.perform_now
    expect(results).not_to include("leftover", "infected")
    expect(reload(abandoned).quarantine_key).to be_present
    expect(reload(infected).quarantine_key).to be_present
    expect(on_disk?(reload(infected).quarantine_key)).to be(true)
    expect(reload(rejected_infected).quarantine_key).to eq(rejected_infected.quarantine_key)
    expect(on_disk?(rejected_infected.quarantine_key)).to be(true)
  end
end
