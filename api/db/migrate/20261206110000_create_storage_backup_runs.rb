# frozen_string_literal: true

class CreateStorageBackupRuns < ActiveRecord::Migration[8.1]
  def change
    create_table :storage_backup_runs do |t|
      t.datetime :started_at, null: false
      t.datetime :finished_at, null: false
      t.string :status, null: false
      t.string :source_bucket
      t.string :backup_bucket
      t.integer :scanned_count, null: false, default: 0
      t.integer :copied_count, null: false, default: 0
      t.integer :skipped_count, null: false, default: 0
      t.integer :failed_count, null: false, default: 0
      t.bigint :bytes_copied, null: false, default: 0
      t.integer :duration_ms, null: false, default: 0
      t.boolean :truncated, null: false, default: false
      t.string :reason
      t.text :error_summary

      t.timestamps
    end

    add_index :storage_backup_runs, :started_at
    add_index :storage_backup_runs, %i[status finished_at]

    add_check_constraint :storage_backup_runs,
                         "status IN ('succeeded', 'partial', 'failed', 'skipped')",
                         name: "storage_backup_runs_status_allowed"
    add_check_constraint :storage_backup_runs,
                         "scanned_count >= 0 AND copied_count >= 0 AND skipped_count >= 0 AND failed_count >= 0 AND bytes_copied >= 0 AND duration_ms >= 0",
                         name: "storage_backup_runs_counts_nonnegative"
  end
end
