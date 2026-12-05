# frozen_string_literal: true

# M4.5 p1.01: tracks whether a user has ever received an explicit
# CompanyAssignment so deleting their last explicit grant never silently falls
# back to user.company_id and restores revoked access.
class AddExplicitCompanyAssignmentsToUsers < ActiveRecord::Migration[8.1]
  def up
    execute "SET LOCAL lock_timeout = '5s'"
    add_column :users, :explicit_company_assignments, :boolean, default: false, null: false
    execute "SET LOCAL row_security = off"
    execute <<~SQL
      UPDATE users
      SET explicit_company_assignments = TRUE
      WHERE EXISTS (
        SELECT 1 FROM company_assignments WHERE company_assignments.user_id = users.id
      )
    SQL
  end

  def down
    execute "SET LOCAL lock_timeout = '5s'"
    execute "SET LOCAL row_security = off"
    execute "LOCK TABLE users IN ACCESS EXCLUSIVE MODE"
    execute "LOCK TABLE company_assignments IN SHARE MODE"
    revoked_exists = select_value(<<~SQL)
      SELECT EXISTS (
        SELECT 1 FROM users u
        WHERE u.explicit_company_assignments = TRUE
          AND NOT EXISTS (SELECT 1 FROM company_assignments ca WHERE ca.user_id = u.id)
      )
    SQL
    if ActiveModel::Type::Boolean.new.cast(revoked_exists)
      raise ActiveRecord::IrreversibleMigration,
        "Users with revoked explicit company assignments exist; dropping explicit_company_assignments would restore legacy home-company fallback."
    end

    remove_column :users, :explicit_company_assignments
  end
end
