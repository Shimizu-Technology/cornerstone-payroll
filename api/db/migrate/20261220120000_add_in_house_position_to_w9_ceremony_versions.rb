# frozen_string_literal: true

# Counsel item 12c. Lets an approved W-9 wording record our own in-house
# position while Guam DRT has not answered, in its own columns, so the DRT
# columns keep meaning only that DRT confirmed. Both columns are set together
# when the row is inserted; the append-only triggers are unchanged. Existing
# rows keep both empty. Rolling back refuses while a row relies on the position.
class AddInHousePositionToW9CeremonyVersions < ActiveRecord::Migration[8.1]
  TABLE = :w9_ceremony_versions
  CONSTRAINT = :w9_ceremony_in_house_check

  def up
    execute "SET LOCAL lock_timeout = '5s'"
    add_column TABLE, :in_house_position_at, :datetime
    add_column TABLE, :in_house_position_reference, :string
    add_check_constraint TABLE, <<~SQL.squish, name: CONSTRAINT
      (in_house_position_at IS NULL AND in_house_position_reference IS NULL)
      OR (in_house_position_at IS NOT NULL AND in_house_position_reference IS NOT NULL
        AND length(btrim(in_house_position_reference)) > 0)
    SQL
  end

  def down
    execute "SET LOCAL lock_timeout = '5s'"
    execute "LOCK TABLE #{TABLE} IN ACCESS EXCLUSIVE MODE"
    if select_value("SELECT EXISTS (SELECT 1 FROM #{TABLE} WHERE in_house_position_at IS NOT NULL)")
      raise ActiveRecord::IrreversibleMigration, "A W-9 signing version records an in-house position. Keep the columns."
    end

    remove_check_constraint TABLE, name: CONSTRAINT
    remove_column TABLE, :in_house_position_reference
    remove_column TABLE, :in_house_position_at
  end
end
