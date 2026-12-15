# frozen_string_literal: true

class AddAuthoringAndScreenshotsToReleaseNotes < ActiveRecord::Migration[8.1]
  ALLOWED_CONTENT_TYPES = %w[image/png image/jpeg image/webp].freeze
  MAX_SCREENSHOT_BYTES = 5 * 1024 * 1024

  def up
    execute "SET LOCAL lock_timeout = '5s'"

    add_column :release_notes, :external_key, :string, limit: 120
    add_column :release_notes, :lock_version, :integer, null: false, default: 0
    add_column :release_notes, :archived_at, :datetime
    add_check_constraint :release_notes,
      "external_key IS NULL OR (char_length(btrim(external_key)) BETWEEN 1 AND 120 AND external_key ~ '^[A-Za-z0-9._:/-]+$')",
      name: "release_notes_external_key_check"
    add_check_constraint :release_notes,
      "archived_at IS NULL OR (status = 'draft' AND published_at IS NULL AND approved_at IS NULL AND approved_by_id IS NULL)",
      name: "release_notes_archived_draft_check"
    add_index :release_notes, %i[organization_id external_key],
      unique: true,
      where: "external_key IS NOT NULL",
      name: "idx_release_notes_org_external_key"
    add_index :release_notes, %i[organization_id id],
      unique: true,
      name: "idx_release_notes_org_id_id"
    add_index :release_notes, %i[organization_id archived_at],
      where: "archived_at IS NULL",
      name: "idx_release_notes_org_active"

    create_table :release_note_screenshots do |t|
      t.references :organization, null: false, index: false, foreign_key: { on_delete: :restrict }
      t.references :release_note, null: false, index: false
      t.references :uploaded_by, foreign_key: { to_table: :users, on_delete: :nullify }, index: false
      t.string :caption, limit: 300, null: false
      t.integer :position, null: false, default: 0
      t.string :storage_key, limit: 500, null: false
      t.string :content_type, limit: 100, null: false
      t.integer :byte_size, null: false
      t.string :sha256, limit: 64, null: false
      t.string :original_filename, limit: 255, null: false
      t.integer :width
      t.integer :height
      t.timestamps null: false

      t.check_constraint "char_length(btrim(caption)) BETWEEN 1 AND 300",
        name: "release_note_screenshots_caption_check"
      t.check_constraint "position >= 0",
        name: "release_note_screenshots_position_check"
      t.check_constraint "content_type IN (#{ALLOWED_CONTENT_TYPES.map { |v| "'#{v}'" }.join(', ')})",
        name: "release_note_screenshots_content_type_check"
      t.check_constraint "byte_size > 0 AND byte_size <= #{MAX_SCREENSHOT_BYTES}",
        name: "release_note_screenshots_byte_size_check"
      t.check_constraint "sha256 ~ '^[0-9a-f]{64}$'",
        name: "release_note_screenshots_sha256_check"
      t.check_constraint "char_length(btrim(storage_key)) >= 1",
        name: "release_note_screenshots_storage_key_check"
      t.check_constraint "char_length(btrim(original_filename)) BETWEEN 1 AND 255",
        name: "release_note_screenshots_filename_check"
    end

    add_foreign_key :release_note_screenshots, :release_notes,
      column: %i[organization_id release_note_id],
      primary_key: %i[organization_id id],
      on_delete: :cascade,
      name: "fk_release_note_screenshots_org_note"

    add_index :release_note_screenshots, %i[release_note_id position id],
      name: "idx_release_note_screenshots_note_order"
    add_index :release_note_screenshots, %i[organization_id release_note_id],
      name: "idx_release_note_screenshots_org_note"
    add_index :release_note_screenshots, :storage_key,
      unique: true,
      name: "idx_release_note_screenshots_storage_key"

    create_table :release_note_screenshot_cleanups do |t|
      t.references :organization, null: false, index: false, foreign_key: { on_delete: :restrict }
      t.string :storage_key, limit: 500, null: false
      t.integer :attempts, null: false, default: 0
      t.string :last_error_class, limit: 255
      t.datetime :completed_at
      t.timestamps null: false

      t.check_constraint "char_length(btrim(storage_key)) >= 1",
        name: "release_note_screenshot_cleanups_storage_key_check"
      t.check_constraint "attempts >= 0",
        name: "release_note_screenshot_cleanups_attempts_check"
    end

    add_index :release_note_screenshot_cleanups, :storage_key,
      unique: true,
      name: "idx_rn_screenshot_cleanups_storage_key"
    add_index :release_note_screenshot_cleanups, :completed_at,
      name: "idx_rn_screenshot_cleanups_completed_at"
    add_index :release_note_screenshot_cleanups, %i[organization_id completed_at],
      name: "idx_rn_screenshot_cleanups_org_completed"

    install_rls_policy("release_note_screenshots")
    install_rls_policy("release_note_screenshot_cleanups")
  end

  def down
    execute "SET LOCAL lock_timeout = '5s'"

    drop_table :release_note_screenshot_cleanups
    drop_table :release_note_screenshots
    remove_index :release_notes, name: "idx_release_notes_org_active"
    remove_index :release_notes, name: "idx_release_notes_org_id_id"
    remove_index :release_notes, name: "idx_release_notes_org_external_key"
    remove_check_constraint :release_notes, name: "release_notes_archived_draft_check"
    remove_check_constraint :release_notes, name: "release_notes_external_key_check"
    remove_column :release_notes, :archived_at
    remove_column :release_notes, :lock_version
    remove_column :release_notes, :external_key
  end

  private

  def install_rls_policy(table)
    execute File.read(Rails.root.join("db/rls_policies.sql"))
    execute "SELECT pg_temp.install_company_policy(current_schema(), '#{table}', NULL, NULL, false, NULL, true)"
    rls_enforced = connection.select_value("SELECT relrowsecurity FROM pg_class WHERE oid = 'organization_module_switches'::regclass")
    return unless rls_enforced

    execute "ALTER TABLE #{table} ENABLE ROW LEVEL SECURITY"
    execute "ALTER TABLE #{table} FORCE ROW LEVEL SECURITY"
  end
end
