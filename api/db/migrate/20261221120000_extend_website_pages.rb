# frozen_string_literal: true

class ExtendWebsitePages < ActiveRecord::Migration[8.1]
  CORE = %w[home about services resource contact].freeze
  RESERVED = %w[api admin app payroll tax clock kiosk supervisor employee assets static public auth login logout index 404 sitemap robots portal intake sign-in sign-out signup dashboard webhooks preview].freeze
  MAX_PAGES_PER_SITE = 12

  def up
    add_column :tenant_site_pages, :show_in_nav, :boolean, default: true, null: false
    add_column :tenant_site_pages, :page_slot, :integer
    remove_check_constraint :tenant_site_pages, name: "tenant_site_pages_page_key_check"
    add_check_constraint :tenant_site_pages, <<~SQL, name: "tenant_site_pages_page_key_check"
      (page_key IN (#{quoted(CORE)}) AND (page_slot IS NULL OR page_slot BETWEEN 1 AND #{MAX_PAGES_PER_SITE})) OR
      (page_key NOT IN (#{quoted(CORE)}) AND page_slot IS NOT NULL
       AND page_slot BETWEEN 1 AND #{MAX_PAGES_PER_SITE}
       AND #{valid_custom("page_key")} AND #{valid_custom("slug")}
       AND slug NOT IN (#{quoted(CORE + %w[resources])}))
    SQL
    # Core pages occupy implicit slots, so no backfill under forced RLS.
    # The unique index bounds concurrent inserts independently of display order.
    cases = CORE.each_with_index.map { |key, i| "WHEN '#{key}' THEN #{i + 1}" }.join(" ")
    add_index :tenant_site_pages, "tenant_site_id, (COALESCE(page_slot, CASE page_key #{cases} END))",
      unique: true, name: "idx_tenant_site_pages_slot"
  end

  def down
    # Restore the constraint first. Rollback fails safely if custom pages remain.
    add_check_constraint :tenant_site_pages, "page_key IN (#{quoted(CORE)})", name: "website_core_only"
    remove_index :tenant_site_pages, name: "idx_tenant_site_pages_slot"
    remove_check_constraint :tenant_site_pages, name: "tenant_site_pages_page_key_check"
    execute "ALTER TABLE tenant_site_pages RENAME CONSTRAINT website_core_only TO tenant_site_pages_page_key_check"
    remove_column :tenant_site_pages, :page_slot
    remove_column :tenant_site_pages, :show_in_nav
  end

  private

  def quoted(values)
    values.map { |value| connection.quote(value) }.join(", ")
  end

  def valid_custom(column)
    "char_length(#{column}) BETWEEN 2 AND 60 AND #{column} ~ '^[a-z0-9]+(-[a-z0-9]+)*$' AND #{column} NOT IN (#{quoted(RESERVED)})"
  end
end
