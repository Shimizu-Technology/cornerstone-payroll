# frozen_string_literal: true

# Pending records survive queue outages and worker termination. Reconcile a
# bounded page per upload type on the existing scheduler; updated_at is the
# retry cooldown.
class ClientDocumentScanRecoveryJob < ApplicationJob
  self.rls_mode = :system

  queue_as :default

  STALE_AFTER = 15.minutes
  BATCH_SIZE = 100

  def perform
    return unless ClientDocumentScanner.adapter.initial_status == "pending"

    recover(ClientDocument.all) { |document| ScanClientDocumentJob.perform_later(document.id) }
    ClientDocumentScanner::SCANNED_UPLOAD_TYPES.each do |type|
      model = type.constantize
      recover(model.upload_scan_states, column: model.upload_scan_status_column) do |state|
        ScanUploadJob.perform_later(type, model.upload_scan_record_id(state))
      end
    end
  end

  private

  def recover(states, column: "scan_status")
    states.where(column => "pending", updated_at: ...STALE_AFTER.ago)
      .order(:updated_at, :id).limit(BATCH_SIZE).each do |state|
      claimed = states.where(id: state.id, column => "pending", updated_at: state.updated_at)
        .update_all(updated_at: Time.current)
      next unless claimed == 1

      begin
        yield state
      rescue StandardError => e
        Rails.logger.error("Upload scan recovery enqueue failed for #{state.class.name} #{state.id}: #{e.class}")
      end
    end
  end
end
