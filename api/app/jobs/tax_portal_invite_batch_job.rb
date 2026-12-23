# frozen_string_literal: true

# Sends one TaxPortal::InviteBatch, SLICE_SIZE clients per run, queueing
# itself again until every client has a result. Runs in the batch's
# organization's Tax staff scope. A run that finds another run of the same
# batch already working leaves it to that one. sealed_token: a single
# invite's encrypted token (TaxPortal::InviteBatch.seal_token).
class TaxPortalInviteBatchJob < ApplicationJob
  LOCK_NAMESPACE = TaxPortal::InviteBatch::LOCK_NAMESPACE + 1

  queue_as :default
  retry_on StandardError, wait: :polynomially_longer, attempts: 3

  def perform(organization_id, batch_id, sealed_token = nil)
    more = TenantScope.with_tax_staff(organization_id) do
      with_batch_lock(batch_id) do
        organization = Organization.find_by(id: organization_id)
        batch = organization && TaxPortal::InviteBatch.find(organization, batch_id)
        batch ? batch.process_slice!(sealed_token: sealed_token) : false
      end
    end
    self.class.perform_later(organization_id, batch_id) if more
  end

  private

  def with_batch_lock(batch_id)
    connection = ApplicationRecord.connection
    key = [ LOCK_NAMESPACE, batch_id.to_i % 2**31 ]
    locked = connection.select_value(ApplicationRecord.sanitize_sql_array([ "SELECT pg_try_advisory_lock(?, ?)", *key ]))
    return false unless locked

    begin
      yield
    ensure
      connection.execute(ApplicationRecord.sanitize_sql_array([ "SELECT pg_advisory_unlock(?, ?)", *key ]))
    end
  end
end
