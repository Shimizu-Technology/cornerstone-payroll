# frozen_string_literal: true

# A scanner that starts uploads pending and returns a set result, for specs
# that turn scanner enforcement on.
module UploadScanHelpers
  class FakeScanner
    attr_accessor :result
    attr_reader :scanned_keys

    def initialize(result: "clean")
      @result = result
      @scanned_keys = []
    end

    def initial_status = "pending"

    def scan(document:, storage:)
      @scanned_keys.concat(document.scan_storage_keys)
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
