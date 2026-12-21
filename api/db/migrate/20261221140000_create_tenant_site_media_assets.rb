# frozen_string_literal: true

class CreateTenantSiteMediaAssets < ActiveRecord::Migration[8.1]
  def up
    create_table :tenant_site_media_assets do |t|
      t.references :organization, null: false, foreign_key: true
      t.references :company, foreign_key: true
      t.references :tenant_site, null: false
      t.virtual :company_scope_id, type: :bigint, as: "COALESCE(company_id, 0::bigint)", stored: true
      t.string :kind, null: false
      t.string :alt_text, limit: 300
      t.string :caption, limit: 300
      t.string :storage_key, null: false, index: { unique: true }
      t.string :content_type, null: false
      t.bigint :byte_size, null: false
      t.string :sha256, null: false
      t.integer :width
      t.integer :height
      t.string :original_filename
      t.references :uploaded_by, foreign_key: { to_table: :users }
      t.timestamps
      t.check_constraint "kind IN ('photo','hero_video') AND (kind <> 'photo' OR COALESCE(alt_text, '') ~ '[^[:space:]]')", name: "website_media_kind"
      t.check_constraint "byte_size > 0 AND sha256 ~ '^[0-9a-f]{64}$'", name: "website_media_integrity"
    end
    add_foreign_key :tenant_site_media_assets, :tenant_sites,
      column: %i[tenant_site_id organization_id company_scope_id],
      primary_key: %i[id organization_id company_scope_id], name: "fk_website_media_scope", on_delete: :restrict
    RlsDatabase.install_website_policy!(connection, "tenant_site_media_assets")
  end

  def down
    # PostgreSQL validates constraints against every row, even under forced RLS.
    add_check_constraint :tenant_site_media_assets, "false", name: "website_media_must_be_empty"
    drop_table :tenant_site_media_assets
  end
end
