# frozen_string_literal: true

require_relative "support/final_pay_rehearsal_guards"

# p3.11: rehearse a separated worker's final pay. A rehearsal records how the
# pay for time earned on or before the separation date is calculated, the
# statutory deadline for the separation kind, delivery evidence, and for
# disputed wages both required notices, the unconditional payment of the
# conceded amount and the amount that stays open. Demo companies only; nothing
# here pays anyone. Events are append-only.
class CreateTimekeepingFinalPayRehearsals < ActiveRecord::Migration[8.1]
  TABLES = %w[timekeeping_final_pay_rehearsals timekeeping_final_pay_rehearsal_events].freeze
  KINDS = %w[discharge resignation].freeze
  STATUSES = %w[calculated delivered disputed_open resolved].freeze
  METHODS = %w[paper_check direct_deposit hand_delivered_check].freeze
  RESOLUTIONS = %w[paid_in_full determined_not_owed director_of_labor_ruling].freeze
  EVENT_TYPES = %w[calculated delivery_recorded dispute_opened worker_notice_recorded director_notice_recorded
    conceded_payment_recorded resolved].freeze

  def up
    execute "SET LOCAL lock_timeout = '5s'"

    create_table :timekeeping_final_pay_rehearsals do |t|
      t.references :company, null: false, foreign_key: { on_delete: :restrict }, index: false
      t.bigint :employee_id, null: false
      t.bigint :pay_period_id, null: false
      t.string :separation_kind, null: false
      t.date :separated_on, null: false
      t.date :last_worked_on
      t.datetime :notice_given_at
      t.string :rule_key, null: false
      t.string :ruleset_version, null: false
      t.string :citation, null: false
      t.date :deadline_on, null: false
      t.datetime :deadline_at, null: false
      t.bigint :earned_gross_cents, null: false
      t.jsonb :calculation, null: false, default: {}
      t.string :calculation_digest, null: false
      t.string :status, null: false, default: "calculated"

      t.string :delivery_method
      t.datetime :delivered_at
      t.string :delivery_reference
      t.string :delivery_proof_reference
      t.references :delivery_recorded_by, foreign_key: { to_table: :users, on_delete: :restrict }, index: false
      t.boolean :on_time

      t.bigint :total_claimed_cents
      t.bigint :conceded_amount_cents
      t.boolean :conceded_unconditional
      t.bigint :disputed_open_amount_cents
      t.datetime :disputed_at
      t.references :disputed_by, foreign_key: { to_table: :users, on_delete: :restrict }, index: false
      t.datetime :worker_notice_recorded_at
      t.string :worker_notice_reference
      t.datetime :director_notice_recorded_at
      t.string :director_notice_reference
      t.string :conceded_delivery_method
      t.datetime :conceded_delivered_at
      t.string :conceded_delivery_reference
      t.string :conceded_proof_reference
      t.references :conceded_recorded_by, foreign_key: { to_table: :users, on_delete: :restrict }, index: false
      t.boolean :conceded_on_time

      t.datetime :resolved_at
      t.references :resolved_by, foreign_key: { to_table: :users, on_delete: :restrict }, index: false
      t.string :resolution_kind
      t.string :resolution_note
      t.string :resolution_reference

      t.references :created_by, null: false, foreign_key: { to_table: :users, on_delete: :restrict }, index: false
      t.timestamps

      t.index %i[id company_id], unique: true, name: :idx_final_pay_rehearsals_tenant_key
      t.index %i[pay_period_id employee_id], unique: true, name: :idx_final_pay_rehearsals_run_worker
      t.index %i[company_id employee_id id], name: :idx_final_pay_rehearsals_worker
      t.index %i[company_id status], name: :idx_final_pay_rehearsals_status

      t.check_constraint "separation_kind IN (#{quoted(KINDS)})", name: :final_pay_rehearsals_kind_check
      t.check_constraint "status IN (#{quoted(STATUSES)})", name: :final_pay_rehearsals_status_check
      t.check_constraint "earned_gross_cents >= 0", name: :final_pay_rehearsals_earned_check
      t.check_constraint "calculation_digest ~ '^[0-9a-f]{64}$' AND jsonb_typeof(calculation) = 'object'",
        name: :final_pay_rehearsals_calculation_check
      t.check_constraint "last_worked_on IS NULL OR last_worked_on <= separated_on", name: :final_pay_rehearsals_last_worked_check
      t.check_constraint "(separation_kind = 'resignation') OR notice_given_at IS NULL", name: :final_pay_rehearsals_notice_kind_check
      t.check_constraint "deadline_on >= separated_on", name: :final_pay_rehearsals_deadline_check
      t.check_constraint "delivery_method IS NULL OR delivery_method IN (#{quoted(METHODS)})", name: :final_pay_rehearsals_delivery_method_check
      t.check_constraint "conceded_delivery_method IS NULL OR conceded_delivery_method IN (#{quoted(METHODS)})",
        name: :final_pay_rehearsals_conceded_method_check
      t.check_constraint "(delivered_at IS NULL) = (delivery_method IS NULL) AND (delivered_at IS NULL) = (delivery_reference IS NULL) AND " \
        "(delivered_at IS NULL) = (on_time IS NULL) AND (delivered_at IS NULL) = (delivery_recorded_by_id IS NULL) AND " \
        "(delivery_proof_reference IS NULL OR delivered_at IS NOT NULL)",
        name: :final_pay_rehearsals_delivery_shape_check
      t.check_constraint "delivered_at IS NULL OR on_time = (delivered_at <= deadline_at)", name: :final_pay_rehearsals_on_time_check
      t.check_constraint "(conceded_delivered_at IS NULL) = (conceded_delivery_method IS NULL) AND " \
        "(conceded_delivered_at IS NULL) = (conceded_delivery_reference IS NULL) AND " \
        "(conceded_delivered_at IS NULL) = (conceded_on_time IS NULL) AND (conceded_delivered_at IS NULL) = (conceded_recorded_by_id IS NULL) AND " \
        "(conceded_proof_reference IS NULL OR conceded_delivered_at IS NOT NULL)",
        name: :final_pay_rehearsals_conceded_shape_check
      t.check_constraint "conceded_delivered_at IS NULL OR conceded_on_time = (conceded_delivered_at <= deadline_at)",
        name: :final_pay_rehearsals_conceded_on_time_check
      t.check_constraint "(worker_notice_recorded_at IS NULL) = (worker_notice_reference IS NULL) AND " \
        "(director_notice_recorded_at IS NULL) = (director_notice_reference IS NULL)",
        name: :final_pay_rehearsals_notice_shape_check
      # A dispute names the claim, the conceded wages (paid unconditionally) and
      # the open balance. Without a dispute none of those exist.
      t.check_constraint "(status IN ('disputed_open', 'resolved')) = (disputed_at IS NOT NULL)", name: :final_pay_rehearsals_dispute_status_check
      t.check_constraint "disputed_at IS NOT NULL OR (total_claimed_cents IS NULL AND conceded_amount_cents IS NULL AND " \
        "conceded_unconditional IS NULL AND disputed_open_amount_cents IS NULL AND disputed_by_id IS NULL AND " \
        "worker_notice_recorded_at IS NULL AND director_notice_recorded_at IS NULL AND conceded_delivered_at IS NULL AND " \
        "resolved_at IS NULL)",
        name: :final_pay_rehearsals_no_dispute_check
      t.check_constraint "disputed_at IS NULL OR (total_claimed_cents IS NOT NULL AND conceded_amount_cents IS NOT NULL AND " \
        "conceded_amount_cents >= 0 AND conceded_amount_cents <= total_claimed_cents AND conceded_unconditional IS TRUE AND " \
        "disputed_open_amount_cents IS NOT NULL AND disputed_open_amount_cents = total_claimed_cents - conceded_amount_cents AND " \
        "disputed_open_amount_cents > 0 AND " \
        "disputed_by_id IS NOT NULL AND delivered_at IS NULL)",
        name: :final_pay_rehearsals_dispute_amounts_check
      t.check_constraint "(status = 'resolved') = (resolved_at IS NOT NULL)", name: :final_pay_rehearsals_resolved_status_check
      # A resolution needs both notices and the conceded wages paid, unless
      # nothing was conceded (then there is no conceded payment to make). With
      # no resolution none of its columns are set.
      t.check_constraint "(resolved_at IS NULL AND resolved_by_id IS NULL AND resolution_kind IS NULL AND " \
        "resolution_note IS NULL AND resolution_reference IS NULL) OR " \
        "(resolved_at IS NOT NULL AND resolved_by_id IS NOT NULL AND resolution_kind IS NOT NULL AND " \
        "resolution_kind IN (#{quoted(RESOLUTIONS)}) AND resolution_note IS NOT NULL AND " \
        "char_length(btrim(resolution_note)) BETWEEN 10 AND 1000 AND resolution_reference IS NOT NULL AND " \
        "worker_notice_recorded_at IS NOT NULL AND director_notice_recorded_at IS NOT NULL AND " \
        "(conceded_amount_cents = 0 OR conceded_delivered_at IS NOT NULL))",
        name: :final_pay_rehearsals_resolution_check
      t.check_constraint "(status = 'delivered') = (delivered_at IS NOT NULL)", name: :final_pay_rehearsals_delivered_status_check
      t.check_constraint "(delivery_reference IS NULL OR char_length(btrim(delivery_reference)) BETWEEN 3 AND 200) AND " \
        "(delivery_proof_reference IS NULL OR char_length(btrim(delivery_proof_reference)) BETWEEN 3 AND 200) AND " \
        "(conceded_delivery_reference IS NULL OR char_length(btrim(conceded_delivery_reference)) BETWEEN 3 AND 200) AND " \
        "(conceded_proof_reference IS NULL OR char_length(btrim(conceded_proof_reference)) BETWEEN 3 AND 200) AND " \
        "(worker_notice_reference IS NULL OR char_length(btrim(worker_notice_reference)) BETWEEN 3 AND 200) AND " \
        "(director_notice_reference IS NULL OR char_length(btrim(director_notice_reference)) BETWEEN 3 AND 200) AND " \
        "(resolution_reference IS NULL OR char_length(btrim(resolution_reference)) BETWEEN 3 AND 200)",
        name: :final_pay_rehearsals_reference_check
    end

    add_foreign_key :timekeeping_final_pay_rehearsals, :employees,
      column: %i[employee_id company_id], primary_key: %i[id company_id],
      name: :fk_final_pay_rehearsals_employee, on_delete: :restrict
    add_foreign_key :timekeeping_final_pay_rehearsals, :pay_periods,
      column: %i[pay_period_id company_id], primary_key: %i[id company_id],
      name: :fk_final_pay_rehearsals_pay_period, on_delete: :restrict
    %i[delivery_recorded_by disputed_by conceded_recorded_by resolved_by created_by].each do |column|
      add_index :timekeeping_final_pay_rehearsals, "#{column}_id", name: "idx_final_pay_rehearsals_#{column}"
    end

    create_table :timekeeping_final_pay_rehearsal_events do |t|
      t.references :company, null: false, foreign_key: { on_delete: :restrict }, index: false
      t.bigint :final_pay_rehearsal_id, null: false
      t.string :event_type, null: false
      t.references :actor, null: false, foreign_key: { to_table: :users, on_delete: :restrict }, index: true
      t.jsonb :payload, null: false, default: {}
      t.datetime :occurred_at, null: false
      t.datetime :created_at, null: false

      t.index %i[company_id final_pay_rehearsal_id id], name: :idx_final_pay_rehearsal_events_rehearsal
      t.check_constraint "event_type IN (#{quoted(EVENT_TYPES)})", name: :final_pay_rehearsal_events_type_check
      t.check_constraint "jsonb_typeof(payload) = 'object'", name: :final_pay_rehearsal_events_payload_check
    end
    add_foreign_key :timekeeping_final_pay_rehearsal_events, :timekeeping_final_pay_rehearsals,
      column: %i[final_pay_rehearsal_id company_id], primary_key: %i[id company_id],
      name: :fk_final_pay_rehearsal_events_rehearsal, on_delete: :restrict

    execute FinalPayRehearsalGuards.schema_sql
    install_rls_policies
  end

  def down
    execute "SET LOCAL lock_timeout = '5s'"
    execute "SET LOCAL row_security = off"
    execute "LOCK TABLE #{TABLES.join(', ')} IN ACCESS EXCLUSIVE MODE"
    if TABLES.any? { |table| connection.select_value("SELECT EXISTS (SELECT 1 FROM #{table})") }
      raise ActiveRecord::IrreversibleMigration,
        "Final pay rehearsal evidence must be retained. Roll back the application code and keep these tables."
    end

    drop_table :timekeeping_final_pay_rehearsal_events
    drop_table :timekeeping_final_pay_rehearsals
    execute "DROP FUNCTION IF EXISTS guard_final_pay_rehearsal_change()"
    execute "DROP FUNCTION IF EXISTS guard_final_pay_rehearsal_insert()"
    execute "DROP FUNCTION IF EXISTS prevent_final_pay_rehearsal_event_mutation()"
  end

  private

  def quoted(values)
    values.map { |value| connection.quote(value) }.join(", ")
  end

  def install_rls_policies
    execute File.read(Rails.root.join("db/rls_policies.sql"))
    rls_enforced = connection.select_value("SELECT relrowsecurity FROM pg_class WHERE oid = 'pay_periods'::regclass")

    TABLES.each do |table_name|
      execute "SELECT pg_temp.install_company_policy(current_schema(), '#{table_name}', NULL, NULL, false)"
      next unless rls_enforced

      execute "ALTER TABLE #{table_name} ENABLE ROW LEVEL SECURITY"
      execute "ALTER TABLE #{table_name} FORCE ROW LEVEL SECURITY"
    end
  end
end
