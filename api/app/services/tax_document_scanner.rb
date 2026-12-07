# frozen_string_literal: true

# Fail-closed malware scanning for the Tax Documents Vault (#973).
#
# The adapter is Payroll's ClientDocumentScanner adapter unless one is set
# here, with the same interface: initial_status, scan(document:, storage:)
# returning a ClientDocument::SCAN_STATUSES value. Unlike Payroll's gates,
# Tax never treats a missing scanner as "usable":
#
# - Outside the test environment, the no-op scanner (or any adapter that
#   doesn't start files pending) makes readiness_failure non-nil, which
#   refuses turning on a Tax Practice switch, refuses a Tax upload (503) and
#   stops the scan job before it touches a file. A file is marked clean only
#   by a real scan result, never by default.
# - Only clean files are ever served (TaxReturnDocument#downloadable?):
#   not_scanned, pending, infected and error are all refused.
#
# Payroll boot never calls this, so Payroll keeps running unchanged while
# every organization's Tax Practice switches are off.
class TaxDocumentScanner
  class Unavailable < StandardError; end

  class_attribute :adapter, instance_writer: false
  # Specs may run the no-op scanner; every other environment refuses it.
  class_attribute :allow_noop, instance_writer: false, default: Rails.env.test?

  REFUSAL = "Tax document malware scanning isn't configured, so Tax documents can't be accepted."

  def self.current_adapter
    adapter || ClientDocumentScanner.adapter
  end

  def self.noop?(scanner = current_adapter)
    scanner.nil? || scanner.is_a?(ClientDocumentScanner::Noop) || scanner.initial_status.to_s != "pending"
  end

  # nil when Tax may accept and scan files, otherwise why not.
  def self.readiness_failure
    return nil if allow_noop
    return REFUSAL if noop?

    nil
  rescue StandardError
    REFUSAL
  end

  def self.ensure_ready!
    failure = readiness_failure
    raise Unavailable, failure if failure
  end

  # The adapter's verdict on the quarantined file, or "error" when it gives
  # anything other than a known status. The adapter reads only this
  # document's quarantined bytes, checked against its upload size and SHA-256.
  def self.scan(document, storage:)
    status = current_adapter.scan(document: document, storage: storage.quarantine_reader(document)).to_s
    ClientDocument::SCAN_STATUSES.include?(status) ? status : "error"
  end
end
