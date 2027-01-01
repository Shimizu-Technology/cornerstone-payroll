# frozen_string_literal: true

require_relative "support/tax_return_review_guards"

class RequireTaxReturnReview < ActiveRecord::Migration[8.1]
  def up
    execute "SET LOCAL lock_timeout = '5s'"
    add_column :tax_workflow_stages, :requires_review_before_entry, :boolean, null: false, default: false
    add_column :tax_practice_settings, :self_approval_policy, :string, null: false, default: "admins_with_reason"
    add_column :tax_returns, :review_approval_event_id, :bigint
    add_column :tax_returns, :review_rule_exempt, :boolean, null: false, default: false
    add_column :tax_returns, :review_preparer_ids, :bigint, array: true, null: false, default: []

    backfill

    add_check_constraint :tax_returns, <<~SQL.squish, name: TaxReturnReviewGuards::FILING_CHECK
      return_type = 'notice' OR review_rule_exempt OR review_approval_event_id IS NOT NULL
        OR (filed_at IS NULL AND filing_status NOT IN (#{TaxReturnReviewGuards.filed_statuses_sql}))
    SQL
    add_check_constraint :tax_practice_settings,
      "self_approval_policy IN (#{quoted(TaxReturnReviewGuards::POLICIES)})", name: "tax_practice_settings_self_approval_policy_check"
    execute TaxReturnReviewGuards.schema_sql(current_schema)
  end

  def down
    execute "SET LOCAL lock_timeout = '5s'"
    execute TaxReturnReviewGuards.drop_sql(current_schema)
    remove_check_constraint :tax_returns, name: TaxReturnReviewGuards::FILING_CHECK
    remove_check_constraint :tax_practice_settings, name: "tax_practice_settings_self_approval_policy_check"
    remove_columns :tax_returns, :review_approval_event_id, :review_rule_exempt, :review_preparer_ids
    remove_column :tax_workflow_stages, :requires_review_before_entry
    remove_column :tax_practice_settings, :self_approval_policy
  end

  private

  def backfill
    execute "SET LOCAL row_security = on"
    execute "SELECT set_config('app.rls_mode', 'tax_system', true), set_config('app.tax_scope', 'system', true)"
    execute <<~SQL
      UPDATE tax_workflow_stages SET requires_review_before_entry = true
      WHERE platform_default_key IN (#{quoted(TaxReturnReviewGuards::DEFAULT_STAGE_KEYS)});
      UPDATE tax_returns r SET review_rule_exempt = true
      WHERE r.return_type <> 'notice' AND (r.filed_at IS NOT NULL OR r.filing_status IN (#{TaxReturnReviewGuards.filed_statuses_sql}) OR EXISTS (
        SELECT 1 FROM tax_workflow_stages s
        WHERE s.id = r.tax_workflow_stage_id AND s.organization_id = r.organization_id AND s.requires_review_before_entry
      ));

      WITH preparers AS (
        SELECT id AS return_id, assigned_to_id AS preparer FROM tax_returns WHERE assigned_to_id IS NOT NULL
        UNION
        SELECT e.tax_return_id, historical.id::bigint
        FROM tax_return_workflow_events e
        CROSS JOIN LATERAL (VALUES (e.metadata->>'from_user_id'), (e.metadata->>'to_user_id')) AS historical(id)
        WHERE e.event_type = 'assigned' AND historical.id ~ '^[1-9][0-9]{0,18}$'
          AND CASE WHEN historical.id ~ '^[1-9][0-9]{0,18}$' THEN historical.id::numeric <= 9223372036854775807 END
      ), grouped AS (
        SELECT return_id, array_agg(preparer ORDER BY preparer) AS ids FROM preparers GROUP BY return_id
      )
      UPDATE tax_returns r SET review_preparer_ids = g.ids FROM grouped g WHERE r.id = g.return_id;
    SQL
    execute "SELECT set_config('app.rls_mode', '', true), set_config('app.tax_scope', '', true)"
  end

  def quoted(values)
    values.map { |value| connection.quote(value) }.join(", ")
  end

  def current_schema
    select_value("SELECT current_schema()")
  end
end
