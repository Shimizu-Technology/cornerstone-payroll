# frozen_string_literal: true

# p3.02 (#867): a staged prior-provider history draft belongs to one tax year,
# so recording or discarding one year's history keeps another year's draft.
# Existing rows take the tax year their payload names, or else the Guam
# calendar year they were last saved in. The table is RLS-protected, so the
# cross-tenant backfill and rollback guard run with row security off.
class ScopePriorProviderHistoryDraftsByTaxYear < ActiveRecord::Migration[8.1]
  TABLE = :prior_provider_history_drafts
  COMPANY_INDEX = "index_prior_provider_history_drafts_on_company_id"
  TAX_YEAR_INDEX = "idx_prior_provider_history_drafts_company_tax_year"
  CHECK_NAME = "prior_provider_draft_tax_year"

  def up
    execute "SET LOCAL lock_timeout = '5s'"
    execute "SET LOCAL row_security = off"
    execute "LOCK TABLE #{TABLE} IN ACCESS EXCLUSIVE MODE"

    add_column TABLE, :tax_year, :integer
    execute <<~SQL.squish
      UPDATE #{TABLE}
      SET tax_year = CASE
        WHEN btrim(payload->>'tax_year') ~ '^0*(20[0-9]{2}|21[0-9]{2}|2200)$'
          THEN regexp_replace(btrim(payload->>'tax_year'), '^0+', '')::integer
        ELSE EXTRACT(YEAR FROM (updated_at AT TIME ZONE 'UTC') AT TIME ZONE 'Pacific/Guam')::integer
      END
    SQL
    change_column_null TABLE, :tax_year, false
    add_check_constraint TABLE, "tax_year >= 2000 AND tax_year <= 2200", name: CHECK_NAME

    remove_index TABLE, name: COMPANY_INDEX
    add_index TABLE, %i[company_id tax_year], unique: true, name: TAX_YEAR_INDEX
  end

  def down
    execute "SET LOCAL lock_timeout = '5s'"
    execute "SET LOCAL row_security = off"
    execute "LOCK TABLE #{TABLE} IN ACCESS EXCLUSIVE MODE"

    multi_year = select_value(<<~SQL.squish)
      SELECT company_id FROM #{TABLE} GROUP BY company_id HAVING COUNT(*) > 1 LIMIT 1
    SQL
    if multi_year
      raise ActiveRecord::IrreversibleMigration,
        "A company has staged prior-provider drafts for more than one tax year; " \
        "record or discard the extra drafts before rolling back"
    end

    remove_index TABLE, name: TAX_YEAR_INDEX
    add_index TABLE, :company_id, unique: true, name: COMPANY_INDEX
    remove_check_constraint TABLE, name: CHECK_NAME
    remove_column TABLE, :tax_year
  end
end
