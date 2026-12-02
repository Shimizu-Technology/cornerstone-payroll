# frozen_string_literal: true

# Issue #742: a W-4 correction links to the election it corrects, so an exact
# retry is recognized from the link and no longer from the "Correction to
# election #<id>:" text in the reason. The column is nullable and unbackfilled:
# the append-only trigger refuses UPDATE, and corrections recorded before this
# change keep matching on that reason text (W4PaperEntryService). The foreign
# key and its check are added NOT VALID so the exclusive lock stays brief;
# 20261202160100 builds the index and validates both.
class AddCorrectsElectionToEmployeeW4Elections < ActiveRecord::Migration[8.1]
  TABLE = :employee_w4_elections
  FOREIGN_KEY = "fk_employee_w4_elections_corrects_same_worker"
  CHECK = "employee_w4_elections_corrects_distinct_check"

  def up
    execute "SET LOCAL lock_timeout = '5s'"
    add_column TABLE, :corrects_election_id, :bigint
    # Same company and same worker as the corrected election. MATCH SIMPLE
    # leaves the key unenforced while corrects_election_id is NULL.
    add_foreign_key TABLE, TABLE,
      column: %i[corrects_election_id company_id employee_id],
      primary_key: %i[id company_id employee_id],
      name: FOREIGN_KEY, on_delete: :restrict, validate: false
    add_check_constraint TABLE, "corrects_election_id IS NULL OR corrects_election_id <> id",
      name: CHECK, validate: false
  end

  def down
    execute "SET LOCAL lock_timeout = '5s'"
    execute "LOCK TABLE #{TABLE} IN ACCESS EXCLUSIVE MODE"
    # Dropping the column would erase which election a correction replaced,
    # which retry recognition now depends on. Refuse instead.
    if select_value("SELECT EXISTS (SELECT 1 FROM #{TABLE} WHERE corrects_election_id IS NOT NULL)")
      raise ActiveRecord::IrreversibleMigration, "W-4 corrections already use corrects_election_id; roll forward instead."
    end
    remove_check_constraint TABLE, name: CHECK
    remove_foreign_key TABLE, name: FOREIGN_KEY
    remove_column TABLE, :corrects_election_id
  end
end
