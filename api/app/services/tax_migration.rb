# frozen_string_literal: true

# Phase 4 historical migration from cornerstone-tax into Payroll Tax Practice
# (#994, #995). TaxMigration::Runner reads a read-only Source (and ObjectSource
# for document files), refuses demo organizations and an unverified isolated
# Tax runtime, and writes all 23 tables inside an audited Tax system scope,
# idempotently by legacy ID (LegacyTaxIdMapping and each table's
# legacy_source_id).
#
# Nothing here logs, reports or raises a taxpayer value: errors name the table,
# the legacy row ID and the failing attribute or constraint only.
module TaxMigration
  class Error < StandardError; end
  # The run was refused before it wrote anything.
  class Refused < Error; end
  # One legacy row couldn't be written; the message is scrubbed.
  class RecordFailed < Error; end
  class SourceError < Error; end
  class DecryptionFailed < Error; end
  class DocumentVerificationFailed < Error; end

  ACTOR = "TaxMigration::Runner"
  # A trigger guard's message starts with its own identifier and names no
  # values, unlike PostgreSQL's constraint DETAIL ("Failing row contains ...").
  GUARD_MESSAGE = /\A[a-z][a-z0-9_]{2,62}: [^()\n]{1,200}\z/

  # A RecordFailed for one legacy row that carries no column value: the
  # invalid attribute names, the violated constraint, a guard's own message,
  # the SQLSTATE, or just the error class (a malformed source value in
  # Integer() or a Date parse is never echoed).
  def self.record_failed(table, legacy_id, error)
    detail = case error
    when ActiveRecord::RecordInvalid
      "invalid #{error.record.errors.attribute_names.map(&:to_s).uniq.sort.join(', ')}"
    when ActiveRecord::StatementInvalid
      statement_detail(error)
    else
      error.class.name
    end
    RecordFailed.new(row_failure(table, legacy_id, detail))
  end

  # "<table> legacy row <id> failed: <detail>", the shape every row error takes.
  def self.row_failure(table, legacy_id, detail)
    row = Integer(legacy_id, exception: false) || "with an unreadable ID"
    "#{table} legacy row #{row} failed: #{detail}"
  end

  def self.statement_detail(error)
    result = error.cause.try(:result)
    return error.class.name unless result

    constraint = result.error_field(PG::Result::PG_DIAG_CONSTRAINT_NAME)
    return "constraint #{constraint}" if constraint.present?

    message = result.error_field(PG::Result::PG_DIAG_MESSAGE_PRIMARY).to_s
    return message if message.match?(GUARD_MESSAGE)

    "SQLSTATE #{result.error_field(PG::Result::PG_DIAG_SQLSTATE)}"
  end
  private_class_method :statement_detail
end
