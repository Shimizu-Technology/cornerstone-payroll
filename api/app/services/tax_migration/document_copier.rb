# frozen_string_literal: true

require "digest"
require "tempfile"

module TaxMigration
  # Copies one legacy document file into the Tax quarantine (#994), streamed
  # in chunks and refused past 50 MB, then reads the stored object back and
  # checks its size and SHA-256 against the bytes it read from the source.
  #
  # The file lands in quarantine pending its malware scan, like any upload:
  # ScanTaxReturnDocumentJob moves it into the vault only once it scans clean
  # (re-checking the SHA-256 again), so a historical file is never served
  # unscanned or unverified.
  #
  # The key's token is derived from the legacy document ID, so a rerun after
  # a crash between the copy and the row insert finds its own object and
  # reuses it only if it is byte-for-byte the same.
  class DocumentCopier
    MAX_BYTES = TaxReturnDocument::MAX_BYTES
    Copy = Data.define(:key, :byte_size, :checksum_sha256)

    def self.token(legacy_document_id)
      "legacy-#{Integer(legacy_document_id)}"
    end

    def initialize(objects:, storage:)
      @objects = objects
      @storage = storage
    end

    def copy!(legacy_key:, destination_key:, content_type:)
      expected = @objects.byte_size(legacy_key)
      raise DocumentVerificationFailed, "Legacy document object is missing" if expected.nil?
      raise DocumentVerificationFailed, "Legacy document is larger than 50 MB" if expected > MAX_BYTES
      raise DocumentVerificationFailed, "Legacy document is empty" unless expected.positive?

      Tempfile.create([ "tax-migration-", ".bin" ], binmode: true) do |file|
        byte_size, checksum = stream(legacy_key, file)
        raise DocumentVerificationFailed, "Legacy document size changed while it was read" unless byte_size == expected

        if @storage.exists?(destination_key, prefix: TaxDocumentStorage::QUARANTINE_PREFIX)
          verify!(destination_key, byte_size, checksum, reused: true)
        else
          file.rewind
          @storage.put_quarantine(destination_key, file, content_type: content_type, checksum: checksum)
          verify!(destination_key, byte_size, checksum, reused: false)
        end
        Copy.new(destination_key, byte_size, checksum)
      end
    end

    # The SHA-256 of a legacy object, streamed; used by the parity check.
    def self.source_sha256(objects, key)
      digest = Digest::SHA256.new
      objects.each_chunk(key) { |chunk| digest.update(chunk) }
      digest.hexdigest
    end

    private

    def stream(legacy_key, file)
      digest = Digest::SHA256.new
      written = 0
      @objects.each_chunk(legacy_key) do |chunk|
        written += chunk.bytesize
        raise DocumentVerificationFailed, "Legacy document is larger than 50 MB" if written > MAX_BYTES

        digest.update(chunk)
        file.write(chunk)
      end
      file.flush
      [ written, digest.hexdigest ]
    end

    def verify!(key, byte_size, checksum, reused:)
      stored = begin
        @storage.with_tempfile(key, prefix: TaxDocumentStorage::QUARANTINE_PREFIX, max_bytes: byte_size) do |file|
          [ file.size, TaxDocumentStorage.sha256_io(file) ]
        end
      rescue TaxDocumentStorage::ObjectTooLarge
        nil
      end
      return if stored == [ byte_size, checksum ]

      # A partial object this run wrote is removed; an earlier run's
      # mismatched object is left for an operator to inspect.
      @storage.delete(key) unless reused
      raise DocumentVerificationFailed, "Stored document doesn't match the legacy file's size and SHA-256"
    end
  end
end
