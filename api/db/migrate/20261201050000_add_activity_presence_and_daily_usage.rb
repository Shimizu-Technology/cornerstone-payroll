# frozen_string_literal: true

class AddActivityPresenceAndDailyUsage < ActiveRecord::Migration[8.1]
  def up
    execute "SET LOCAL lock_timeout = '5s'"

    add_column :users, :last_active_company_id, :bigint
    add_column :users, :last_active_area, :string, limit: 120
    add_column :users, :last_active_pay_period_id, :bigint

    add_index :users, :last_active_at, name: "index_users_on_last_active_at"
    add_index :users, :last_active_company_id, name: "index_users_on_last_active_company_id"
    add_index :users, :last_active_pay_period_id, name: "index_users_on_last_active_pay_period_id"

    add_foreign_key :users, :companies, column: :last_active_company_id, on_delete: :nullify
    add_foreign_key :users, :pay_periods, column: :last_active_pay_period_id, on_delete: :nullify

    create_table :user_daily_activities do |t|
      t.references :user, null: false, foreign_key: { on_delete: :cascade }, index: false
      t.references :organization, null: false, foreign_key: { on_delete: :cascade }, index: false
      t.date :activity_date, null: false
      t.string :role_group, null: false, limit: 20
      t.string :area, null: false, limit: 120
      t.integer :hit_count, null: false, default: 1
      t.datetime :last_seen_at, null: false
      t.timestamps null: false

      t.index %i[user_id activity_date area], unique: true, name: "idx_user_daily_activities_unique"
      t.index %i[organization_id activity_date], name: "idx_user_daily_activities_org_date"
      t.index :activity_date, name: "idx_user_daily_activities_date"

      t.check_constraint "role_group IN ('staff', 'client', 'employee')", name: "user_daily_activities_role_group_check"
      t.check_constraint "hit_count > 0", name: "user_daily_activities_hit_count_positive"
    end
  end

  def down
    execute "SET LOCAL lock_timeout = '5s'"

    drop_table :user_daily_activities
    remove_foreign_key :users, column: :last_active_pay_period_id
    remove_foreign_key :users, column: :last_active_company_id
    remove_index :users, name: "index_users_on_last_active_pay_period_id"
    remove_index :users, name: "index_users_on_last_active_company_id"
    remove_index :users, name: "index_users_on_last_active_at"
    remove_column :users, :last_active_pay_period_id
    remove_column :users, :last_active_area
    remove_column :users, :last_active_company_id
  end
end
