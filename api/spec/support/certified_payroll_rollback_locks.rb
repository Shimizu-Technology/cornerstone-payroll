# frozen_string_literal: true

# Like the loan schedule specs, wait out brief holders (including autovacuum)
# before testing a NOWAIT rollback. Acquire the migration's locks in order
# inside its spec's existing rollback transaction, never in the row guard.
module CertifiedPayrollRollbackLocks
  def self.acquire!(connection, migration)
    tables = migration::ROLLBACK_LOCK_ORDER
    # CP-0.4 rolls back before its CP-0.3 parents in the project and module
    # switch specs. Include those child tables when that migration is loaded.
    if defined?(CreateCertifiedPayrollWageDeterminationsAndRates)
      tables |= CreateCertifiedPayrollWageDeterminationsAndRates::ROLLBACK_LOCK_ORDER
    end
    # CP-1.1's hours entries reference the CP-0.3 tables too, and its own spec rolls it back.
    tables |= CreateCertifiedPayrollTimeEntries::ROLLBACK_LOCK_ORDER if defined?(CreateCertifiedPayrollTimeEntries)
    connection.execute("SET LOCAL lock_timeout = '5s'")
    connection.execute("LOCK TABLE #{tables.join(', ')} IN ACCESS EXCLUSIVE MODE")
  end

  def rolled_back
    super do
      CertifiedPayrollRollbackLocks.acquire!(connection, described_class)
      yield
    end
  end
end

RSpec.configure do |config|
  config.prepend CertifiedPayrollRollbackLocks,
    file_path: %r{/spec/migrations/create_certified_payroll_(projects_and_classifications|wage_determinations_and_rates|time_entries)_spec\.rb\z}
end
