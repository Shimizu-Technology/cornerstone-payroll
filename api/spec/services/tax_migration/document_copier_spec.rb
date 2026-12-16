# frozen_string_literal: true

require "rails_helper"

RSpec.describe TaxMigration::DocumentCopier do
  let(:storage_root) { Pathname(Dir.mktmpdir("tax-migration-copier")) }
  let(:storage) { TaxDocumentStorage.new }
  let(:key) { "tax_quarantine/org/1/tax_returns/2/legacy-3/file.pdf" }

  before { stub_const("TaxDocumentStorage::LOCAL_ROOT", storage_root) }
  after { FileUtils.rm_rf(storage_root) }

  def copier(objects)
    described_class.new(objects: TaxMigration::MemoryObjectSource.new(objects), storage: storage)
  end

  def stored_files
    Dir.glob(storage_root.join("**/*")).select { |path| File.file?(path) }
  end

  it "copies exactly 50 MB in chunks and verifies the stored SHA-256" do
    object = TaxMigrationFixture::GeneratedObject.new(seed: 7, byte_size: described_class::MAX_BYTES)
    expected = TaxMigration::DocumentCopier.source_sha256(TaxMigration::MemoryObjectSource.new("legacy" => object), "legacy")

    copy = copier("legacy" => object).copy!(legacy_key: "legacy", destination_key: key, content_type: "application/pdf")

    expect(copy).to have_attributes(key: key, byte_size: 50.megabytes, checksum_sha256: expected, reused: false)
    expect(storage.with_tempfile(key, prefix: TaxDocumentStorage::QUARANTINE_PREFIX, max_bytes: copy.byte_size) do |file|
      TaxDocumentStorage.sha256_io(file)
    end).to eq(expected)
  end

  it "refuses a file over 50 MB before storing anything" do
    object = TaxMigrationFixture::GeneratedObject.new(seed: 8, byte_size: described_class::MAX_BYTES + 1)

    expect { copier("legacy" => object).copy!(legacy_key: "legacy", destination_key: key, content_type: "application/pdf") }
      .to raise_error(TaxMigration::DocumentVerificationFailed, /larger than 50 MB/)
    expect(stored_files).to be_empty
  end

  it "refuses an object whose streamed size doesn't match its reported size" do
    lying = Class.new do
      def byte_size = 10
      def each_chunk = yield("short")
    end.new

    expect { copier("legacy" => lying).copy!(legacy_key: "legacy", destination_key: key, content_type: "application/pdf") }
      .to raise_error(TaxMigration::DocumentVerificationFailed, /size changed/)
    expect(stored_files).to be_empty
  end

  it "reuses its own identical object on a rerun and refuses a different one" do
    copier("legacy" => "same bytes").copy!(legacy_key: "legacy", destination_key: key, content_type: "application/pdf")
    again = copier("legacy" => "same bytes").copy!(legacy_key: "legacy", destination_key: key, content_type: "application/pdf")
    expect(again).to have_attributes(byte_size: 10, reused: true)

    expect { copier("legacy" => "different!").copy!(legacy_key: "legacy", destination_key: key, content_type: "application/pdf") }
      .to raise_error(TaxMigration::DocumentVerificationFailed, /doesn't match/)
    expect(stored_files.size).to eq(1)
  end

  it "removes an object it wrote that fails verification, and a failed removal never hides the failure" do
    allow(storage).to receive(:with_tempfile).and_return([ 10, "0" * 64 ])
    allow(storage).to receive(:delete).and_raise(TaxDocumentStorage::StorageError, "unavailable")
    allow(PayrollTelemetry).to receive(:log).and_call_original
    copier = described_class.new(objects: TaxMigration::MemoryObjectSource.new("legacy" => "same bytes"), storage: storage)

    expect { copier.copy!(legacy_key: "legacy", destination_key: key, content_type: "application/pdf") }
      .to raise_error(TaxMigration::DocumentVerificationFailed, /doesn't match/)
    expect(storage).to have_received(:delete).with(key)
    expect(PayrollTelemetry).to have_received(:log)
      .with(:warn, "tax_migration_quarantine_cleanup_failed", error_class: "TaxDocumentStorage::StorageError")
  end

  it "discards a new copy whose readback fails, and leaves a reused one alone" do
    allow(storage).to receive(:with_tempfile).and_raise(TaxDocumentStorage::StorageError, "Tax storage read failed")
    allow(storage).to receive(:delete).and_call_original

    expect { copier("legacy" => "same bytes").copy!(legacy_key: "legacy", destination_key: key, content_type: "application/pdf") }
      .to raise_error(TaxDocumentStorage::StorageError, "Tax storage read failed")
    expect(storage).to have_received(:delete).with(key)
    expect(stored_files).to be_empty

    allow(storage).to receive(:with_tempfile).and_call_original
    copier("legacy" => "same bytes").copy!(legacy_key: "legacy", destination_key: key, content_type: "application/pdf")
    allow(storage).to receive(:with_tempfile).and_raise(TaxDocumentStorage::StorageError, "Tax storage read failed")
    expect { copier("legacy" => "same bytes").copy!(legacy_key: "legacy", destination_key: key, content_type: "application/pdf") }
      .to raise_error(TaxDocumentStorage::StorageError)
    expect(stored_files.size).to eq(1)
  end

  it "never leaves a partial local file when a write fails midway" do
    allow(IO).to receive(:copy_stream).and_raise(IOError, "disk went away")

    expect { storage.put_quarantine(key, StringIO.new("bytes"), content_type: "application/pdf", checksum: "a" * 64) }
      .to raise_error(IOError)
    expect(stored_files).to be_empty

    allow(IO).to receive(:copy_stream).and_call_original
    expect(storage.put_quarantine(key, StringIO.new("bytes"), content_type: "application/pdf", checksum: "a" * 64)).to eq(key)
  end

  it "refuses a missing or empty legacy object" do
    expect { copier({}).copy!(legacy_key: "gone", destination_key: key, content_type: "application/pdf") }
      .to raise_error(TaxMigration::DocumentVerificationFailed, /missing/)
    expect { copier("empty" => "").copy!(legacy_key: "empty", destination_key: key, content_type: "application/pdf") }
      .to raise_error(TaxMigration::DocumentVerificationFailed, /empty/)
  end
end
