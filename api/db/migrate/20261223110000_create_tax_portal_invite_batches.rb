# frozen_string_literal: true

require_relative "support/tax_portal_invite_batch_guards"

# Portal invites at scale (Tax Practice, slice B).
#
# 1. tax_portal_invite_batches: one row per group of portal invites a Tax
#    admin starts (bulk), or per single invite's email (single). The job
#    (TaxPortalInviteBatchJob) records each client's result in results, so
#    the page can show progress and per-client outcomes. It is an isolated
#    Tax table: organization_id NOT NULL (pinned by
#    TaxPortalInviteBatchGuards), row level security enabled and forced here
#    with the Tax staff and Tax system policies.
#
# 2. tax_client_account_links.legacy_portal_login: true on a client's self
#    link that the Phase 4 migration staged from an old-portal login
#    (TaxMigration::LegacyUsers#stage_clients!). It picks the invite email's
#    wording ("moved to a new portal") and survives the link being invited,
#    re-invited and accepted. Backfilled for links still staged (an invited
#    self link with no token that no staff member invited) and for links the
#    onboarding campaign invited.
#
# 3. tax_client_account_links.last_invited_at: when the link's current
#    invitation was issued, for the client list's "Invited (date)". Backfilled
#    from updated_at on links that hold an invite token now.
#
# Backfills run in the Tax system scope (FORCE RLS hides every row without
# one). One new table: the Tax RLS table count goes from 26 to 27.
class CreateTaxPortalInviteBatches < ActiveRecord::Migration[8.1]
  TABLE = :tax_portal_invite_batches
  LINKS = :tax_client_account_links
  CAMPAIGN_LINK_ACTION = "tax_portal_onboarding_campaign#invite"

  def up
    execute "SET LOCAL lock_timeout = '5s'"

    create_table TABLE do |t|
      t.references :organization, null: false, index: false, foreign_key: { on_delete: :restrict }
      t.string :kind, null: false
      t.string :request_key, null: false
      t.bigint :started_by_id, null: false
      t.bigint :tax_client_ids, array: true, null: false
      t.bigint :tax_client_account_link_id
      t.boolean :resend_pending, null: false, default: false
      t.jsonb :results, null: false, default: {}
      t.timestamptz :started_at, null: false
      t.timestamptz :finished_at
      t.string :stopped_reason
      t.timestamps null: false

      t.check_constraint "kind IN ('bulk', 'single')", name: "tax_portal_invite_batches_kind_check"
      t.check_constraint "char_length(request_key) BETWEEN 8 AND 100 AND request_key ~ '^[A-Za-z0-9_-]+$'",
        name: "tax_portal_invite_batches_request_key_check"
      t.check_constraint "cardinality(tax_client_ids) BETWEEN 1 AND 5000 AND array_position(tax_client_ids, NULL) IS NULL",
        name: "tax_portal_invite_batches_client_ids_check"
      # A single invite's email names its link and exactly one client.
      t.check_constraint "(kind = 'single') = (tax_client_account_link_id IS NOT NULL) " \
        "AND (kind = 'bulk' OR cardinality(tax_client_ids) = 1)", name: "tax_portal_invite_batches_single_check"
      t.check_constraint "jsonb_typeof(results) = 'object'", name: "tax_portal_invite_batches_results_check"
      t.check_constraint "stopped_reason IS NULL OR (finished_at IS NOT NULL AND char_length(stopped_reason) <= 200)",
        name: "tax_portal_invite_batches_stopped_reason_check"
    end
    add_index TABLE, %i[organization_id request_key], unique: true, name: "idx_tax_portal_invite_batches_request_key"
    add_index TABLE, %i[id organization_id], unique: true, name: "idx_tax_portal_invite_batches_tenant_key"
    add_index TABLE, %i[organization_id kind started_at], name: "idx_tax_portal_invite_batches_org_kind_started"
    add_index TABLE, :started_by_id, name: "idx_tax_portal_invite_batches_started_by"
    add_foreign_key TABLE, :users, column: :started_by_id, name: "fk_tax_portal_invite_batches_started_by", on_delete: :restrict
    add_foreign_key TABLE, LINKS, column: %i[tax_client_account_link_id organization_id], primary_key: %i[id organization_id],
      name: "fk_tax_portal_invite_batches_link_tenant", on_delete: :restrict
    RlsDatabase.install_tax_policy!(connection, TABLE.to_s)
    execute TaxPortalInviteBatchGuards.schema_sql

    add_column LINKS, :legacy_portal_login, :boolean, null: false, default: false
    add_column LINKS, :last_invited_at, :timestamptz
    backfill_links!
  end

  def down
    execute "SET LOCAL lock_timeout = '5s'"
    remove_column LINKS, :last_invited_at
    remove_column LINKS, :legacy_portal_login
    drop_table TABLE
  end

  private

  def backfill_links!
    tax_system do
      execute <<~SQL.squish
        UPDATE #{LINKS} SET legacy_portal_login = true
        WHERE relationship = 'self' AND legacy_portal_login = false
          AND ((status = 'invited' AND invite_token_digest IS NULL AND invited_by_id IS NULL)
            OR id::text IN (SELECT resource_id FROM tax_audit_logs
              WHERE action = #{connection.quote(CAMPAIGN_LINK_ACTION)} AND resource_type = 'TaxClientAccountLink'
                AND outcome = 'success' AND organization_id = #{LINKS}.organization_id))
      SQL
      execute "UPDATE #{LINKS} SET last_invited_at = updated_at WHERE invite_token_digest IS NOT NULL AND last_invited_at IS NULL"
    end
  end

  # The Tax system scope for this transaction only: every organization's rows
  # under FORCE RLS, even when the RLS guard is off.
  def tax_system
    execute "SET LOCAL row_security = on"
    execute "SELECT set_config('app.rls_mode', 'tax_system', true), set_config('app.tax_scope', 'system', true)"
    yield
  ensure
    execute "SELECT set_config('app.rls_mode', '', true), set_config('app.tax_scope', '', true)"
  end
end
