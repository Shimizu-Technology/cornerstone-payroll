# frozen_string_literal: true

class VersionSplitShiftEmployerAttestations < ActiveRecord::Migration[8.1]
  LEGACY_INDEX = :idx_timekeeping_shift_exceptions_split_unique
  WORKER_REPORT_INDEX = :idx_timekeeping_shift_exceptions_split_worker_unique
  ATTESTATION_V2_INDEX = :idx_timekeeping_shift_exceptions_split_attestation_v2_unique

  def up
    execute "SET LOCAL lock_timeout = '5s'"

    execute <<~SQL
      CREATE UNIQUE INDEX #{WORKER_REPORT_INDEX}
        ON timekeeping_shift_exceptions (
          company_id,
          LEAST(shift_id, related_shift_id),
          GREATEST(shift_id, related_shift_id),
          exception_type
        )
        WHERE related_shift_id IS NOT NULL AND authority_kind = 'worker_report'
    SQL

    execute <<~SQL
      CREATE UNIQUE INDEX #{ATTESTATION_V2_INDEX}
        ON timekeeping_shift_exceptions (
          company_id,
          LEAST(shift_id, related_shift_id),
          GREATEST(shift_id, related_shift_id),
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

    has_multi_version_attestations = connection.select_value(<<~SQL)
      SELECT EXISTS (
        SELECT 1
        FROM timekeeping_shift_exceptions
        WHERE related_shift_id IS NOT NULL
          AND authority_kind = 'employer_attestation'
        GROUP BY company_id, LEAST(shift_id, related_shift_id), GREATEST(shift_id, related_shift_id), exception_type
        HAVING COUNT(*) > 1
      )
    SQL

    has_legacy_key_collision = connection.select_value(<<~SQL)
      SELECT EXISTS (
        SELECT 1
        FROM timekeeping_shift_exceptions
        WHERE related_shift_id IS NOT NULL
        GROUP BY company_id, shift_id, exception_type, related_shift_id, authority_kind
        HAVING COUNT(*) > 1
      )
    SQL

    if has_multi_version_attestations || has_legacy_key_collision
      raise ActiveRecord::IrreversibleMigration,
        "Retained multi-revision split-shift employer attestations exist; rolling back to pair-only uniqueness would be lossy."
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
