# frozen_string_literal: true

module ExternalWorkforceHistory
  # The v1 snapshot bundle contract (docs/EXTERNAL_WORKFORCE_HISTORY_SNAPSHOT.md).
  # A bundle is a manifest plus ordered chunk files. Each record carries its
  # source type, source ID, payload and the SHA-256 of the payload's canonical
  # JSON bytes. The bundle checksum covers every record regardless of chunking.
  module Contract
    CONTRACT = "cornerstone.external_workforce_snapshot"
    VERSION = 1

    # Record types, each grounded in one AIRE table (users, time_entries, ...).
    RECORD_TYPES = {
      "worker" => "users",
      "worker_approval_group" => "user_approval_groups",
      "worker_time_category" => "user_time_categories",
      "worker_pay_rate" => "employee_pay_rates",
      "payroll_account_link" => "payroll_account_links",
      "kiosk_device_session" => "kiosk_device_sessions",
      "time_category" => "time_categories",
      "schedule" => "schedules",
      "schedule_time_preset" => "schedule_time_presets",
      "time_entry" => "time_entries",
      "time_entry_break" => "time_entry_breaks",
      "time_entry_revision" => "payroll_time_entry_revisions",
      "review_batch" => "review_batches",
      "review_batch_item" => "review_batch_items",
      "leave_request" => "leave_requests",
      "payroll_calendar_period" => "payroll_calendar_periods",
      "payroll_calendar_period_revision" => "payroll_calendar_period_revisions",
      "payroll_cutoff_acknowledgement" => "payroll_cutoff_acknowledgements",
      "payroll_batch" => "payroll_batches",
      "payroll_batch_entry" => "payroll_batch_entries",
      "payroll_batch_exclusion" => "payroll_batch_exclusions",
      "payroll_batch_processing_event" => "payroll_batch_processing_events",
      "payroll_entry_processing_event" => "payroll_entry_processing_events",
      "payroll_late_hours_retirement" => "payroll_late_hours_retirements",
      "payroll_manual_allocation" => "payroll_manual_allocations",
      "payroll_manual_allocation_revision" => "payroll_manual_allocation_revisions",
      "payroll_manual_allocation_event" => "payroll_manual_allocation_events",
      "payroll_obligation_correction" => "payroll_obligation_corrections",
      "payroll_payment_attestation" => "payroll_payment_attestations",
      "payroll_payment_attestation_event" => "payroll_payment_attestation_events",
      "payroll_settlement_case" => "payroll_settlement_cases",
      "payroll_settlement_case_event" => "payroll_settlement_case_events",
      "payroll_settlement_reconciliation" => "payroll_settlement_reconciliations",
      "pay_document_request" => "pay_document_requests",
      "pay_document_delivery" => "pay_document_deliveries",
      "pay_document_item" => "pay_document_items",
      "pay_document_download" => "pay_document_downloads",
      "report_export" => "report_exports",
      "payroll_lock_rollout" => "payroll_lock_rollouts",
      "payroll_integration_command" => "payroll_integration_commands",
      "setting" => "settings",
      "audit_log" => "audit_logs"
    }.freeze

    # Credential material and payroll PII never become evidence: a bundle
    # carrying either, at any depth of any record, is refused. This matches key
    # names only (never values), and deliberately not every "_digest":
    # request_digest and variation_digest are integrity checksums, not
    # credentials. Names are compared case-insensitively, camelCase included
    # (socialSecurityNumber matches social_security_number).
    SECRET_KEY_FORMAT = /
      \Aencrypted_ |
      (?:\A|_)(?:password|passwd|secret|credentials?|api_key|private_key|token_digest|pin_digest|pin_lookup_hash|
        access_token|refresh_token|auth_token|session_token|bearer_token)(?:_|\z)
    /x

    # Social Security numbers and bank details: Payroll holds these for
    # employees; a workforce snapshot must never copy them.
    SENSITIVE_PII_KEY_FORMAT = /
      (?:\A|_)(?:ssn\d*|social_security(?:_number|_no)?|bank_account(?:_number|_no)?|bank_routing(?:_number|_no)?|
        routing_number|routing_no|account_number|account_no|iban|aba(?:_number)?)(?:_|\z)
    /x

    # The same names with every separator and letter case removed, for keys the
    # snake_case reading misses (sSn, SsN). Short names must match whole, so
    # ordinary keys such as business_name ("...ssn...") or accounting_notes are
    # never caught by a substring.
    SENSITIVE_PII_COLLAPSED_EXACT = /\A(?:ssn\d*|ssnlast\d+|ssnencrypted|encryptedssn|iban|aba|abanumber|accountno|routingno)\z/
    SENSITIVE_PII_COLLAPSED_CONTAINS = /socialsecurity|bankaccount|bankrouting|routingnumber|accountnumber/

    SNAPSHOT_KEY_FORMAT = /\A[A-Za-z0-9][A-Za-z0-9._:-]{2,119}\z/
    SOURCE_ID_FORMAT = /\A[A-Za-z0-9][A-Za-z0-9._:-]{0,127}\z/
    SHA256_FORMAT = /\A[0-9a-f]{64}\z/
    CHUNK_PATH_FORMAT = /\A[A-Za-z0-9][A-Za-z0-9._-]{0,127}\.json\z/
    MANIFEST_KEYS = %w[
      contract contract_version source_system snapshot_key exported_at source_instance source_revision
      record_counts record_total bundle_sha256 chunks
    ].freeze
    RECORD_KEYS = %w[record_type source_id payload_sha256 payload].freeze
    MAX_PAYLOAD_BYTES = 1.megabyte
    MAX_DEPTH = 32

    Manifest = Data.define(:source_system, :snapshot_key, :bundle_sha256, :record_counts, :record_total, :chunks,
      :canonical, :sha256)
    Record = Data.define(:record_type, :source_id, :canonical_payload, :payload_sha256, :chunk_index) do
      def key = [ record_type, source_id ]
      def bytesize = canonical_payload.bytesize
    end

    module_function

    # Canonical JSON: object keys sorted by their UTF-8 bytes, no insignificant
    # whitespace, Ruby JSON.generate escaping. Decimals travel as strings, so a
    # float anywhere in a payload is refused instead of silently rounded.
    def canonical_json(value)
      JSON.generate(normalize(value, 0))
    end

    def sha256(string)
      Digest::SHA256.hexdigest(string.b)
    end

    # One line per record, sorted by type then source ID (byte order), so the
    # checksum is the same however the records were split into chunks.
    def bundle_sha256(triples)
      digest = Digest::SHA256.new
      triples.sort_by { |type, id, _sha| [ type.b, id.b ] }.each do |type, id, sha|
        digest << "#{type}\t#{id}\t#{sha}\n"
      end
      digest.hexdigest
    end

    def validate_manifest!(manifest)
      invalid!("manifest_invalid", "The manifest must be a JSON object.") unless manifest.is_a?(Hash)
      unknown = manifest.keys - MANIFEST_KEYS
      invalid!("manifest_invalid", "The manifest has unknown fields: #{unknown.sort.join(', ')}.") if unknown.any?
      invalid!("contract_unsupported", "This is not a #{CONTRACT} v#{VERSION} manifest.") unless
        manifest["contract"] == CONTRACT && manifest["contract_version"] == VERSION
      unless manifest["source_system"].in?(ExternalWorkforceSnapshot::SOURCE_SYSTEMS)
        invalid!("source_system_unsupported", "Only AIRE workforce snapshots are supported.")
      end
      key = manifest["snapshot_key"]
      invalid!("snapshot_key_invalid", "Use a snapshot key of 3-120 letters, numbers, dots, dashes, colons or underscores.") unless
        key.is_a?(String) && key.match?(SNAPSHOT_KEY_FORMAT)
      exported_at = manifest["exported_at"]
      invalid!("exported_at_invalid", "exported_at must be an ISO 8601 time.") unless exported_at.is_a?(String) && iso8601?(exported_at)
      %w[source_instance source_revision].each do |field|
        value = manifest[field]
        invalid!("manifest_invalid", "#{field} must be a short string.") unless value.nil? || (value.is_a?(String) && value.length <= 200)
      end
      bundle_sha = manifest["bundle_sha256"]
      invalid!("bundle_checksum_invalid", "bundle_sha256 must be 64 lowercase hex characters.") unless
        bundle_sha.is_a?(String) && bundle_sha.match?(SHA256_FORMAT)

      counts = manifest["record_counts"]
      unless counts.is_a?(Hash) && counts.all? { |type, count| RECORD_TYPES.key?(type) && count.is_a?(Integer) && count >= 0 }
        invalid!("record_counts_invalid", "record_counts must map known record types to whole numbers.")
      end
      total = manifest["record_total"]
      invalid!("record_counts_invalid", "record_total must equal the sum of record_counts.") unless
        total.is_a?(Integer) && total == counts.values.sum

      chunks = manifest["chunks"]
      invalid!("chunks_invalid", "chunks must list at least one chunk file.") unless chunks.is_a?(Array) && chunks.any?
      chunks.each_with_index do |chunk, index|
        unless chunk.is_a?(Hash) && chunk.keys.sort == %w[index path record_count] && chunk["index"] == index &&
            chunk["path"].is_a?(String) && chunk["path"].match?(CHUNK_PATH_FORMAT) &&
            chunk["record_count"].is_a?(Integer) && chunk["record_count"] >= 0
          invalid!("chunks_invalid", "Chunk #{index} must have index #{index}, a .json file name and a record_count.")
        end
      end
      invalid!("chunks_invalid", "Chunk file names must be unique.") unless chunks.map { |chunk| chunk["path"] }.uniq.size == chunks.size
      invalid!("chunks_invalid", "Chunk record counts must add up to record_total.") unless chunks.sum { |chunk| chunk["record_count"] } == total

      canonical = canonical_json(manifest)
      Manifest.new(
        source_system: manifest["source_system"], snapshot_key: key, bundle_sha256: bundle_sha,
        record_counts: counts.select { |_type, count| count.positive? }.sort.to_h, record_total: total,
        chunks: chunks, canonical: canonical, sha256: sha256(canonical)
      )
    end

    def validate_chunk!(chunk, manifest, index)
      declared = manifest.chunks.fetch(index)
      unless chunk.is_a?(Hash) && chunk.keys.sort == %w[chunk_index records] && chunk["chunk_index"] == index &&
          chunk["records"].is_a?(Array)
        invalid!("chunk_invalid", "Chunk #{index} must be an object with chunk_index #{index} and a records list.")
      end
      unless chunk["records"].size == declared["record_count"]
        invalid!("chunk_invalid", "Chunk #{index} has #{chunk['records'].size} records; the manifest declares #{declared['record_count']}.")
      end

      chunk["records"].each_with_index.map { |record, position| validate_record!(record, index, position) }
    end

    def validate_record!(record, chunk_index, position)
      where = "Chunk #{chunk_index} record #{position}"
      invalid!("record_invalid", "#{where} must have exactly #{RECORD_KEYS.join(', ')}.") unless
        record.is_a?(Hash) && record.keys.sort == RECORD_KEYS.sort
      type = record["record_type"]
      invalid!("record_type_unsupported", "#{where} has an unsupported record type.") unless RECORD_TYPES.key?(type)
      source_id = record["source_id"]
      invalid!("source_id_invalid", "#{where} needs a source_id string of letters, numbers, dots, dashes, colons or underscores.") unless
        source_id.is_a?(String) && source_id.match?(SOURCE_ID_FORMAT)
      payload = record["payload"]
      invalid!("payload_invalid", "#{where} payload must be a JSON object.") unless payload.is_a?(Hash)
      invalid!("payload_invalid", "#{where} payload id must equal its source_id.") unless payload["id"].to_s == source_id
      secrets = secret_key_paths(payload)
      invalid!("payload_secret_field", "#{where} (#{type} #{source_id}) includes #{secrets.first(5).join(', ')}. Leave credential, Social Security number and bank account fields out of the export.") if
        secrets.any?

      canonical = canonical_json(payload)
      invalid!("payload_too_large", "#{where} payload is larger than #{MAX_PAYLOAD_BYTES} bytes.") if canonical.bytesize > MAX_PAYLOAD_BYTES
      checksum = sha256(canonical)
      declared = record["payload_sha256"]
      unless declared.is_a?(String) && declared.match?(SHA256_FORMAT) && ActiveSupport::SecurityUtils.secure_compare(declared, checksum)
        invalid!("payload_checksum_mismatch", "#{where} (#{type} #{source_id}) does not match its declared payload_sha256.",
          details: { record_type: type, source_id: source_id })
      end

      Record.new(record_type: type, source_id: source_id, canonical_payload: canonical, payload_sha256: checksum,
        chunk_index: chunk_index)
    end

    # Paths of every credential-looking key, nested objects and arrays included.
    # Depth-capped so a hostile payload cannot exhaust the stack before
    # canonical_json reports its depth error.
    def secret_key_paths(value, path = nil, depth = 0, found = [])
      return found if depth > MAX_DEPTH + 1

      case value
      when Hash
        value.each do |key, item|
          name = key.to_s
          child = path ? "#{path}.#{name}" : name
          found << child if forbidden_key?(name)
          secret_key_paths(item, child, depth + 1, found)
        end
      when Array
        value.each_with_index { |item, index| secret_key_paths(item, "#{path}[#{index}]", depth + 1, found) }
      end
      found
    end

    # camelCase and acronyms are read as snake_case (employeeSSN, SSNLast4,
    # bankAccountNumber). Odd casing inside a word (sSn) is caught by comparing
    # each separator-delimited segment on its own (employee_sSn -> ssn) and the
    # whole name with separators removed.
    def forbidden_key?(name)
      snake = name.gsub(/([A-Z]+)([A-Z][a-z])/, '\1_\2').gsub(/([a-z\d])([A-Z])/, '\1_\2').downcase
      return true if snake.match?(SECRET_KEY_FORMAT) || snake.match?(SENSITIVE_PII_KEY_FORMAT)

      return true if name.split(/[^A-Za-z0-9]+/).any? { |segment| segment.downcase.match?(SENSITIVE_PII_COLLAPSED_EXACT) }

      collapsed = name.downcase.gsub(/[^a-z0-9]/, "")
      collapsed.match?(SENSITIVE_PII_COLLAPSED_EXACT) || collapsed.match?(SENSITIVE_PII_COLLAPSED_CONTAINS)
    end

    # Digest of one chunk: its records' types, source IDs and payload
    # checksums in file order. Derived from checksums already verified against
    # the bundle checksum, so it can pin a chunk between preview and storage.
    def chunk_digest(records)
      digest = Digest::SHA256.new
      records.each { |record| digest << "#{record.record_type}\t#{record.source_id}\t#{record.payload_sha256}\n" }
      digest.hexdigest
    end

    def normalize(value, depth)
      invalid!("payload_invalid", "Payload nesting is deeper than #{MAX_DEPTH} levels.") if depth > MAX_DEPTH

      case value
      when Hash
        unless value.keys.all?(String)
          invalid!("payload_invalid", "Payload object keys must be strings.")
        end
        value.sort_by { |key, _| key.b }.to_h { |key, item| [ valid_string!(key), normalize(item, depth + 1) ] }
      when Array
        value.map { |item| normalize(item, depth + 1) }
      when String
        valid_string!(value)
      when Integer, true, false, nil
        value
      when Float
        invalid!("payload_float", "Payload numbers with decimals must be strings so their exact digits are preserved.")
      else
        invalid!("payload_invalid", "Payload values must be JSON strings, whole numbers, booleans, null, arrays or objects.")
      end
    end

    # ASCII-only text in another encoding (a Ruby UUID, a timestamp) is
    # already valid UTF-8; anything else must arrive as valid UTF-8.
    def valid_string!(value)
      string = if value.encoding == Encoding::UTF_8 then value
      elsif value.ascii_only? then value.dup.force_encoding(Encoding::UTF_8)
      end
      invalid!("payload_invalid", "Payload text must be valid UTF-8.") unless string&.valid_encoding?

      string
    end

    def iso8601?(value)
      Time.iso8601(value)
      true
    rescue ArgumentError
      false
    end

    def invalid!(code, message, details: {})
      raise Error.new(code, message, status: :unprocessable_content, details: details)
    end
  end
end
