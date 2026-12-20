# frozen_string_literal: true

# Cutoff notices (W-D):
# - a 48-hour stage before the 24-hour one;
# - client managers acknowledge from the client portal;
# - a reminder email four hours before the cutoff. It has days_before 0, so the
#   existing once-only index also keeps it to one per recipient.
# Every change widens a rule, so code from before this migration keeps working.
class ExtendTimekeepingCutoffNotices < ActiveRecord::Migration[8.1]
  ACKS = :timekeeping_cutoff_acknowledgements
  REMINDERS = :timekeeping_cutoff_reminder_deliveries

  def up
    execute "SET LOCAL lock_timeout = '5s'"
    replace_acknowledgement_checks(stages: %w[48h 24h 4h locked], manager_surfaces: %w[staff supervisor client])

    add_column REMINDERS, :reminder_kind, :string, default: "day", null: false
    replace_check REMINDERS, :tk_cutoff_reminders_days_check,
      "(reminder_kind = 'day' AND days_before IN (1, 2)) OR (reminder_kind = 'four_hour' AND days_before = 0)"
  end

  def down
    execute "SET LOCAL lock_timeout = '5s'"
    execute "SET LOCAL row_security = off"
    execute "LOCK TABLE #{ACKS}, #{REMINDERS} IN ACCESS EXCLUSIVE MODE"
    if exists?(ACKS, "stage = '48h' OR surface = 'client'") || exists?(REMINDERS, "reminder_kind = 'four_hour'")
      raise ActiveRecord::IrreversibleMigration,
        "Cutoff notice history must be retained. Roll back the application code and keep these rules."
    end

    replace_check REMINDERS, :tk_cutoff_reminders_days_check, "days_before IN (1, 2)"
    remove_column REMINDERS, :reminder_kind
    replace_acknowledgement_checks(stages: %w[24h 4h locked], manager_surfaces: %w[staff supervisor])
  end

  private

  def exists?(table, condition)
    connection.select_value("SELECT EXISTS (SELECT 1 FROM #{table} WHERE #{condition})")
  end

  def replace_acknowledgement_checks(stages:, manager_surfaces:)
    replace_check ACKS, :tk_cutoff_acks_stage_check, "stage IN (#{list(stages)})"
    replace_check ACKS, :tk_cutoff_acks_surface_check, "surface IN (#{list(manager_surfaces + %w[kiosk phone])})"
    replace_check ACKS, :tk_cutoff_acks_actor_check, <<~SQL.squish
      (user_id IS NOT NULL AND employee_id IS NULL AND surface IN (#{list(manager_surfaces)}))
      OR (employee_id IS NOT NULL AND user_id IS NULL AND surface IN ('kiosk', 'phone'))
    SQL
  end

  def replace_check(table, name, expression)
    remove_check_constraint table, name: name
    add_check_constraint table, expression, name: name
  end

  def list(values)
    values.map { |value| connection.quote(value) }.join(", ")
  end
end
