# frozen_string_literal: true

# Fail-closed malware scanning for the Tax Documents Vault (#973 / p2.06b).
#
# The adapter is configured from UPLOAD_SCANNER ("guardduty" or "clamav") for
# Tax Practice ONLY, leaving Payroll's ClientDocumentScanner.adapter untouched
# (Noop while UPLOAD_SCAN_ENFORCEMENT=false) so Tax gets fail-closed scanning
# without disrupting Payroll uploads.
#
# - Outside the test environment, the no-op scanner (or any adapter that
#   doesn't start files pending, or a misconfigured adapter) makes
#   readiness_failure non-nil, which refuses turning on a live Tax Practice
#   switch, refuses a Tax upload (503) and stops the scan job before it touches
#   a file. A file is marked clean only by a real scan result, never by default.
# - Only clean files are ever served (TaxReturnDocument#downloadable?):
#   not_scanned, pending, infected and error are all refused.
#
# Payroll boot never calls scan, so Payroll keeps running unchanged while
# UPLOAD_SCANNER is unset.
class TaxDocumentScanner
  class Unavailable < StandardError; end
  # Scrubbed operational/security alert classes reported via Rails.error.report
  # (routed through ErrorAlertSubscriber with table + ID + status only, zero PII).
  class InfectedDocumentAlert < StandardError; end
  class ScanErrorAlert < StandardError; end
  class StuckPendingAlert < StandardError; end

  ENGINES = %w[guardduty clamav].freeze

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

  def self.configured_engine(env: ENV)
    raw = env["UPLOAD_SCANNER"].to_s.strip.downcase
    return raw if ENGINES.include?(raw)

    nil
  end

  def self.configured_any?(env: ENV)
    raw = env["UPLOAD_SCANNER"].to_s.strip.downcase
    (raw.present? && raw != "noop") ||
      ClientDocumentScanner::GuardDutyAdapter.configured_any?(env: env) ||
      ClientDocumentScanner::ClamAvAdapter.configured_any?(env: env)
  end

  # Environment-based scanner configuration check (setting names only, never
  # values). Returns nil only when UPLOAD_SCANNER selects a supported engine
  # whose required settings pass validation.
  def self.configuration_failure(env: ENV)
    raw = env["UPLOAD_SCANNER"].to_s.strip.downcase
    case raw
    when "", "noop"
      if ClientDocumentScanner::GuardDutyAdapter.configured_any?(env: env) ||
          ClientDocumentScanner::ClamAvAdapter.configured_any?(env: env)
        return "Set UPLOAD_SCANNER=guardduty or UPLOAD_SCANNER=clamav to activate the configured scanner settings"
      end

      REFUSAL
    when "guardduty"
      ClientDocumentScanner::GuardDutyAdapter.configuration_failure(env: env)
    when "clamav"
      ClientDocumentScanner::ClamAvAdapter.configuration_failure(env: env)
    else
      "Unknown UPLOAD_SCANNER setting; expected guardduty, clamav, or noop"
    end
  end

  # Instantiates the configured Tax scanner adapter, or returns nil when unset
  # or invalid (so boot never crash-loops and uploads stay fail-closed).
  def self.build_adapter(env: ENV)
    return nil if configuration_failure(env: env).present?

    case configured_engine(env: env)
    when "guardduty" then ClientDocumentScanner::GuardDutyAdapter.new(env: env)
    when "clamav" then ClientDocumentScanner::ClamAvAdapter.new(env: env)
    end
  end

  def self.configure_from_env!(env: ENV)
    self.adapter = build_adapter(env: env)
  end

  # nil when Tax may accept and scan files, otherwise why not.
  def self.readiness_failure(env: ENV)
    return nil if allow_noop

    scanner = current_adapter
    if scanner.respond_to?(:configuration_failure)
      adapter_failure = scanner.configuration_failure
      return adapter_failure if adapter_failure.present?
    end
    return configuration_failure(env: env) || REFUSAL if noop?(scanner)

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
  def self.scan(document, storage:, force_upload: false)
    scanner = current_adapter
    kwargs = { document: document, storage: storage.quarantine_reader(document) }
    kwargs[:force_upload] = true if force_upload && accepts_keyword?(scanner, :force_upload)
    status = scanner.scan(**kwargs).to_s
    ClientDocument::SCAN_STATUSES.include?(status) ? status : "error"
  end

  # Best-effort cleanup of any transient remote scan object on terminal error.
  def self.cleanup(document)
    scanner = current_adapter
    return false unless scanner.respond_to?(:cleanup)

    scanner.cleanup(document)
  rescue StandardError
    false
  end

  def self.accepts_keyword?(scanner, name)
    params = scanner.method(:scan).parameters
    params.any? { |type, param_name| type == :keyrest || ((type == :key || type == :keyreq) && param_name == name) }
  rescue NameError
    false
  end
  private_class_method :accepts_keyword?
end
