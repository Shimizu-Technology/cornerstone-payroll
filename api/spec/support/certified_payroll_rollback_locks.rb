# frozen_string_literal: true

# Like the loan schedule specs, wait out brief holders (including autovacuum)
# before testing a NOWAIT rollback. Acquire the migration's locks in order
# inside its spec's existing rollback transaction, never in the row guard.
module CertifiedPayrollRollbackLocks
  def rolled_back
    super do
      connection.execute("SET LOCAL lock_timeout = '5s'")
      connection.execute("LOCK TABLE #{described_class::ROLLBACK_LOCK_ORDER.join(', ')} IN ACCESS EXCLUSIVE MODE")
      yield
    end
  end
end

RSpec.configure do |config|
  config.prepend CertifiedPayrollRollbackLocks,
    file_path: %r{/spec/migrations/create_certified_payroll_(projects_and_classifications|wage_determinations_and_rates)_spec\.rb\z}
end
