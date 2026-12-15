# frozen_string_literal: true

require_relative "support/tax_audit_log_guards"

# Phase 2 build-ahead (#969): the isolated, append-only Tax audit log. It is
# never a Payroll protected table: the Tax policies (staff SELECT for its own
# organization, the Tax system scope for everything) are enabled and forced
# here unconditionally, payroll_app gets SELECT only, and every write goes
# through the SECURITY DEFINER tax_audit_log_append.
#
# organization_id is null only for an entry no organization owns (a Tax
# system scope run across organizations, or a denial before the organization
# is known). The tax_isolation policy compares organization_id with the
# scope's organization, so those rows are visible to the Tax system scope and
# never to any organization's staff. A legacy_source_id needs an organization,
# so the partial unique index always makes Phase 4 imports idempotent.
class CreateTaxAuditLogs < ActiveRecord::Migration[8.1]
  TABLE = TaxAuditLogGuards::TABLE

  def up
    execute "SET LOCAL lock_timeout = '5s'"

    create_table :tax_audit_logs do |t|
      t.references :organization, index: false, foreign_key: { on_delete: :restrict }
      t.references :actor_user, index: false, foreign_key: { to_table: :users, on_delete: :restrict }
      t.string :actor_type, null: false
      t.string :actor_label
      t.string :event_category, null: false
      t.string :action, null: false
      t.string :outcome, null: false
      t.integer :http_status
      t.string :resource_type
      t.string :resource_id
      t.bigint :tax_client_id
      t.text :reason
      t.string :ip_address
      t.string :user_agent
      t.string :request_id
      t.jsonb :metadata, null: false, default: {}
      t.timestamptz :occurred_at, null: false, default: -> { "CURRENT_TIMESTAMP" }
      t.timestamptz :created_at, null: false, default: -> { "CURRENT_TIMESTAMP" }
      t.string :legacy_source_id
      t.string :legacy_actor_name
      t.string :legacy_actor_email

      t.check_constraint "actor_type IN ('staff', 'tax_client', 'public_intake', 'system', 'anonymous')",
        name: "tax_audit_logs_actor_type_check"
      t.check_constraint "event_category IN ('read', 'download', 'upload', 'export', 'mutation', 'security', 'system_scope')",
        name: "tax_audit_logs_event_category_check"
      t.check_constraint "outcome IN ('success', 'denied', 'error')", name: "tax_audit_logs_outcome_check"
      t.check_constraint "char_length(btrim(action)) BETWEEN 1 AND 200", name: "tax_audit_logs_action_check"
      t.check_constraint "http_status IS NULL OR http_status BETWEEN 100 AND 599", name: "tax_audit_logs_http_status_check"
      t.check_constraint "jsonb_typeof(metadata) = 'object'", name: "tax_audit_logs_metadata_object"
      t.check_constraint "legacy_source_id IS NULL OR organization_id IS NOT NULL",
        name: "tax_audit_logs_legacy_source_organization_check"
    end

    add_index :tax_audit_logs, [ :organization_id, :legacy_source_id ], unique: true,
      where: "legacy_source_id IS NOT NULL", name: "idx_tax_audit_logs_legacy_source"
    add_index :tax_audit_logs, [ :organization_id, :occurred_at ], order: { occurred_at: :desc },
      name: "idx_tax_audit_logs_org_occurred_at"
    add_index :tax_audit_logs, [ :organization_id, :tax_client_id, :occurred_at ], order: { occurred_at: :desc },
      name: "idx_tax_audit_logs_org_client_occurred_at"
    add_index :tax_audit_logs, [ :organization_id, :event_category, :occurred_at ], order: { occurred_at: :desc },
      name: "idx_tax_audit_logs_org_category_occurred_at"
    add_index :tax_audit_logs, [ :actor_user_id, :occurred_at ], order: { occurred_at: :desc },
      name: "idx_tax_audit_logs_actor_occurred_at"

    RlsDatabase.install_tax_policy!(connection, TABLE, staff: :select)
    execute TaxAuditLogGuards.schema_sql(current_schema)
  end

  def down
    execute "SET LOCAL lock_timeout = '5s'"
    execute TaxAuditLogGuards.drop_sql(current_schema)
    drop_table :tax_audit_logs
  end

  private

  def current_schema
    select_value("SELECT current_schema()")
  end
end
