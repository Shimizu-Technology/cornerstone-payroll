# frozen_string_literal: true

# WISP security gap G-19: retire the legacy user_invitations table whose
# plaintext token column has no live readers or writers (replaced by Clerk
# metadata + SHA-256 invite_nonce_digest in PayrollInvitation, commit
# 06aed23bf).
class DropLegacyUserInvitations < ActiveRecord::Migration[8.1]
  def up
    execute "SET LOCAL lock_timeout = '5s'"
    drop_table :user_invitations, if_exists: true
  end

  def down
    execute "SET LOCAL lock_timeout = '5s'"
    create_table :user_invitations, if_not_exists: true do |t|
      t.references :company, null: false, foreign_key: true
      t.references :invited_by, null: true, foreign_key: { to_table: :users }
      t.string :email, null: false
      t.string :name
      t.integer :role, null: false, default: 2
      t.string :token, null: false
      t.datetime :invited_at, null: false
      t.datetime :accepted_at
      t.datetime :expires_at, null: false

      t.timestamps
    end

    add_index :user_invitations, :token, unique: true, if_not_exists: true
    add_index :user_invitations, [ :company_id, :email, :accepted_at ],
              name: "idx_user_invitations_company_email",
              if_not_exists: true
  end
end
