# frozen_string_literal: true

require_relative "support/tax_client_master_guards"
require_relative "support/tax_return_workflow_guards"

# Phase 2 build-ahead (#972): per-organization Tax workflow stages, Tax
# returns and Notice Responses, their income sources, and the append-only
# workflow history. Every table is an isolated Tax table: organization_id NOT
# NULL, row level security enabled and forced here with the Tax staff and Tax
# system policies, never a Payroll protected table.
#
# Children reference their parents through composite (id, organization_id)
# foreign keys, and a return's assignee and reviewer through users' own
# (id, organization_id) key, so nothing here can point into another
# organization. Fees, discounts, payments and outcomes are integer cents
# (bigint), never floating point, matching the legacy practice data.
#
# Linking a return to an Invoice Center invoice (linked_invoice_id) is p2.08.
class CreateTaxWorkflowStagesAndReturns < ActiveRecord::Migration[8.1]
  TABLES = TaxReturnWorkflowGuards::TABLES
  MAX_CENTS = 99_999_999_999
  SLUG = "^[a-z][a-z0-9_]{0,59}$"
  FILED_STATUSES = %w[filed_drt filed_irs paper_filed accepted rejected].freeze

  def up
    execute "SET LOCAL lock_timeout = '5s'"

    create_table :tax_workflow_stages do |t|
      t.references :organization, null: false, index: false, foreign_key: { on_delete: :restrict }
      t.string :name, null: false
      t.string :slug, null: false
      t.text :description
      t.string :color
      t.integer :position, null: false, default: 0
      t.boolean :notify_client, null: false, default: false
      t.boolean :is_active, null: false, default: true
      t.boolean :requires_signature_before_entry, null: false, default: false
      t.boolean :requests_signature_on_entry, null: false, default: false
      t.boolean :is_terminal, null: false, default: false
      t.string :portal_action_kind, null: false, default: "none"
      t.string :platform_default_key
      t.timestamps null: false

      t.check_constraint "char_length(btrim(name)) BETWEEN 1 AND 80", name: "tax_workflow_stages_name_check"
      t.check_constraint "slug ~ '#{SLUG}'", name: "tax_workflow_stages_slug_check"
      t.check_constraint "description IS NULL OR char_length(description) <= 500", name: "tax_workflow_stages_description_check"
      t.check_constraint "color IS NULL OR color ~ '^#[0-9A-Fa-f]{6}$'", name: "tax_workflow_stages_color_check"
      t.check_constraint "position BETWEEN 0 AND 10000", name: "tax_workflow_stages_position_check"
      t.check_constraint "portal_action_kind IN ('none', 'documents_needed', 'ready_to_sign', 'ready_for_pickup')",
        name: "tax_workflow_stages_portal_action_kind_check"
      t.check_constraint "platform_default_key IS NULL OR platform_default_key ~ '#{SLUG}'",
        name: "tax_workflow_stages_platform_default_key_check"
    end
    add_index :tax_workflow_stages, %i[id organization_id], unique: true, name: "idx_tax_workflow_stages_tenant_key"
    add_index :tax_workflow_stages, %i[organization_id slug], unique: true, name: "idx_tax_workflow_stages_org_slug"
    add_index :tax_workflow_stages, %i[organization_id platform_default_key], unique: true,
      where: "platform_default_key IS NOT NULL", name: "idx_tax_workflow_stages_org_default_key"
    add_index :tax_workflow_stages, %i[organization_id is_active position], name: "idx_tax_workflow_stages_org_active"

    create_table :tax_returns do |t|
      t.references :organization, null: false, index: false, foreign_key: { on_delete: :restrict }
      t.bigint :tax_client_id, null: false
      t.integer :tax_year, null: false
      t.string :return_type, null: false, default: "individual"
      t.string :form_type, null: false, default: "general"
      t.string :jurisdiction, null: false, default: "both"
      t.string :source, null: false, default: "admin_created"
      t.string :priority, null: false, default: "normal"
      t.date :due_on
      t.bigint :tax_workflow_stage_id
      t.bigint :assigned_to_id
      t.bigint :reviewed_by_id
      t.string :legacy_assigned_actor_name
      t.string :legacy_reviewed_actor_name
      t.string :filing_status, null: false, default: "not_filed"
      t.timestamptz :filed_at
      t.string :drt_confirmation
      t.string :irs_confirmation
      t.string :signature_status, null: false, default: "not_needed"
      t.timestamptz :signature_requested_at
      t.timestamptz :signed_at
      t.string :tax_outcome_status, null: false, default: "unknown"
      t.bigint :tax_outcome_amount_cents, null: false, default: 0
      t.text :tax_outcome_notes
      t.bigint :base_fee_cents, null: false, default: 0
      t.jsonb :fee_line_items, null: false, default: []
      t.bigint :discount_amount_cents, null: false, default: 0
      t.text :discount_reason
      t.bigint :amount_paid_cents, null: false, default: 0
      t.string :payment_status, null: false, default: "unpaid"
      t.timestamptz :paid_at
      t.text :payment_notes
      t.boolean :portal_visible, null: false, default: false
      t.boolean :documents_enabled, null: false, default: true
      t.text :notes
      t.timestamptz :received_at
      t.timestamptz :completed_at
      t.string :notice_category
      t.string :notice_number
      t.date :notice_received_on
      t.string :payroll_notice_reference
      t.bigint :related_tax_return_id
      t.string :legacy_source_id
      t.timestamps null: false

      t.check_constraint "tax_year BETWEEN 1990 AND 2100", name: "tax_returns_tax_year_check"
      t.check_constraint "return_type IN ('individual', 'business', 'amended', 'prior_year', 'extension', 'notice', 'other')",
        name: "tax_returns_return_type_check"
      t.check_constraint "char_length(btrim(form_type)) BETWEEN 1 AND 60", name: "tax_returns_form_type_check"
      t.check_constraint "jurisdiction IN ('guam', 'federal', 'both', 'other')", name: "tax_returns_jurisdiction_check"
      t.check_constraint "source IN ('admin_created', 'public_intake', 'spreadsheet_import', 'portal', 'legacy_import')",
        name: "tax_returns_source_check"
      t.check_constraint "priority IN ('normal', 'high', 'urgent')", name: "tax_returns_priority_check"
      t.check_constraint "filing_status IN ('not_filed', 'ready_to_file', #{FILED_STATUSES.map { |status| "'#{status}'" }.join(', ')})",
        name: "tax_returns_filing_status_check"
      t.check_constraint "signature_status IN ('not_needed', 'requested', 'signed', 'waived')", name: "tax_returns_signature_status_check"
      # The signature-before-filing guard in the row itself: a filed status
      # or filed_at needs a signed or waived signature.
      t.check_constraint <<~SQL.squish, name: "tax_returns_signature_before_filing"
        signature_status IN ('signed', 'waived')
        OR (filing_status NOT IN (#{FILED_STATUSES.map { |status| "'#{status}'" }.join(', ')}) AND filed_at IS NULL)
      SQL
      t.check_constraint "tax_outcome_status IN ('unknown', 'refund', 'tax_due', 'no_balance')", name: "tax_returns_tax_outcome_status_check"
      t.check_constraint "tax_outcome_status IN ('refund', 'tax_due') OR tax_outcome_amount_cents = 0",
        name: "tax_returns_tax_outcome_amount_status"
      %w[tax_outcome_amount_cents base_fee_cents discount_amount_cents amount_paid_cents].each do |column|
        t.check_constraint "#{column} BETWEEN 0 AND #{MAX_CENTS}", name: "tax_returns_#{column}_check"
      end
      t.check_constraint "discount_amount_cents = 0 OR coalesce(char_length(btrim(discount_reason)), 0) >= 1",
        name: "tax_returns_discount_reason_required"
      # Every fee line is an object with a string label and whole,
      # non-negative amount_cents; the model checks lengths and keys.
      t.check_constraint <<~SQL.squish, name: "tax_returns_fee_line_items_check"
        CASE WHEN jsonb_typeof(fee_line_items) = 'array' THEN jsonb_array_length(fee_line_items) <= 50
          AND NOT jsonb_path_exists(fee_line_items, '$[*] ? (@.type() != "object" || !exists(@.amount_cents)
            || @.amount_cents.type() != "number" || @.amount_cents < 0 || @.amount_cents > #{MAX_CENTS}
            || @.amount_cents != @.amount_cents.floor() || !exists(@.label) || @.label.type() != "string")')
        ELSE false END
      SQL
      t.check_constraint "payment_status IN ('unpaid', 'partially_paid', 'paid', 'waived')", name: "tax_returns_payment_status_check"
      t.check_constraint "notice_category IS NULL OR notice_category IN ('income_tax', 'guam_grt', 'other')",
        name: "tax_returns_notice_category_check"
      t.check_constraint <<~SQL.squish, name: "tax_returns_notice_fields_only_on_notices"
        return_type = 'notice' OR (notice_category IS NULL AND notice_number IS NULL AND notice_received_on IS NULL
          AND payroll_notice_reference IS NULL)
      SQL
      t.check_constraint "related_tax_return_id IS NULL OR related_tax_return_id <> id", name: "tax_returns_related_not_self"
      {
        drt_confirmation: 100, irs_confirmation: 100, notice_number: 100, payroll_notice_reference: 200,
        legacy_assigned_actor_name: 200, legacy_reviewed_actor_name: 200, discount_reason: 500,
        tax_outcome_notes: 2_000, payment_notes: 2_000, notes: 10_000
      }.each do |column, limit|
        t.check_constraint "#{column} IS NULL OR char_length(#{column}) <= #{limit}", name: "tax_returns_#{column}_length"
      end
      t.check_constraint "legacy_source_id IS NULL OR char_length(btrim(legacy_source_id)) BETWEEN 1 AND 200",
        name: "tax_returns_legacy_source_id_check"
    end
    add_index :tax_returns, %i[id organization_id], unique: true, name: "idx_tax_returns_tenant_key"
    add_index :tax_returns, %i[organization_id tax_client_id tax_year return_type form_type], unique: true,
      name: "idx_tax_returns_unique_work_item"
    add_index :tax_returns, %i[organization_id legacy_source_id], unique: true, where: "legacy_source_id IS NOT NULL",
      name: "idx_tax_returns_legacy_source"
    add_index :tax_returns, %i[tax_client_id organization_id], name: "idx_tax_returns_client"
    add_index :tax_returns, %i[organization_id tax_workflow_stage_id], name: "idx_tax_returns_org_stage"
    add_index :tax_returns, %i[organization_id tax_year return_type], name: "idx_tax_returns_org_year_type"
    add_index :tax_returns, %i[organization_id assigned_to_id], name: "idx_tax_returns_org_assignee"
    add_index :tax_returns, %i[organization_id due_on], name: "idx_tax_returns_org_due_on"
    add_index :tax_returns, %i[reviewed_by_id organization_id], where: "reviewed_by_id IS NOT NULL",
      name: "idx_tax_returns_reviewer"
    add_index :tax_returns, %i[related_tax_return_id organization_id], where: "related_tax_return_id IS NOT NULL",
      name: "idx_tax_returns_related"
    add_tenant_foreign_key :tax_returns, :tax_clients, :tax_client_id
    add_tenant_foreign_key :tax_returns, :tax_workflow_stages, :tax_workflow_stage_id
    add_tenant_foreign_key :tax_returns, :tax_returns, :related_tax_return_id
    add_tenant_foreign_key :tax_returns, :users, :assigned_to_id
    add_tenant_foreign_key :tax_returns, :users, :reviewed_by_id

    create_table :tax_return_income_sources do |t|
      t.bigint :organization_id, null: false
      t.bigint :tax_return_id, null: false
      t.string :source_type
      t.string :payer_name, null: false
      t.text :notes
      t.timestamps null: false

      t.check_constraint <<~SQL.squish, name: "tax_return_income_sources_source_type_check"
        source_type IS NULL OR source_type IN ('w2', '1099', '1099_misc', '1099_int', '1099_div', '1099_nec', '1099_r',
          '1099_ssa', 'business', 'rental', 'investment', 'retirement', 'social_security', 'other')
      SQL
      t.check_constraint "char_length(btrim(payer_name)) BETWEEN 1 AND 200", name: "tax_return_income_sources_payer_name_check"
      t.check_constraint "notes IS NULL OR char_length(notes) <= 2000", name: "tax_return_income_sources_notes_check"
    end
    add_index :tax_return_income_sources, %i[organization_id tax_return_id], name: "idx_tax_return_income_sources_org_return"
    add_index :tax_return_income_sources, %i[tax_return_id organization_id], name: "idx_tax_return_income_sources_return"
    add_tenant_foreign_key :tax_return_income_sources, :tax_returns, :tax_return_id

    create_table :tax_return_workflow_events do |t|
      t.bigint :organization_id, null: false
      t.bigint :tax_return_id, null: false
      t.string :event_type, null: false
      t.string :description, null: false
      t.string :old_value
      t.string :new_value
      t.jsonb :metadata, null: false, default: {}
      t.string :actor_type, null: false
      t.references :actor_user, index: false, foreign_key: { to_table: :users, on_delete: :restrict }
      t.string :actor_name
      t.string :actor_email
      t.string :legacy_actor_name
      t.string :legacy_actor_email
      t.timestamptz :occurred_at, null: false, default: -> { "CURRENT_TIMESTAMP" }
      t.timestamptz :created_at, null: false, default: -> { "CURRENT_TIMESTAMP" }

      t.check_constraint "event_type ~ '#{SLUG}'", name: "tax_return_workflow_events_event_type_check"
      t.check_constraint "char_length(btrim(description)) BETWEEN 1 AND 500", name: "tax_return_workflow_events_description_check"
      t.check_constraint "old_value IS NULL OR char_length(old_value) <= 500", name: "tax_return_workflow_events_old_value_check"
      t.check_constraint "new_value IS NULL OR char_length(new_value) <= 500", name: "tax_return_workflow_events_new_value_check"
      t.check_constraint "jsonb_typeof(metadata) = 'object'", name: "tax_return_workflow_events_metadata_object"
      t.check_constraint "actor_type IN ('staff', 'tax_client', 'system', 'legacy')", name: "tax_return_workflow_events_actor_type_check"
      # Staff and client events name their user; a legacy event (a former
      # employee from the practice's old system) keeps the name it had.
      t.check_constraint <<~SQL.squish, name: "tax_return_workflow_events_actor_attribution"
        (actor_type IN ('staff', 'tax_client') AND actor_user_id IS NOT NULL)
        OR (actor_type = 'legacy' AND coalesce(char_length(btrim(legacy_actor_name)), 0) >= 1)
        OR actor_type = 'system'
      SQL
      %w[actor_name legacy_actor_name].each do |column|
        t.check_constraint "#{column} IS NULL OR char_length(#{column}) <= 200", name: "tax_return_workflow_events_#{column}_length"
      end
      %w[actor_email legacy_actor_email].each do |column|
        t.check_constraint "#{column} IS NULL OR char_length(#{column}) <= 320", name: "tax_return_workflow_events_#{column}_length"
      end
    end
    add_index :tax_return_workflow_events, %i[organization_id tax_return_id occurred_at],
      name: "idx_tax_return_workflow_events_org_return_occurred"
    add_index :tax_return_workflow_events, %i[tax_return_id organization_id], name: "idx_tax_return_workflow_events_return"
    add_index :tax_return_workflow_events, :actor_user_id, where: "actor_user_id IS NOT NULL",
      name: "idx_tax_return_workflow_events_actor"
    add_tenant_foreign_key :tax_return_workflow_events, :tax_returns, :tax_return_id

    TABLES.each do |table|
      add_foreign_key table, :organizations, on_delete: :restrict unless foreign_key_exists?(table, :organizations)
      RlsDatabase.install_tax_policy!(connection, table)
    end
    execute TaxReturnWorkflowGuards.schema_sql(current_schema)
  end

  def down
    execute "SET LOCAL lock_timeout = '5s'"
    execute TaxReturnWorkflowGuards.drop_sql(current_schema)
    TABLES.reverse_each { |table| drop_table table }
  end

  private

  def current_schema
    select_value("SELECT current_schema()")
  end

  def add_tenant_foreign_key(table, parent, column)
    add_foreign_key table, parent, column: [ column, :organization_id ], primary_key: %i[id organization_id],
      name: "fk_#{table}_#{column.to_s.delete_suffix('_id')}_tenant", on_delete: :restrict
  end
end
