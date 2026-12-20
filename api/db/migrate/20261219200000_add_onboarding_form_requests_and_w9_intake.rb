# frozen_string_literal: true

# Onboarding slice 2 (spec v5 §3.1, §8.2–8.4, §10.2, §10.3; v3 §5.1, §5.2).
#
# - employees.w9_intake_pending: a pre-engagement contractor, created so a W-9
#   can be requested before the contractor is engaged. The check keeps such a
#   row out of every pay, readiness and intake path: an inactive contractor at
#   a zero rate, not waiting on a client request, not readiness-gated, with no
#   intake exception. Only Engage clears it.
# - employees.w9_engaged_at: when Engage did. The row is older than the
#   engagement, so checklists count the hire from here, not from created_at.
# - onboarding_form_requests: one row per W-9 (later W-4) request, company
#   isolated, with same-company composite keys to the worker, the W-9 link and
#   the app link. One open request per worker and form.
# - employee_w9_review_requests: a W-9 that reached the wrong person is
#   quarantined (status, who and when, reason misdirected_recipient).
#
# New constraints on existing tables are added NOT VALID, then validated.
# Rolling back refuses while a pre-engagement or engaged contractor, a request
# or a quarantined review exists, because each would lose its meaning.
class AddOnboardingFormRequestsAndW9Intake < ActiveRecord::Migration[8.1]
  TABLE = "onboarding_form_requests"
  FORM_KINDS = %w[w4 w9].freeze
  CHANNELS = %w[w9_link app_email app_code paper].freeze
  STATUSES = %w[open closed cancelled superseded].freeze
  CLOSE_REASONS = %w[signed paper_received].freeze
  CANCEL_REASONS = %w[sender_cancelled intake_closed deactivated terminated reclassified].freeze
  OLD_REVIEW_STATUSES = %w[pending applied applied_for_pending_tin rejected superseded].freeze
  OLD_REVIEW_REASONS = %w[tin_mismatch incomplete_or_illegible foreign_payee_w8_required identity_doubt payee_says_false other].freeze

  def up
    add_column :employees, :w9_intake_pending, :boolean, null: false, default: false
    add_column :employees, :w9_intake_created_by_id, :bigint
    add_column :employees, :w9_intake_closed_at, :datetime
    add_column :employees, :w9_engaged_at, :datetime
    add_foreign_key :employees, :users, column: :w9_intake_created_by_id, on_delete: :restrict,
      name: :fk_employees_w9_intake_created_by, validate: false
    validate_foreign_key :employees, name: :fk_employees_w9_intake_created_by
    add_index :employees, :w9_intake_created_by_id, where: "w9_intake_created_by_id IS NOT NULL",
      name: :idx_employees_w9_intake_created_by
    add_index :employees, %i[company_id id], where: "w9_intake_pending = true", name: :idx_employees_w9_intake_pending

    execute <<~SQL
      ALTER TABLE employees ADD CONSTRAINT employees_w9_intake_pending_check CHECK (
        w9_intake_pending = false OR (
          employment_type = 'contractor' AND status = 'inactive' AND pay_rate = 0
          AND portal_pending_approval = false AND readiness_gate_enforced = false
          AND intake_exception = '{}'::jsonb
        )
      ) NOT VALID;
      ALTER TABLE employees VALIDATE CONSTRAINT employees_w9_intake_pending_check;
      ALTER TABLE employees ADD CONSTRAINT employees_w9_intake_closed_check CHECK (
        w9_intake_closed_at IS NULL OR w9_intake_pending = true
      ) NOT VALID;
      ALTER TABLE employees VALIDATE CONSTRAINT employees_w9_intake_closed_check;
      ALTER TABLE employees ADD CONSTRAINT employees_w9_engaged_check CHECK (
        w9_engaged_at IS NULL OR w9_intake_pending = false
      ) NOT VALID;
      ALTER TABLE employees VALIDATE CONSTRAINT employees_w9_engaged_check;
    SQL

    create_request_table
    install_rls_policy
    quarantine_w9_reviews
  end

  def down
    transaction do
      execute "SET LOCAL lock_timeout = '5s'"
      execute "SET LOCAL row_security = off"
      refuse_if!("SELECT EXISTS (SELECT 1 FROM employees WHERE w9_intake_pending)",
        "Pre-engagement contractors exist. Engage or keep them; roll back application code instead.")
      refuse_if!("SELECT EXISTS (SELECT 1 FROM employees WHERE w9_engaged_at IS NOT NULL)",
        "Contractors engaged after a W-9 request exist. Roll back application code instead.")
      refuse_if!("SELECT EXISTS (SELECT 1 FROM #{TABLE})",
        "Onboarding form requests exist. Roll back application code instead.")
      refuse_if!("SELECT EXISTS (SELECT 1 FROM employee_w9_review_requests WHERE status = 'quarantined')",
        "Quarantined W-9 reviews exist. Older code would show them: follow docs/runbooks/W9_QUARANTINE_ROLLBACK.md.")
    end

    execute <<~SQL
      ALTER TABLE employee_w9_review_requests DROP CONSTRAINT IF EXISTS w9_review_requests_quarantine_check;
      ALTER TABLE employee_w9_review_requests DROP CONSTRAINT IF EXISTS w9_review_requests_status_check;
      ALTER TABLE employee_w9_review_requests ADD CONSTRAINT w9_review_requests_status_check
        CHECK (status::text = ANY (ARRAY[#{sql_list(OLD_REVIEW_STATUSES)}]));
      ALTER TABLE employee_w9_review_requests DROP CONSTRAINT IF EXISTS w9_review_requests_reason_check;
      ALTER TABLE employee_w9_review_requests ADD CONSTRAINT w9_review_requests_reason_check
        CHECK (review_reason_code IS NULL OR review_reason_code::text = ANY (ARRAY[#{sql_list(OLD_REVIEW_REASONS)}]));
    SQL
    remove_reference :employee_w9_review_requests, :quarantined_by, foreign_key: { to_table: :users },
      index: { name: :idx_w9_review_requests_quarantined_by }
    remove_column :employee_w9_review_requests, :quarantined_at

    drop_table TABLE

    execute <<~SQL
      ALTER TABLE employees DROP CONSTRAINT IF EXISTS employees_w9_engaged_check;
      ALTER TABLE employees DROP CONSTRAINT IF EXISTS employees_w9_intake_closed_check;
      ALTER TABLE employees DROP CONSTRAINT IF EXISTS employees_w9_intake_pending_check;
    SQL
    remove_index :employees, name: :idx_employees_w9_intake_pending
    remove_index :employees, name: :idx_employees_w9_intake_created_by
    remove_foreign_key :employees, name: :fk_employees_w9_intake_created_by
    remove_column :employees, :w9_engaged_at
    remove_column :employees, :w9_intake_closed_at
    remove_column :employees, :w9_intake_created_by_id
    remove_column :employees, :w9_intake_pending
  end

  private

  def create_request_table
    create_table TABLE do |t|
      t.references :company, null: false, index: false, foreign_key: { on_delete: :restrict }
      t.bigint :employee_id, null: false
      t.string :form_kind, null: false
      t.string :channel, null: false
      t.bigint :employee_w9_invite_id
      t.bigint :employee_account_link_id
      t.references :requested_by, null: false, index: { name: :idx_onboarding_form_requests_requested_by },
        foreign_key: { to_table: :users, on_delete: :restrict }
      t.datetime :requested_at, null: false
      t.date :due_on
      t.string :request_key, null: false
      t.string :status, null: false, default: "open"
      t.string :close_reason
      t.string :cancel_reason
      t.bigint :superseded_by_id
      t.datetime :closed_at
      t.references :closed_by, index: { name: :idx_onboarding_form_requests_closed_by, where: "closed_by_id IS NOT NULL" },
        foreign_key: { to_table: :users, on_delete: :restrict }
      t.integer :reminder_count, null: false, default: 0
      t.date :next_reminder_on
      t.timestamps

      t.index %i[id company_id], unique: true, name: :idx_onboarding_form_requests_tenant_key
      t.index %i[company_id request_key], unique: true, name: :idx_onboarding_form_requests_key
      t.index %i[company_id employee_id form_kind], unique: true, where: "status = 'open'",
        name: :idx_onboarding_form_requests_one_open
      t.index %i[company_id status created_at], name: :idx_onboarding_form_requests_company_status
      t.index %i[employee_w9_invite_id], where: "employee_w9_invite_id IS NOT NULL",
        name: :idx_onboarding_form_requests_w9_invite
      t.index %i[employee_account_link_id], where: "employee_account_link_id IS NOT NULL",
        name: :idx_onboarding_form_requests_app_link

      t.check_constraint "form_kind IN (#{sql_list(FORM_KINDS)})", name: :onboarding_form_requests_kind_check
      t.check_constraint "channel IN (#{sql_list(CHANNELS)})", name: :onboarding_form_requests_channel_check
      t.check_constraint "(form_kind = 'w9' AND channel IN ('w9_link', 'paper') AND employee_account_link_id IS NULL) OR " \
        "(form_kind = 'w4' AND channel IN ('app_email', 'app_code', 'paper') AND employee_w9_invite_id IS NULL)",
        name: :onboarding_form_requests_kind_channel_check
      t.check_constraint "status IN (#{sql_list(STATUSES)})", name: :onboarding_form_requests_status_check
      t.check_constraint "(status = 'closed') = (close_reason IS NOT NULL) AND " \
        "(close_reason IS NULL OR close_reason IN (#{sql_list(CLOSE_REASONS)}))",
        name: :onboarding_form_requests_close_reason_check
      t.check_constraint "(status = 'cancelled') = (cancel_reason IS NOT NULL) AND " \
        "(cancel_reason IS NULL OR cancel_reason IN (#{sql_list(CANCEL_REASONS)}))",
        name: :onboarding_form_requests_cancel_reason_check
      t.check_constraint "(status = 'superseded') = (superseded_by_id IS NOT NULL) AND superseded_by_id IS DISTINCT FROM id",
        name: :onboarding_form_requests_superseded_check
      t.check_constraint "(status = 'open') = (closed_at IS NULL)", name: :onboarding_form_requests_closed_at_check
      t.check_constraint "char_length(request_key) BETWEEN 8 AND 100", name: :onboarding_form_requests_key_length_check
      t.check_constraint "reminder_count >= 0", name: :onboarding_form_requests_reminder_count_check
    end

    add_foreign_key TABLE, :employees, column: %i[employee_id company_id], primary_key: %i[id company_id],
      name: :fk_onboarding_form_requests_employee, on_delete: :restrict
    add_foreign_key TABLE, :employee_w9_invites, column: %i[employee_w9_invite_id company_id employee_id],
      primary_key: %i[id company_id employee_id], name: :fk_onboarding_form_requests_w9_invite, on_delete: :restrict
    add_foreign_key TABLE, :employee_account_links, column: %i[employee_account_link_id employee_id company_id],
      primary_key: %i[id employee_id company_id], name: :fk_onboarding_form_requests_app_link, on_delete: :restrict
    add_foreign_key TABLE, TABLE, column: %i[superseded_by_id company_id], primary_key: %i[id company_id],
      name: :fk_onboarding_form_requests_superseded_by, on_delete: :restrict
  end

  def install_rls_policy
    execute File.read(Rails.root.join("db/rls_policies.sql"))
    execute "SELECT pg_temp.install_company_policy(current_schema(), '#{TABLE}', NULL, NULL, false)"
    return unless connection.select_value("SELECT relrowsecurity FROM pg_class WHERE oid = 'non_employee_checks'::regclass")

    execute "ALTER TABLE #{TABLE} ENABLE ROW LEVEL SECURITY"
    execute "ALTER TABLE #{TABLE} FORCE ROW LEVEL SECURITY"
  end

  def quarantine_w9_reviews
    add_column :employee_w9_review_requests, :quarantined_at, :datetime
    add_reference :employee_w9_review_requests, :quarantined_by,
      index: { name: :idx_w9_review_requests_quarantined_by, where: "quarantined_by_id IS NOT NULL" },
      foreign_key: { to_table: :users, on_delete: :restrict }

    execute <<~SQL
      ALTER TABLE employee_w9_review_requests DROP CONSTRAINT w9_review_requests_status_check;
      ALTER TABLE employee_w9_review_requests ADD CONSTRAINT w9_review_requests_status_check
        CHECK (status::text = ANY (ARRAY[#{sql_list(OLD_REVIEW_STATUSES + %w[quarantined])}])) NOT VALID;
      ALTER TABLE employee_w9_review_requests VALIDATE CONSTRAINT w9_review_requests_status_check;
      ALTER TABLE employee_w9_review_requests DROP CONSTRAINT w9_review_requests_reason_check;
      ALTER TABLE employee_w9_review_requests ADD CONSTRAINT w9_review_requests_reason_check
        CHECK (review_reason_code IS NULL OR
          review_reason_code::text = ANY (ARRAY[#{sql_list(OLD_REVIEW_REASONS + %w[misdirected_recipient])}])) NOT VALID;
      ALTER TABLE employee_w9_review_requests VALIDATE CONSTRAINT w9_review_requests_reason_check;
      ALTER TABLE employee_w9_review_requests ADD CONSTRAINT w9_review_requests_quarantine_check CHECK (
        (status::text = 'quarantined') = (quarantined_at IS NOT NULL AND quarantined_by_id IS NOT NULL)
        AND (status::text <> 'quarantined' OR review_reason_code = 'misdirected_recipient')
      ) NOT VALID;
      ALTER TABLE employee_w9_review_requests VALIDATE CONSTRAINT w9_review_requests_quarantine_check;
    SQL
  end

  def refuse_if!(sql, message)
    raise ActiveRecord::IrreversibleMigration, message if connection.select_value(sql)
  end

  def sql_list(values)
    values.map { |value| connection.quote(value) }.join(", ")
  end
end
