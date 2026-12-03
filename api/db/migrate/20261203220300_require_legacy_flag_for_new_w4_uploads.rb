# frozen_string_literal: true

class RequireLegacyFlagForNewW4Uploads < ActiveRecord::Migration[8.1]
  TABLE = :employee_signed_form_uploads
  CONSTRAINT = :signed_form_uploads_w4_legacy_flag_check

  def up
    TenantScope.as_system(reason: "Require classification for new W-4 uploads") do
      execute "SET LOCAL lock_timeout = '5s'"
      # Existing NULL flags remain unclassified. All current W-4 writers set the flag.
      add_check_constraint TABLE, "form_kind <> 'w4' OR linked_to_legacy_source IS NOT NULL", name: CONSTRAINT, validate: false,
        if_not_exists: true
    end
  end

  def down
    TenantScope.as_system(reason: "Remove the W-4 upload classification constraint") do
      execute "SET LOCAL lock_timeout = '5s'"
      remove_check_constraint TABLE, name: CONSTRAINT, if_exists: true
    end
  end
end
