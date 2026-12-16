# frozen_string_literal: true

module ExternalWorkforceHistory
  # The stored inventory of one snapshot: record counts by type and the bundle
  # checksum recomputed from the stored per-record checksums.
  module Inventory
    BATCH = 5_000

    module_function

    def for(snapshot)
      counts = ExternalWorkforceSnapshotRecord.where(snapshot_id: snapshot.id, company_id: snapshot.company_id)
        .group(:record_type).count.sort.to_h
      { record_counts: counts, record_total: counts.values.sum, bundle_sha256: Contract.bundle_sha256(triples(snapshot)) }
    end

    def triples(snapshot)
      scope = ExternalWorkforceSnapshotRecord.where(snapshot_id: snapshot.id, company_id: snapshot.company_id)
      rows = []
      last_id = 0
      loop do
        batch = scope.where("id > ?", last_id).order(:id).limit(BATCH).pluck(:id, :record_type, :source_id, :payload_sha256)
        break if batch.empty?

        batch.each { |_id, type, source_id, sha| rows << [ type, source_id, sha ] }
        last_id = batch.last.first
      end
      rows
    end
  end
end
