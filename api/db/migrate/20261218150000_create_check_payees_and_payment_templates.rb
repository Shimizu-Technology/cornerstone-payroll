# frozen_string_literal: true

# Checks & payments Phase D: per-company saved payees and payment templates.
# Additive only: two new, empty company-scoped tables under the standard
# company RLS policy (EXPECT_RLS +2). A template points at its own company's
# payee through a composite (id, company_id) key, so it can never name another
# company's payee. Payments keep their own payable_to text and never reference
# a saved payee, so renaming or deactivating one never changes a past payment.
class CreateCheckPayeesAndPaymentTemplates < ActiveRecord::Migration[8.1]
  PAYEES = :check_payees
  TEMPLATES = :check_payment_templates
  CHECK_TYPES = %w[
    contractor tax_deposit grt estimated_tax w1_balance swica
    child_support garnishment vendor reimbursement other
  ].freeze
  PERIOD_KINDS = %w[none month quarter year].freeze

  def up
    execute "SET LOCAL lock_timeout = '5s'"

    create_table PAYEES do |t|
      t.bigint :company_id, null: false
      t.string :name, null: false
      t.string :default_check_type
      t.boolean :active, null: false, default: true
      t.datetime :deactivated_at
      t.bigint :created_by_user_id
      t.bigint :updated_by_user_id
      t.timestamps

      t.index %i[id company_id], unique: true, name: :idx_check_payees_tenant_key
      # One saved payee per name per company, ignoring case.
      t.index "company_id, lower(name)", unique: true, name: :idx_check_payees_company_name
      t.index %i[company_id active], name: :idx_check_payees_company_active

      t.check_constraint "btrim(name) <> '' AND name = btrim(name) AND char_length(name) <= 255", name: :check_payees_name_check
      t.check_constraint "default_check_type IS NULL OR default_check_type IN (#{quoted(CHECK_TYPES)})",
        name: :check_payees_default_check_type_check
      t.check_constraint "active = (deactivated_at IS NULL)", name: :check_payees_active_check
    end

    create_table TEMPLATES do |t|
      t.bigint :company_id, null: false
      t.bigint :check_payee_id, null: false
      t.string :name, null: false
      t.string :check_type, null: false
      t.string :payment_period_type, null: false, default: "none"
      t.string :memo_pattern
      t.text :default_description
      t.boolean :active, null: false, default: true
      t.datetime :deactivated_at
      t.bigint :created_by_user_id
      t.bigint :updated_by_user_id
      t.timestamps

      t.index %i[id company_id], unique: true, name: :idx_check_payment_templates_tenant_key
      t.index "company_id, lower(name)", unique: true, name: :idx_check_payment_templates_company_name
      t.index %i[check_payee_id company_id], name: :idx_check_payment_templates_payee
      t.index %i[company_id active], name: :idx_check_payment_templates_company_active

      t.check_constraint "btrim(name) <> '' AND name = btrim(name) AND char_length(name) <= 255",
        name: :check_payment_templates_name_check
      t.check_constraint "check_type IN (#{quoted(CHECK_TYPES)})", name: :check_payment_templates_check_type_check
      t.check_constraint "payment_period_type IN (#{quoted(PERIOD_KINDS)})", name: :check_payment_templates_period_check
      t.check_constraint "memo_pattern IS NULL OR char_length(memo_pattern) <= 200", name: :check_payment_templates_memo_check
      t.check_constraint "active = (deactivated_at IS NULL)", name: :check_payment_templates_active_check
    end

    add_foreign_key PAYEES, :companies, on_delete: :restrict
    add_foreign_key PAYEES, :users, column: :created_by_user_id, on_delete: :nullify
    add_foreign_key PAYEES, :users, column: :updated_by_user_id, on_delete: :nullify
    add_foreign_key TEMPLATES, :companies, on_delete: :restrict
    add_foreign_key TEMPLATES, PAYEES, column: %i[check_payee_id company_id], primary_key: %i[id company_id],
      name: :fk_check_payment_templates_payee, on_delete: :restrict
    add_foreign_key TEMPLATES, :users, column: :created_by_user_id, on_delete: :nullify
    add_foreign_key TEMPLATES, :users, column: :updated_by_user_id, on_delete: :nullify

    install_rls_policies
  end

  def down
    execute "SET LOCAL lock_timeout = '5s'"
    drop_table TEMPLATES
    drop_table PAYEES
  end

  private

  def quoted(values)
    values.map { |value| connection.quote(value) }.join(", ")
  end

  def install_rls_policies
    execute File.read(Rails.root.join("db/rls_policies.sql"))
    enforced = connection.select_value("SELECT relrowsecurity FROM pg_class WHERE oid = 'non_employee_checks'::regclass")
    [ PAYEES, TEMPLATES ].each do |table|
      execute "SELECT pg_temp.install_company_policy(current_schema(), '#{table}', NULL, NULL, false)"
      next unless enforced

      execute "ALTER TABLE #{table} ENABLE ROW LEVEL SECURITY"
      execute "ALTER TABLE #{table} FORCE ROW LEVEL SECURITY"
    end
  end
end
