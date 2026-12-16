# frozen_string_literal: true

# audit_logs is append-only in PostgreSQL (WISP addendum G-8). Specs that
# backdate fixture timestamps or clean up committed concurrency fixtures use
# the explicit owner-only transaction-local escape hatch rather than disabling
# triggers (avoiding DDL lock contention while keeping production guards live).
module AuditLogAppendOnlyHelpers
  def with_audit_log_owner_escape_hatch(connection = ActiveRecord::Base.connection)
    connection.transaction(requires_new: true) do
      connection.execute("SET LOCAL app.audit_log_owner_escape_hatch = 'allow_owner_mutation'")
      yield
    ensure
      if connection.raw_connection.transaction_status != PG::PQTRANS_INERROR
        connection.execute("SET LOCAL app.audit_log_owner_escape_hatch = ''")
      end
    end
  end
end

RSpec.configure { |config| config.include AuditLogAppendOnlyHelpers }
