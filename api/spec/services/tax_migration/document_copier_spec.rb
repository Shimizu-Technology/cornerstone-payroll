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

    expect(copy).to have_attributes(key: key, byte_size: 50.megabytes, checksum_sha256: expected)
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
    expect(again.byte_size).to eq(10)

    expect { copier("legacy" => "different!").copy!(legacy_key: "legacy", destination_key: key, content_type: "application/pdf") }
      .to raise_error(TaxMigration::DocumentVerificationFailed, /doesn't match/)
    expect(stored_files.size).to eq(1)
  end

  it "refuses a missing or empty legacy object" do
    expect { copier({}).copy!(legacy_key: "gone", destination_key: key, content_type: "application/pdf") }
      .to raise_error(TaxMigration::DocumentVerificationFailed, /missing/)
    expect { copier("empty" => "").copy!(legacy_key: "empty", destination_key: key, content_type: "application/pdf") }
      .to raise_error(TaxMigration::DocumentVerificationFailed, /empty/)
  end
end
