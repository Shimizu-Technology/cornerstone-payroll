# frozen_string_literal: true

class CreateCheckCatchUps < ActiveRecord::Migration[8.1]
  PAPER = :non_employee_checks_paid_paper_prepared_check
  ORDINARY = "paid_at IS NULL OR payment_method <> 'check' OR printed_at IS NOT NULL OR prepared_at IS NOT NULL"
  TABLES = %i[check_catch_up_previews check_catch_ups].freeze

  def up
    execute "SET LOCAL lock_timeout = '5s'"
    create_table :check_catch_up_previews do |t|
      t.references :company, null: false, foreign_key: true
      t.references :created_by, null: false, foreign_key: { to_table: :users }
      t.date :cutoff, null: false
      t.jsonb :rows, null: false
      t.datetime :saved_at
      t.datetime :executed_at
      t.check_constraint "executed_at IS NULL OR saved_at IS NOT NULL", name: :check_catch_up_preview_execution
      t.timestamps
      t.index %i[id company_id], unique: true
    end

    create_table :check_catch_ups do |t|
      t.references :company, null: false, foreign_key: true
      t.bigint :preview_id, null: false
      t.bigint :non_employee_check_id, null: false
      t.bigint :pay_period_id
      t.references :recorded_by, null: false, foreign_key: { to_table: :users }
      t.string :confirmed_by, null: false
      t.text :note, null: false
      t.date :original_date
      t.date :assumed_date, null: false
      t.bigint :created_allocation_ids, array: true, null: false, default: []
      t.string :recorded_digest, null: false
      t.datetime :reversed_at
      t.references :reversed_by, foreign_key: { to_table: :users }
      t.text :reversal_reason
      t.timestamps
      t.index %i[preview_id non_employee_check_id], unique: true
      t.index :non_employee_check_id, unique: true, where: "reversed_at IS NULL", name: :one_current_check_catch_up
      t.index %i[pay_period_id company_id]
      t.check_constraint "confirmed_by IN ('client', 'staff') AND btrim(note) <> ''", name: :check_catch_up_confirmation
      t.check_constraint "(reversed_at IS NULL AND reversed_by_id IS NULL AND reversal_reason IS NULL) OR
        (reversed_at IS NOT NULL AND reversed_by_id IS NOT NULL AND reversal_reason IS NOT NULL AND btrim(reversal_reason) <> '')",
        name: :check_catch_up_reversal
    end
    { preview_id: :check_catch_up_previews, non_employee_check_id: :non_employee_checks, pay_period_id: :pay_periods }.each do |column, table|
      add_foreign_key :check_catch_ups, table, column: [ column, :company_id ], primary_key: %i[id company_id]
    end

    execute File.read(Rails.root.join("db/rls_policies.sql"))
    TABLES.each do |table|
      execute "SELECT pg_temp.install_company_policy(current_schema(), '#{table}', NULL, NULL, false)"
      %w[ENABLE FORCE].zip(%w[relrowsecurity relforcerowsecurity]).each do |action, flag|
        if connection.select_value("SELECT #{flag} FROM pg_class WHERE oid = 'non_employee_checks'::regclass")
          execute "ALTER TABLE #{table} #{action} ROW LEVEL SECURITY"
        end
      end
    end

    add_column :non_employee_checks, :issued_outside_app, :boolean, default: false, null: false
    remove_check_constraint :non_employee_checks, name: PAPER
    add_check_constraint :non_employee_checks, "#{ORDINARY} OR issued_outside_app", name: PAPER
    add_check_constraint :non_employee_checks, "NOT issued_outside_app OR
      (paid_at IS NOT NULL AND payment_method = 'check' AND printed_at IS NULL AND print_count = 0 AND
       prepared_at IS NULL AND prepared_source_updated_at IS NULL)", name: :non_employee_checks_outside_issue_check
  end

  def down
    execute "SET LOCAL lock_timeout = '5s'"
    execute "SET LOCAL app.rls_mode = 'system'"
    execute "LOCK TABLE check_catch_ups IN ACCESS EXCLUSIVE MODE"
    if connection.select_value("SELECT EXISTS (SELECT 1 FROM check_catch_ups)")
      raise ActiveRecord::IrreversibleMigration, "Retain recorded check history"
    end

    remove_check_constraint :non_employee_checks, name: PAPER
    add_check_constraint :non_employee_checks, ORDINARY, name: PAPER
    remove_check_constraint :non_employee_checks, name: :non_employee_checks_outside_issue_check
    remove_column :non_employee_checks, :issued_outside_app
    TABLES.reverse_each { |table| drop_table table }
  end
end
