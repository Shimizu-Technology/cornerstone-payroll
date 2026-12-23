# frozen_string_literal: true

# Lock reopen: an admin can reopen an AIRE pay period time tracking already
# locked, before its batch was imported or paid. A reopen is one more row in
# the append-only lock-time history, naming the finalized event and batch it
# replaces. Rows stay append-only, so the history keeps every lock and reopen.
class AddLockReopenToAirePayrollCutoffOverrides < ActiveRecord::Migration[8.1]
  def up
    execute "SET LOCAL lock_timeout = '5s'"
    add_reference :aire_payroll_cutoff_overrides, :superseded_aire_payroll_event,
                  foreign_key: { to_table: :aire_payroll_events }, index: { name: "idx_aire_cutoff_overrides_superseded_event" }
    add_column :aire_payroll_cutoff_overrides, :superseded_payroll_batch_id, :string
    remove_check_constraint :aire_payroll_cutoff_overrides, name: "aire_cutoff_overrides_action"
    add_check_constraint :aire_payroll_cutoff_overrides, "action IN ('lock_now', 'change', 'reset', 'reopen')",
                         name: "aire_cutoff_overrides_action"
    add_check_constraint :aire_payroll_cutoff_overrides,
                         "(action = 'reopen') = (superseded_aire_payroll_event_id IS NOT NULL AND " \
                         "length(btrim(COALESCE(superseded_payroll_batch_id, ''))) > 0)",
                         name: "aire_cutoff_overrides_reopen_shape"
  end

  def down
    execute "SET LOCAL lock_timeout = '5s'"
    if select_value("SELECT EXISTS (SELECT 1 FROM aire_payroll_cutoff_overrides WHERE action = 'reopen')")
      raise ActiveRecord::IrreversibleMigration, "Lock reopen history exists and is payroll evidence"
    end

    remove_check_constraint :aire_payroll_cutoff_overrides, name: "aire_cutoff_overrides_reopen_shape"
    remove_check_constraint :aire_payroll_cutoff_overrides, name: "aire_cutoff_overrides_action"
    add_check_constraint :aire_payroll_cutoff_overrides, "action IN ('lock_now', 'change', 'reset')",
                         name: "aire_cutoff_overrides_action"
    remove_column :aire_payroll_cutoff_overrides, :superseded_payroll_batch_id
    remove_reference :aire_payroll_cutoff_overrides, :superseded_aire_payroll_event,
                     foreign_key: { to_table: :aire_payroll_events }, index: { name: "idx_aire_cutoff_overrides_superseded_event" }
  end
end
