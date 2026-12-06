# frozen_string_literal: true

class VersionSplitShiftEmployerAttestations < ActiveRecord::Migration[8.1]
  LEGACY_INDEX = :idx_timekeeping_shift_exceptions_split_unique
  WORKER_REPORT_INDEX = :idx_timekeeping_shift_exceptions_split_worker_unique
  ATTESTATION_V2_INDEX = :idx_timekeeping_shift_exceptions_split_attestation_v2_unique

  def up
    execute "SET LOCAL lock_timeout = '5s'"

    # Keep prior directional uniqueness for worker reports so legitimate #910
    # rows (including any legacy reverse-direction worker reports) are preserved
    # without deleting or rewriting append-only evidence; application writes
    # already deduplicate unordered pairs under the clock-subject FOR UPDATE lock.
    add_index :timekeeping_shift_exceptions,
      %i[company_id shift_id exception_type related_shift_id],
      unique: true,
      where: "related_shift_id IS NOT NULL AND authority_kind = 'worker_report'",
      name: WORKER_REPORT_INDEX

    # Keep original directional orientation (shift_id, related_shift_id) on the
    # versioned employer attestation index so legitimate #910 directional
    # employer attestations in opposite orientations with the same canonical pair
    # metadata are preserved without mutating or deleting append-only evidence,
    # while permitting successive material revisions. Application writes continue
    # unordered exact-revision deduplication under the clock-subject FOR UPDATE lock.
    execute <<~SQL
      CREATE UNIQUE INDEX #{ATTESTATION_V2_INDEX}
        ON timekeeping_shift_exceptions (
          company_id,
          shift_id,
          related_shift_id,
          exception_type,
          (COALESCE(metadata->>'originating_shift_id', '')),
          (COALESCE(metadata->>'originating_shift_clocked_in_at', '')),
          (COALESCE(metadata->>'originating_shift_clocked_out_at', '')),
          (COALESCE(metadata->>'paired_shift_id', '')),
          (COALESCE(metadata->>'paired_shift_clocked_in_at', '')),
          (COALESCE(metadata->>'paired_shift_clocked_out_at', ''))
        )
        WHERE related_shift_id IS NOT NULL AND authority_kind = 'employer_attestation'
    SQL

    remove_index :timekeeping_shift_exceptions, name: LEGACY_INDEX
  end

  def down
    execute "SET LOCAL lock_timeout = '5s'"
    execute "SET LOCAL row_security = off"
    execute "LOCK TABLE timekeeping_shift_exceptions IN ACCESS EXCLUSIVE MODE"

    has_legacy_key_collision = connection.select_value(<<~SQL)
      SELECT EXISTS (
        SELECT 1
        FROM timekeeping_shift_exceptions
        WHERE related_shift_id IS NOT NULL
        GROUP BY company_id, shift_id, exception_type, related_shift_id, authority_kind
        HAVING COUNT(*) > 1
      )
    SQL

    if has_legacy_key_collision
      raise ActiveRecord::IrreversibleMigration,
        "Retained multi-revision split-shift employer attestations collide on the legacy directional unique index; rolling back would be lossy."
    end

    add_index :timekeeping_shift_exceptions,
      %i[company_id shift_id exception_type related_shift_id authority_kind],
      unique: true,
      where: "related_shift_id IS NOT NULL",
      name: LEGACY_INDEX

    remove_index :timekeeping_shift_exceptions, name: ATTESTATION_V2_INDEX
    remove_index :timekeeping_shift_exceptions, name: WORKER_REPORT_INDEX
  end
end
