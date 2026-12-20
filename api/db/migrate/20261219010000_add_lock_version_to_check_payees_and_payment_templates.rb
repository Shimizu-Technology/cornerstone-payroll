# frozen_string_literal: true

# Checks & payments Phase D follow-up (#1414): optimistic locking on saved
# payees and payment templates so concurrent edits don't silently overwrite
# each other. Both tables already exist under company RLS; no new tables or
# RLS changes.
class AddLockVersionToCheckPayeesAndPaymentTemplates < ActiveRecord::Migration[8.1]
  def up
    execute "SET LOCAL lock_timeout = '5s'"
    add_column :check_payees, :lock_version, :integer, default: 0, null: false
    add_column :check_payment_templates, :lock_version, :integer, default: 0, null: false
  end

  def down
    execute "SET LOCAL lock_timeout = '5s'"
    remove_column :check_payment_templates, :lock_version
    remove_column :check_payees, :lock_version
  end
end
