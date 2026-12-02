# frozen_string_literal: true

# Issue #742: a scan of a paper W-4 recorded before W4-2b links to an election
# whose source is staff, client_direct, client_approved or employee_creation.
# The upload row records that, so reports can tell those scans apart without
# touching the append-only election. A constant default makes this a
# metadata-only change, and no UPDATE reaches the append-only trigger.
class AddLinkedToLegacySourceToEmployeeSignedFormUploads < ActiveRecord::Migration[8.1]
  def up
    execute "SET LOCAL lock_timeout = '5s'"
    add_column :employee_signed_form_uploads, :linked_to_legacy_source, :boolean, null: false, default: false
  end

  def down
    execute "SET LOCAL lock_timeout = '5s'"
    execute "LOCK TABLE employee_signed_form_uploads IN ACCESS EXCLUSIVE MODE"
    # Dropping the column would erase which scans link to a legacy election.
    if select_value("SELECT EXISTS (SELECT 1 FROM employee_signed_form_uploads WHERE linked_to_legacy_source)")
      raise ActiveRecord::IrreversibleMigration, "Signed form uploads already use linked_to_legacy_source; roll forward instead."
    end
    remove_column :employee_signed_form_uploads, :linked_to_legacy_source
  end
end
