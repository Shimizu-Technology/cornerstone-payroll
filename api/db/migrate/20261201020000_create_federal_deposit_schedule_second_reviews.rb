# frozen_string_literal: true

class CreateFederalDepositScheduleSecondReviews < ActiveRecord::Migration[8.1]
  def up
    execute "SET LOCAL lock_timeout = '5s'"

    add_index :federal_deposit_schedule_determinations, %i[company_id id], unique: true,
      name: "idx_federal_deposit_determinations_company_id"
    create_table :federal_deposit_schedule_second_reviews do |t|
      t.references :company, null: false, index: false, foreign_key: { on_delete: :restrict }
      t.references :determination, null: false, index: false
      t.integer :confirmation_index, null: false
      t.references :reviewer, null: false, foreign_key: { to_table: :users, on_delete: :restrict }
      t.string :reviewer_name, null: false
      t.datetime :reviewed_at, null: false

      t.index %i[determination_id confirmation_index], unique: true, name: "idx_deposit_second_reviews_confirmation"
      t.index :company_id
      t.check_constraint "confirmation_index >= 0", name: "deposit_second_review_confirmation_index_check"
    end
    add_foreign_key :federal_deposit_schedule_second_reviews, :federal_deposit_schedule_determinations,
      column: %i[company_id determination_id], primary_key: %i[company_id id], on_delete: :restrict

    execute <<~SQL
      CREATE OR REPLACE FUNCTION reject_federal_deposit_second_review_mutation() RETURNS trigger
      LANGUAGE plpgsql AS $$
      BEGIN
        RAISE EXCEPTION 'federal_deposit_schedule_second_reviews is append-only';
      END;
      $$;

      DROP TRIGGER IF EXISTS federal_deposit_second_reviews_append_only ON federal_deposit_schedule_second_reviews;
      CREATE TRIGGER federal_deposit_second_reviews_append_only BEFORE UPDATE OR DELETE ON federal_deposit_schedule_second_reviews
        FOR EACH ROW EXECUTE FUNCTION reject_federal_deposit_second_review_mutation();

      DROP TRIGGER IF EXISTS federal_deposit_second_reviews_no_truncate ON federal_deposit_schedule_second_reviews;
      CREATE TRIGGER federal_deposit_second_reviews_no_truncate BEFORE TRUNCATE ON federal_deposit_schedule_second_reviews
        FOR EACH STATEMENT EXECUTE FUNCTION reject_federal_deposit_second_review_mutation();
    SQL

    execute File.read(Rails.root.join("db/rls_policies.sql"))
    execute "SELECT pg_temp.install_company_policy(current_schema(), 'federal_deposit_schedule_second_reviews', NULL, NULL, false)"
    return unless connection.select_value("SELECT relrowsecurity FROM pg_class WHERE oid = 'employee_account_links'::regclass")

    execute "ALTER TABLE federal_deposit_schedule_second_reviews ENABLE ROW LEVEL SECURITY"
    execute "ALTER TABLE federal_deposit_schedule_second_reviews FORCE ROW LEVEL SECURITY"
  end

  def down
    execute "SET LOCAL lock_timeout = '5s'"
    drop_table :federal_deposit_schedule_second_reviews
    execute "DROP FUNCTION reject_federal_deposit_second_review_mutation()"
    remove_index :federal_deposit_schedule_determinations, name: "idx_federal_deposit_determinations_company_id"
  end
end
