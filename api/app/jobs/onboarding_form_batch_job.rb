# frozen_string_literal: true

# Sends one bulk W-4 invite batch (OnboardingForms::Batch); W-9 batches use
# its subclass OnboardingFormW9BatchJob. A run that finds
# another run of the same batch already working leaves it to that one; every
# send is worked through once, because each holds its own status.
class OnboardingFormBatchJob < ApplicationJob
  self.rls_mode = :company

  queue_as :default
  retry_on StandardError, wait: :polynomially_longer, attempts: 3

  def perform(company_id, batch_id)
    batch = OnboardingFormBatch.find_by(id: batch_id, company_id: company_id)
    return unless batch&.running?

    with_batch_lock(batch.id) { OnboardingForms::Batch.process!(batch) }
  end

  private

  def with_batch_lock(batch_id)
    connection = ApplicationRecord.connection
    key = [ OnboardingForms::Batch::LOCK_NAMESPACE + 1, batch_id.to_i % 2**31 ]
    locked = connection.select_value(ApplicationRecord.sanitize_sql_array([ "SELECT pg_try_advisory_lock(?, ?)", *key ]))
    return false unless locked

    begin
      yield
    ensure
      connection.execute(ApplicationRecord.sanitize_sql_array([ "SELECT pg_advisory_unlock(?, ?)", *key ]))
    end
  end
end
