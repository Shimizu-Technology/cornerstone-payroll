# frozen_string_literal: true

# M4.5 p3.03: validates the NOT VALID foreign key and takeover-quarter check
# constraint added in 20261209140100 in a separate transaction so the schema
# lock is never held during constraint validation.
class ValidateRegisterImportLifecycleConstraints < ActiveRecord::Migration[8.1]
  CONFIRMATION_CONSTRAINT = "prior_provider_takeover_quarter_confirmation"

  def up
    execute "SET LOCAL lock_timeout = '5s'"
    execute "SET LOCAL row_security = off"
    validate_foreign_key :prior_provider_history_onboardings, :users, column: :takeover_quarter_confirmed_by_id
    validate_check_constraint :prior_provider_history_onboardings, name: CONFIRMATION_CONSTRAINT
  end

  def down
    # Validating existing constraints cannot be undone without dropping them;
    # 20261209140100 handles full removal on rollback.
  end
end
