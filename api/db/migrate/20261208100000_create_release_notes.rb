# frozen_string_literal: true

class CreateReleaseNotes < ActiveRecord::Migration[8.1]
  AUDIENCES = %w[firm_staff client_portal employee].freeze
  STATUSES = %w[draft approved published].freeze
  CATEGORIES = %w[new changed fixed moved summary].freeze
  TABLES = %w[release_notes release_note_reads].freeze

  def up
    execute "SET LOCAL lock_timeout = '5s'"

    create_table :release_notes do |t|
      t.references :organization, null: false, index: false, foreign_key: { on_delete: :restrict }
      t.string :title, limit: 200, null: false
      t.text :what_changed, null: false
      t.text :why, null: false
      t.string :where_label, limit: 120
      t.string :where_path, limit: 300
      t.string :who_it_affects, limit: 200
      t.string :audience, null: false
      t.string :category, null: false, default: "new"
      t.date :released_on, null: false
      t.string :status, null: false, default: "draft"
      t.datetime :published_at
      t.references :approved_by, foreign_key: { to_table: :users, on_delete: :restrict }, index: false
      t.datetime :approved_at
      t.references :created_by, foreign_key: { to_table: :users, on_delete: :nullify }, index: false
      t.references :updated_by, foreign_key: { to_table: :users, on_delete: :nullify }, index: false
      t.references :published_by, foreign_key: { to_table: :users, on_delete: :nullify }, index: false
      t.string :module_switch_key, limit: 120
      t.string :platform_module_key, limit: 120
      t.string :required_capability, limit: 120
      t.boolean :major, null: false, default: false
      t.jsonb :screenshots, null: false, default: []
      t.timestamps null: false

      t.check_constraint "char_length(btrim(title)) BETWEEN 1 AND 200", name: "release_notes_title_check"
      t.check_constraint "char_length(btrim(what_changed)) >= 1", name: "release_notes_what_changed_check"
      t.check_constraint "char_length(btrim(why)) >= 1", name: "release_notes_why_check"
      t.check_constraint "audience IN (#{AUDIENCES.map { |v| "'#{v}'" }.join(', ')})", name: "release_notes_audience_check"
      t.check_constraint "status IN (#{STATUSES.map { |v| "'#{v}'" }.join(', ')})", name: "release_notes_status_check"
      t.check_constraint "category IN (#{CATEGORIES.map { |v| "'#{v}'" }.join(', ')})", name: "release_notes_category_check"
      t.check_constraint "status <> 'published' OR published_at IS NOT NULL", name: "release_notes_published_at_check"
      t.check_constraint <<~SQL.squish, name: "release_notes_approval_pair_check"
        (approved_at IS NULL AND approved_by_id IS NULL)
        OR (approved_at IS NOT NULL AND approved_by_id IS NOT NULL)
      SQL
      t.check_constraint "status <> 'approved' OR (approved_at IS NOT NULL AND approved_by_id IS NOT NULL)",
        name: "release_notes_approved_status_check"
      t.check_constraint <<~SQL.squish, name: "release_notes_client_portal_approval_check"
        NOT (audience = 'client_portal' AND status = 'published')
        OR (approved_at IS NOT NULL AND approved_by_id IS NOT NULL)
      SQL
      t.check_constraint <<~SQL.squish, name: "release_notes_where_pair_check"
        (where_label IS NULL AND where_path IS NULL)
        OR (
          where_label IS NOT NULL AND char_length(btrim(where_label)) BETWEEN 1 AND 120
          AND where_path IS NOT NULL
          AND left(where_path, 2) <> '//'
          AND where_path ~ '^/[A-Za-z0-9/_.?=&:%~+-]+$'
          AND position(':' in replace(where_path, ':companyId', '')) = 0
          AND split_part(where_path, '?', 1) !~ '(^|/)\\.\\.(/|$)'
        )
      SQL
      t.check_constraint "category <> 'summary' OR major = FALSE", name: "release_notes_summary_not_major_check"
      t.check_constraint "jsonb_typeof(screenshots) = 'array'", name: "release_notes_screenshots_array_check"
    end

    add_index :release_notes, %i[organization_id audience status released_on published_at],
      name: "idx_release_notes_org_audience_feed"
    add_index :release_notes, :approved_by_id,
      where: "approved_by_id IS NOT NULL",
      name: "idx_release_notes_approved_by"
    add_index :release_notes, :created_by_id,
      where: "created_by_id IS NOT NULL",
      name: "idx_release_notes_created_by"

    create_table :release_note_reads do |t|
      t.references :organization, null: false, index: false, foreign_key: { on_delete: :restrict }
      t.references :user, null: false, index: true, foreign_key: { on_delete: :cascade }
      t.string :audience, null: false
      t.datetime :last_seen_at
      t.references :dismissed_major_note, foreign_key: { to_table: :release_notes, on_delete: :nullify }, index: false
      t.datetime :dismissed_major_at
      t.timestamps null: false

      t.check_constraint "audience IN (#{AUDIENCES.map { |v| "'#{v}'" }.join(', ')})", name: "release_note_reads_audience_check"
    end

    add_index :release_note_reads, %i[organization_id user_id audience],
      unique: true,
      name: "idx_release_note_reads_org_user_audience"
    add_index :release_note_reads, :dismissed_major_note_id,
      where: "dismissed_major_note_id IS NOT NULL",
      name: "idx_release_note_reads_dismissed_major"

    TABLES.each { |table| install_rls_policy(table) }
  end

  def down
    execute "SET LOCAL lock_timeout = '5s'"
    drop_table :release_note_reads
    drop_table :release_notes
  end

  private

  # The same policy RlsDatabase.install! creates for organization-scoped tables.
  def install_rls_policy(table)
    execute File.read(Rails.root.join("db/rls_policies.sql"))
    execute "SELECT pg_temp.install_company_policy(current_schema(), '#{table}', NULL, NULL, false, NULL, true)"
    rls_enforced = connection.select_value("SELECT relrowsecurity FROM pg_class WHERE oid = 'organization_module_switches'::regclass")
    return unless rls_enforced

    execute "ALTER TABLE #{table} ENABLE ROW LEVEL SECURITY"
    execute "ALTER TABLE #{table} FORCE ROW LEVEL SECURITY"
  end
end
