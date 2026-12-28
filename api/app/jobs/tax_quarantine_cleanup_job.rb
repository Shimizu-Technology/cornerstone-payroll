# frozen_string_literal: true

# Daily purge of Tax quarantine objects nobody will ever scan, serve or
# attach (#987):
#
# - abandoned: a staged public intake upload still in quarantine (pending or
#   error, never attached) past the organization's public_intake_abandon_hours
#   (48 by default). It is tombstoned in PostgreSQL first, and only if that
#   compare-and-set still matches (unattached, live, pending or error, same
#   key) is its object removed and its key cleared. A failed removal keeps the
#   key on the tombstone, so the leftover pass retries it.
# - infected: an infected file whose quarantined object is still there (the
#   scan job's own removal failed) has it removed, unless the organization
#   holds infected files for an incident (infected_file_policy
#   quarantine_incident_hold); a held organization's infected files are never
#   even listed, deleted or not.
# - leftover: a deleted staged intake upload (a rejected submission, or an
#   abandoned upload whose removal failed) whose objects outlived it has them
#   removed.
#
# It is inert while Tax storage is unconfigured (nothing can be stored), fails
# closed (raises) when RlsDatabase.verify_isolated_runtime! fails, and runs
# every read and write in an audited TenantScope.as_tax_system entry, each
# with the document id and reason (never file names). Candidates are read in
# id-keyset batches up to MAX_BATCHES per run, so rows it skips never starve
# the rest.
class TaxQuarantineCleanupJob < ApplicationJob
  queue_as :tax_documents

  BATCH_SIZE = 500
  MAX_BATCHES = 20
  DEFAULT_ABANDON_HOURS = 48
  INCIDENT_HOLD = "quarantine_incident_hold"
  ABANDONED_STATUSES = %w[pending error].freeze

  def perform(now: Time.current)
    return if TaxDocumentStorage.configuration_failure.present?

    RlsDatabase.verify_isolated_runtime!(ActiveRecord::Base.connection)
    storage = TaxDocumentStorage.new
    results = Hash.new(0)
    cursor = 0
    MAX_BATCHES.times do
      rows, settings = load_candidates(now, after_id: cursor)
      rows.each do |row|
        reason = reason_for(row, settings.fetch(row[:organization_id], {}), now)
        results[purge!(storage, row, reason, now) ? reason : "skipped"] += 1 if reason
      end
      results["candidates"] += rows.size
      break if rows.size < BATCH_SIZE

      cursor = rows.last[:id]
    end
    PayrollTelemetry.log(:info, "tax_quarantine_cleanup", **results.symbolize_keys)
    results
  end

  private

  def load_candidates(now, after_id:)
    TenantScope.as_tax_system(reason: "List Tax quarantine cleanup candidates", actor: self.class.name,
      action: "tax_quarantine_cleanup_scan", metadata: { after_id: after_id, limit: BATCH_SIZE }) do
      documents = TaxReturnDocument.arel_table
      staged = documents[:tax_intake_submission_id].not_eq(nil)
      held = TaxPracticeSetting.where(infected_file_policy: INCIDENT_HOLD).select(:organization_id)
      abandoned = staged.and(documents[:tax_return_id].eq(nil)).and(documents[:deleted_at].eq(nil))
        .and(documents[:scan_status].in(ABANDONED_STATUSES)).and(documents[:quarantine_key].not_eq(nil))
        .and(documents[:created_at].lt(now - 1.hour))
      held_infected = documents[:scan_status].eq("infected").and(documents[:organization_id].in(held.arel))
      infected = documents[:scan_status].eq("infected").and(documents[:quarantine_key].not_eq(nil)).and(held_infected.not)
      # A held organization's infected file stays put even once deleted.
      leftover = staged.and(documents[:deleted_at].not_eq(nil))
        .and(documents[:quarantine_key].not_eq(nil).or(documents[:storage_key].not_eq(nil))).and(held_infected.not)
      rows = TaxReturnDocument.where(abandoned.or(infected).or(leftover)).where(documents[:id].gt(after_id))
        .order(:id).limit(BATCH_SIZE)
        .pluck(:id, :organization_id, :scan_status, :tax_intake_submission_id, :tax_return_id, :deleted_at, :created_at,
          :quarantine_key, :storage_key)
        .map do |id, organization_id, scan_status, submission_id, return_id, deleted_at, created_at, quarantine_key, storage_key|
          { id: id, organization_id: organization_id, scan_status: scan_status, staged: submission_id.present? && return_id.nil?,
            intake: submission_id.present?, deleted_at: deleted_at, created_at: created_at, quarantine_key: quarantine_key,
            storage_key: storage_key }
        end
      settings = TaxPracticeSetting.where(organization_id: rows.pluck(:organization_id).uniq)
        .pluck(:organization_id, :public_intake_abandon_hours, :infected_file_policy)
        .to_h { |organization_id, hours, policy| [ organization_id, { abandon_hours: hours, infected_file_policy: policy } ] }
      [ rows, settings ]
    end
  end

  def reason_for(row, setting, now)
    return nil if row[:scan_status] == "infected" && setting[:infected_file_policy] == INCIDENT_HOLD

    if row[:intake] && row[:deleted_at]
      "leftover"
    elsif row[:scan_status] == "infected"
      "infected"
    elsif row[:staged] && row[:created_at] <= now - (setting[:abandon_hours] || DEFAULT_ABANDON_HOURS).hours
      "abandoned"
    end
  end

  # Whether this run removed the row's objects (and recorded it).
  def purge!(storage, row, reason, now)
    return false if reason == "abandoned" && !tombstone_abandoned!(row, now)

    keys = reason == "leftover" ? [ row[:quarantine_key], row[:storage_key] ].compact : [ row[:quarantine_key] ]
    # Never a certified payroll file; the retention check refuses loudly if one ever appears.
    keys.each { |key| CertifiedPayroll::RetentionHold.refuse_delete!(key) }
    keys.each { |key| storage.delete(key) }
    clear_keys!(row, reason, now)
  rescue TaxDocumentStorage::StorageError, TaxDocumentStorage::InvalidKeyError, ActiveRecord::ActiveRecordError => error
    PayrollTelemetry.log(:warn, "tax_quarantine_cleanup_failed", tax_return_document_id: row[:id],
      organization_id: row[:organization_id], cleanup_reason: reason, error_class: error.class.name)
    false
  end

  # Compare-and-set: tombstones the upload only if it is still unattached,
  # live, pending or error, and holding the same key.
  def tombstone_abandoned!(row, now)
    tax_system(row, "tax_quarantine_cleanup_tombstone", "abandoned") do
      TaxReturnDocument.where(id: row[:id], organization_id: row[:organization_id], tax_return_id: nil, deleted_at: nil,
        scan_status: ABANDONED_STATUSES, quarantine_key: row[:quarantine_key])
        .update_all(deleted_at: now, client_visible: false, updated_at: now) == 1
    end
  end

  def clear_keys!(row, reason, now)
    tax_system(row, "tax_quarantine_cleanup", reason) do
      scope = TaxReturnDocument.where(id: row[:id], organization_id: row[:organization_id], quarantine_key: row[:quarantine_key])
      attributes = { quarantine_key: nil, updated_at: now }
      scope = case reason
      when "infected" then scope.where(scan_status: "infected")
      when "leftover"
        attributes[:storage_key] = nil
        scope.where.not(deleted_at: nil).where(storage_key: row[:storage_key])
      else scope.where.not(deleted_at: nil)
      end
      scope.update_all(attributes) == 1
    end
  end

  def tax_system(row, action, reason, &)
    TenantScope.as_tax_system(reason: "Purge a Tax quarantine object (#{reason})", actor: self.class.name,
      organization_id: row[:organization_id], action: action,
      metadata: { tax_return_document_id: row[:id], cleanup_reason: reason, scan_status: row[:scan_status] }, &)
  end
end
