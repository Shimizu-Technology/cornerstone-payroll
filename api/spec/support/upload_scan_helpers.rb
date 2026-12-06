# frozen_string_literal: true

# A scanner that starts uploads pending and returns a set result, for specs
# that turn scanner enforcement on. With require_stored, it refuses a key that
# names no object where R2StorageService would read it.
module UploadScanHelpers
  class FakeScanner
    attr_accessor :result, :require_stored
    attr_reader :scanned_keys

    def initialize(result: "clean")
      @result = result
      @scanned_keys = []
    end

    def initial_status = "pending"

    def scan(document:, storage:)
      keys = document.scan_storage_keys
      missing = keys.reject { |key| storage.exists?(key) } if require_stored
      raise ArgumentError, "No stored object for #{missing.join(', ')}" if missing.present?

      @scanned_keys.concat(keys)
      raise result if result.is_a?(Exception)

      result
    end

    def allowed?(document:, purpose:) = true
  end

  def enforce_upload_scans!(adapter = FakeScanner.new)
    allow(ClientDocumentScanner).to receive_messages(enforcement: true, adapter: adapter)
    adapter
  end
end
