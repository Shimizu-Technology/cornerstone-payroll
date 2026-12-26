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
    # CP-1.3a's certified lines reference those tables and payroll items; their specs roll it back first.
    tables |= CreatePayrollItemCertifiedLines::ROLLBACK_LOCK_ORDER if defined?(CreatePayrollItemCertifiedLines)
    # CP-1.5's weekly reports reference the projects and pay periods.
    tables |= CreateCertifiedPayrollReports::ROLLBACK_LOCK_ORDER if defined?(CreateCertifiedPayrollReports)
    # CP-1.7's officials and signatures reference the reports, so specs that roll back the reports roll them back first.
    tables |= CreateCertifiedPayrollSignatures::ROLLBACK_LOCK_ORDER if defined?(CreateCertifiedPayrollSignatures)
    # CP-2.2's portal mappings reference the projects.
    tables |= CreateCertifiedPayrollPortalMappings::ROLLBACK_LOCK_ORDER if defined?(CreateCertifiedPayrollPortalMappings)
    # CP-1.8a's retention lock sits on all of them and rolls back first.
    tables |= AddCertifiedPayrollRetentionLock::ROLLBACK_LOCK_ORDER if defined?(AddCertifiedPayrollRetentionLock)
    tables |= AddCertifiedPayrollRetentionSharedGuards::ROLLBACK_LOCK_ORDER if defined?(AddCertifiedPayrollRetentionSharedGuards)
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
    file_path: %r{/spec/migrations/create_(certified_payroll_(projects_and_classifications|wage_determinations_and_rates|time_entries)|payroll_item_certified_lines)_spec\.rb\z}
end
