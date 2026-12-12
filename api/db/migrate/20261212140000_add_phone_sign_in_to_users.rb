# frozen_string_literal: true

# Employee app phone sign-in (docs/EMPLOYEE_APP_PHONE_SIGN_IN.md): an
# employee-app login may have a sign-in phone instead of an email. Every other
# login keeps its email, which the check constraint holds at the database.
#
# sign_in_phone_e164: the US/Guam mobile number the person signs in with.
# pending_clerk_user_id: the Clerk user Payroll created for an unfinished
#   phone sign-up; binding accepts only that exact Clerk user.
# sign_in_phone_verified_at: when a text-code sign-in proved the phone (bind).
#
# The new columns start empty, so the index build and constraint checks scan
# the table once without blocking for long; lock_timeout keeps the migration
# from queueing behind a long transaction.
class AddPhoneSignInToUsers < ActiveRecord::Migration[8.1]
  def up
    execute "SET LOCAL lock_timeout = '5s'"
    add_column :users, :sign_in_phone_e164, :string
    add_column :users, :pending_clerk_user_id, :string
    add_column :users, :sign_in_phone_verified_at, :datetime
    change_column_null :users, :email, true
    add_index :users, :sign_in_phone_e164, unique: true, where: "sign_in_phone_e164 IS NOT NULL",
      name: "index_users_on_sign_in_phone_e164"
    add_index :users, :pending_clerk_user_id, unique: true, where: "pending_clerk_user_id IS NOT NULL",
      name: "index_users_on_pending_clerk_user_id"
    add_check_constraint :users, "sign_in_phone_e164 IS NULL OR sign_in_phone_e164 ~ '^\\+1[2-9][0-9]{2}[2-9][0-9]{6}$'",
      name: "users_sign_in_phone_e164_format"
    add_check_constraint :users, "sign_in_phone_e164 IS NULL OR role = 7", name: "users_sign_in_phone_employee_only"
    # A phone sign-up that closed before anyone signed in may give up its
    # number (inactive, never bound) so someone else can sign up with it.
    add_check_constraint :users,
      "email IS NOT NULL OR (role = 7 AND (sign_in_phone_e164 IS NOT NULL OR (active = false AND clerk_id IS NULL)))",
      name: "users_email_required_unless_phone_employee"
    # Email or phone, never both: an email on a phone login would turn off its
    # phone second-step rule.
    add_check_constraint :users, "email IS NULL OR sign_in_phone_e164 IS NULL", name: "users_email_or_sign_in_phone"
  end

  def down
    execute "SET LOCAL lock_timeout = '5s'"
    if select_value("SELECT EXISTS (SELECT 1 FROM users WHERE email IS NULL)")
      raise ActiveRecord::IrreversibleMigration,
        "Phone-only employee logins exist. Close them (or give each an email) before rolling back."
    end

    remove_check_constraint :users, name: "users_email_or_sign_in_phone", if_exists: true
    remove_check_constraint :users, name: "users_email_required_unless_phone_employee"
    remove_check_constraint :users, name: "users_sign_in_phone_employee_only"
    remove_check_constraint :users, name: "users_sign_in_phone_e164_format"
    remove_index :users, name: "index_users_on_pending_clerk_user_id"
    remove_index :users, name: "index_users_on_sign_in_phone_e164"
    change_column_null :users, :email, false
    remove_column :users, :sign_in_phone_verified_at
    remove_column :users, :pending_clerk_user_id
    remove_column :users, :sign_in_phone_e164
  end
end
