# frozen_string_literal: true

# Sends one bulk W-9 invite batch (OnboardingForms::Batch with form_kind
# "w9"). Its own class, not an argument of OnboardingFormBatchJob, on purpose:
# a worker still running code from before W-9 batches can't load this class,
# so its run fails and a later nudge queues it again, instead of working the
# contractors through the W-4 path and marking them skipped.
class OnboardingFormW9BatchJob < OnboardingFormBatchJob
  def perform(company_id, batch_id)
    batch = OnboardingFormBatch.find_by(id: batch_id, company_id: company_id)
    return unless batch&.running? && batch.form_kind == "w9"

    with_batch_lock(batch.id) { OnboardingForms::Batch.process!(batch) }
  end
end
