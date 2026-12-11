# frozen_string_literal: true

require_relative "support/module_switch_key_constraint"
require_relative "support/tax_client_master_guards"
require_relative "support/website_module_guards"

# Phase 3 slice p3.05 (#986): Universal Website module data plane, isolated
# dual-scope Website RLS, append-only website_audit_logs, SECURITY DEFINER
# website_audit_log_append & tenant_domain_resolve, upgraded
# company_has_tax_or_website_links, and org/company Website publishing switch
# keys (org.website.publishing, company.website.publishing).
#
# All 6 Website tables live exclusively in RlsTables::RLS_WEBSITE_PROTECTED_TABLES
# (never in Payroll's PROTECTED_TABLES; Payroll EXPECT_RLS stays 251, Tax stays
# 22, Website becomes 6, ISO_FUNCS becomes 7). Every table unconditionally enables
# and forces row level security at creation.
class CreateUniversalWebsiteModuleTablesAndRls < ActiveRecord::Migration[8.1]
  include ModuleSwitchKeyConstraint

  ORG_WEBSITE_SWITCH_KEY = "org.website.publishing"
  COMPANY_WEBSITE_SWITCH_KEY = "company.website.publishing"
  ORG_SWITCH_KEYS_BEFORE = %w[
    org.firm_ops.enabled
    org.tax_staff_shared_login
    org.tax_practice.workspace
    org.tax_practice.client_portal
    org.tax_practice.public_intake
  ].freeze
  ORG_SWITCH_KEYS_AFTER = (ORG_SWITCH_KEYS_BEFORE + [ ORG_WEBSITE_SWITCH_KEY ]).freeze
  SITE_HOST_LABEL_PATTERN = "^[a-z0-9]([a-z0-9-]{0,61}[a-z0-9])?$"
  HOSTNAME_PATTERN = "^[a-z0-9]([a-z0-9-]{0,61}[a-z0-9])?(\\.[a-z0-9]([a-z0-9-]{0,61}[a-z0-9])?)+$"
  SLUG_PATTERN = "^(/|[a-z0-9]+(?:-[a-z0-9]+)*)$"
  PUBLISHED_RELEASE_FK = "fk_tenant_sites_published_release"

  def up
    execute "SET LOCAL lock_timeout = '5s'"

    create_table :tenant_sites do |t|
      t.references :organization, null: false, index: false, foreign_key: { on_delete: :restrict }
      t.bigint :company_id
      t.virtual :company_scope_id, type: :bigint, as: "COALESCE(company_id, 0::bigint)", stored: true
      t.string :site_host_label, null: false
      t.string :template_key, null: false
      t.string :status, null: false, default: "draft"
      t.jsonb :branding, null: false, default: {}
      t.jsonb :seo_metadata, null: false, default: {}
      t.bigint :published_release_id
      t.timestamptz :first_published_at
      t.timestamps null: false

      t.check_constraint "site_host_label ~ '#{SITE_HOST_LABEL_PATTERN}' AND left(site_host_label, 4) <> 'xn--'",
        name: "tenant_sites_site_host_label_check"
      t.check_constraint "template_key IN ('accounting_tax_firm', 'employer_business')",
        name: "tenant_sites_template_key_check"
      t.check_constraint "status IN ('draft', 'published', 'unpublished')",
        name: "tenant_sites_status_check"
      t.check_constraint "status <> 'published' OR first_published_at IS NOT NULL",
        name: "tenant_sites_published_requires_first_published_at"
      t.check_constraint "jsonb_typeof(branding) = 'object' AND octet_length(branding::text) <= 32768",
        name: "tenant_sites_branding_object"
      t.check_constraint "jsonb_typeof(seo_metadata) = 'object' AND octet_length(seo_metadata::text) <= 16384",
        name: "tenant_sites_seo_metadata_object"
    end
    add_index :tenant_sites, %i[id organization_id company_scope_id], unique: true, name: "idx_tenant_sites_scope_key"
    add_index :tenant_sites, :organization_id, unique: true, where: "company_id IS NULL",
      name: "idx_tenant_sites_one_org_site"
    add_index :tenant_sites, :company_id, unique: true, where: "company_id IS NOT NULL",
      name: "idx_tenant_sites_one_company_site"
    add_index :tenant_sites, "lower(site_host_label)", unique: true, name: "idx_tenant_sites_lower_site_host_label"
    add_index :tenant_sites, %i[organization_id company_id], name: "idx_tenant_sites_org_company"
    add_foreign_key :tenant_sites, :companies, column: %i[company_id organization_id], primary_key: %i[id organization_id],
      name: "fk_tenant_sites_company_org", on_delete: :restrict

    create_table :tenant_site_pages do |t|
      t.bigint :tenant_site_id, null: false
      t.references :organization, null: false, index: false, foreign_key: { on_delete: :restrict }
      t.bigint :company_id
      t.virtual :company_scope_id, type: :bigint, as: "COALESCE(company_id, 0::bigint)", stored: true
      t.string :page_key, null: false
      t.string :title, null: false
      t.string :slug, null: false
      t.string :seo_title
      t.string :seo_description
      t.jsonb :sections, null: false, default: []
      t.integer :position, null: false, default: 0
      t.boolean :visible, null: false, default: true
      t.timestamps null: false

      t.check_constraint "page_key IN ('home', 'about', 'services', 'resource', 'contact')",
        name: "tenant_site_pages_page_key_check"
      t.check_constraint "char_length(btrim(title)) BETWEEN 1 AND 200", name: "tenant_site_pages_title_check"
      t.check_constraint "slug ~ '#{SLUG_PATTERN}' AND char_length(slug) <= 100", name: "tenant_site_pages_slug_check"
      t.check_constraint "seo_title IS NULL OR char_length(seo_title) <= 200", name: "tenant_site_pages_seo_title_length"
      t.check_constraint "seo_description IS NULL OR char_length(seo_description) <= 500",
        name: "tenant_site_pages_seo_description_length"
      t.check_constraint "jsonb_typeof(sections) = 'array' AND jsonb_array_length(sections) <= 30 AND octet_length(sections::text) <= 200000",
        name: "tenant_site_pages_sections_array"
      t.check_constraint "position >= 0", name: "tenant_site_pages_position_check"
    end
    add_index :tenant_site_pages, %i[tenant_site_id page_key], unique: true, name: "idx_tenant_site_pages_site_page_key"
    add_index :tenant_site_pages, %i[tenant_site_id slug], unique: true, name: "idx_tenant_site_pages_site_slug"
    add_index :tenant_site_pages, %i[organization_id company_scope_id tenant_site_id], name: "idx_tenant_site_pages_scope"
    add_site_scope_foreign_key :tenant_site_pages

    create_table :tenant_site_releases do |t|
      t.bigint :tenant_site_id, null: false
      t.references :organization, null: false, index: false, foreign_key: { on_delete: :restrict }
      t.bigint :company_id
      t.virtual :company_scope_id, type: :bigint, as: "COALESCE(company_id, 0::bigint)", stored: true
      t.integer :version_number, null: false
      t.string :status, null: false, default: "building"
      t.jsonb :snapshot, null: false, default: {}
      t.references :published_by, index: false, foreign_key: { to_table: :users, on_delete: :restrict }
      t.timestamptz :published_at
      t.string :deploy_id
      t.string :deploy_url
      t.text :notes
      t.timestamps null: false

      t.check_constraint "version_number > 0", name: "tenant_site_releases_version_number_check"
      t.check_constraint "status IN ('building', 'live', 'failed', 'rolled_back', 'unpublished')",
        name: "tenant_site_releases_status_check"
      t.check_constraint "jsonb_typeof(snapshot) = 'object' AND octet_length(snapshot::text) <= 500000",
        name: "tenant_site_releases_snapshot_object"
      t.check_constraint "deploy_id IS NULL OR char_length(deploy_id) <= 200", name: "tenant_site_releases_deploy_id_length"
      t.check_constraint "deploy_url IS NULL OR char_length(deploy_url) <= 500", name: "tenant_site_releases_deploy_url_length"
      t.check_constraint "notes IS NULL OR char_length(notes) <= 2000", name: "tenant_site_releases_notes_length"
    end
    add_index :tenant_site_releases, %i[tenant_site_id version_number], unique: true,
      name: "idx_tenant_site_releases_site_version"
    add_index :tenant_site_releases, %i[id tenant_site_id organization_id company_scope_id], unique: true,
      name: "idx_tenant_site_releases_scope_key"
    add_index :tenant_site_releases, %i[organization_id company_scope_id tenant_site_id],
      name: "idx_tenant_site_releases_scope"
    add_site_scope_foreign_key :tenant_site_releases

    add_foreign_key :tenant_sites, :tenant_site_releases,
      column: %i[published_release_id id organization_id company_scope_id],
      primary_key: %i[id tenant_site_id organization_id company_scope_id],
      name: PUBLISHED_RELEASE_FK, on_delete: :restrict

    create_table :tenant_domains do |t|
      t.bigint :tenant_site_id, null: false
      t.references :organization, null: false, index: false, foreign_key: { on_delete: :restrict }
      t.bigint :company_id
      t.virtual :company_scope_id, type: :bigint, as: "COALESCE(company_id, 0::bigint)", stored: true
      t.string :hostname, null: false
      t.string :dns_status, null: false, default: "pending"
      t.string :ssl_status, null: false, default: "pending"
      t.string :verification_token, null: false
      t.timestamptz :claim_expires_at
      t.timestamptz :verified_at
      t.timestamptz :dangling_dns_warning_at
      t.boolean :is_primary, null: false, default: false
      t.timestamps null: false

      t.check_constraint "hostname = lower(hostname) AND hostname ~ '#{HOSTNAME_PATTERN}' AND char_length(hostname) <= 253",
        name: "tenant_domains_hostname_check"
      t.check_constraint "dns_status IN ('pending', 'verified', 'failed', 'expired', 'removed')",
        name: "tenant_domains_dns_status_check"
      t.check_constraint "ssl_status IN ('pending', 'active', 'failed', 'removed')",
        name: "tenant_domains_ssl_status_check"
      t.check_constraint "char_length(verification_token) BETWEEN 16 AND 128",
        name: "tenant_domains_verification_token_check"
      t.check_constraint "dns_status <> 'pending' OR claim_expires_at IS NOT NULL",
        name: "tenant_domains_pending_claim_expires_at_check"
      t.check_constraint "dns_status <> 'verified' OR verified_at IS NOT NULL",
        name: "tenant_domains_verified_at_check"
    end
    # Anti-squatting partial unique index: unverified pending claims can never
    # permanently block another tenant from verifying a hostname.
    add_index :tenant_domains, "lower(hostname)", unique: true, where: "dns_status = 'verified'",
      name: "idx_tenant_domains_verified_hostname"
    add_index :tenant_domains, "tenant_site_id, lower(hostname)", unique: true,
      where: "dns_status NOT IN ('removed', 'expired')",
      name: "idx_tenant_domains_site_active_hostname"
    add_index :tenant_domains, %i[organization_id company_scope_id tenant_site_id], name: "idx_tenant_domains_scope"
    add_index :tenant_domains, %i[dns_status claim_expires_at], where: "dns_status = 'pending'",
      name: "idx_tenant_domains_pending_expiry"
    add_site_scope_foreign_key :tenant_domains

    create_table :website_form_submissions do |t|
      t.bigint :tenant_site_id, null: false
      t.references :organization, null: false, index: false, foreign_key: { on_delete: :restrict }
      t.bigint :company_id
      t.virtual :company_scope_id, type: :bigint, as: "COALESCE(company_id, 0::bigint)", stored: true
      t.uuid :reference_uuid, null: false
      t.string :form_kind, null: false
      t.string :status, null: false, default: "new"
      t.string :submitter_name
      t.string :submitter_email
      t.string :submitter_phone
      t.jsonb :payload, null: false, default: {}
      t.boolean :redacted_sensitive_patterns, null: false, default: false
      t.string :source_hostname
      t.timestamptz :submitted_at, null: false, default: -> { "CURRENT_TIMESTAMP" }
      t.timestamptz :purged_at
      t.timestamps null: false

      t.check_constraint "form_kind IN ('contact', 'interest', 'business_tax_inquiry')",
        name: "website_form_submissions_form_kind_check"
      t.check_constraint "status IN ('new', 'in_progress', 'resolved', 'spam')",
        name: "website_form_submissions_status_check"
      t.check_constraint "jsonb_typeof(payload) = 'object' AND octet_length(payload::text) <= 65536",
        name: "website_form_submissions_payload_object"
      t.check_constraint "submitter_name IS NULL OR char_length(submitter_name) <= 200",
        name: "website_form_submissions_submitter_name_length"
      t.check_constraint "submitter_email IS NULL OR char_length(submitter_email) <= 320",
        name: "website_form_submissions_submitter_email_length"
      t.check_constraint "submitter_phone IS NULL OR char_length(submitter_phone) <= 40",
        name: "website_form_submissions_submitter_phone_length"
      t.check_constraint "source_hostname IS NULL OR char_length(source_hostname) <= 255",
        name: "website_form_submissions_source_hostname_length"
    end
    add_index :website_form_submissions, :reference_uuid, unique: true,
      name: "idx_website_form_submissions_reference_uuid"
    add_index :website_form_submissions, %i[tenant_site_id status submitted_at], order: { submitted_at: :desc },
      name: "idx_website_form_submissions_site_status"
    add_index :website_form_submissions, %i[organization_id company_scope_id submitted_at], order: { submitted_at: :desc },
      name: "idx_website_form_submissions_scope_submitted"
    add_site_scope_foreign_key :website_form_submissions

    create_table :website_audit_logs do |t|
      t.references :organization, null: false, index: false, foreign_key: { on_delete: :restrict }
      t.bigint :company_id
      t.virtual :company_scope_id, type: :bigint, as: "COALESCE(company_id, 0::bigint)", stored: true
      t.string :actor_type, null: false
      t.references :actor_user, index: false, foreign_key: { to_table: :users, on_delete: :restrict }
      t.string :actor_label
      t.string :event_category, null: false
      t.string :action, null: false
      t.string :outcome, null: false
      t.text :reason
      t.string :record_type
      t.string :record_id
      t.string :request_id
      t.jsonb :metadata, null: false, default: {}
      t.timestamptz :created_at, null: false, default: -> { "CURRENT_TIMESTAMP" }

      t.check_constraint "actor_type IN ('staff', 'client', 'system', 'public', 'anonymous')",
        name: "website_audit_logs_actor_type_check"
      t.check_constraint "event_category IN ('read', 'mutation', 'publish', 'teardown', 'domain', 'submission', 'security', 'system_scope')",
        name: "website_audit_logs_event_category_check"
      t.check_constraint "outcome IN ('success', 'denied', 'error')",
        name: "website_audit_logs_outcome_check"
      t.check_constraint "char_length(btrim(action)) BETWEEN 1 AND 200", name: "website_audit_logs_action_check"
      t.check_constraint "jsonb_typeof(metadata) = 'object' AND octet_length(metadata::text) <= 16384",
        name: "website_audit_logs_metadata_object"
    end
    add_index :website_audit_logs, %i[organization_id company_scope_id created_at], order: { created_at: :desc },
      name: "idx_website_audit_logs_scope_created_at"
    add_index :website_audit_logs, %i[organization_id event_category created_at], order: { created_at: :desc },
      name: "idx_website_audit_logs_org_category_created_at"
    add_index :website_audit_logs, %i[actor_user_id created_at], order: { created_at: :desc },
      name: "idx_website_audit_logs_actor_created_at"
    add_foreign_key :website_audit_logs, :companies, column: %i[company_id organization_id], primary_key: %i[id organization_id],
      name: "fk_website_audit_logs_company_org", on_delete: :restrict

    WebsiteModuleGuards::TABLES.each { |table| RlsDatabase.install_website_policy!(connection, table) }
    execute WebsiteModuleGuards.schema_sql(current_schema)
    execute TaxClientMasterGuards.company_links_sql(current_schema, include_website: true)

    replace_organization_switch_key_check(ORG_SWITCH_KEYS_AFTER)
    lock_module_switches!
    replace_key_check((current_allowed_keys! + [ COMPANY_WEBSITE_SWITCH_KEY ]).uniq, validate: true)
  end

  def down
    execute "SET LOCAL lock_timeout = '5s'"

    execute "SET LOCAL row_security = off"
    if select_value("SELECT EXISTS (SELECT 1 FROM organization_module_switches WHERE key = #{connection.quote(ORG_WEBSITE_SWITCH_KEY)})")
      raise ActiveRecord::IrreversibleMigration,
        "Organization website publishing switch history must be retained before rolling back."
    end

    lock_module_switches!
    if select_value("SELECT EXISTS (SELECT 1 FROM company_module_switches WHERE key = #{connection.quote(COMPANY_WEBSITE_SWITCH_KEY)})")
      raise ActiveRecord::IrreversibleMigration,
        "Company website publishing switch history must be retained before rolling back."
    end
    remaining_company_keys = current_allowed_keys! - [ COMPANY_WEBSITE_SWITCH_KEY ]
    raise ActiveRecord::IrreversibleMigration, "Cannot remove #{COMPANY_WEBSITE_SWITCH_KEY} when no other module keys remain." if remaining_company_keys.empty?

    replace_key_check(remaining_company_keys, validate: true)
    replace_organization_switch_key_check(ORG_SWITCH_KEYS_BEFORE)

    execute TaxClientMasterGuards.company_links_sql(current_schema, include_website: false)
    execute WebsiteModuleGuards.drop_sql(current_schema)

    remove_foreign_key :tenant_sites, name: PUBLISHED_RELEASE_FK
    drop_table :website_audit_logs
    drop_table :website_form_submissions
    drop_table :tenant_domains
    drop_table :tenant_site_releases
    drop_table :tenant_site_pages
    drop_table :tenant_sites
  end

  private

  def current_schema
    select_value("SELECT current_schema()")
  end

  def add_site_scope_foreign_key(table)
    add_foreign_key table, :tenant_sites,
      column: %i[tenant_site_id organization_id company_scope_id],
      primary_key: %i[id organization_id company_scope_id],
      name: "fk_#{table}_site_scope", on_delete: :restrict
  end

  def replace_organization_switch_key_check(keys)
    remove_check_constraint :organization_module_switches, name: "organization_module_switches_key_check"
    add_check_constraint :organization_module_switches,
      "key IN (#{keys.map { |key| connection.quote(key) }.join(', ')})",
      name: "organization_module_switches_key_check"
  end
end
