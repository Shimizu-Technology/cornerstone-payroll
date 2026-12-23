# frozen_string_literal: true

require "rails_helper"

# p2.06 (#973): Tax document storage, the fail-closed scanner gate, Tax
# Practice switch readiness and the keyset-batched Tax backup.
RSpec.describe "Tax Documents Vault services" do
  let(:organization) { create(:organization) }
  let(:real_scanner) do
    Class.new do
      def initial_status = "pending"
      def scan(document:, storage:) = "clean"
    end.new
  end
  let(:s3_env) do
    {
      "TAX_STORAGE_BACKEND" => "s3", "TAX_DOCUMENTS_BUCKET" => "tax-vault-us", "TAX_QUARANTINE_BUCKET" => "tax-quarantine-us",
      "TAX_STORAGE_REGION" => "us-west-2", "TAX_STORAGE_ACCESS_KEY_ID" => "tax-key", "TAX_STORAGE_SECRET_ACCESS_KEY" => "tax-secret",
      "R2_BUCKET_NAME" => "payroll-primary", "BACKUP_S3_BUCKET" => "payroll-backup-sg"
    }
  end

  after do
    TaxDocumentScanner.adapter = nil
    TaxDocumentScanner.allow_noop = true
    FileUtils.rm_rf(TaxDocumentStorage::LOCAL_ROOT)
  end

  describe TaxDocumentStorage do
    let(:vault_key) { described_class.key_for(described_class::VAULT_PREFIX, organization_id: 7, tax_return_id: 9, filename: "a.pdf") }

    it "needs a dedicated, configured Tax target outside development and test, never Payroll's buckets" do
      expect(described_class.configuration_failure).to be_nil
      expect(described_class.configuration_failure(env: s3_env)).to be_nil
      expect(described_class.configuration_failure(env: s3_env.except("TAX_STORAGE_REGION")))
        .to eq("Tax document storage isn't configured: TAX_STORAGE_REGION")
      expect(described_class.configuration_failure(env: s3_env.merge("TAX_QUARANTINE_BUCKET" => "payroll-primary")))
        .to include("must not share Payroll's")
      expect(described_class.configuration_failure(env: s3_env.merge("TAX_DOCUMENTS_BUCKET" => "payroll-backup-sg")))
        .to include("must not share Payroll's")
      expect(described_class.configuration_failure(env: s3_env.merge("TAX_BACKUP_S3_BUCKET" => "tax-vault-us")))
        .to include("must not share the Tax backup or malware scan bucket")
      expect(described_class.configuration_failure(env: s3_env.merge("UPLOAD_SCAN_BUCKET" => "tax-quarantine-us")))
        .to include("must not share the Tax backup or malware scan bucket")
      expect(described_class.configuration_failure(env: { "TAX_STORAGE_BACKEND" => "local", "DEPLOYMENT_ENV" => "staging" })).to be_nil
      expect { described_class.new(env: s3_env.except("TAX_DOCUMENTS_BUCKET")) }
        .to raise_error(described_class::ConfigurationError, /TAX_DOCUMENTS_BUCKET/)
    end

    it "keeps keys in their organization's and return's namespace with a plain file name" do
      key = described_class.key_for(described_class::QUARANTINE_PREFIX, organization_id: 7, tax_return_id: 9,
        filename: "../../etc/W-2 (Avery).pdf", token: "t")
      expect(key).to eq("tax_quarantine/org/7/tax_returns/9/t/W-2__Avery_.pdf")
      expect { described_class.key_for("payroll/", organization_id: 7, tax_return_id: 9, filename: "a") }.to raise_error(ArgumentError)
    end

    it "signs only short-lived links to this organization's vault keys, never quarantine" do
      client = Aws::S3::Client.new(stub_responses: true, region: "us-west-2", access_key_id: "k", secret_access_key: "s")
      storage = described_class.new(env: s3_env, client: client)
      url = storage.signed_url(vault_key, organization_id: 7, filename: "a.pdf", content_type: "application/pdf")
      expect(url).to include("tax-vault-us", "X-Amz-Expires=300", "response-content-disposition=attachment")
      expect(url).not_to include("tax-quarantine-us")

      quarantine_key = vault_key.sub("tax_vault/", "tax_quarantine/")
      expect { storage.signed_url(quarantine_key, organization_id: 7, filename: "a", content_type: "application/pdf") }
        .to raise_error(described_class::InvalidKeyError)
      expect { storage.signed_url(vault_key, organization_id: 8, filename: "a", content_type: "application/pdf") }
        .to raise_error(described_class::InvalidKeyError)
      expect { storage.signed_url("#{vault_key}/../../x", organization_id: 7, filename: "a", content_type: "application/pdf") }
        .to raise_error(described_class::InvalidKeyError)
      expect do
        storage.signed_url(vault_key, organization_id: 7, filename: "a", content_type: "application/pdf", expires_in: 16.minutes)
      end.to raise_error(ArgumentError, /at most 900 seconds/)
    end

    it "stops streaming a remote object as soon as it passes the byte cap" do
      client = Aws::S3::Client.new(stub_responses: true, region: "us-west-2", access_key_id: "k", secret_access_key: "s")
      client.stub_responses(:get_object, { body: "x" * 64.kilobytes })
      storage = described_class.new(env: s3_env, client: client)
      expect { storage.with_tempfile(vault_key, prefix: described_class::VAULT_PREFIX, max_bytes: 1.kilobyte) { raise "yielded an oversized object" } }
        .to raise_error(described_class::ObjectTooLarge)
      expect(storage.read(vault_key, prefix: described_class::VAULT_PREFIX, max_bytes: 64.kilobytes).bytesize).to eq(64.kilobytes)
    end

    it "stops a remote download at read_timeout without yielding, and leaves callers without one untimed" do
      client = Aws::S3::Client.new(stub_responses: true, region: "us-west-2", access_key_id: "k", secret_access_key: "s")
      client.stub_responses(:get_object, { body: "x" * 10 })
      storage = described_class.new(env: s3_env, client: client)
      slow = client.method(:get_object)
      allow(client).to receive(:get_object) do |*args, **kwargs, &block|
        sleep 5
        slow.call(*args, **kwargs, &block)
      end

      started = Process.clock_gettime(Process::CLOCK_MONOTONIC)
      expect do
        storage.with_tempfile(vault_key, prefix: described_class::VAULT_PREFIX, read_timeout: 0.2) { raise "yielded a partial object" }
      end.to raise_error(described_class::ReadTimedOut)
      # Well under the 5 s stub, with room for a loaded CI runner.
      expect(Process.clock_gettime(Process::CLOCK_MONOTONIC) - started).to be < 3
      expect { storage.with_tempfile(vault_key, prefix: described_class::VAULT_PREFIX, read_timeout: 0) { raise "yielded" } }
        .to raise_error(described_class::ReadTimedOut)

      # The untimed call needs no slow download, only proof it isn't timed.
      allow(client).to receive(:get_object).and_call_original
      expect(Timeout).not_to receive(:timeout)
      expect(storage.with_tempfile(vault_key, prefix: described_class::VAULT_PREFIX, &:read)).to eq("x" * 10)
    end

    it "writes uploads to quarantine without overwriting, and promotes only an unchanged file" do
      storage = described_class.new
      quarantine_key = vault_key.sub("tax_vault/", "tax_quarantine/")
      checksum = Digest::SHA256.hexdigest("bytes")
      storage.put_quarantine(quarantine_key, StringIO.new("bytes"), content_type: "text/plain", checksum: checksum)
      expect { storage.put_quarantine(quarantine_key, StringIO.new("other"), content_type: "text/plain", checksum: checksum) }
        .to raise_error(described_class::StorageError, /already exists/)
      expect { storage.put_quarantine(vault_key, StringIO.new("x"), content_type: "text/plain", checksum: checksum) }
        .to raise_error(described_class::InvalidKeyError)
      upload = Struct.new(:quarantine_key, :byte_size, :checksum_sha256)
      expect(storage.quarantine_reader(upload.new(quarantine_key, 5, checksum)).download(quarantine_key)).to eq("bytes")
      expect { storage.quarantine_reader(upload.new(quarantine_key, 5, checksum)).download(vault_key) }
        .to raise_error(described_class::InvalidKeyError)
      # The recorded size caps the read, and size and digest must both match.
      expect { storage.quarantine_reader(upload.new(quarantine_key, 4, checksum)).download(quarantine_key) }
        .to raise_error(described_class::ObjectTooLarge)
      expect { storage.quarantine_reader(upload.new(quarantine_key, 6, checksum)).download(quarantine_key) }
        .to raise_error(described_class::ChecksumMismatch)
      expect { storage.quarantine_reader(upload.new(quarantine_key, 5, "0" * 64)).download(quarantine_key) }
        .to raise_error(described_class::ChecksumMismatch)

      expect { storage.promote!(quarantine_key, vault_key, content_type: "text/plain", checksum: "0" * 64, byte_size: 5) }
        .to raise_error(described_class::ChecksumMismatch)
      expect { storage.promote!(quarantine_key, vault_key, content_type: "text/plain", checksum: checksum, byte_size: 3) }
        .to raise_error(described_class::ObjectTooLarge)
      storage.promote!(quarantine_key, vault_key, content_type: "text/plain", checksum: checksum, byte_size: 5)
      expect(storage.read(vault_key, prefix: described_class::VAULT_PREFIX)).to eq("bytes")
    end
  end

  describe TaxDocumentScanner do
    it "refuses the no-op scanner, or any scanner that doesn't start files pending, outside the test environment" do
      TaxDocumentScanner.allow_noop = false
      TaxDocumentScanner.adapter = nil
      expect(ClientDocumentScanner.adapter).to be_a(ClientDocumentScanner::Noop)
      expect(TaxDocumentScanner.readiness_failure).to eq(TaxDocumentScanner::REFUSAL)
      expect { TaxDocumentScanner.ensure_ready! }.to raise_error(TaxDocumentScanner::Unavailable)

      TaxDocumentScanner.adapter = Class.new { def initial_status = "not_scanned" }.new
      expect(TaxDocumentScanner.readiness_failure).to eq(TaxDocumentScanner::REFUSAL)
      TaxDocumentScanner.adapter = real_scanner
      expect(TaxDocumentScanner.readiness_failure).to be_nil
    end

    it "configures GuardDuty or ClamAV from UPLOAD_SCANNER for Tax only, keeping Payroll Noop untouched and failing closed when invalid" do
      TaxDocumentScanner.allow_noop = false
      guardduty_env = {
        "UPLOAD_SCANNER" => "guardduty",
        "UPLOAD_SCAN_BUCKET" => "tax-scan-bucket",
        "UPLOAD_SCAN_REGION" => "ap-southeast-1",
        "UPLOAD_SCAN_ACCESS_KEY_ID" => "scan-key",
        "UPLOAD_SCAN_SECRET_ACCESS_KEY" => "scan-secret"
      }
      TaxDocumentScanner.configure_from_env!(env: guardduty_env)
      expect(TaxDocumentScanner.adapter).to be_a(ClientDocumentScanner::GuardDutyAdapter)
      expect(ClientDocumentScanner.adapter).to be_a(ClientDocumentScanner::Noop)
      expect(TaxDocumentScanner.readiness_failure(env: guardduty_env)).to be_nil

      clamav_env = { "UPLOAD_SCANNER" => "clamav", "UPLOAD_SCAN_CLAMAV_HOST" => "clamav.internal" }
      TaxDocumentScanner.configure_from_env!(env: clamav_env)
      expect(TaxDocumentScanner.adapter).to be_a(ClientDocumentScanner::ClamAvAdapter)
      expect(ClientDocumentScanner.adapter).to be_a(ClientDocumentScanner::Noop)
      expect(TaxDocumentScanner.readiness_failure(env: clamav_env)).to be_nil

      invalid_env = { "UPLOAD_SCANNER" => "guardduty" }
      TaxDocumentScanner.configure_from_env!(env: invalid_env)
      expect(TaxDocumentScanner.adapter).to be_nil
      expect(TaxDocumentScanner.readiness_failure(env: invalid_env)).to include("UPLOAD_SCAN_BUCKET")

      unknown_env = { "UPLOAD_SCANNER" => "mystery" }
      TaxDocumentScanner.configure_from_env!(env: unknown_env)
      expect(TaxDocumentScanner.adapter).to be_nil
      expect(TaxDocumentScanner.readiness_failure(env: unknown_env)).to include("Unknown UPLOAD_SCANNER")
    end

    it "never turns an unknown scanner result into clean" do
      TaxDocumentScanner.adapter = Class.new do
        def initial_status = "pending"
        def scan(document:, storage:) = "looks fine"
      end.new
      expect(TaxDocumentScanner.scan(instance_double(TaxReturnDocument), storage: TaxDocumentStorage.new)).to eq("error")
    end
  end

  describe "Tax Practice switch readiness" do
    let(:memo) { { isolated_runtime: nil, org_admin_mfa: :enrolled } }

    def check(key, org: organization, readiness_memo: memo)
      OrganizationModuleSwitchService.evaluate_readiness(org, OrganizationModuleSwitch::TAX_PRACTICE_WORKSPACE_KEY, readiness_memo)
        .find { |readiness| readiness.key == key }
    end

    it "blocks turning on Tax Practice on a live organization without a real scanner or Tax storage, and leaves Payroll switches alone" do
      expect(check("tax_malware_scanner_ready").status).to eq("passed")
      expect(check("tax_document_storage_ready").status).to eq("passed")

      TaxDocumentScanner.allow_noop = false
      expect(check("tax_malware_scanner_ready")).to have_attributes(status: "failed", blocking?: true)
      allow(TaxDocumentStorage).to receive(:configuration_failure).and_return("missing")
      expect(check("tax_document_storage_ready")).to have_attributes(status: "failed", blocking?: true)

      firm_ops = OrganizationModuleSwitchService.evaluate_readiness(organization, OrganizationModuleSwitch::FIRM_OPS_KEY, memo)
      expect(firm_ops.map(&:key)).not_to include("tax_malware_scanner_ready", "tax_document_storage_ready")
    end

    it "exempts immutable demo organizations from scanner and storage switch readiness with paused-upload detail while keeping isolation and MFA blocking" do
      demo_org = create(:organization, demo: true)
      TaxDocumentScanner.allow_noop = false
      allow(TaxDocumentStorage).to receive(:configuration_failure).and_return("missing")

      expect(check("tax_malware_scanner_ready", org: demo_org)).to have_attributes(
        status: "passed",
        blocking?: false,
        detail: a_string_including("Demo organizations", "uploads stay paused")
      )
      expect(check("tax_document_storage_ready", org: demo_org)).to have_attributes(
        status: "passed",
        blocking?: false,
        detail: a_string_including("Demo organizations", "uploads stay paused")
      )

      failing_memo = { isolated_runtime: RuntimeError.new("no"), org_admin_mfa: :not_enrolled }
      expect(check("tax_isolation_ready", org: demo_org, readiness_memo: failing_memo)).to have_attributes(status: "failed", blocking?: true)
      expect(check("org_admin_mfa_enrolled", org: demo_org, readiness_memo: failing_memo)).to have_attributes(status: "failed", blocking?: true)

      # When a real scanner and storage are configured on a demo org, report the live-ready wording.
      TaxDocumentScanner.adapter = real_scanner
      allow(TaxDocumentStorage).to receive(:configuration_failure).and_return(nil)
      expect(check("tax_malware_scanner_ready", org: demo_org).detail).to include("scanned for malware")
      expect(check("tax_document_storage_ready", org: demo_org).detail).to include("private storage and quarantine")
    end
  end

  describe TaxDocumentBackupService do
    let(:staff) { create(:user, organization: organization, company: nil, role: :tax_only) }
    let(:backup_env) do
      { "TAX_BACKUP_S3_BUCKET" => "tax-backup-us", "TAX_BACKUP_S3_REGION" => "us-east-1", "TAX_BACKUP_S3_ACCESS_KEY_ID" => "b",
        "TAX_BACKUP_S3_SECRET_ACCESS_KEY" => "s" }
    end
    let(:backed_up) { {} }
    let(:backup_client) do
      instance_double(Aws::S3::Client).tap do |client|
        allow(client).to receive(:head_object) do |bucket:, key:|
          raise Aws::S3::Errors::NotFound.new(nil, "Not Found") unless backed_up.key?(key)

          Struct.new(:metadata).new(backed_up.fetch(key))
        end
        allow(client).to receive(:put_object) do |bucket:, key:, body:, content_type:, metadata:|
          expect(bucket).to eq("tax-backup-us")
          expect(body.read).to start_with("file")
          backed_up[key] = metadata
        end
      end
    end

    # Five clean vault files, a pending one in quarantine and a deleted one.
    def seed!
      storage = TaxDocumentStorage.new
      tax_return = TenantScope.with_tax_staff(organization.id) do
        client = TaxClient.create!(organization: organization, first_name: "Avery", last_name: "Sample")
        TaxReturn.create!(organization: organization, tax_client: client, tax_year: 2026)
      end
      7.times.map do |index|
        bytes = "file #{index}"
        key = ->(prefix) { TaxDocumentStorage.key_for(prefix, organization_id: organization.id, tax_return_id: tax_return.id, filename: "f.pdf") }
        document = TenantScope.with_tax_staff(organization.id) do
          TaxReturnDocument.create!(organization: organization, tax_return: tax_return, tax_client_id: tax_return.tax_client_id,
            filename: "f.pdf", content_type: "application/pdf", byte_size: bytes.bytesize, scan_status: "pending",
            checksum_sha256: Digest::SHA256.hexdigest(bytes), quarantine_key: key.call(TaxDocumentStorage::QUARANTINE_PREFIX),
            uploaded_by: staff)
        end
        next document if index == 5

        vault_key = key.call(TaxDocumentStorage::VAULT_PREFIX)
        storage.send(:write, vault_key, StringIO.new(bytes), prefix: TaxDocumentStorage::VAULT_PREFIX,
          content_type: "application/pdf", checksum: document.checksum_sha256)
        TenantScope.as_tax_system(reason: "Settle a spec Tax document", actor: "spec") do
          attributes = { scan_status: "clean", scanned_at: Time.current, storage_key: vault_key, quarantine_key: nil }
          attributes[:deleted_at] = Time.current if index == 6
          TaxReturnDocument.where(id: document.id).update_all(attributes)
        end
        document
      end
    end

    it "copies only clean vault files, in keyset batches that resume from last_id, never with OFFSET" do
      documents = seed!
      clean = documents.first(5)
      queries = []
      subscription = ActiveSupport::Notifications.subscribe("sql.active_record") do |*, payload|
        queries << payload[:sql] if payload[:sql].include?(%(FROM "tax_return_documents"))
      end

      first = described_class.new(env: backup_env, backup_client: backup_client, batch_size: 2, max_objects: 3).call
      expect(first).to have_attributes(status: "partial", reason: "max_objects_reached", copied_count: 3, last_id: clean[2].id,
        truncated: true)
      second = described_class.new(env: backup_env, backup_client: backup_client, batch_size: 2).call(after_id: first.last_id)
      expect(second).to have_attributes(status: "succeeded", copied_count: 2, last_id: clean[4].id)
      again = described_class.new(env: backup_env, backup_client: backup_client, batch_size: 2).call
      expect(again).to have_attributes(status: "succeeded", copied_count: 0, skipped_count: 5)
      ActiveSupport::Notifications.unsubscribe(subscription)

      expect(backed_up.keys).to all(start_with("tax_vault/org/#{organization.id}/"))
      expect(backed_up.size).to eq(5)
      expect(backed_up.values).to match_array(clean.map { |document| { "sha256" => document.checksum_sha256 } })
      expect(queries).not_to be_empty
      expect(queries).to all(match(/"tax_return_documents"\."id" > \d+/).and(match(/LIMIT/)))
      expect(queries.join).not_to match(/OFFSET/i)
    end

    it "skips without a dedicated backup target, and refuses sharing a Tax or Payroll bucket" do
      expect(described_class.new(env: {}).call).to have_attributes(status: "skipped", reason: "unconfigured")
      expect(described_class.configuration_failure(env: backup_env.merge("TAX_DOCUMENTS_BUCKET" => "tax-backup-us")))
        .to eq("Tax document backup must use its own bucket")
      expect(described_class.configuration_failure(env: backup_env.merge("BACKUP_S3_BUCKET" => "tax-backup-us")))
        .to eq("Tax document backup must use its own bucket")
      expect(described_class.configuration_failure(env: backup_env.merge("UPLOAD_SCAN_BUCKET" => "tax-backup-us")))
        .to eq("Tax document backup must use its own bucket")
      expect(described_class.new(env: backup_env.merge("DEPLOYMENT_ENV" => "staging")).call)
        .to have_attributes(status: "skipped", reason: "contained_environment")
    end
  end
end
