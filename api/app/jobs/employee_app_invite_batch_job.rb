# frozen_string_literal: true

# Sends one EmployeeAppInviteBatch, SLICE_SIZE employees per run, queueing
# itself again until everyone has a result. A run that finds another run of
# the same batch already working leaves it to that one.
class EmployeeAppInviteBatchJob < ApplicationJob
  self.rls_mode = :company

  queue_as :default
  retry_on StandardError, wait: :polynomially_longer, attempts: 3

  def perform(company_id, batch_id)
    company = Company.find_by(id: company_id)
    return unless company

    # Loaded under the lock, so it includes what the run before this one did.
    more = with_batch_lock(batch_id) { EmployeeAppInviteBatch.find(company, batch_id)&.process_slice! }
    self.class.perform_later(company_id, batch_id) if more
  end

  private

  def with_batch_lock(batch_id)
    connection = ApplicationRecord.connection
    key = [ EmployeeAppInviteBatch::LOCK_NAMESPACE + 1, batch_id.to_i % 2**31 ]
    locked = connection.select_value(ApplicationRecord.sanitize_sql_array([ "SELECT pg_try_advisory_lock(?, ?)", *key ]))
    return false unless locked

    begin
      yield
    ensure
      connection.execute(ApplicationRecord.sanitize_sql_array([ "SELECT pg_advisory_unlock(?, ?)", *key ]))
    end
  end
end
