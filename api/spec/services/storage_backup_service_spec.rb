# frozen_string_literal: true

require "rails_helper"
require "stringio"

RSpec.describe StorageBackupService do
  let(:s3_object) { Struct.new(:key, :size, :etag, keyword_init: true) }
  let(:list_page) { Struct.new(:contents, :is_truncated, :next_continuation_token, keyword_init: true) }
  let(:get_response) { Struct.new(:content_type, :body, keyword_init: true) }
  let(:head_response) { Struct.new(:content_length, :metadata, keyword_init: true) }

  let(:base_env) do
    {
      "DEPLOYMENT_ENV" => "production",
      "R2_BUCKET_NAME" => "primary-payroll-bucket",
      "R2_ACCESS_KEY_ID" => "primary-key",
      "R2_SECRET_ACCESS_KEY" => "primary-secret",
      "R2_ENDPOINT" => "https://primary.r2.example.test",
      "BACKUP_S3_BUCKET" => "backup-payroll-bucket",
      "BACKUP_S3_REGION" => "ap-southeast-1",
      "BACKUP_S3_ACCESS_KEY_ID" => "backup-key",
      "BACKUP_S3_SECRET_ACCESS_KEY" => "backup-secret"
    }
  end

  def make_in_memory_clients(primary_store:, backup_store:)
    primary_client = instance_double(Aws::S3::Client)
    backup_client = instance_double(Aws::S3::Client)

    allow(primary_client).to receive(:list_objects_v2) do |bucket:, continuation_token: nil|
      expect(bucket).to eq("primary-payroll-bucket")
      contents = primary_store.map do |key, entry|
        s3_object.new(key: key, size: entry[:data].bytesize, etag: entry[:etag])
      end
      list_page.new(contents: contents, is_truncated: false, next_continuation_token: nil)
    end

    allow(primary_client).to receive(:get_object) do |bucket:, key:, if_match: nil, &block|
      expect(bucket).to eq("primary-payroll-bucket")
      entry = primary_store.fetch(key)
      expect(if_match).to eq(entry[:etag])
      if block
        entry[:data].bytes.each_slice(4) { |slice| block.call(slice.pack("C*")) }
        get_response.new(content_type: entry[:content_type] || "application/pdf", body: nil)
      else
        get_response.new(content_type: entry[:content_type] || "application/pdf", body: StringIO.new(entry[:data]))
      end
    end

    allow(backup_client).to receive(:list_objects_v2) do |bucket:, continuation_token: nil|
      expect(bucket).to eq("backup-payroll-bucket")
      contents = backup_store.map do |key, entry|
        s3_object.new(key: key, size: entry[:data].bytesize, etag: entry[:etag])
      end
      list_page.new(contents: contents, is_truncated: false, next_continuation_token: nil)
    end

    allow(backup_client).to receive(:put_object) do |bucket:, key:, body:, content_type: nil, metadata: nil|
      expect(bucket).to eq("backup-payroll-bucket")
      expect(body).to respond_to(:read)
      expect(body).to be_a(File)
      data = body.read
      backup_store[key] = {
        data: data,
        etag: %("#{Digest::MD5.hexdigest(data)}"),
        content_type: content_type,
        metadata: metadata || {}
      }
      Struct.new(:etag).new(backup_store[key][:etag])
    end

    allow(backup_client).to receive(:head_object) do |bucket:, key:|
      expect(bucket).to eq("backup-payroll-bucket")
      entry = backup_store[key]
      raise Aws::S3::Errors::NotFound.new(nil, "Not Found") unless entry

      head_response.new(content_length: entry[:data].bytesize, metadata: entry[:metadata] || {})
    end

    [ primary_client, backup_client ]
  end

  describe "unconfigured no-op" do
    %w[BACKUP_S3_BUCKET BACKUP_S3_REGION BACKUP_S3_ACCESS_KEY_ID BACKUP_S3_SECRET_ACCESS_KEY R2_ACCESS_KEY_ID].each do |missing_var|
      it "logs once and exits cleanly when #{missing_var} is missing" do
        primary_client = instance_double(Aws::S3::Client)
        backup_client = instance_double(Aws::S3::Client)
        expect(primary_client).not_to receive(:list_objects_v2)
        expect(backup_client).not_to receive(:list_objects_v2)
        expect(PayrollTelemetry).to receive(:log).with(
          :info,
          "storage_backup.skipped",
          hash_including(reason: "unconfigured", missing: array_including(missing_var))
        ).once

        result = nil
        expect do
          result = described_class.new(
            env: base_env.except(missing_var),
            primary_client: primary_client,
            backup_client: backup_client
          ).call
        end.not_to change(StorageBackupRun, :count)

        expect(result.status).to eq("skipped")
        expect(result.reason).to eq("unconfigured")
      end
    end
  end

  describe "S3 backup client construction" do
    it "omits custom endpoint and force_path_style when BACKUP_S3_ENDPOINT is unset (AWS S3)" do
      service = described_class.new(env: base_env)

      expect(Aws::S3::Client).to receive(:new).with(
        access_key_id: "backup-key",
        secret_access_key: "backup-secret",
        region: "ap-southeast-1"
      ).and_return(instance_double(Aws::S3::Client))

      service.send(:backup_client)
    end

    it "passes endpoint and force_path_style when BACKUP_S3_ENDPOINT is set" do
      env = base_env.merge("BACKUP_S3_ENDPOINT" => "https://s3-compat.example.test")
      service = described_class.new(env: env)

      expect(Aws::S3::Client).to receive(:new).with(
        access_key_id: "backup-key",
        secret_access_key: "backup-secret",
        region: "ap-southeast-1",
        endpoint: "https://s3-compat.example.test",
        force_path_style: true
      ).and_return(instance_double(Aws::S3::Client))

      service.send(:backup_client)
    end
  end

  describe "staging and local containment" do
    %w[staging local].each do |deployment_env|
      it "skips with zero S3 calls when DEPLOYMENT_ENV=#{deployment_env}" do
        primary_client = instance_double(Aws::S3::Client)
        backup_client = instance_double(Aws::S3::Client)
        expect(primary_client).not_to receive(:list_objects_v2)
        expect(backup_client).not_to receive(:list_objects_v2)
        expect(PayrollTelemetry).to receive(:log).with(
          :info,
          "storage_backup.skipped",
          reason: "contained_environment",
          deployment_env: deployment_env
        ).once

        result = described_class.new(
          env: base_env.merge("DEPLOYMENT_ENV" => deployment_env),
          primary_client: primary_client,
          backup_client: backup_client
        ).call

        expect(result.status).to eq("skipped")
        expect(result.reason).to eq("contained_environment")
      end
    end

    it "validates StagingOutboundPolicy when staging opt-in is explicitly enabled" do
      env = base_env.merge(
        "DEPLOYMENT_ENV" => "staging",
        "BACKUP_S3_ALLOW_NON_PRODUCTION" => "true"
      )
      expect do
        described_class.new(env: env).call
      end.to raise_error(StagingOutboundPolicy::ConfigurationError, /STAGING_STORAGE_BUCKET/)
    end
  end

  describe "same-bucket protection" do
    it "refuses to run if backup bucket and custom endpoint match primary" do
      primary_client = instance_double(Aws::S3::Client)
      backup_client = instance_double(Aws::S3::Client)
      expect(primary_client).not_to receive(:list_objects_v2)
      expect(backup_client).not_to receive(:put_object)

      env = base_env.merge(
        "BACKUP_S3_BUCKET" => "primary-payroll-bucket",
        "BACKUP_S3_ENDPOINT" => "https://primary.r2.example.test/"
      )

      result = described_class.new(env: env, primary_client: primary_client, backup_client: backup_client).call

      expect(result.status).to eq("failed")
      expect(result.reason).to eq("same_bucket_refused")
      expect(StorageBackupRun.last.status).to eq("failed")
      expect(StorageBackupRun.last.reason).to eq("same_bucket_refused")
    end
  end

  describe "copying, idempotency, immutability, and streaming" do
    let(:unchanged_bytes) { "unchanged-pdf-bytes" }
    let(:changed_old_bytes) { "old-version" }
    let(:changed_new_bytes) { "new-version-updated" }
    let(:missing_bytes) { "brand-new-document-stream" }
    let(:backup_only_bytes) { "deleted-from-primary-but-retained" }

    let(:primary_store) do
      {
        "docs/unchanged.pdf" => { data: unchanged_bytes, etag: %("#{Digest::MD5.hexdigest(unchanged_bytes)}") },
        "docs/changed.pdf" => { data: changed_new_bytes, etag: %("#{Digest::MD5.hexdigest(changed_new_bytes)}") },
        "docs/missing.pdf" => { data: missing_bytes, etag: %("#{Digest::MD5.hexdigest(missing_bytes)}") }
      }
    end

    let(:backup_store) do
      {
        "docs/unchanged.pdf" => { data: unchanged_bytes, etag: %("#{Digest::MD5.hexdigest(unchanged_bytes)}") },
        "docs/changed.pdf" => { data: changed_old_bytes, etag: %("#{Digest::MD5.hexdigest(changed_old_bytes)}") },
        "docs/only-in-backup.pdf" => { data: backup_only_bytes, etag: %("#{Digest::MD5.hexdigest(backup_only_bytes)}") }
      }
    end

    it "copies only missing or changed objects, never deletes from backup, never writes to primary, and is idempotent on re-run" do
      primary_client, backup_client = make_in_memory_clients(primary_store: primary_store, backup_store: backup_store)

      expect(primary_client).not_to receive(:put_object)
      expect(primary_client).not_to receive(:delete_object)
      expect(primary_client).not_to receive(:delete_objects)
      expect(primary_client).not_to receive(:copy_object)
      expect(backup_client).not_to receive(:delete_object)
      expect(backup_client).not_to receive(:delete_objects)

      first_run = described_class.new(env: base_env, primary_client: primary_client, backup_client: backup_client).call

      expect(first_run.status).to eq("succeeded")
      expect(first_run.scanned_count).to eq(3)
      expect(first_run.copied_count).to eq(2)
      expect(first_run.skipped_count).to eq(1)
      expect(first_run.failed_count).to eq(0)
      expect(first_run.bytes_copied).to eq(changed_new_bytes.bytesize + missing_bytes.bytesize)
      expect(first_run.truncated).to be(false)

      expect(backup_store["docs/missing.pdf"][:data]).to eq(missing_bytes)
      expect(backup_store["docs/changed.pdf"][:data]).to eq(changed_new_bytes)
      expect(backup_store["docs/only-in-backup.pdf"][:data]).to eq(backup_only_bytes)

      record = StorageBackupRun.find(first_run.run_id)
      expect(record).to have_attributes(
        status: "succeeded",
        source_bucket: "primary-payroll-bucket",
        backup_bucket: "backup-payroll-bucket",
        scanned_count: 3,
        copied_count: 2,
        skipped_count: 1,
        failed_count: 0,
        bytes_copied: changed_new_bytes.bytesize + missing_bytes.bytesize,
        truncated: false
      )
      expect(StorageBackupRun.last_good).to eq(record)

      # Re-run must be idempotent: zero objects copied, all skipped.
      expect(backup_client).not_to receive(:put_object)
      second_run = described_class.new(env: base_env, primary_client: primary_client, backup_client: backup_client).call

      expect(second_run.status).to eq("succeeded")
      expect(second_run.scanned_count).to eq(3)
      expect(second_run.copied_count).to eq(0)
      expect(second_run.skipped_count).to eq(3)
      expect(second_run.bytes_copied).to eq(0)
    end

    it "skips multipart objects already backed up with matching source-etag metadata" do
      multipart_bytes = "multipart-payload-content"
      primary = { "docs/large.pdf" => { data: multipart_bytes, etag: '"abc123def456-2"' } }
      backup = {}
      primary_client, backup_client = make_in_memory_clients(primary_store: primary, backup_store: backup)

      first = described_class.new(env: base_env, primary_client: primary_client, backup_client: backup_client).call
      expect(first.copied_count).to eq(1)
      expect(backup["docs/large.pdf"][:metadata]).to eq("source-etag" => "abc123def456-2")

      expect(backup_client).not_to receive(:put_object)
      second = described_class.new(env: base_env, primary_client: primary_client, backup_client: backup_client).call
      expect(second.copied_count).to eq(0)
      expect(second.skipped_count).to eq(1)
    end
  end

  describe "bounds and DB connection release" do
    it "stops cleanly at max_objects and resumes remaining objects on the next run" do
      primary = {
        "docs/a.pdf" => { data: "aaa", etag: %("#{Digest::MD5.hexdigest('aaa')}") },
        "docs/b.pdf" => { data: "bbb", etag: %("#{Digest::MD5.hexdigest('bbb')}") },
        "docs/c.pdf" => { data: "ccc", etag: %("#{Digest::MD5.hexdigest('ccc')}") }
      }
      backup = {}
      primary_client, backup_client = make_in_memory_clients(primary_store: primary, backup_store: backup)

      first = described_class.new(
        env: base_env,
        primary_client: primary_client,
        backup_client: backup_client,
        max_objects: 2
      ).call

      expect(first.status).to eq("partial")
      expect(first.reason).to eq("max_objects_reached")
      expect(first.truncated).to be(true)
      expect(first.copied_count).to eq(2)
      expect(StorageBackupRun.last_good).to be_nil

      second = described_class.new(
        env: base_env,
        primary_client: primary_client,
        backup_client: backup_client,
        max_objects: 2
      ).call

      expect(second.status).to eq("succeeded")
      expect(second.truncated).to be(false)
      expect(second.copied_count).to eq(1)
      expect(second.skipped_count).to eq(2)
      expect(StorageBackupRun.last_good.id).to eq(second.run_id)
    end

    it "releases any idle ActiveRecord connection before starting S3 I/O" do
      primary_client, backup_client = make_in_memory_clients(primary_store: {}, backup_store: {})
      pool = ActiveRecord::Base.connection_pool
      fake_conn = double(open_transactions: 0)

      allow(pool).to receive(:active_connection).and_return(fake_conn)
      expect(pool).to receive(:release_connection).ordered
      expect(backup_client).to receive(:list_objects_v2).ordered.and_return(
        list_page.new(contents: [], is_truncated: false, next_continuation_token: nil)
      )

      result = described_class.new(env: base_env, primary_client: primary_client, backup_client: backup_client).call
      expect(result.status).to eq("succeeded")
    end

    it "continues backing up remaining objects and scrubs errors when one object fails" do
      primary = {
        "docs/bad.pdf" => { data: "bad", etag: %("#{Digest::MD5.hexdigest('bad')}") },
        "docs/good.pdf" => { data: "good", etag: %("#{Digest::MD5.hexdigest('good')}") }
      }
      backup = {}
      primary_client, backup_client = make_in_memory_clients(primary_store: primary, backup_store: backup)

      allow(primary_client).to receive(:get_object).with(bucket: "primary-payroll-bucket", key: "docs/bad.pdf", if_match: primary["docs/bad.pdf"][:etag])
        .and_raise(StandardError, "failed for jane@example.test SSN 123-45-6789")

      result = described_class.new(env: base_env, primary_client: primary_client, backup_client: backup_client).call

      expect(result.status).to eq("failed")
      expect(result.copied_count).to eq(1)
      expect(result.failed_count).to eq(1)
      expect(result.error_summary).to include("[REDACTED_EMAIL]", "[REDACTED_SSN]")
      expect(result.error_summary).not_to include("jane@example.test", "123-45-6789")
      expect(backup["docs/good.pdf"][:data]).to eq("good")
    end

    it "applies the byte budget to the first object too" do
      primary = { "docs/eleven.pdf" => { data: "eleven-byte", etag: %("#{Digest::MD5.hexdigest('eleven-byte')}") } }
      backup = {}
      primary_client, backup_client = make_in_memory_clients(primary_store: primary, backup_store: backup)

      result = described_class.new(env: base_env, primary_client: primary_client, backup_client: backup_client, max_bytes: 10, max_object_bytes: 100).call

      expect(result.copied_count).to eq(0)
      expect(result.status).to eq("partial")
      expect(backup).to be_empty
    end

    it "copies an object that exactly fits the remaining byte budget" do
      primary = { "docs/ten.pdf" => { data: "ten-bytes!", etag: %("#{Digest::MD5.hexdigest('ten-bytes!')}") } }
      backup = {}
      primary_client, backup_client = make_in_memory_clients(primary_store: primary, backup_store: backup)

      result = described_class.new(env: base_env, primary_client: primary_client, backup_client: backup_client, max_bytes: 10, max_object_bytes: 100).call

      expect(result.copied_count).to eq(1)
      expect(backup["docs/ten.pdf"][:data]).to eq("ten-bytes!")
    end
  end

  describe "Tax Documents Vault keys (#973)" do
    it "never copies quarantined or vault Tax files, even from a misconfigured shared bucket" do
      primary_store = {
        "paystubs/stub.pdf" => { data: "paystub", etag: %("#{Digest::MD5.hexdigest('paystub')}") },
        "tax_quarantine/org/1/tax_returns/2/a/upload.pdf" => { data: "unscanned", etag: %("q") },
        "tax_vault/org/1/tax_returns/2/b/w2.pdf" => { data: "clean", etag: %("v") }
      }
      backup_store = {}
      primary_client, backup_client = make_in_memory_clients(primary_store: primary_store, backup_store: backup_store)

      result = described_class.new(env: base_env, primary_client: primary_client, backup_client: backup_client).call

      expect(result).to have_attributes(status: "succeeded", scanned_count: 1, copied_count: 1)
      expect(backup_store.keys).to eq([ "paystubs/stub.pdf" ])
    end
  end
end
