# frozen_string_literal: true

# Issue #742: a scan of a paper W-4 can link to an election whose source is
# staff, client_direct, client_approved or employee_creation, a W-4 entered
# before W4-2b. The upload row records that, so reports can tell those scans
# apart without touching the append-only election.
#
# The column is nullable with no default. NULL means unclassified: every row
# that exists before this migration, some of which already link to those
# sources, and the append-only trigger refuses the UPDATE that would classify
# them. A reader derives the flag for a NULL row from the linked election
# (EmployeeSignedFormUpload#linked_to_legacy_source?). New W-4 uploads always
# store true or false; the check is added NOT VALID so it binds new rows only
# and no existing row is scanned or rewritten.
class AddLinkedToLegacySourceToEmployeeSignedFormUploads < ActiveRecord::Migration[8.1]
  TABLE = :employee_signed_form_uploads
  CHECK = "signed_form_uploads_w4_legacy_flag_check"

  def up
    execute "SET LOCAL lock_timeout = '5s'"
    add_column TABLE, :linked_to_legacy_source, :boolean
    add_check_constraint TABLE, "form_kind <> 'w4' OR linked_to_legacy_source IS NOT NULL",
      name: CHECK, validate: false
  end

  def down
    execute "SET LOCAL lock_timeout = '5s'"
    execute "LOCK TABLE #{TABLE} IN ACCESS EXCLUSIVE MODE"
    # Dropping the column would erase which scans link to a legacy election.
    if select_value("SELECT EXISTS (SELECT 1 FROM #{TABLE} WHERE linked_to_legacy_source IS NOT NULL)")
      raise ActiveRecord::IrreversibleMigration, "Signed form uploads already use linked_to_legacy_source; roll forward instead."
    end
    remove_check_constraint TABLE, name: CHECK
    remove_column TABLE, :linked_to_legacy_source
  end
end
