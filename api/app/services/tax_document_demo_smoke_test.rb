# frozen_string_literal: true

require "digest"
require "net/http"
require "stringio"
require "uri"

# End-to-end operational smoke test for Tax document storage, malware scanning,
# vault promotion, presigned download, and cleanup (p4.01).
#
# HARD SAFETY GUARD: Refuses to run on any organization unless org.demo? == true.
# Never prints secrets, access keys, or presigned URLs.
class TaxDocumentDemoSmokeTest
  DEFAULT_TIMEOUT_SECONDS = 90
  DEFAULT_POLL_INTERVAL_SECONDS = 3
  SYNTHETIC_PDF = "%PDF-1.4\n1 0 obj<<>>endobj\ntrailer<<>>\n%%EOF\n"
  CLIENT_FIRST_NAME = "Automated"
  CLIENT_LAST_NAME = "Smoke Test"
  TAX_YEAR = 2025
  FILENAME = "smoke-test-clean.pdf"

  def initialize(
    organization_id:,
    timeout_seconds: DEFAULT_TIMEOUT_SECONDS,
    poll_interval_seconds: DEFAULT_POLL_INTERVAL_SECONDS,
    storage_factory: -> { TaxDocumentStorage.new },
    http_get: nil,
    sleeper: ->(seconds) { sleep(seconds) },
    clock: -> { Process.clock_gettime(Process::CLOCK_MONOTONIC) },
    check_readiness: true
  )
    @raw_organization_id = organization_id
    @timeout_seconds = Integer(timeout_seconds).clamp(1, 600)
    @poll_interval_seconds = Float(poll_interval_seconds).clamp(0.0, 30.0)
    @storage_factory = storage_factory
    @http_get = http_get || method(:default_http_get)
    @sleeper = sleeper
    @clock = clock
    @check_readiness = check_readiness
  end

  def call
    org_id = parse_organization_id(@raw_organization_id)
    return failure_payload("ORGANIZATION_ID must be a positive integer") unless org_id

    organization = TenantScope.as_system(reason: "Verify demo organization guard for Tax document storage smoke test") do
      Organization.find_by(id: org_id)
    end
    unless organization&.demo?
      return failure_payload(
        "Refused: organization #{org_id} must exist and have demo=true",
        organization_id: org_id
      )
    end

    if @check_readiness
      readiness_error = check_stack_readiness
      return failure_payload(readiness_error, organization_id: organization.id) if readiness_error
    end

    storage = @storage_factory.call
    checksum = Digest::SHA256.hexdigest(SYNTHETIC_PDF)
    document = nil
    scanned = nil
    tracked_keys = []
    quarantine_signed_url_blocked = false
    payload = nil

    begin
      document, quarantine_key, quarantine_signed_url_blocked = create_quarantined_document!(
        organization: organization,
        storage: storage,
        checksum: checksum,
        tracked_keys: tracked_keys
      )
      if !quarantine_signed_url_blocked
        payload = failure_payload(
          "Quarantine key unexpectedly allowed signed_url generation",
          organization_id: organization.id,
          tax_return_document_id: document.id,
          quarantine_signed_url_blocked: false
        )
      else
        scanned = poll_until_settled(document_id: document.id, organization_id: organization.id)
        if !(scanned&.scan_status == TaxReturnDocument::DOWNLOADABLE_STATUS &&
            scanned.storage_key.present? && scanned.quarantine_key.nil?)
          payload = failure_payload(
            "Document did not reach clean vault state (scan_status=#{scanned&.scan_status || 'missing'})",
            organization_id: organization.id,
            tax_return_document_id: document.id,
            scan_status: scanned&.scan_status,
            quarantine_signed_url_blocked: true
          )
        else
          vault_present = storage.exists?(scanned.storage_key, prefix: TaxDocumentStorage::VAULT_PREFIX)
          quarantine_removed = !storage.exists?(quarantine_key, prefix: TaxDocumentStorage::QUARANTINE_PREFIX)
          url = storage.signed_url(
            scanned.storage_key,
            organization_id: organization.id,
            filename: scanned.filename,
            content_type: scanned.content_type
          )

          http_status, downloaded_bytes = fetch_vault_object(url, storage: storage, vault_key: scanned.storage_key)
          sha256_matched = downloaded_bytes.present? && Digest::SHA256.hexdigest(downloaded_bytes) == checksum

          passed = vault_present && quarantine_removed && http_status == 200 && sha256_matched
          payload = {
            event: "tax_document_storage_demo_smoke_test",
            passed: passed,
            organization_id: organization.id,
            tax_return_document_id: scanned.id,
            scan_status: scanned.scan_status,
            quarantine_signed_url_blocked: quarantine_signed_url_blocked,
            vault_present: vault_present,
            quarantine_removed: quarantine_removed,
            http_status: http_status,
            sha256_matched: sha256_matched
          }
        end
      end
    rescue StandardError => error
      payload = failure_payload(
        "Smoke test raised #{error.class.name}",
        organization_id: organization.id,
        tax_return_document_id: document&.id,
        quarantine_signed_url_blocked: quarantine_signed_url_blocked
      )
    ensure
      keys_to_clean = (tracked_keys + [ scanned&.storage_key, document&.storage_key ]).compact.uniq
      cleaned = if document || keys_to_clean.any?
        cleanup_document!(
          organization_id: organization.id,
          document_id: document&.id,
          storage: storage,
          keys: keys_to_clean
        )
      else
        true
      end
      if payload.is_a?(Hash)
        payload[:cleaned_up] = cleaned
        if !cleaned
          payload[:passed] = false
          payload[:error] ||= "Smoke test cleanup failed"
        end
      end
    end

    payload
  end

  private

  def parse_organization_id(raw)
    value = raw.to_s.strip
    return nil unless value.match?(TenantScope::POSITIVE_ID) && value.to_i <= 2**63 - 1

    value.to_i
  end

  def check_stack_readiness
    failures = [
      TaxDocumentStorage.configuration_failure,
      TaxDocumentScanner.readiness_failure,
      TaxDocumentBackupService.configuration_failure
    ].compact
    return nil if failures.empty?

    failures.join("; ")
  end

  def create_quarantined_document!(organization:, storage:, checksum:, tracked_keys:)
    TenantScope.with_tax_staff(organization.id) do
      client = TaxClient.for_organization(organization).find_or_create_by!(
        client_type: "individual",
        first_name: CLIENT_FIRST_NAME,
        last_name: CLIENT_LAST_NAME
      )
      tax_return = TaxReturn.for_organization(organization).find_or_create_by!(
        tax_client: client,
        tax_year: TAX_YEAR,
        return_type: "individual",
        form_type: "1040"
      )
      quarantine_key = TaxDocumentStorage.key_for(
        TaxDocumentStorage::QUARANTINE_PREFIX,
        organization_id: organization.id,
        tax_return_id: tax_return.id,
        filename: FILENAME
      )
      storage.put_quarantine(
        quarantine_key,
        StringIO.new(SYNTHETIC_PDF),
        content_type: "application/pdf",
        checksum: checksum
      )
      tracked_keys << quarantine_key
      document = TaxReturnDocument.create!(
        organization: organization,
        tax_client: client,
        tax_return: tax_return,
        category: "other",
        filename: FILENAME,
        content_type: "application/pdf",
        byte_size: SYNTHETIC_PDF.bytesize,
        checksum_sha256: checksum,
        scan_status: "pending",
        quarantine_key: quarantine_key,
        upload_source: "staff",
        client_visible: false
      )

      blocked = begin
        storage.signed_url(
          quarantine_key,
          organization_id: organization.id,
          filename: document.filename,
          content_type: document.content_type
        )
        false
      rescue TaxDocumentStorage::InvalidKeyError
        true
      end

      [ document, quarantine_key, blocked ]
    end
  end

  def poll_until_settled(document_id:, organization_id:)
    deadline = @clock.call + @timeout_seconds
    loop do
      ScanTaxReturnDocumentJob.perform_now(document_id, organization_id, attempt: 0)
      current = TenantScope.with_tax_staff(organization_id) do
        TaxReturnDocument.for_organization(organization_id).find_by(id: document_id)
      end
      return current if current.nil? || current.scan_status != "pending"

      remaining = deadline - @clock.call
      return current if remaining <= 0

      @sleeper.call([ @poll_interval_seconds, remaining ].min)
      return current if @clock.call >= deadline
    end
  end

  def fetch_vault_object(url, storage:, vault_key:)
    if url.start_with?("local-tax-vault://")
      bytes = storage.read(vault_key, prefix: TaxDocumentStorage::VAULT_PREFIX)
      return [ bytes.nil? ? 404 : 200, bytes ]
    end

    @http_get.call(URI.parse(url))
  end

  def default_http_get(uri)
    request = Net::HTTP::Get.new(uri)
    response = Net::HTTP.start(
      uri.host,
      uri.port,
      use_ssl: uri.scheme == "https",
      open_timeout: 5,
      read_timeout: 15
    ) { |http| http.request(request) }
    [ response.code.to_i, response.body ]
  end

  def cleanup_document!(organization_id:, document_id:, storage:, keys:)
    all_clean = true
    doc_for_scanner_cleanup = nil
    if document_id
      TenantScope.with_tax_staff(organization_id) do
        doc = TaxReturnDocument.for_organization(organization_id).find_by(id: document_id)
        if doc
          doc_for_scanner_cleanup = doc
          keys |= [ doc.storage_key, doc.quarantine_key ].compact
          doc.update!(deleted_at: Time.current, client_visible: false) if doc.deleted_at.nil?
        end
      end
    end
    if doc_for_scanner_cleanup&.scan_status == "pending"
      TaxDocumentScanner.cleanup(doc_for_scanner_cleanup)
    end
    keys.uniq.each do |key|
      storage.delete(key)
    rescue TaxDocumentStorage::StorageError, TaxDocumentStorage::InvalidKeyError
      all_clean = false
    end
    all_clean
  rescue StandardError
    false
  end

  def failure_payload(error_message, extra = {})
    {
      event: "tax_document_storage_demo_smoke_test",
      passed: false,
      error: error_message
    }.merge(extra)
  end
end
