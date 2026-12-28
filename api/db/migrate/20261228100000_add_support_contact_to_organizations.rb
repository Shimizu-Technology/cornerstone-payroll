# frozen_string_literal: true

# The phone number and email a firm's clients call or write to with a
# question (piece 2e). Both are optional and start empty for every firm: the
# firm's own owner or admin fills them in. Nothing is copied from anywhere.
#
# Adding nullable columns without a default rewrites no rows, and code from
# before this change never reads them, so it keeps working mid-deploy. The
# rollback drops both columns and whatever a firm saved in them.
class AddSupportContactToOrganizations < ActiveRecord::Migration[8.1]
  def up
    execute "SET LOCAL lock_timeout = '5s'"

    add_column :organizations, :support_phone, :string
    add_column :organizations, :support_email, :string
  end

  def down
    execute "SET LOCAL lock_timeout = '5s'"

    remove_column :organizations, :support_email
    remove_column :organizations, :support_phone
  end
end
