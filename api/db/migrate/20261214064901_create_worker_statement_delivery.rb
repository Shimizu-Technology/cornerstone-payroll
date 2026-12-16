# frozen_string_literal: true

# Worker statements and supervisor delivery (p3.07, #880). A kiosk-only worker
# asks for a pay stub at the time clock (worker_statement_requests); staff, or
# a time supervisor for their own review groups, send a pay stub link to the
# worker's email on file or dismiss the request with a reason; a worker with
# the employee app emails one of their own stubs to themselves. Each link
# (worker_statement_links) names one statement and is opened by a token whose
# SHA-256 digest is the only copy kept. No amount, rate, PDF or email address
# is stored here: the PDF is read live from the posted pay stub at download.
class CreateWorkerStatementDelivery < ActiveRecord::Migration[8.1]
  REQUESTS = :worker_statement_requests
  LINKS = :worker_statement_links

  def up
    execute "SET LOCAL lock_timeout = '5s'"

    create_table REQUESTS do |t|
      t.bigint :company_id, null: false
      t.bigint :employee_id, null: false
      t.string :source, null: false, default: "kiosk"
      t.string :scope, null: false, default: "latest"
      t.string :status, null: false, default: "open"
      t.bigint :resolved_by_user_id
      t.datetime :resolved_at
      t.string :resolution_reason, limit: 500
      t.timestamps

      # Carries the worker too, so a link can only name a request for its own worker.
      t.index %i[id company_id employee_id], unique: true, name: :idx_worker_statement_requests_tenant_key
      t.index %i[company_id status created_at], name: :idx_worker_statement_requests_status
      t.index %i[company_id employee_id created_at], name: :idx_worker_statement_requests_employee
      # Duplicate protection: one open request per worker at a time.
      t.index %i[company_id employee_id], unique: true, where: "status = 'open'", name: :idx_worker_statement_requests_one_open
      t.index :resolved_by_user_id, where: "resolved_by_user_id IS NOT NULL", name: :idx_worker_statement_requests_resolver

      t.check_constraint "source IN ('kiosk')", name: :worker_statement_requests_source_check
      t.check_constraint "scope IN ('latest')", name: :worker_statement_requests_scope_check
      t.check_constraint "status IN ('open', 'fulfilled', 'dismissed')", name: :worker_statement_requests_status_check
      t.check_constraint <<~SQL.squish, name: :worker_statement_requests_resolution_check
        (status = 'open' AND resolved_by_user_id IS NULL AND resolved_at IS NULL AND resolution_reason IS NULL)
        OR (status = 'fulfilled' AND resolved_by_user_id IS NOT NULL AND resolved_at IS NOT NULL)
        OR (status = 'dismissed' AND resolved_by_user_id IS NOT NULL AND resolved_at IS NOT NULL
          AND resolution_reason IS NOT NULL AND length(btrim(resolution_reason)) > 0)
      SQL
    end

    create_table LINKS do |t|
      t.bigint :company_id, null: false
      t.bigint :employee_id, null: false
      t.bigint :request_id
      t.string :origin, null: false
      t.bigint :sent_by_user_id, null: false
      t.string :statement_ref, null: false
      t.date :pay_date, null: false
      t.date :period_start
      t.date :period_end
      t.string :recipient_digest, null: false
      t.string :token_digest, null: false
      t.datetime :expires_at, null: false
      t.integer :max_uses, null: false
      t.integer :use_count, null: false, default: 0
      t.string :email_status, null: false, default: "pending"
      t.datetime :emailed_at
      t.datetime :revoked_at
      t.timestamps

      t.index :token_digest, unique: true, name: :idx_worker_statement_links_token
      t.index %i[company_id employee_id created_at], name: :idx_worker_statement_links_employee
      t.index %i[company_id employee_id statement_ref created_at], name: :idx_worker_statement_links_statement
      t.index %i[company_id sent_by_user_id created_at], name: :idx_worker_statement_links_sender
      t.index :request_id, where: "request_id IS NOT NULL", name: :idx_worker_statement_links_request
      t.index :sent_by_user_id, name: :idx_worker_statement_links_sent_by

      t.check_constraint "origin IN ('self', 'staff', 'supervisor')", name: :worker_statement_links_origin_check
      t.check_constraint "origin <> 'self' OR request_id IS NULL", name: :worker_statement_links_self_request_check
      t.check_constraint "statement_ref ~ '^(qb-)?[1-9][0-9]{0,18}$'", name: :worker_statement_links_statement_ref_check
      t.check_constraint "token_digest ~ '^[0-9a-f]{64}$'", name: :worker_statement_links_token_digest_check
      t.check_constraint "recipient_digest ~ '^[0-9a-f]{64}$'", name: :worker_statement_links_recipient_digest_check
      t.check_constraint "max_uses > 0 AND use_count >= 0 AND use_count <= max_uses", name: :worker_statement_links_uses_check
      t.check_constraint "email_status IN ('pending', 'sent', 'captured', 'failed', 'suppressed')",
        name: :worker_statement_links_email_status_check
      t.check_constraint "(email_status IN ('sent', 'captured')) = (emailed_at IS NOT NULL)",
        name: :worker_statement_links_emailed_check
      t.check_constraint "expires_at > created_at", name: :worker_statement_links_expiry_check
    end

    add_foreign_key REQUESTS, :companies, on_delete: :restrict
    add_foreign_key REQUESTS, :employees, column: %i[employee_id company_id], primary_key: %i[id company_id],
      name: :fk_worker_statement_requests_employee, on_delete: :restrict
    add_foreign_key REQUESTS, :users, column: :resolved_by_user_id, on_delete: :restrict

    add_foreign_key LINKS, :companies, on_delete: :restrict
    add_foreign_key LINKS, :employees, column: %i[employee_id company_id], primary_key: %i[id company_id],
      name: :fk_worker_statement_links_employee, on_delete: :restrict
    # MATCH SIMPLE: a link without a request has no request row.
    add_foreign_key LINKS, REQUESTS, column: %i[request_id company_id employee_id], primary_key: %i[id company_id employee_id],
      name: :fk_worker_statement_links_request, on_delete: :restrict
    add_foreign_key LINKS, :users, column: :sent_by_user_id, on_delete: :restrict

    install_rls_policies
  end

  # Requests and links are the record of who was sent which pay stub and why a
  # request was dismissed, so a rollback refuses once either table holds a row.
  # Dropping the tables drops their foreign keys, constraints and policies.
  def down
    execute "SET LOCAL lock_timeout = '5s'"
    execute "SET LOCAL row_security = off"
    execute "LOCK TABLE #{LINKS}, #{REQUESTS} IN ACCESS EXCLUSIVE MODE"
    if [ LINKS, REQUESTS ].any? { |table| connection.select_value("SELECT EXISTS (SELECT 1 FROM #{table})") }
      raise ActiveRecord::IrreversibleMigration,
        "Worker statement delivery history must be retained. Roll back the application code and keep these tables."
    end

    drop_table LINKS
    drop_table REQUESTS
  end

  private

  # Enforced only where the database already enforces tenant RLS, matching
  # every other company table.
  def install_rls_policies
    execute File.read(Rails.root.join("db/rls_policies.sql"))
    enforced = connection.select_value("SELECT relrowsecurity FROM pg_class WHERE oid = 'non_employee_checks'::regclass")
    [ REQUESTS, LINKS ].each do |table|
      execute "SELECT pg_temp.install_company_policy(current_schema(), '#{table}', NULL, NULL, false)"
      next unless enforced

      execute "ALTER TABLE #{table} ENABLE ROW LEVEL SECURITY"
      execute "ALTER TABLE #{table} FORCE ROW LEVEL SECURITY"
    end
  end
end
