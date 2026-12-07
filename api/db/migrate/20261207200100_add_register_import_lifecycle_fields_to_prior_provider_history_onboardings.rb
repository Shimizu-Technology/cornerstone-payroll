# frozen_string_literal: true

# M4.5 p3.03: additive, reversible lifecycle fields on prior-provider
# onboardings.
#   requires_admin_activation: set when history is recorded under
#     payroll.register_import or for a client with other-year payroll, so
#     activation and reversal need client administration even after the switch
#     is turned off. Existing rows keep false (single-year behavior).
#   takeover_quarter_*: the operator's explicit confirmation, at activation, of
#     who files the takeover quarter and who remitted its pre-takeover deposits
#     when the takeover date falls mid-quarter. All set together or all blank.
# Existing rows only gain defaults; the constraint and foreign key validate
# against rows that are all blank, with row security off so every row is seen.
class AddRegisterImportLifecycleFieldsToPriorProviderHistoryOnboardings < ActiveRecord::Migration[8.1]
  CONFIRMATION_CONSTRAINT = "prior_provider_takeover_quarter_confirmation"

  def up
    execute "SET LOCAL lock_timeout = '5s'"
    execute "SET LOCAL row_security = off"
    change_table :prior_provider_history_onboardings, bulk: true do |t|
      t.boolean :requires_admin_activation, default: false, null: false
      t.string :takeover_quarter_filing_party
      t.string :takeover_quarter_deposit_custody
      t.text :takeover_quarter_receipt_notes
      t.datetime :takeover_quarter_confirmed_at
      t.bigint :takeover_quarter_confirmed_by_id
    end
    add_index :prior_provider_history_onboardings, :takeover_quarter_confirmed_by_id,
      name: "idx_prior_provider_quarter_confirmed_by"
    add_foreign_key :prior_provider_history_onboardings, :users, column: :takeover_quarter_confirmed_by_id
    add_check_constraint :prior_provider_history_onboardings, <<~SQL.squish, name: CONFIRMATION_CONSTRAINT
      (takeover_quarter_filing_party IS NULL AND takeover_quarter_deposit_custody IS NULL
        AND takeover_quarter_receipt_notes IS NULL AND takeover_quarter_confirmed_at IS NULL
        AND takeover_quarter_confirmed_by_id IS NULL)
      OR (takeover_quarter_filing_party IN ('external_provider', 'cornerstone')
        AND takeover_quarter_deposit_custody IN ('prior_provider', 'client')
        AND char_length(btrim(takeover_quarter_receipt_notes)) BETWEEN 1 AND 2000
        AND takeover_quarter_confirmed_at IS NOT NULL AND takeover_quarter_confirmed_by_id IS NOT NULL)
    SQL
  end

  def down
    execute "SET LOCAL lock_timeout = '5s'"
    execute "SET LOCAL row_security = off"
    execute "LOCK TABLE prior_provider_history_onboardings IN ACCESS EXCLUSIVE MODE"
    retained = connection.select_value(<<~SQL)
      SELECT EXISTS (
        SELECT 1 FROM prior_provider_history_onboardings
        WHERE requires_admin_activation OR takeover_quarter_confirmed_at IS NOT NULL
      )
    SQL
    if retained
      raise ActiveRecord::IrreversibleMigration,
        "Admin-activation bindings and takeover-quarter confirmations are retained evidence. Roll back the application code instead."
    end

    remove_check_constraint :prior_provider_history_onboardings, name: CONFIRMATION_CONSTRAINT
    remove_foreign_key :prior_provider_history_onboardings, column: :takeover_quarter_confirmed_by_id
    remove_index :prior_provider_history_onboardings, name: "idx_prior_provider_quarter_confirmed_by"
    change_table :prior_provider_history_onboardings, bulk: true do |t|
      t.remove :takeover_quarter_confirmed_by_id, :takeover_quarter_confirmed_at, :takeover_quarter_receipt_notes,
        :takeover_quarter_deposit_custody, :takeover_quarter_filing_party, :requires_admin_activation
    end
  end
end
