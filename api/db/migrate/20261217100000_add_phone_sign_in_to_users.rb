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
    # Any E.164 number; which regions new sign-ups may use is configuration
    # (config/phone_sign_in_regions.yml, PHONE_SIGN_IN_REGIONS).
    add_check_constraint :users, "sign_in_phone_e164 IS NULL OR sign_in_phone_e164 ~ '^\\+[1-9][0-9]{6,14}$'",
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
    # A phone login staff replaced after a number change (EmployeeLinks::ReplacePhoneLogin).
    replace_deactivation_reasons(%w[last_employee_link_closed pending_sign_up_closed deactivated phone_login_replaced])
  end

  def down
    execute "SET LOCAL lock_timeout = '5s'"
    if select_value("SELECT EXISTS (SELECT 1 FROM users WHERE email IS NULL)")
      raise ActiveRecord::IrreversibleMigration,
        "Employee logins without an email exist (phone sign-ins, and closed or replaced ones). Give each an email and clear " \
        "its sign-in phone before rolling back."
    end

    if select_value("SELECT EXISTS (SELECT 1 FROM users WHERE deactivation_reason = 'phone_login_replaced')")
      raise ActiveRecord::IrreversibleMigration, "Replaced phone logins exist; they can't be described without this migration."
    end

    replace_deactivation_reasons(%w[last_employee_link_closed pending_sign_up_closed deactivated])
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

  private

  def replace_deactivation_reasons(reasons)
    remove_check_constraint :users, name: "users_deactivation_reason_check"
    list = reasons.map { |reason| connection.quote(reason) }.join(", ")
    add_check_constraint :users, "deactivation_reason IS NULL OR deactivation_reason IN (#{list})",
      name: "users_deactivation_reason_check"
  end
end
