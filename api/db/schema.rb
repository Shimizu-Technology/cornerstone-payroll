# This file is auto-generated from the current state of the database. Instead
# of editing this file, please use the migrations feature of Active Record to
# incrementally modify your database, and then regenerate this schema definition.
#
# This file is the source Rails uses to define your schema when running `bin/rails
# db:schema:load`. When creating a new database, `bin/rails db:schema:load` tends to
# be faster and is potentially less error prone than running all of your
# migrations from scratch. Old migrations may fail to apply correctly if those
# migrations use external dependencies or application code.
#
# It's strongly recommended that you check this file into your version control system.

ActiveRecord::Schema[8.1].define(version: 2026_12_13_135340) do
  # These are extensions that must be enabled in order to support this database
  enable_extension "btree_gist"
  enable_extension "pg_catalog.plpgsql"

  create_table "accounting_handoff_measurements", force: :cascade do |t|
    t.bigint "company_id", null: false
    t.bigint "pay_period_id"
    t.string "target_system", default: "quickbooks", null: false
    t.integer "minutes_spent", null: false
    t.integer "error_count", default: 0, null: false
    t.text "error_notes"
    t.bigint "recorded_by_id", null: false
    t.datetime "recorded_at", null: false
    t.datetime "created_at", null: false
    t.datetime "updated_at", null: false
    t.index ["company_id", "pay_period_id"], name: "idx_accounting_handoff_measurements_company_pay_period"
    t.index ["company_id", "recorded_at"], name: "idx_accounting_handoff_measurements_company_recorded"
    t.index ["recorded_by_id"], name: "idx_accounting_handoff_measurements_recorded_by"
    t.check_constraint "char_length(btrim(target_system::text)) >= 1 AND char_length(btrim(target_system::text)) <= 64", name: "accounting_handoff_measurements_target_system_check"
    t.check_constraint "error_count >= 0 AND error_count <= 10000", name: "accounting_handoff_measurements_error_count_check"
    t.check_constraint "error_notes IS NULL OR char_length(error_notes) <= 2000", name: "accounting_handoff_measurements_error_notes_check"
    t.check_constraint "minutes_spent > 0 AND minutes_spent <= 10080", name: "accounting_handoff_measurements_minutes_check"
  end

  create_table "admin_overrides", force: :cascade do |t|
    t.bigint "company_id", null: false
    t.bigint "actor_id", null: false
    t.bigint "real_user_id"
    t.string "subject_type", null: false
    t.bigint "subject_id", null: false
    t.string "action", null: false
    t.text "reason", null: false
    t.jsonb "before_snapshot", null: false
    t.jsonb "after_snapshot", null: false
    t.jsonb "preflight_result", null: false
    t.boolean "self_override", default: false, null: false
    t.datetime "created_at", null: false
    t.index ["actor_id"], name: "index_admin_overrides_on_actor_id"
    t.index ["company_id"], name: "index_admin_overrides_on_company_id"
    t.index ["id", "company_id"], name: "idx_admin_overrides_tenant_key", unique: true
    t.index ["real_user_id"], name: "index_admin_overrides_on_real_user_id"
    t.index ["subject_type", "subject_id"], name: "index_admin_overrides_on_subject"
    t.check_constraint "char_length(btrim(reason)) >= 10 AND char_length(btrim(reason)) <= 1000", name: "admin_overrides_reason_length"
  end

  create_table "agency_notice_documents", force: :cascade do |t|
    t.bigint "company_id", null: false
    t.bigint "agency_notice_id", null: false
    t.bigint "client_document_id", null: false
    t.bigint "attached_event_id", null: false
    t.bigint "attached_by_id", null: false
    t.string "role", default: "notice_copy", null: false
    t.datetime "created_at", null: false
    t.datetime "updated_at", null: false
    t.index ["attached_by_id"], name: "index_agency_notice_documents_on_attached_by_id"
    t.index ["company_id", "agency_notice_id", "client_document_id"], name: "idx_agency_notice_documents_unique_link", unique: true
    t.index ["company_id", "attached_event_id"], name: "idx_agency_notice_documents_unique_attached_event", unique: true
    t.index ["company_id", "client_document_id"], name: "idx_agency_notice_documents_company_document"
    t.check_constraint "role::text = ANY (ARRAY['notice_copy'::character varying::text, 'response_packet'::character varying::text, 'agency_receipt'::character varying::text, 'supporting_evidence'::character varying::text])", name: "agency_notice_documents_role_check"
  end

  create_table "agency_notice_events", force: :cascade do |t|
    t.bigint "company_id", null: false
    t.bigint "agency_notice_id", null: false
    t.bigint "actor_id", null: false
    t.string "event_type", null: false
    t.bigint "client_document_id"
    t.string "from_status"
    t.string "to_status"
    t.text "note"
    t.jsonb "metadata", default: {}, null: false
    t.datetime "occurred_at", null: false
    t.datetime "created_at", null: false
    t.datetime "updated_at", null: false
    t.index ["actor_id"], name: "index_agency_notice_events_on_actor_id"
    t.index ["agency_notice_id", "occurred_at", "id"], name: "idx_agency_notice_events_timeline"
    t.index ["company_id", "client_document_id"], name: "idx_agency_notice_events_company_document", where: "(client_document_id IS NOT NULL)"
    t.index ["id", "company_id"], name: "idx_agency_notice_events_tenant_key", unique: true
    t.check_constraint "(event_type::text = ANY (ARRAY['document_attached'::character varying::text, 'document_unlinked'::character varying::text])) AND client_document_id IS NOT NULL OR (event_type::text <> ALL (ARRAY['document_attached'::character varying::text, 'document_unlinked'::character varying::text])) AND client_document_id IS NULL", name: "agency_notice_events_document_event_type_check"
    t.check_constraint "event_type::text = ANY (ARRAY['created'::character varying::text, 'assigned'::character varying::text, 'note_added'::character varying::text, 'document_attached'::character varying::text, 'document_unlinked'::character varying::text, 'status_changed'::character varying::text, 'response_recorded'::character varying::text, 'resolved'::character varying::text, 'reopened'::character varying::text])", name: "agency_notice_events_event_type_check"
    t.check_constraint "jsonb_typeof(metadata) = 'object'::text", name: "agency_notice_events_metadata_check"
  end

  create_table "agency_notices", force: :cascade do |t|
    t.bigint "company_id", null: false
    t.string "agency", null: false
    t.string "notice_code", null: false
    t.string "title", null: false
    t.integer "tax_year"
    t.integer "quarter"
    t.date "notice_date", null: false
    t.date "received_on", null: false
    t.date "response_due_on"
    t.bigint "assigned_to_id"
    t.string "status", default: "open", null: false
    t.string "disposition"
    t.text "resolution_summary"
    t.string "receipt_reference"
    t.bigint "linked_filing_record_id"
    t.bigint "created_by_id", null: false
    t.bigint "resolved_by_id"
    t.datetime "resolved_at"
    t.integer "lock_version", default: 0, null: false
    t.datetime "created_at", null: false
    t.datetime "updated_at", null: false
    t.bigint "linked_w2c_batch_id"
    t.bigint "linked_form_941x_id"
    t.index ["assigned_to_id", "status"], name: "idx_agency_notices_assignee_status"
    t.index ["company_id", "linked_filing_record_id"], name: "idx_agency_notices_company_filing", where: "(linked_filing_record_id IS NOT NULL)"
    t.index ["company_id", "linked_form_941x_id"], name: "idx_agency_notices_company_form_941x", where: "(linked_form_941x_id IS NOT NULL)"
    t.index ["company_id", "linked_w2c_batch_id"], name: "idx_agency_notices_company_w2c_batch", where: "(linked_w2c_batch_id IS NOT NULL)"
    t.index ["company_id", "status", "response_due_on"], name: "idx_agency_notices_company_status_due"
    t.index ["created_by_id"], name: "index_agency_notices_on_created_by_id"
    t.index ["id", "company_id"], name: "idx_agency_notices_tenant_key", unique: true
    t.index ["resolved_by_id"], name: "index_agency_notices_on_resolved_by_id"
    t.check_constraint "(status::text <> ALL (ARRAY['resolved'::character varying::text, 'closed_no_action'::character varying::text])) OR disposition IS NOT NULL AND btrim(disposition::text) <> ''::text", name: "agency_notices_closed_requires_disposition_check"
    t.check_constraint "(status::text <> ALL (ARRAY['resolved'::character varying::text, 'closed_no_action'::character varying::text])) OR resolved_at IS NOT NULL AND resolved_by_id IS NOT NULL", name: "agency_notices_closed_requires_resolution_actor_check"
    t.check_constraint "agency::text = ANY (ARRAY['irs'::character varying::text, 'ssa'::character varying::text, 'guam_drt'::character varying::text, 'guam_dol'::character varying::text, 'other'::character varying::text])", name: "agency_notices_agency_check"
    t.check_constraint "char_length(btrim(notice_code::text)) >= 1 AND char_length(btrim(notice_code::text)) <= 100", name: "agency_notices_notice_code_check"
    t.check_constraint "char_length(btrim(title::text)) >= 1 AND char_length(btrim(title::text)) <= 255", name: "agency_notices_title_check"
    t.check_constraint "disposition IS NULL OR (disposition::text = ANY (ARRAY['resolved_no_balance'::character varying::text, 'amended_filing_submitted'::character varying::text, 'payment_submitted'::character varying::text, 'penalty_abated'::character varying::text, 'routed_to_tax'::character varying::text, 'duplicate_or_no_action'::character varying::text, 'other'::character varying::text]))", name: "agency_notices_disposition_values_check"
    t.check_constraint "quarter IS NULL OR quarter >= 1 AND quarter <= 4", name: "agency_notices_quarter_check"
    t.check_constraint "quarter IS NULL OR tax_year IS NOT NULL", name: "agency_notices_quarter_requires_tax_year_check"
    t.check_constraint "received_on >= notice_date", name: "agency_notices_received_on_check"
    t.check_constraint "status::text = ANY (ARRAY['open'::character varying::text, 'in_progress'::character varying::text, 'response_sent'::character varying::text, 'resolved'::character varying::text, 'closed_no_action'::character varying::text])", name: "agency_notices_status_check"
    t.check_constraint "tax_year IS NULL OR tax_year >= 2000 AND tax_year <= 2100", name: "agency_notices_tax_year_check"
  end

  create_table "aire_history_operations", force: :cascade do |t|
    t.bigint "actor_id", null: false
    t.jsonb "arguments", default: {}, null: false
    t.bigint "company_id", null: false
    t.datetime "created_at", null: false
    t.text "error"
    t.datetime "finished_at"
    t.string "kind", null: false
    t.string "request_key", null: false
    t.jsonb "result"
    t.jsonb "source_changes", default: [], null: false
    t.string "status", default: "queued", null: false
    t.bigint "time_tracking_source_id", null: false
    t.datetime "updated_at", null: false
    t.index ["actor_id", "time_tracking_source_id", "request_key"], name: "idx_aire_history_operation_request", unique: true
    t.index ["actor_id"], name: "index_aire_history_operations_on_actor_id"
    t.index ["company_id"], name: "index_aire_history_operations_on_company_id"
    t.index ["time_tracking_source_id"], name: "index_aire_history_operations_on_time_tracking_source_id"
    t.check_constraint "kind::text = ANY (ARRAY['preview'::character varying::text, 'approve'::character varying::text])", name: "aire_history_operation_kind"
    t.check_constraint "status::text = ANY (ARRAY['queued'::character varying::text, 'completed'::character varying::text, 'failed'::character varying::text])", name: "aire_history_operation_status"
  end

  create_table "aire_history_reviews", force: :cascade do |t|
    t.bigint "actor_id", null: false
    t.datetime "approved_at"
    t.jsonb "approved_packet"
    t.text "attestation"
    t.bigint "company_id", null: false
    t.datetime "created_at", null: false
    t.string "digest", null: false
    t.bigint "receipt_id"
    t.jsonb "snapshot", default: {}, null: false
    t.jsonb "summary", default: {}, null: false
    t.bigint "time_tracking_source_id", null: false
    t.datetime "updated_at", null: false
    t.index ["actor_id"], name: "index_aire_history_reviews_on_actor_id"
    t.index ["company_id"], name: "index_aire_history_reviews_on_company_id"
    t.index ["receipt_id"], name: "index_aire_history_reviews_on_receipt_id"
    t.index ["time_tracking_source_id"], name: "index_aire_history_reviews_on_time_tracking_source_id"
    t.check_constraint "approved_at IS NULL AND receipt_id IS NULL AND attestation IS NULL AND approved_packet IS NULL OR approved_at IS NOT NULL AND receipt_id IS NOT NULL AND attestation IS NOT NULL AND approved_packet IS NOT NULL", name: "aire_history_review_approval_shape"
  end

  create_table "aire_payroll_acknowledgements", force: :cascade do |t|
    t.datetime "created_at", null: false
    t.datetime "delivered_at"
    t.datetime "enqueued_at"
    t.string "event_id", null: false
    t.text "last_error"
    t.datetime "occurred_at", null: false
    t.string "status", null: false
    t.bigint "time_tracking_import_id", null: false
    t.datetime "updated_at", null: false
    t.index ["delivered_at", "enqueued_at"], name: "idx_aire_payroll_acknowledgements_dispatch"
    t.index ["event_id"], name: "index_aire_payroll_acknowledgements_on_event_id", unique: true
    t.index ["time_tracking_import_id"], name: "index_aire_payroll_acknowledgements_on_time_tracking_import_id"
    t.check_constraint "status::text = ANY (ARRAY['imported'::character varying::text, 'committed'::character varying::text, 'payment_issued'::character varying::text, 'payment_failed'::character varying::text])", name: "aire_payroll_acknowledgements_status_check"
  end

  create_table "aire_payroll_calendar_periods", force: :cascade do |t|
    t.bigint "company_id", null: false
    t.datetime "created_at", null: false
    t.uuid "external_pay_period_id", null: false
    t.bigint "pay_period_id", null: false
    t.bigint "time_tracking_source_id", null: false
    t.datetime "updated_at", null: false
    t.index ["company_id"], name: "index_aire_payroll_calendar_periods_on_company_id"
    t.index ["external_pay_period_id"], name: "idx_aire_calendar_periods_external_id", unique: true
    t.index ["id", "time_tracking_source_id"], name: "idx_aire_calendar_periods_source_key", unique: true
    t.index ["pay_period_id"], name: "index_aire_payroll_calendar_periods_on_pay_period_id"
    t.index ["time_tracking_source_id", "pay_period_id"], name: "idx_aire_calendar_periods_source_pay_period", unique: true
    t.index ["time_tracking_source_id"], name: "index_aire_payroll_calendar_periods_on_time_tracking_source_id"
  end

  create_table "aire_payroll_calendar_publications", force: :cascade do |t|
    t.bigint "aire_payroll_calendar_period_id", null: false
    t.datetime "created_at", null: false
    t.bigint "created_by_id"
    t.datetime "delivered_at"
    t.integer "delivery_attempts", default: 0, null: false
    t.datetime "delivery_enqueued_until"
    t.string "delivery_status", default: "pending", null: false
    t.datetime "last_delivery_attempt_at"
    t.text "last_error"
    t.integer "last_response_status"
    t.datetime "next_delivery_attempt_at"
    t.jsonb "payload", default: {}, null: false
    t.string "payload_checksum", null: false
    t.uuid "publication_id", null: false
    t.integer "schedule_version", null: false
    t.jsonb "source_state", default: {}, null: false
    t.datetime "updated_at", null: false
    t.index ["aire_payroll_calendar_period_id", "schedule_version"], name: "idx_aire_calendar_publications_version", unique: true
    t.index ["aire_payroll_calendar_period_id"], name: "idx_aire_calendar_publications_period"
    t.index ["created_by_id"], name: "index_aire_payroll_calendar_publications_on_created_by_id"
    t.index ["delivery_status", "next_delivery_attempt_at", "delivery_enqueued_until"], name: "idx_aire_calendar_publications_due"
    t.index ["id", "aire_payroll_calendar_period_id"], name: "idx_aire_calendar_publications_period_key", unique: true
    t.index ["publication_id"], name: "idx_aire_calendar_publications_publication", unique: true
    t.check_constraint "delivery_attempts >= 0", name: "aire_calendar_publications_attempts_check"
    t.check_constraint "delivery_status::text = ANY (ARRAY['pending'::character varying::text, 'failed'::character varying::text, 'delivered'::character varying::text])", name: "aire_calendar_publications_status_check"
    t.check_constraint "schedule_version > 0", name: "aire_calendar_publications_version_check"
  end

  create_table "aire_payroll_cutoff_overrides", force: :cascade do |t|
    t.string "action", null: false
    t.bigint "aire_payroll_calendar_period_id", null: false
    t.bigint "company_id", null: false
    t.datetime "created_at", null: false
    t.datetime "cutoff_at", null: false
    t.uuid "override_id", null: false
    t.bigint "pay_period_id", null: false
    t.datetime "policy_cutoff_at", null: false
    t.datetime "previous_cutoff_at", null: false
    t.text "reason", null: false
    t.uuid "request_id"
    t.string "requested_via", null: false
    t.bigint "set_by_id"
    t.jsonb "source_actor"
    t.index ["aire_payroll_calendar_period_id"], name: "idx_aire_cutoff_overrides_calendar_period"
    t.index ["company_id"], name: "index_aire_payroll_cutoff_overrides_on_company_id"
    t.index ["override_id"], name: "index_aire_payroll_cutoff_overrides_on_override_id", unique: true
    t.index ["pay_period_id", "created_at", "id"], name: "idx_aire_cutoff_overrides_pay_period_newest"
    t.index ["pay_period_id"], name: "index_aire_payroll_cutoff_overrides_on_pay_period_id"
    t.index ["request_id"], name: "index_aire_payroll_cutoff_overrides_on_request_id", unique: true, where: "(request_id IS NOT NULL)"
    t.index ["set_by_id"], name: "index_aire_payroll_cutoff_overrides_on_set_by_id"
    t.check_constraint "action::text <> 'reset'::text OR cutoff_at = policy_cutoff_at", name: "aire_cutoff_overrides_reset_policy"
    t.check_constraint "action::text = ANY (ARRAY['lock_now'::character varying::text, 'change'::character varying::text, 'reset'::character varying::text])", name: "aire_cutoff_overrides_action"
    t.check_constraint "length(btrim(reason)) > 0 AND length(reason) <= 500", name: "aire_cutoff_overrides_reason"
    t.check_constraint "requested_via::text = 'cornerstone_payroll'::text AND set_by_id IS NOT NULL OR requested_via::text = 'aire_services'::text AND source_actor IS NOT NULL AND jsonb_typeof(source_actor) = 'object'::text", name: "aire_cutoff_overrides_actor"
    t.check_constraint "requested_via::text = ANY (ARRAY['cornerstone_payroll'::character varying::text, 'aire_services'::character varying::text])", name: "aire_cutoff_overrides_requested_via"
  end

  create_table "aire_payroll_entry_acknowledgements", force: :cascade do |t|
    t.jsonb "cancellation_metadata", default: {}, null: false
    t.bigint "check_event_id"
    t.string "contract_version"
    t.datetime "created_at", null: false
    t.datetime "delivered_at"
    t.jsonb "delivery_dependencies", default: [], null: false
    t.datetime "enqueued_at"
    t.string "event_id", null: false
    t.text "last_error"
    t.datetime "occurred_at", null: false
    t.decimal "overtime_hours", precision: 8, scale: 2
    t.date "payment_effective_on"
    t.string "payment_method"
    t.string "payment_reference"
    t.bigint "payroll_item_id", null: false
    t.decimal "regular_hours", precision: 8, scale: 2
    t.string "source_event_key", null: false
    t.string "source_kind"
    t.string "source_line_key"
    t.string "source_time_entry_id", null: false
    t.string "source_user_id", null: false
    t.uuid "source_user_uuid"
    t.string "status", null: false
    t.bigint "time_tracking_import_id", null: false
    t.decimal "total_hours", precision: 8, scale: 2
    t.datetime "updated_at", null: false
    t.bigint "financial_correction_link_id"
    t.jsonb "wire_payload", default: {}, null: false
    t.bigint "company_id", null: false
    t.index ["check_event_id"], name: "index_aire_payroll_entry_acknowledgements_on_check_event_id"
    t.index ["company_id", "payroll_item_id"], name: "idx_on_company_id_payroll_item_id_72b0cfdc5e"
    t.index ["delivered_at", "enqueued_at"], name: "idx_aire_entry_ack_dispatch"
    t.index ["event_id"], name: "index_aire_payroll_entry_acknowledgements_on_event_id", unique: true
    t.index ["financial_correction_link_id"], name: "idx_on_financial_correction_link_id_0706d8c7fe"
    t.index ["payroll_item_id"], name: "index_aire_payroll_entry_acknowledgements_on_payroll_item_id"
    t.index ["source_event_key"], name: "idx_aire_entry_ack_unique_source_event", unique: true
    t.index ["time_tracking_import_id", "source_time_entry_id", "source_line_key", "status"], name: "idx_aire_entry_ack_payable_line_status"
    t.index ["time_tracking_import_id"], name: "idx_on_time_tracking_import_id_95ff82b3b6"
    t.check_constraint "contract_version IS NULL AND source_line_key IS NULL AND source_kind IS NULL AND total_hours IS NULL AND regular_hours IS NULL AND overtime_hours IS NULL OR contract_version::text = '2.0'::text AND source_line_key IS NOT NULL AND (source_kind::text = ANY (ARRAY['current'::character varying::text, 'carryover'::character varying::text, 'correction'::character varying::text])) AND total_hours IS NOT NULL AND regular_hours IS NOT NULL AND overtime_hours IS NOT NULL AND total_hours = (regular_hours + overtime_hours)", name: "aire_entry_ack_line_contract_shape"
    t.check_constraint "status::text <> 'payment_cancelled'::text OR contract_version::text = '2.0'::text AND source_user_uuid IS NOT NULL AND payment_method IS NOT NULL AND payment_method::text = 'paper_check'::text AND payment_reference IS NOT NULL AND COALESCE(cancellation_metadata ->> 'cancelled_payment_event_id'::text, ''::text) <> ''::text AND COALESCE(cancellation_metadata ->> 'cancellation_evidence_reference'::text, ''::text) <> ''::text AND COALESCE(cancellation_metadata -> 'payroll_obligation_retained'::text, 'false'::jsonb) = 'true'::jsonb", name: "aire_entry_payment_cancellation_shape"
    t.check_constraint "status::text = ANY (ARRAY['imported'::character varying::text, 'committed'::character varying::text, 'payment_prepared'::character varying::text, 'payment_issued'::character varying::text, 'payment_failed'::character varying::text, 'payment_voided'::character varying::text, 'payment_cancelled'::character varying::text])", name: "aire_payroll_entry_ack_status_check"
  end

  create_table "aire_payroll_events", force: :cascade do |t|
    t.bigint "aire_payroll_calendar_period_id", null: false
    t.bigint "aire_payroll_calendar_publication_id", null: false
    t.datetime "created_at", null: false
    t.uuid "event_id", null: false
    t.string "event_type", null: false
    t.text "last_error"
    t.datetime "last_verification_attempt_at"
    t.datetime "next_verification_attempt_at"
    t.datetime "occurred_at", null: false
    t.jsonb "payload", default: {}, null: false
    t.string "payload_checksum", null: false
    t.string "payroll_batch_checksum", null: false
    t.string "payroll_batch_id", null: false
    t.bigint "time_tracking_source_id", null: false
    t.datetime "updated_at", null: false
    t.integer "verification_attempts", default: 0, null: false
    t.datetime "verification_enqueued_until"
    t.string "verification_status", default: "pending", null: false
    t.datetime "verified_at"
    t.jsonb "verified_batch_summary", default: {}, null: false
    t.index ["aire_payroll_calendar_period_id"], name: "idx_aire_payroll_events_period"
    t.index ["aire_payroll_calendar_publication_id"], name: "idx_aire_payroll_events_publication"
    t.index ["event_id"], name: "idx_aire_payroll_events_event_id", unique: true
    t.index ["time_tracking_source_id", "payroll_batch_id"], name: "idx_aire_payroll_events_source_batch", unique: true
    t.index ["time_tracking_source_id"], name: "idx_aire_payroll_events_source"
    t.index ["verification_status", "next_verification_attempt_at", "verification_enqueued_until"], name: "idx_aire_payroll_events_due"
    t.check_constraint "event_type::text = 'payroll_batch.finalized'::text", name: "aire_payroll_events_type_check"
    t.check_constraint "verification_attempts >= 0", name: "aire_payroll_events_attempts_check"
    t.check_constraint "verification_status::text = ANY (ARRAY['pending'::character varying::text, 'failed'::character varying::text, 'rejected'::character varying::text, 'verified'::character varying::text])", name: "aire_payroll_events_status_check"
  end

  create_table "aire_verified_history_rollout_receipts", force: :cascade do |t|
    t.string "accepted_manifest_sha256", limit: 64
    t.bigint "approved_by_id"
    t.bigint "company_id", null: false
    t.datetime "completed_at", null: false
    t.boolean "coverage_verified", default: false, null: false
    t.datetime "created_at", null: false
    t.integer "identity_count", null: false
    t.string "manifest_sha256", limit: 64, null: false
    t.integer "paid_source_entry_count", null: false
    t.string "release_owner"
    t.uuid "source_instance_id"
    t.bigint "time_tracking_source_id", null: false
    t.datetime "updated_at", null: false
    t.index ["approved_by_id"], name: "idx_verified_history_approver"
    t.index ["company_id"], name: "index_aire_verified_history_rollout_receipts_on_company_id"
    t.index ["time_tracking_source_id", "manifest_sha256", "coverage_verified"], name: "idx_verified_history_manifest_approval", unique: true
    t.index ["time_tracking_source_id"], name: "idx_aire_verified_rollout_receipts_source"
  end

  create_table "annual_retirement_limits", force: :cascade do |t|
    t.decimal "annual_additions_limit", precision: 14, scale: 2
    t.decimal "catch_up_limit", precision: 14, scale: 2, null: false
    t.decimal "compensation_limit", precision: 14, scale: 2
    t.datetime "created_at", null: false
    t.decimal "elective_deferral_limit", precision: 14, scale: 2, null: false
    t.decimal "enhanced_catch_up_limit", precision: 14, scale: 2, null: false
    t.decimal "roth_catch_up_wage_threshold", precision: 14, scale: 2, null: false
    t.string "source_name", null: false
    t.string "source_url", null: false
    t.integer "tax_year", null: false
    t.datetime "updated_at", null: false
    t.index ["tax_year"], name: "index_annual_retirement_limits_on_tax_year", unique: true
    t.check_constraint "(annual_additions_limit IS NULL OR annual_additions_limit >= 0::numeric) AND (compensation_limit IS NULL OR compensation_limit >= 0::numeric)", name: "retirement_limits_additional_amounts"
  end

  create_table "annual_tax_configs", force: :cascade do |t|
    t.decimal "additional_medicare_rate", precision: 6, scale: 5, default: "0.009", null: false
    t.decimal "additional_medicare_threshold", precision: 12, scale: 2, default: "200000.0", null: false
    t.datetime "created_at", null: false
    t.bigint "created_by_id"
    t.boolean "is_active", default: false, null: false
    t.decimal "medicare_rate", precision: 6, scale: 5, default: "0.0145", null: false
    t.text "source_references"
    t.decimal "ss_rate", precision: 6, scale: 5, default: "0.062", null: false
    t.decimal "ss_wage_base", precision: 12, scale: 2, null: false
    t.decimal "supplemental_flat_rate", precision: 6, scale: 5, default: "0.22", null: false
    t.decimal "supplemental_mandatory_rate", precision: 6, scale: 5, default: "0.37", null: false
    t.decimal "supplemental_mandatory_threshold", precision: 14, scale: 2, default: "1000000.0", null: false
    t.integer "tax_year", null: false
    t.datetime "updated_at", null: false
    t.bigint "updated_by_id"
    t.string "verification_status", default: "draft", null: false
    t.datetime "verified_at"
    t.string "verified_by"
    t.jsonb "withholding_source"
    t.index ["is_active"], name: "index_annual_tax_configs_on_is_active"
    t.index ["tax_year"], name: "index_annual_tax_configs_on_tax_year", unique: true
    t.check_constraint "supplemental_flat_rate >= 0::numeric AND supplemental_flat_rate < 1::numeric AND supplemental_mandatory_rate >= 0::numeric AND supplemental_mandatory_rate < 1::numeric AND supplemental_mandatory_threshold > 0::numeric", name: "annual_tax_supplemental_rates"
    t.check_constraint "verification_status::text = ANY (ARRAY['draft'::character varying::text, 'verified'::character varying::text])", name: "annual_tax_verification_status"
  end

  create_table "audit_logs", force: :cascade do |t|
    t.string "action", null: false
    t.string "actor_email"
    t.string "actor_id"
    t.string "actor_name"
    t.string "actor_role"
    t.string "actor_type"
    t.bigint "company_id"
    t.datetime "created_at", null: false
    t.string "event_category", default: "activity", null: false
    t.string "ip_address"
    t.jsonb "metadata", default: {}, null: false
    t.bigint "organization_id"
    t.bigint "record_id"
    t.string "record_type"
    t.string "request_id"
    t.string "subject_name"
    t.string "user_agent"
    t.bigint "user_id"
    t.bigint "real_user_id"
    t.bigint "view_as_grant_id"
    t.index "company_id, ((metadata ->> 'pay_period_id'::text))", name: "idx_audit_logs_company_pay_period"
    t.index ["company_id", "action", "created_at"], name: "idx_audit_logs_company_action_created_at"
    t.index ["company_id", "actor_type", "created_at"], name: "idx_audit_logs_company_actor_type_created_at"
    t.index ["company_id", "created_at", "id"], name: "idx_audit_logs_support_access", where: "((action)::text = 'view_as#started'::text)"
    t.index ["company_id", "user_id", "created_at"], name: "idx_audit_logs_employee_app_opens", order: { created_at: :desc }, where: "((action)::text = 'employee_portal/context#show'::text)"
    t.index ["company_id"], name: "index_audit_logs_on_company_id"
    t.index ["created_at"], name: "index_audit_logs_on_created_at"
    t.index ["organization_id", "created_at", "id"], name: "idx_audit_logs_org_history"
    t.index ["organization_id", "record_type", "record_id"], name: "idx_audit_logs_org_subject"
    t.index ["organization_id"], name: "index_audit_logs_on_organization_id"
    t.index ["record_type", "record_id"], name: "index_audit_logs_on_record_type_and_record_id"
    t.index ["request_id"], name: "index_audit_logs_on_request_id"
    t.index ["user_id"], name: "index_audit_logs_on_user_id"
  end

  create_table "cable_connection_tickets", force: :cascade do |t|
    t.bigint "company_id", null: false
    t.datetime "created_at", null: false
    t.datetime "expires_at", null: false
    t.string "token_digest", null: false
    t.datetime "updated_at", null: false
    t.datetime "used_at"
    t.bigint "user_id", null: false
    t.string "session_ref_sha256"
    t.index ["company_id"], name: "index_cable_connection_tickets_on_company_id"
    t.index ["expires_at", "used_at"], name: "index_cable_connection_tickets_on_expires_at_and_used_at"
    t.index ["token_digest"], name: "index_cable_connection_tickets_on_token_digest", unique: true
    t.index ["user_id"], name: "index_cable_connection_tickets_on_user_id"
    t.check_constraint "session_ref_sha256 IS NULL OR session_ref_sha256::text ~ '^[0-9a-f]{64}$'::text", name: "cable_connection_tickets_session_ref_check"
  end

  create_table "certified_payroll_classifications", force: :cascade do |t|
    t.bigint "company_id", null: false
    t.string "code", limit: 40, null: false
    t.string "name", limit: 160, null: false
    t.bigint "timekeeping_work_category_id"
    t.string "guam_ccpwr_occupation_key", limit: 80
    t.string "status", limit: 20, default: "active", null: false
    t.datetime "archived_at"
    t.bigint "archived_by_user_id"
    t.bigint "created_by_user_id", null: false
    t.datetime "created_at", null: false
    t.datetime "updated_at", null: false
    t.index "company_id, lower(btrim((code)::text))", name: "idx_certified_payroll_classifications_code", unique: true
    t.index "company_id, lower(btrim((name)::text))", name: "idx_certified_payroll_classifications_active_name", unique: true, where: "((status)::text = 'active'::text)"
    t.index ["archived_by_user_id"], name: "idx_certified_payroll_classifications_archived_by", where: "(archived_by_user_id IS NOT NULL)"
    t.index ["company_id", "status"], name: "idx_certified_payroll_classifications_company_status"
    t.index ["company_id", "timekeeping_work_category_id"], name: "idx_certified_payroll_classifications_active_category", unique: true, where: "((timekeeping_work_category_id IS NOT NULL) AND ((status)::text = 'active'::text))"
    t.index ["created_by_user_id"], name: "idx_certified_payroll_classifications_created_by"
    t.index ["id", "company_id"], name: "idx_certified_payroll_classifications_tenant_key", unique: true
    t.index ["timekeeping_work_category_id"], name: "idx_certified_payroll_classifications_category", where: "(timekeeping_work_category_id IS NOT NULL)"
    t.check_constraint "code::text = btrim(code::text) AND char_length(code::text) >= 1 AND code::text !~ '[[:cntrl:]]'::text", name: "certified_payroll_classifications_code_shape"
    t.check_constraint "guam_ccpwr_occupation_key IS NULL OR guam_ccpwr_occupation_key::text = btrim(guam_ccpwr_occupation_key::text) AND char_length(guam_ccpwr_occupation_key::text) >= 1", name: "certified_payroll_classifications_occupation_key_shape"
    t.check_constraint "name::text = btrim(name::text) AND char_length(name::text) >= 1 AND name::text !~ '[[:cntrl:]]'::text", name: "certified_payroll_classifications_name_shape"
    t.check_constraint "status::text = 'archived'::text AND archived_at IS NOT NULL AND archived_by_user_id IS NOT NULL OR status::text = 'active'::text AND archived_at IS NULL AND archived_by_user_id IS NULL", name: "certified_payroll_classifications_archival_check"
    t.check_constraint "status::text = ANY (ARRAY['active'::character varying, 'archived'::character varying]::text[])", name: "certified_payroll_classifications_status_check"
  end

  create_table "certified_payroll_project_regimes", force: :cascade do |t|
    t.bigint "company_id", null: false
    t.bigint "project_id", null: false
    t.string "regime_key", limit: 40, null: false
    t.integer "paid_holidays_per_year_required", default: 0, null: false
    t.date "effective_on", null: false
    t.date "ends_on"
    t.bigint "created_by_user_id", null: false
    t.datetime "created_at", null: false
    t.datetime "updated_at", null: false
    t.index ["company_id", "project_id"], name: "idx_certified_payroll_project_regimes_project"
    t.index ["created_by_user_id"], name: "idx_certified_payroll_project_regimes_created_by"
    t.index ["id", "company_id", "project_id"], name: "idx_certified_payroll_project_regimes_project_key", unique: true
    t.index ["id", "company_id"], name: "idx_certified_payroll_project_regimes_tenant_key", unique: true
    t.check_constraint "ends_on IS NULL OR ends_on >= effective_on", name: "certified_payroll_project_regimes_range_check"
    t.check_constraint "paid_holidays_per_year_required >= 0 AND paid_holidays_per_year_required <= 366", name: "certified_payroll_project_regimes_holidays_check"
    t.check_constraint "regime_key::text = ANY (ARRAY['federal_dbra'::character varying, 'govguam_5gca_5801'::character varying, 'govguam_ch55'::character varying, 'guam_h2b_ccpwr'::character varying]::text[])", name: "certified_payroll_project_regimes_regime_key_check"
    t.exclusion_constraint "project_id WITH =, regime_key WITH =, daterange(effective_on, ends_on, '[]'::text) WITH &&", using: :gist, name: "certified_payroll_project_regimes_no_overlap"
  end

  create_table "certified_payroll_projects", force: :cascade do |t|
    t.bigint "company_id", null: false
    t.string "code", limit: 40, null: false
    t.string "name", limit: 160, null: false
    t.string "status", limit: 20, default: "active", null: false
    t.bigint "timekeeping_site_id"
    t.string "contractor_role", limit: 20, null: false
    t.string "contract_number", limit: 80
    t.string "subcontract_number", limit: 80
    t.string "prime_contractor_name", limit: 160
    t.string "contracting_agency_name", limit: 160
    t.string "project_location", limit: 240
    t.boolean "cwhssa_applicable", default: true, null: false
    t.string "weighted_ot_floor_mode", limit: 40, default: "per_classification_wd_floor", null: false
    t.string "excess_cash_fringe_ot_treatment", limit: 40, default: "include_full_cash_rate", null: false
    t.boolean "ccpwr_offsets_fringe", default: false, null: false
    t.string "submission_channel", limit: 40, default: "wh347_pdf", null: false
    t.boolean "requires_no_work_reports", default: false, null: false
    t.date "starts_on"
    t.date "subcontract_completed_on"
    t.date "prime_contract_completed_on"
    t.integer "next_payroll_sequence_number", default: 1, null: false
    t.datetime "archived_at"
    t.bigint "archived_by_user_id"
    t.bigint "created_by_user_id", null: false
    t.datetime "created_at", null: false
    t.datetime "updated_at", null: false
    t.index "company_id, lower(btrim((code)::text))", name: "idx_certified_payroll_projects_code", unique: true
    t.index ["archived_by_user_id"], name: "idx_certified_payroll_projects_archived_by", where: "(archived_by_user_id IS NOT NULL)"
    t.index ["company_id", "status"], name: "idx_certified_payroll_projects_company_status"
    t.index ["company_id", "timekeeping_site_id"], name: "idx_certified_payroll_projects_active_site", unique: true, where: "((timekeeping_site_id IS NOT NULL) AND ((status)::text = 'active'::text))"
    t.index ["created_by_user_id"], name: "idx_certified_payroll_projects_created_by"
    t.index ["id", "company_id"], name: "idx_certified_payroll_projects_tenant_key", unique: true
    t.index ["timekeeping_site_id"], name: "idx_certified_payroll_projects_site", where: "(timekeeping_site_id IS NOT NULL)"
    t.check_constraint "(starts_on IS NULL OR subcontract_completed_on IS NULL OR subcontract_completed_on >= starts_on) AND (starts_on IS NULL OR prime_contract_completed_on IS NULL OR prime_contract_completed_on >= starts_on)", name: "certified_payroll_projects_completion_dates"
    t.check_constraint "code::text = btrim(code::text) AND char_length(code::text) >= 1 AND code::text !~ '[[:cntrl:]]'::text", name: "certified_payroll_projects_code_shape"
    t.check_constraint "contractor_role::text = ANY (ARRAY['prime'::character varying, 'subcontractor'::character varying]::text[])", name: "certified_payroll_projects_contractor_role_check"
    t.check_constraint "excess_cash_fringe_ot_treatment::text = ANY (ARRAY['include_full_cash_rate'::character varying, 'exclude_up_to_wd_fringe'::character varying]::text[])", name: "certified_payroll_projects_excess_cash_check"
    t.check_constraint "name::text = btrim(name::text) AND char_length(name::text) >= 1 AND name::text !~ '[[:cntrl:]]'::text", name: "certified_payroll_projects_name_shape"
    t.check_constraint "next_payroll_sequence_number >= 1", name: "certified_payroll_projects_sequence_positive"
    t.check_constraint "status::text = 'archived'::text AND archived_at IS NOT NULL AND archived_by_user_id IS NOT NULL OR status::text <> 'archived'::text AND archived_at IS NULL AND archived_by_user_id IS NULL", name: "certified_payroll_projects_archival_check"
    t.check_constraint "status::text = ANY (ARRAY['active'::character varying, 'completed'::character varying, 'archived'::character varying]::text[])", name: "certified_payroll_projects_status_check"
    t.check_constraint "submission_channel::text = ANY (ARRAY['wh347_pdf'::character varying, 'lcptracker_csv'::character varying, 'emars_csv'::character varying, 'custom_csv'::character varying, 'both_pdf_and_portal'::character varying, 'govguam_invoice_certification'::character varying]::text[])", name: "certified_payroll_projects_submission_channel_check"
    t.check_constraint "weighted_ot_floor_mode::text = ANY (ARRAY['per_classification_wd_floor'::character varying, 'weekly_weighted_only'::character varying]::text[])", name: "certified_payroll_projects_ot_floor_mode_check"
  end

  create_table "certified_payroll_rule_sets", force: :cascade do |t|
    t.string "regime_key", limit: 40, null: false
    t.integer "version", null: false
    t.date "effective_from", null: false
    t.date "effective_to"
    t.jsonb "params", null: false
    t.jsonb "source_citations", null: false
    t.jsonb "review_refs", default: [], null: false
    t.bigint "approved_by_id"
    t.datetime "approved_at", null: false
    t.datetime "created_at", null: false
    t.datetime "updated_at", null: false
    t.index ["regime_key", "version"], name: "idx_certified_payroll_rule_sets_regime_version", unique: true
    t.check_constraint "NOT params ? 'minimum_wage'::text", name: "certified_payroll_rule_sets_no_minimum_wage"
    t.check_constraint "effective_to IS NULL OR effective_to >= effective_from", name: "certified_payroll_rule_sets_effective_range"
    t.check_constraint "jsonb_typeof(params) = 'object'::text", name: "certified_payroll_rule_sets_params_object"
    t.check_constraint "jsonb_typeof(review_refs) = 'array'::text", name: "certified_payroll_rule_sets_review_refs_array"
    t.check_constraint "jsonb_typeof(source_citations) = 'object'::text", name: "certified_payroll_rule_sets_citations_object"
    t.check_constraint "regime_key::text = ANY (ARRAY['federal_dbra'::character varying::text, 'govguam_5gca_5801'::character varying::text, 'govguam_ch55'::character varying::text, 'guam_h2b_ccpwr'::character varying::text])", name: "certified_payroll_rule_sets_regime_key_check"
    t.check_constraint "version > 0", name: "certified_payroll_rule_sets_version_positive"
    t.exclusion_constraint "regime_key WITH =, daterange(effective_from, effective_to, '[]'::text) WITH &&", using: :gist, name: "certified_payroll_rule_sets_no_overlap"
  end

  create_table "certified_payroll_time_entries", force: :cascade do |t|
    t.bigint "company_id", null: false
    t.bigint "pay_period_id", null: false
    t.bigint "employee_id", null: false
    t.date "work_date", null: false
    t.date "workweek_started_on", null: false
    t.datetime "started_at"
    t.integer "sequence_in_day", null: false
    t.bigint "project_id"
    t.bigint "classification_id"
    t.decimal "hours_worked", precision: 8, scale: 4, null: false
    t.string "source_type", limit: 30, null: false
    t.jsonb "source_reference_ids", default: [], null: false
    t.bigint "entered_by_user_id", null: false
    t.datetime "created_at", null: false
    t.datetime "updated_at", null: false
    t.index ["classification_id", "company_id"], name: "idx_certified_payroll_time_entries_classification", where: "(classification_id IS NOT NULL)"
    t.index ["company_id", "employee_id", "work_date"], name: "idx_certified_payroll_time_entries_employee_date"
    t.index ["employee_id", "company_id"], name: "idx_certified_payroll_time_entries_employee"
    t.index ["entered_by_user_id"], name: "idx_certified_payroll_time_entries_entered_by"
    t.index ["id", "company_id"], name: "idx_certified_payroll_time_entries_tenant_key", unique: true
    t.index ["pay_period_id", "company_id"], name: "idx_certified_payroll_time_entries_pay_period"
    t.index ["pay_period_id", "employee_id", "work_date", "sequence_in_day"], name: "idx_certified_payroll_time_entries_sequence", unique: true
    t.index ["project_id", "company_id"], name: "idx_certified_payroll_time_entries_project", where: "(project_id IS NOT NULL)"
    t.check_constraint "hours_worked > 0::numeric AND hours_worked <= 24::numeric", name: "certified_payroll_time_entries_hours_check"
    t.check_constraint "jsonb_typeof(source_reference_ids) = 'array'::text", name: "certified_payroll_time_entries_source_refs_check"
    t.check_constraint "project_id IS NULL OR classification_id IS NOT NULL", name: "certified_payroll_time_entries_classification_check"
    t.check_constraint "sequence_in_day >= 1 AND sequence_in_day <= 99", name: "certified_payroll_time_entries_sequence_check"
    t.check_constraint "source_type::text = ANY (ARRAY['native_timekeeping'::character varying, 'foreman_sheet'::character varying, 'manual_entry'::character varying, 'csv_import'::character varying, 'external_time_tracking'::character varying]::text[])", name: "certified_payroll_time_entries_source_type_check"
    t.check_constraint "workweek_started_on <= work_date AND (work_date - workweek_started_on) < 7", name: "certified_payroll_time_entries_workweek_check"
  end

  create_table "certified_payroll_wage_determinations", force: :cascade do |t|
    t.bigint "company_id", null: false
    t.bigint "project_id", null: false
    t.bigint "project_regime_id", null: false
    t.string "wd_number", limit: 80, null: false
    t.string "modification_number", limit: 40, null: false
    t.string "wd_source_type", limit: 30, null: false
    t.string "construction_type", limit: 30
    t.date "effective_on", null: false
    t.date "ends_on"
    t.string "change_reason", limit: 30, default: "initial_award", null: false
    t.string "source_url", limit: 500
    t.string "source_document_storage_key", limit: 255
    t.string "source_document_filename", limit: 255
    t.string "source_document_content_type", limit: 100
    t.bigint "source_document_byte_size"
    t.string "source_document_sha256", limit: 64
    t.datetime "source_document_uploaded_at"
    t.bigint "source_document_uploaded_by_user_id"
    t.bigint "created_by_user_id", null: false
    t.datetime "created_at", null: false
    t.datetime "updated_at", null: false
    t.index "project_regime_id, lower(btrim((wd_number)::text)), lower(btrim((modification_number)::text))", name: "idx_certified_payroll_wds_revision", unique: true
    t.index ["company_id", "project_id"], name: "idx_certified_payroll_wds_project"
    t.index ["created_by_user_id"], name: "idx_certified_payroll_wds_created_by"
    t.index ["id", "company_id"], name: "idx_certified_payroll_wds_tenant_key", unique: true
    t.index ["source_document_storage_key"], name: "idx_certified_payroll_wds_document_key", unique: true, where: "(source_document_storage_key IS NOT NULL)"
    t.index ["source_document_uploaded_by_user_id"], name: "idx_certified_payroll_wds_document_uploaded_by", where: "(source_document_uploaded_by_user_id IS NOT NULL)"
    t.check_constraint "change_reason::text = ANY (ARRAY['initial_award'::character varying, 'option_exercise'::character varying, 'annual_anniversary'::character varying, 'renewal'::character varying, 'scope_modification'::character varying, 'conformance'::character varying]::text[])", name: "certified_payroll_wds_change_reason_check"
    t.check_constraint "construction_type IS NULL OR (construction_type::text = ANY (ARRAY['building'::character varying, 'heavy'::character varying, 'highway'::character varying, 'residential'::character varying, 'multi'::character varying, 'service_procurement'::character varying]::text[]))", name: "certified_payroll_wds_construction_type_check"
    t.check_constraint "ends_on IS NULL OR ends_on >= effective_on", name: "certified_payroll_wds_range_check"
    t.check_constraint "modification_number::text = btrim(modification_number::text) AND char_length(modification_number::text) >= 1 AND modification_number::text !~ '[[:cntrl:]]'::text", name: "certified_payroll_wds_modification_shape"
    t.check_constraint "source_document_storage_key IS NULL AND source_document_filename IS NULL AND source_document_content_type IS NULL AND source_document_byte_size IS NULL AND source_document_sha256 IS NULL AND source_document_uploaded_at IS NULL AND source_document_uploaded_by_user_id IS NULL OR source_document_storage_key IS NOT NULL AND char_length(source_document_storage_key::text) >= 1 AND source_document_filename IS NOT NULL AND char_length(source_document_filename::text) >= 1 AND source_document_content_type IS NOT NULL AND source_document_content_type::text = 'application/pdf'::text AND source_document_byte_size IS NOT NULL AND source_document_byte_size >= 1 AND source_document_byte_size <= 10485760 AND source_document_sha256 IS NOT NULL AND source_document_sha256::text ~ '^[0-9a-f]{64}$'::text AND source_document_uploaded_at IS NOT NULL AND source_document_uploaded_by_user_id IS NOT NULL", name: "certified_payroll_wds_document_check"
    t.check_constraint "source_url IS NULL OR source_url::text ~ '^https?://[^[:space:][:cntrl:]]+$'::text", name: "certified_payroll_wds_source_url_check"
    t.check_constraint "wd_number::text = btrim(wd_number::text) AND char_length(wd_number::text) >= 1 AND wd_number::text !~ '[[:cntrl:]]'::text", name: "certified_payroll_wds_number_shape"
    t.check_constraint "wd_source_type::text = ANY (ARRAY['sam_dba'::character varying, 'sam_sca_govguam'::character varying, 'gdol_ch55'::character varying]::text[])", name: "certified_payroll_wds_source_type_check"
    t.exclusion_constraint "project_regime_id WITH =, daterange(effective_on, ends_on, '[]'::text) WITH &&", using: :gist, name: "certified_payroll_wds_no_overlap"
  end

  create_table "certified_payroll_wd_rates", force: :cascade do |t|
    t.bigint "company_id", null: false
    t.bigint "wage_determination_id", null: false
    t.bigint "classification_id", null: false
    t.decimal "basic_hourly_rate", precision: 12, scale: 4, null: false
    t.decimal "fringe_hourly_rate", precision: 12, scale: 4, default: "0.0", null: false
    t.boolean "is_conformance", default: false, null: false
    t.string "conformance_sf1444_status", limit: 20, default: "none", null: false
    t.date "conformance_retroactive_from"
    t.bigint "created_by_user_id", null: false
    t.datetime "created_at", null: false
    t.datetime "updated_at", null: false
    t.index ["classification_id", "company_id"], name: "idx_certified_payroll_wd_rates_classification"
    t.index ["company_id"], name: "idx_certified_payroll_wd_rates_company"
    t.index ["created_by_user_id"], name: "idx_certified_payroll_wd_rates_created_by"
    t.index ["id", "company_id"], name: "idx_certified_payroll_wd_rates_tenant_key", unique: true
    t.index ["wage_determination_id", "classification_id"], name: "idx_certified_payroll_wd_rates_trade", unique: true
    t.check_constraint "basic_hourly_rate > 0::numeric AND basic_hourly_rate <= 10000::numeric", name: "certified_payroll_wd_rates_basic_check"
    t.check_constraint "conformance_sf1444_status::text = ANY (ARRAY['none'::character varying, 'pending_dol'::character varying, 'approved'::character varying, 'denied'::character varying]::text[])", name: "certified_payroll_wd_rates_conformance_status_check"
    t.check_constraint "fringe_hourly_rate >= 0::numeric AND fringe_hourly_rate <= 10000::numeric", name: "certified_payroll_wd_rates_fringe_check"
    t.check_constraint "is_conformance OR conformance_sf1444_status::text = 'none'::text AND conformance_retroactive_from IS NULL", name: "certified_payroll_wd_rates_conformance_check"
  end

  create_table "check_events", force: :cascade do |t|
    t.string "check_number", null: false
    t.datetime "created_at", null: false
    t.jsonb "details", default: {}, null: false
    t.date "effective_on", null: false
    t.string "event_type", null: false
    t.string "evidence_reference"
    t.string "evidence_type"
    t.string "ip_address"
    t.bigint "payroll_item_id", null: false
    t.string "reason"
    t.datetime "updated_at", null: false
    t.bigint "user_id"
    t.bigint "company_id", null: false
    t.index ["check_number"], name: "index_check_events_on_check_number"
    t.index ["company_id", "payroll_item_id"], name: "index_check_events_on_company_id_and_payroll_item_id"
    t.index ["event_type"], name: "index_check_events_on_event_type"
    t.index ["payroll_item_id", "event_type"], name: "index_check_events_on_payroll_item_id_and_event_type"
    t.index ["payroll_item_id"], name: "index_check_events_on_payroll_item_id"
    t.index ["user_id"], name: "index_check_events_on_user_id"
  end

  create_table "check_print_generations", force: :cascade do |t|
    t.bigint "check_print_run_id"
    t.bigint "company_id", null: false
    t.datetime "completed_at"
    t.integer "completed_items", default: 0, null: false
    t.datetime "created_at", null: false
    t.string "error_code"
    t.text "error_message"
    t.datetime "failed_at"
    t.string "idempotency_key", null: false
    t.jsonb "non_employee_check_ids", default: [], null: false
    t.bigint "pay_period_id", null: false
    t.jsonb "payroll_item_ids", default: [], null: false
    t.string "phase", default: "queued", null: false
    t.bigint "printer_profile_id", null: false
    t.integer "printer_profile_lock_version", null: false
    t.string "request_digest", null: false
    t.string "request_ip"
    t.bigint "requested_by_id", null: false
    t.datetime "started_at"
    t.integer "starting_slot", default: 1, null: false
    t.string "status", default: "queued", null: false
    t.integer "total_items", null: false
    t.datetime "updated_at", null: false
    t.string "worker_job_id"
    t.index ["check_print_run_id"], name: "index_check_print_generations_on_check_print_run_id"
    t.index ["company_id", "requested_by_id", "idempotency_key"], name: "idx_check_print_generations_idempotency", unique: true
    t.index ["company_id"], name: "index_check_print_generations_on_company_id"
    t.index ["pay_period_id", "requested_by_id", "created_at"], name: "idx_check_print_generations_active_lookup"
    t.index ["pay_period_id"], name: "index_check_print_generations_on_pay_period_id"
    t.index ["printer_profile_id"], name: "index_check_print_generations_on_printer_profile_id"
    t.index ["requested_by_id"], name: "index_check_print_generations_on_requested_by_id"
    t.check_constraint "completed_items >= 0 AND total_items > 0 AND completed_items <= total_items", name: "check_print_generations_progress_check"
    t.check_constraint "phase::text = ANY (ARRAY['queued'::character varying::text, 'validating'::character varying::text, 'rendering'::character varying::text, 'assembling'::character varying::text, 'uploading'::character varying::text, 'verifying'::character varying::text, 'ready'::character varying::text, 'failed'::character varying::text])", name: "check_print_generations_phase_check"
    t.check_constraint "starting_slot >= 1 AND starting_slot <= 4", name: "check_print_generations_starting_slot_check"
    t.check_constraint "status::text = ANY (ARRAY['queued'::character varying::text, 'processing'::character varying::text, 'ready'::character varying::text, 'failed'::character varying::text])", name: "check_print_generations_status_check"
  end

  create_table "check_print_runs", force: :cascade do |t|
    t.bigint "byte_size", null: false
    t.jsonb "calibration_snapshot", default: {}, null: false
    t.string "check_stock_type", null: false
    t.bigint "company_id", null: false
    t.datetime "confirmed_at"
    t.bigint "confirmed_by_id"
    t.datetime "created_at", null: false
    t.bigint "created_by_id"
    t.string "filename", null: false
    t.datetime "generated_at", null: false
    t.jsonb "manifest", default: [], null: false
    t.bigint "pay_period_id", null: false
    t.bigint "printer_profile_id"
    t.integer "selected_count", null: false
    t.string "sha256", null: false
    t.integer "starting_slot", default: 1, null: false
    t.string "status", default: "generated", null: false
    t.string "storage_key", null: false
    t.datetime "updated_at", null: false
    t.index ["company_id"], name: "index_check_print_runs_on_company_id"
    t.index ["confirmed_by_id"], name: "index_check_print_runs_on_confirmed_by_id"
    t.index ["created_by_id"], name: "index_check_print_runs_on_created_by_id"
    t.index ["pay_period_id", "generated_at"], name: "idx_check_print_runs_period_generated"
    t.index ["pay_period_id"], name: "index_check_print_runs_on_pay_period_id"
    t.index ["printer_profile_id"], name: "index_check_print_runs_on_printer_profile_id"
    t.index ["storage_key"], name: "index_check_print_runs_on_storage_key", unique: true
    t.check_constraint "byte_size > 0", name: "check_print_runs_byte_size_check"
    t.check_constraint "selected_count > 0", name: "check_print_runs_selected_count_check"
    t.check_constraint "starting_slot >= 1 AND starting_slot <= 4", name: "check_print_runs_starting_slot_check"
    t.check_constraint "status::text = ANY (ARRAY['generated'::character varying::text, 'prepared'::character varying::text, 'confirmed'::character varying::text])", name: "check_print_runs_status_check"
  end

  create_table "check_reconciliation_events", force: :cascade do |t|
    t.decimal "amount", precision: 12, scale: 2, null: false
    t.string "check_number", null: false
    t.bigint "company_id", null: false
    t.datetime "created_at", null: false
    t.date "effective_on", null: false
    t.string "event_type", null: false
    t.string "evidence_reference"
    t.string "evidence_type"
    t.string "idempotency_key", null: false
    t.bigint "non_employee_check_id"
    t.bigint "pay_period_id"
    t.bigint "payroll_item_id"
    t.text "reason"
    t.bigint "recorded_by_id", null: false
    t.datetime "updated_at", null: false
    t.index ["company_id", "idempotency_key"], name: "idx_check_reconciliation_events_idempotency", unique: true
    t.index ["company_id"], name: "index_check_reconciliation_events_on_company_id"
    t.index ["non_employee_check_id", "check_number", "created_at"], name: "idx_check_reconciliation_events_non_employee_instrument"
    t.index ["non_employee_check_id"], name: "index_check_reconciliation_events_on_non_employee_check_id"
    t.index ["pay_period_id"], name: "index_check_reconciliation_events_on_pay_period_id"
    t.index ["payroll_item_id", "check_number", "created_at"], name: "idx_check_reconciliation_events_payroll_instrument"
    t.index ["payroll_item_id"], name: "index_check_reconciliation_events_on_payroll_item_id"
    t.index ["recorded_by_id"], name: "index_check_reconciliation_events_on_recorded_by_id"
    t.check_constraint "((payroll_item_id IS NOT NULL)::integer + (non_employee_check_id IS NOT NULL)::integer) = 1", name: "check_reconciliation_events_one_source"
    t.check_constraint "amount > 0::numeric", name: "check_reconciliation_events_positive_amount"
    t.check_constraint "event_type::text = ANY (ARRAY['cleared'::character varying::text, 'clearing_reversed'::character varying::text, 'replacement_required'::character varying::text])", name: "check_reconciliation_events_event_type"
    t.check_constraint "evidence_type IS NULL OR (evidence_type::text = ANY (ARRAY['bank_statement'::character varying::text, 'bank_portal'::character varying::text, 'accountant_review'::character varying::text, 'payee_confirmation'::character varying::text, 'other'::character varying::text]))", name: "check_reconciliation_events_evidence_type"
  end

  create_table "check_signoff_sheets", force: :cascade do |t|
    t.bigint "company_id", null: false
    t.datetime "created_at", null: false
    t.jsonb "entries", default: []
    t.datetime "generated_at"
    t.jsonb "notes", default: []
    t.bigint "pay_period_id", null: false
    t.datetime "updated_at", null: false
    t.bigint "updated_by_id"
    t.index ["company_id"], name: "index_check_signoff_sheets_on_company_id"
    t.index ["pay_period_id"], name: "index_check_signoff_sheets_on_pay_period_id", unique: true
    t.index ["updated_by_id"], name: "index_check_signoff_sheets_on_updated_by_id"
  end

  create_table "check_supersession_rollout_approvals", force: :cascade do |t|
    t.datetime "approved_at", null: false
    t.bigint "approved_by_id", null: false
    t.bigint "company_id", null: false
    t.datetime "created_at", null: false
    t.text "reason", null: false
    t.index ["approved_by_id"], name: "index_check_supersession_rollout_approvals_on_approved_by_id"
    t.index ["company_id"], name: "index_check_supersession_rollout_approvals_on_company_id", unique: true
  end

  create_table "client_documents", force: :cascade do |t|
    t.string "category", null: false
    t.bigint "company_id", null: false
    t.string "content_type", null: false
    t.datetime "created_at", null: false
    t.bigint "employee_id"
    t.string "file_key", null: false
    t.string "file_name", null: false
    t.bigint "file_size", default: 0, null: false
    t.text "notes"
    t.string "preview_content_type"
    t.text "preview_error"
    t.string "preview_file_key"
    t.datetime "preview_generated_at"
    t.string "preview_status", default: "pending", null: false
    t.boolean "shared_by_staff", default: false, null: false
    t.string "title", null: false
    t.datetime "updated_at", null: false
    t.bigint "uploaded_by_id"
    t.boolean "visible_to_client", default: true, null: false
    t.string "scan_status", default: "not_scanned", null: false
    t.datetime "archived_at"
    t.bigint "archived_by_id"
    t.bigint "reviewed_by_id"
    t.datetime "reviewed_at"
    t.string "upload_idempotency_key", limit: 128
    t.string "upload_request_fingerprint", limit: 64
    t.integer "upload_position"
    t.boolean "uploaded_for_message", default: false, null: false
    t.boolean "evidence_retained", default: false, null: false
    t.index ["archived_by_id"], name: "index_client_documents_on_archived_by_id"
    t.index ["company_id", "category"], name: "index_client_documents_on_company_id_and_category"
    t.index ["company_id", "created_at"], name: "index_client_documents_on_company_id_and_created_at"
    t.index ["company_id", "preview_status"], name: "index_client_documents_on_company_id_and_preview_status"
    t.index ["company_id", "uploaded_by_id", "upload_idempotency_key", "upload_position"], name: "idx_client_documents_upload_retry_key", unique: true, where: "(upload_idempotency_key IS NOT NULL)"
    t.index ["company_id", "visible_to_client"], name: "index_client_documents_on_company_and_client_visibility"
    t.index ["company_id"], name: "index_client_documents_on_company_id"
    t.index ["employee_id"], name: "index_client_documents_on_employee_id"
    t.index ["file_key"], name: "index_client_documents_on_file_key", unique: true
    t.index ["id", "company_id"], name: "idx_client_documents_readiness_tenant_key", unique: true
    t.index ["reviewed_by_id"], name: "index_client_documents_on_reviewed_by_id"
    t.index ["uploaded_by_id"], name: "index_client_documents_on_uploaded_by_id"
    t.check_constraint "scan_status::text = ANY (ARRAY['not_scanned'::character varying::text, 'pending'::character varying::text, 'clean'::character varying::text, 'infected'::character varying::text, 'error'::character varying::text])", name: "client_document_scan_status"
  end

  create_table "client_operating_profiles", force: :cascade do |t|
    t.bigint "changed_by_id"
    t.boolean "client_portal_enabled", default: false, null: false
    t.bigint "company_id", null: false
    t.datetime "confirmed_at"
    t.datetime "created_at", null: false
    t.date "effective_on", null: false
    t.boolean "employee_portal_enabled", default: false, null: false
    t.date "ends_on"
    t.string "hours_source", null: false
    t.string "intake_adapter"
    t.integer "lock_version", default: 0, null: false
    t.string "offering", null: false
    t.jsonb "options", default: {}, null: false
    t.text "reason"
    t.datetime "updated_at", null: false
    t.integer "version", default: 1, null: false
    t.datetime "lifecycle_mode_activated_at"
    t.datetime "lifecycle_mode_activation_failed_at"
    t.jsonb "lifecycle_mode_activation_blockers", default: {}, null: false
    t.string "intake_rules_format", default: "inherit"
    t.boolean "legacy_pinned", default: true, null: false
    t.jsonb "explicit_override_keys", default: [], null: false
    t.index ["changed_by_id"], name: "index_client_operating_profiles_on_changed_by_id"
    t.index ["company_id", "effective_on"], name: "idx_client_operating_profiles_company_effective_on", unique: true
    t.index ["company_id", "version"], name: "idx_client_operating_profiles_company_version", unique: true
    t.index ["company_id"], name: "idx_client_operating_profiles_one_current", unique: true, where: "(ends_on IS NULL)"
    t.index ["company_id"], name: "index_client_operating_profiles_on_company_id"
    t.check_constraint "ends_on IS NULL OR ends_on >= effective_on", name: "client_operating_profiles_dates_check"
    t.check_constraint "hours_source::text = 'intake_adapter'::text AND intake_adapter IS NOT NULL OR hours_source::text <> 'intake_adapter'::text AND intake_adapter IS NULL", name: "client_operating_profiles_intake_adapter_shape_check"
    t.check_constraint "hours_source::text = ANY (ARRAY['connected_app'::character varying::text, 'intake_adapter'::character varying::text, 'manual'::character varying::text, 'salaried_only'::character varying::text])", name: "client_operating_profiles_hours_source_check"
    t.check_constraint "jsonb_typeof(explicit_override_keys) = 'array'::text", name: "client_operating_profiles_explicit_override_keys_array_check"
    t.check_constraint "jsonb_typeof(options) = 'object'::text", name: "client_operating_profiles_options_object_check"
    t.check_constraint "offering::text = ANY (ARRAY['payroll_service'::character varying::text, 'payroll_portals'::character varying::text, 'workforce_suite'::character varying::text])", name: "client_operating_profiles_offering_check"
    t.check_constraint "version >= 1", name: "client_operating_profiles_version_check"
    t.exclusion_constraint "company_id WITH =, daterange(effective_on, ends_on, '[]'::text) WITH &&", using: :gist, name: "client_operating_profiles_no_overlapping_dates"
  end

  create_table "client_portal_messages", force: :cascade do |t|
    t.bigint "author_id"
    t.text "body"
    t.bigint "client_document_id"
    t.bigint "client_portal_thread_id", null: false
    t.bigint "company_id", null: false
    t.datetime "created_at", null: false
    t.datetime "updated_at", null: false
    t.string "idempotency_key", limit: 128
    t.string "author_audience", default: "unknown", null: false
    t.string "author_name_snapshot"
    t.string "kind", default: "message", null: false
    t.bigint "portal_file_request_id"
    t.index ["author_id"], name: "index_client_portal_messages_on_author_id"
    t.index ["client_document_id"], name: "index_client_portal_messages_on_client_document_id"
    t.index ["client_portal_thread_id", "author_id", "idempotency_key"], name: "index_portal_messages_on_retry_key", unique: true
    t.index ["client_portal_thread_id"], name: "index_client_portal_messages_on_thread_id"
    t.index ["company_id", "created_at"], name: "index_client_portal_messages_on_company_created_at"
    t.index ["company_id"], name: "index_client_portal_messages_on_company_id"
    t.index ["id", "company_id"], name: "idx_client_portal_messages_tenant_key", unique: true
    t.index ["portal_file_request_id"], name: "idx_client_portal_messages_file_request", where: "(portal_file_request_id IS NOT NULL)"
    t.check_constraint "(kind::text = 'message'::text) = (portal_file_request_id IS NULL)", name: "portal_message_kind_request"
    t.check_constraint "author_audience::text = ANY (ARRAY['client'::character varying::text, 'staff'::character varying::text, 'unknown'::character varying::text])", name: "portal_message_author_audience"
    t.check_constraint "kind::text = ANY (ARRAY['message'::character varying::text, 'file_request'::character varying::text, 'file_response'::character varying::text, 'file_request_accepted'::character varying::text, 'file_request_asked_again'::character varying::text, 'file_request_withdrawn'::character varying::text])", name: "portal_message_kind"
  end

  create_table "client_portal_threads", force: :cascade do |t|
    t.datetime "client_last_read_at"
    t.bigint "company_id", null: false
    t.datetime "created_at", null: false
    t.bigint "created_by_id"
    t.datetime "last_message_at"
    t.datetime "resolved_at"
    t.bigint "resolved_by_id"
    t.datetime "staff_last_read_at"
    t.string "status", default: "open", null: false
    t.string "subject", null: false
    t.datetime "updated_at", null: false
    t.bigint "read_baseline_message_id", default: 0, null: false
    t.string "idempotency_key"
    t.jsonb "creation_payload", default: {}, null: false
    t.string "created_by_audience", default: "unknown", null: false
    t.string "created_by_name_snapshot"
    t.index ["company_id", "created_by_id", "idempotency_key"], name: "idx_portal_threads_author_retry", unique: true, where: "(idempotency_key IS NOT NULL)"
    t.index ["company_id", "status", "last_message_at"], name: "index_client_portal_threads_on_company_status_last_message"
    t.index ["company_id"], name: "index_client_portal_threads_on_company_id"
    t.index ["created_by_id"], name: "index_client_portal_threads_on_created_by_id"
    t.index ["id", "company_id"], name: "idx_client_portal_threads_tenant_key", unique: true
    t.index ["resolved_by_id"], name: "index_client_portal_threads_on_resolved_by_id"
    t.check_constraint "created_by_audience::text = ANY (ARRAY['client'::character varying::text, 'staff'::character varying::text, 'unknown'::character varying::text])", name: "portal_thread_creator_audience"
  end

  create_table "client_profitability_settings", force: :cascade do |t|
    t.string "cost_basis", default: "pay_date", null: false
    t.datetime "created_at", null: false
    t.boolean "default_cost_pending", default: false, null: false
    t.string "default_period", default: "month", null: false
    t.boolean "default_spread_overhead", default: false, null: false
    t.bigint "finance_book_id"
    t.bigint "organization_id", null: false
    t.bigint "practice_company_id"
    t.jsonb "tax_prep_service_names", default: [], null: false
    t.datetime "updated_at", null: false
    t.bigint "updated_by_id"
    t.index ["finance_book_id"], name: "index_client_profitability_settings_on_finance_book_id"
    t.index ["organization_id"], name: "index_client_profitability_settings_on_organization_id", unique: true
    t.index ["practice_company_id"], name: "index_client_profitability_settings_on_practice_company_id"
    t.index ["updated_by_id"], name: "index_client_profitability_settings_on_updated_by_id"
    t.check_constraint "cost_basis::text = ANY (ARRAY['pay_date'::character varying::text, 'work_period'::character varying::text])", name: "client_profitability_cost_basis_valid"
    t.check_constraint "default_period::text = ANY (ARRAY['month'::character varying::text, 'quarter'::character varying::text, 'custom'::character varying::text])", name: "client_profitability_default_period_valid"
  end

  create_table "companies", force: :cascade do |t|
    t.string "establishment_number"
    t.string "employment_code", default: "R", null: false
    t.string "kind_of_employer", default: "N", null: false
    t.string "filing_contact_name"
    t.boolean "active", default: true
    t.bigint "active_printer_profile_id"
    t.string "address_line1"
    t.string "address_line2"
    t.boolean "auto_create_fit_check", default: false, null: false
    t.string "bank_address"
    t.string "bank_name"
    t.jsonb "check_layout_config", default: {}, null: false
    t.string "check_memo_template"
    t.decimal "check_offset_x", precision: 5, scale: 3, default: "0.0", null: false
    t.decimal "check_offset_y", precision: 5, scale: 3, default: "0.0", null: false
    t.string "check_stock_type", default: "bottom_check", null: false
    t.string "city"
    t.boolean "client_payroll_approval_required", default: false, null: false
    t.datetime "created_at", null: false
    t.boolean "demo", default: false, null: false
    t.string "ein"
    t.string "email"
    t.bigint "employee_intake_enabled_by_id"
    t.datetime "employee_intake_expires_at"
    t.text "employee_intake_reason"
    t.boolean "historical_payroll_enabled", default: false, null: false
    t.datetime "migration_rehearsal_completed_at"
    t.datetime "migration_rehearsal_created_at"
    t.bigint "migration_rehearsal_created_by_id"
    t.text "migration_rehearsal_error"
    t.string "migration_rehearsal_status"
    t.bigint "migration_source_batch_id"
    t.bigint "migration_source_company_id"
    t.string "name", null: false
    t.integer "next_check_number", default: 1001, null: false
    t.bigint "organization_id", null: false
    t.string "pay_frequency", default: "biweekly"
    t.string "payroll_environment", default: "live", null: false
    t.jsonb "payroll_intake_settings", default: {}, null: false
    t.jsonb "payroll_intake_source_types", default: [], null: false
    t.string "phone"
    t.boolean "simple_payroll_register_enabled", default: false, null: false
    t.string "state"
    t.datetime "test_workspace_archived_at"
    t.datetime "test_workspace_expires_at"
    t.jsonb "test_workspace_manifest", default: {}, null: false
    t.string "test_workspace_purpose"
    t.datetime "test_workspace_sealed_at"
    t.datetime "updated_at", null: false
    t.string "zip"
    t.bigint "created_by_id"
    t.integer "regular_pay_lookback", default: 4, null: false
    t.integer "regular_pay_threshold", default: 3, null: false
    t.string "subdomain_slug"
    t.jsonb "branding", default: {}, null: false
    t.string "brand_logo_storage_key"
    t.string "brand_logo_content_type"
    t.string "brand_logo_sha256"
    t.integer "brand_logo_byte_size"
    t.jsonb "brand_logo_variants", default: {}, null: false
    t.string "w2_delivery"
    t.string "payroll_intake_primary_portal_source"
    t.string "primary_hours_source"
    t.string "legacy_run_hours_source"
    t.string "brand_logo_scan_status", default: "not_scanned", null: false
    t.string "payday_rule_baseline"
    t.date "payday_rule_baseline_until"
    t.string "ssa_address_line1"
    t.string "ssa_address_line2"
    t.index "lower((subdomain_slug)::text)", name: "index_live_and_demo_companies_on_lower_subdomain_slug", unique: true, where: "((subdomain_slug IS NOT NULL) AND (((payroll_environment)::text = 'live'::text) OR ((COALESCE(test_workspace_purpose, ''::character varying))::text = 'demo'::text)))"
    t.index "lower((subdomain_slug)::text)", name: "index_live_companies_on_lower_subdomain_slug", unique: true, where: "(((payroll_environment)::text = 'live'::text) AND (subdomain_slug IS NOT NULL))"
    t.index "organization_id, ((test_workspace_manifest ->> 'demo_fixture_key'::text))", name: "index_demo_companies_on_organization_fixture_key", unique: true, where: "(((demo = true) OR ((COALESCE(test_workspace_purpose, ''::character varying))::text = 'demo'::text)) AND (COALESCE((test_workspace_manifest ->> 'demo_fixture_key'::text), ''::text) <> ''::text))"
    t.index ["active_printer_profile_id"], name: "index_companies_on_active_printer_profile_id"
    t.index ["brand_logo_scan_status", "updated_at"], name: "idx_companies_pending_scans", where: "((brand_logo_scan_status)::text = 'pending'::text)"
    t.index ["created_by_id"], name: "index_companies_on_created_by_id"
    t.index ["ein"], name: "index_live_companies_on_ein", unique: true, where: "(((payroll_environment)::text = 'live'::text) AND (NOT demo))"
    t.index ["employee_intake_enabled_by_id"], name: "index_companies_on_employee_intake_enabled_by_id"
    t.index ["id", "organization_id"], name: "index_companies_on_id_and_organization_id", unique: true
    t.index ["id", "payroll_environment"], name: "idx_companies_payroll_environment_key", unique: true
    t.index ["migration_rehearsal_created_by_id"], name: "index_companies_on_migration_rehearsal_created_by_id"
    t.index ["migration_source_batch_id"], name: "index_companies_on_migration_source_batch_id"
    t.index ["migration_source_company_id", "test_workspace_purpose"], name: "idx_companies_active_test_workspaces", unique: true, where: "(((payroll_environment)::text = 'migration_rehearsal'::text) AND (active = true) AND (test_workspace_archived_at IS NULL) AND ((test_workspace_purpose)::text = ANY (ARRAY[('migration_rehearsal'::character varying)::text, ('training_replay'::character varying)::text, ('backup_snapshot'::character varying)::text])))"
    t.index ["migration_source_company_id"], name: "index_companies_on_migration_source_company_id"
    t.index ["name"], name: "index_companies_on_name"
    t.index ["organization_id"], name: "index_companies_on_organization_id"
    t.check_constraint "(num_nonnulls(brand_logo_storage_key, brand_logo_content_type, brand_logo_sha256, brand_logo_byte_size) = ANY (ARRAY[0, 4])) AND (brand_logo_content_type IS NULL OR (brand_logo_content_type::text = ANY (ARRAY['image/png'::character varying::text, 'image/webp'::character varying::text]))) AND (brand_logo_sha256 IS NULL OR brand_logo_sha256::text ~ '^[0-9a-f]{64}$'::text)", name: "company_brand_logo_shape"
    t.check_constraint "NOT demo OR NOT test_workspace_manifest ? 'demo_fixture_key'::text OR COALESCE(test_workspace_manifest ->> 'demo_fixture_key'::text, ''::text) ~ '^[a-z0-9][a-z0-9-]{2,62}$'::text", name: "companies_demo_fixture_key_format"
    t.check_constraint "NOT demo OR payroll_environment::text = 'live'::text", name: "companies_demo_requires_live_payroll"
    t.check_constraint "NOT demo OR test_workspace_expires_at IS NULL AND test_workspace_archived_at IS NULL AND test_workspace_sealed_at IS NULL", name: "companies_demo_no_test_workspace_lifecycle"
    t.check_constraint "brand_logo_scan_status::text = ANY (ARRAY['not_scanned'::character varying::text, 'pending'::character varying::text, 'clean'::character varying::text, 'infected'::character varying::text, 'error'::character varying::text])", name: "companies_brand_logo_scan_status_check"
    t.check_constraint "migration_rehearsal_status IS NULL OR (migration_rehearsal_status::text = ANY (ARRAY['pending'::character varying::text, 'ready'::character varying::text, 'failed'::character varying::text]))", name: "companies_migration_rehearsal_status_check"
    t.check_constraint "payday_rule_baseline IS NULL OR payday_rule_baseline::text = 'no_shift'::text", name: "companies_payday_rule_baseline_allowed"
    t.check_constraint "payday_rule_baseline_until IS NULL OR payday_rule_baseline IS NOT NULL", name: "companies_payday_rule_baseline_until_needs_baseline"
    t.check_constraint "payroll_environment::text = 'live'::text AND migration_source_company_id IS NULL AND migration_source_batch_id IS NULL AND migration_rehearsal_status IS NULL AND test_workspace_purpose IS NULL OR payroll_environment::text = 'migration_rehearsal'::text AND COALESCE(test_workspace_purpose, ''::character varying)::text = 'demo'::text AND migration_source_company_id IS NULL AND migration_source_batch_id IS NULL AND migration_rehearsal_status IS NOT NULL AND test_workspace_expires_at IS NULL AND test_workspace_archived_at IS NULL AND test_workspace_sealed_at IS NULL AND COALESCE(test_workspace_manifest ->> 'demo_fixture_key'::text, ''::text) ~ '^[a-z0-9][a-z0-9-]{2,62}$'::text OR payroll_environment::text = 'migration_rehearsal'::text AND COALESCE(test_workspace_purpose, ''::character varying)::text <> 'demo'::text AND migration_source_company_id IS NOT NULL AND migration_rehearsal_status IS NOT NULL AND test_workspace_purpose IS NOT NULL AND (test_workspace_purpose::text <> 'migration_rehearsal'::text OR migration_source_batch_id IS NOT NULL)", name: "companies_test_workspace_shape_check"
    t.check_constraint "payroll_environment::text = ANY (ARRAY['live'::character varying::text, 'migration_rehearsal'::character varying::text])", name: "companies_payroll_environment_check"
    t.check_constraint "regular_pay_threshold > 0 AND regular_pay_threshold <= regular_pay_lookback AND regular_pay_lookback <= 24", name: "regular_pay_rule"
    t.check_constraint "subdomain_slug IS NULL OR payroll_environment::text = 'live'::text OR payroll_environment::text = 'migration_rehearsal'::text AND COALESCE(test_workspace_purpose, ''::character varying)::text = 'demo'::text", name: "company_subdomain_requires_live_payroll"
    t.check_constraint "test_workspace_purpose IS NULL OR (test_workspace_purpose::text = ANY (ARRAY['sandbox'::character varying::text, 'migration_rehearsal'::character varying::text, 'training_replay'::character varying::text, 'backup_snapshot'::character varying::text, 'demo'::character varying::text]))", name: "companies_test_workspace_purpose_check"
    t.check_constraint "w2_delivery IS NULL OR (w2_delivery::text = ANY (ARRAY['mailed'::character varying::text, 'handed_out'::character varying::text]))", name: "companies_w2_delivery_check"
  end

  create_table "company_assignments", force: :cascade do |t|
    t.boolean "client_management", default: false, null: false
    t.bigint "company_id", null: false
    t.datetime "created_at", null: false
    t.datetime "expires_at"
    t.bigint "granted_by_id"
    t.datetime "updated_at", null: false
    t.bigint "user_id", null: false
    t.string "workspace_access_level"
    t.index ["company_id"], name: "index_company_assignments_on_company_id"
    t.index ["granted_by_id"], name: "index_company_assignments_on_granted_by_id"
    t.index ["user_id", "company_id"], name: "index_company_assignments_on_user_id_and_company_id", unique: true
    t.index ["user_id"], name: "index_company_assignments_on_user_id"
    t.check_constraint "NOT client_management OR workspace_access_level IS NULL AND granted_by_id IS NOT NULL", name: "company_assignments_client_management_live_shape"
    t.check_constraint "workspace_access_level IS NULL OR (workspace_access_level::text = ANY (ARRAY['operator'::character varying::text, 'reviewer'::character varying::text, 'workspace_admin'::character varying::text]))", name: "company_assignments_workspace_access_level_check"
  end

  create_table "company_checklist_item_overrides", force: :cascade do |t|
    t.bigint "company_id", null: false
    t.bigint "organization_id", null: false
    t.string "item_key", null: false
    t.string "source", null: false
    t.string "label"
    t.string "category"
    t.boolean "enabled", default: true, null: false
    t.string "auto_check_signal"
    t.boolean "proof_required"
    t.integer "due_offset_days_from_payday"
    t.bigint "default_assignee_id"
    t.integer "position", default: 0, null: false
    t.bigint "updated_by_id"
    t.datetime "created_at", null: false
    t.datetime "updated_at", null: false
    t.index ["company_id", "item_key"], name: "idx_company_checklist_item_overrides_key", unique: true
    t.index ["default_assignee_id"], name: "index_company_checklist_item_overrides_on_default_assignee_id"
    t.index ["organization_id"], name: "index_company_checklist_item_overrides_on_organization_id"
    t.index ["updated_by_id"], name: "index_company_checklist_item_overrides_on_updated_by_id"
    t.check_constraint "(source::text = 'company_custom'::text) = (item_key::text ~~ 'company\\_%'::text)", name: "company_checklist_item_overrides_key_namespace_check"
    t.check_constraint "auto_check_signal IS NULL OR (auto_check_signal::text = ANY (ARRAY['none'::character varying::text, 'eftps_recorded'::character varying::text, 'guam_withholding_recorded'::character varying::text]))", name: "company_checklist_item_overrides_signal_check"
    t.check_constraint "due_offset_days_from_payday IS NULL OR due_offset_days_from_payday >= '-7'::integer AND due_offset_days_from_payday <= 14", name: "company_checklist_item_overrides_due_offset_check"
    t.check_constraint "item_key::text ~ '^[a-z][a-z0-9_]{0,63}$'::text", name: "company_checklist_item_overrides_item_key_check"
    t.check_constraint "source::text <> 'company_custom'::text OR label IS NOT NULL AND category IS NOT NULL", name: "company_checklist_item_overrides_custom_fields_check"
    t.check_constraint "source::text = ANY (ARRAY['firm_override'::character varying::text, 'company_custom'::character varying::text])", name: "company_checklist_item_overrides_source_check"
  end

  create_table "company_credential_types", force: :cascade do |t|
    t.bigint "company_id", null: false
    t.string "name", null: false
    t.string "category", default: "health_certificate", null: false
    t.string "owner_party", default: "client", null: false
    t.jsonb "applies_to", default: {"scope"=>"assigned_only"}, null: false
    t.jsonb "reminder_days", default: [30, 7, 0], null: false
    t.text "renewal_note"
    t.string "status", default: "active", null: false
    t.datetime "archived_at"
    t.bigint "archived_by_id"
    t.bigint "created_by_id"
    t.datetime "created_at", null: false
    t.datetime "updated_at", null: false
    t.index "company_id, lower(btrim((name)::text))", name: "idx_company_credential_types_unique_name", unique: true
    t.index ["archived_by_id"], name: "index_company_credential_types_on_archived_by_id"
    t.index ["company_id", "status"], name: "index_company_credential_types_on_company_id_and_status"
    t.index ["created_by_id"], name: "index_company_credential_types_on_created_by_id"
    t.index ["id", "company_id"], name: "index_company_credential_types_on_id_and_company_id", unique: true
    t.check_constraint "(status::text = 'archived'::text) = (archived_at IS NOT NULL)", name: "company_credential_types_archived_at"
    t.check_constraint "category::text = ANY (ARRAY['health_certificate'::character varying::text, 'license'::character varying::text, 'certification'::character varying::text, 'permit'::character varying::text, 'other'::character varying::text])", name: "company_credential_types_category"
    t.check_constraint "jsonb_typeof(applies_to) = 'object'::text", name: "company_credential_types_applies_to_object"
    t.check_constraint "jsonb_typeof(reminder_days) = 'array'::text", name: "company_credential_types_reminder_days_array"
    t.check_constraint "length(btrim(name::text)) > 0", name: "company_credential_types_name_present"
    t.check_constraint "owner_party::text = ANY (ARRAY['client'::character varying::text, 'cornerstone'::character varying::text])", name: "company_credential_types_owner_party"
    t.check_constraint "status::text = ANY (ARRAY['active'::character varying::text, 'archived'::character varying::text])", name: "company_credential_types_status"
  end

  create_table "company_entitlements", force: :cascade do |t|
    t.bigint "company_id", null: false
    t.bigint "organization_id", null: false
    t.date "effective_on", null: false
    t.date "ends_on"
    t.datetime "superseded_at"
    t.integer "version", null: false
    t.integer "lock_version", default: 0, null: false
    t.string "plan_key", null: false
    t.jsonb "addon_module_keys", default: [], null: false
    t.string "payer_type", default: "firm", null: false
    t.string "enforcement_mode", default: "advisory", null: false
    t.jsonb "limits", default: {}, null: false
    t.bigint "changed_by_id"
    t.string "reason", limit: 500, null: false
    t.datetime "created_at", null: false
    t.datetime "updated_at", null: false
    t.index ["changed_by_id"], name: "index_company_entitlements_on_changed_by_id"
    t.index ["company_id", "version"], name: "idx_company_entitlements_company_version", unique: true
    t.index ["company_id"], name: "idx_company_entitlements_one_current", unique: true, where: "(superseded_at IS NULL)"
    t.index ["organization_id"], name: "index_company_entitlements_on_organization_id"
    t.check_constraint "char_length(btrim(reason::text)) >= 1 AND char_length(btrim(reason::text)) <= 500", name: "company_entitlements_reason_check"
    t.check_constraint "ends_on IS NULL OR ends_on >= effective_on", name: "company_entitlements_ends_on_check"
    t.check_constraint "enforcement_mode::text = ANY (ARRAY['advisory'::character varying::text, 'enforced'::character varying::text])", name: "company_entitlements_enforcement_mode_check"
    t.check_constraint "jsonb_typeof(addon_module_keys) = 'array'::text", name: "company_entitlements_addon_keys_array"
    t.check_constraint "jsonb_typeof(limits) = 'object'::text", name: "company_entitlements_limits_object"
    t.check_constraint "payer_type::text = ANY (ARRAY['firm'::character varying::text, 'client'::character varying::text])", name: "company_entitlements_payer_type_check"
    t.check_constraint "plan_key::text = ANY (ARRAY['base'::character varying::text, 'portals_hr'::character varying::text, 'workforce_suite'::character varying::text])", name: "company_entitlements_plan_key_check"
    t.check_constraint "version > 0", name: "company_entitlements_version_check"
  end

  create_table "company_fulfillment_step_defaults", force: :cascade do |t|
    t.bigint "company_id", null: false
    t.string "step_key", null: false
    t.boolean "enabled", default: true, null: false
    t.bigint "default_assignee_id"
    t.integer "due_offset_days_from_payday", null: false
    t.boolean "proof_required", null: false
    t.bigint "updated_by_id"
    t.datetime "created_at", null: false
    t.datetime "updated_at", null: false
    t.index ["company_id", "step_key"], name: "idx_company_fulfillment_step_defaults_key", unique: true
    t.index ["default_assignee_id"], name: "index_company_fulfillment_step_defaults_on_default_assignee_id"
    t.index ["updated_by_id"], name: "index_company_fulfillment_step_defaults_on_updated_by_id"
    t.check_constraint "due_offset_days_from_payday >= '-7'::integer AND due_offset_days_from_payday <= 14", name: "company_fulfillment_step_defaults_due_offset_check"
    t.check_constraint "step_key::text = ANY (ARRAY['prep_tax_checks'::character varying::text, 'drop_tax_checks'::character varying::text, 'prep_payroll_checks'::character varying::text, 'deliver_payroll_checks'::character varying::text])", name: "company_fulfillment_step_defaults_step_key_check"
  end

  create_table "company_help_contacts", force: :cascade do |t|
    t.bigint "company_id", null: false
    t.integer "position", null: false
    t.string "name", null: false
    t.string "role"
    t.string "phone"
    t.string "email"
    t.boolean "text_ok", default: false, null: false
    t.datetime "created_at", null: false
    t.datetime "updated_at", null: false
    t.index ["company_id", "position"], name: "index_company_help_contacts_on_company_id_and_position", unique: true
    t.check_constraint "NOT text_ok OR phone IS NOT NULL", name: "company_help_contact_text_needs_phone"
    t.check_constraint "\"position\" >= 1 AND \"position\" <= 5", name: "company_help_contact_position_range"
    t.check_constraint "char_length(btrim(name::text)) >= 1 AND char_length(btrim(name::text)) <= 80", name: "company_help_contact_name_length"
    t.check_constraint "num_nonnulls(phone, email) >= 1", name: "company_help_contact_reachable"
  end

  create_table "company_hr_task_options", force: :cascade do |t|
    t.bigint "company_id", null: false
    t.string "task_key", null: false
    t.string "owner_party"
    t.jsonb "items", default: [], null: false
    t.datetime "created_at", null: false
    t.datetime "updated_at", null: false
    t.index ["company_id", "task_key"], name: "index_company_hr_task_options_on_company_id_and_task_key", unique: true
    t.check_constraint "jsonb_typeof(items) = 'array'::text", name: "company_hr_task_options_items"
    t.check_constraint "owner_party::text = ANY (ARRAY['client'::character varying::text, 'cornerstone'::character varying::text, 'employee'::character varying::text])", name: "company_hr_task_options_owner"
  end

  create_table "company_job_roles", force: :cascade do |t|
    t.bigint "company_id", null: false
    t.string "name", null: false
    t.string "occupation_code"
    t.boolean "active", default: true, null: false
    t.datetime "created_at", null: false
    t.datetime "updated_at", null: false
    t.index ["company_id", "name"], name: "index_company_job_roles_on_company_id_and_name", unique: true
    t.index ["company_id"], name: "index_company_job_roles_on_company_id"
    t.index ["id", "company_id"], name: "index_company_job_roles_on_id_and_company_id", unique: true
  end

  create_table "company_module_switches", force: :cascade do |t|
    t.bigint "company_id", null: false
    t.string "key", null: false
    t.datetime "turned_on_at", null: false
    t.bigint "turned_on_by_id", null: false
    t.date "catch_up_from"
    t.jsonb "checks", default: [], null: false
    t.datetime "turned_off_at"
    t.bigint "turned_off_by_id"
    t.text "off_reason"
    t.index ["company_id", "key", "id"], name: "idx_company_module_switches_history"
    t.index ["company_id", "key"], name: "idx_company_module_switches_open", unique: true, where: "(turned_off_at IS NULL)"
    t.index ["id", "company_id"], name: "index_company_module_switches_on_id_and_company_id", unique: true
    t.index ["turned_off_by_id"], name: "index_company_module_switches_on_turned_off_by_id"
    t.index ["turned_on_by_id"], name: "index_company_module_switches_on_turned_on_by_id"
    t.check_constraint "jsonb_typeof(checks) = 'array'::text", name: "company_module_switches_checks_array"
    t.check_constraint "key::text = ANY (ARRAY['hr.checklists'::character varying::text, 'hr.checklists.client_view'::character varying::text, 'hr.i9_dates'::character varying::text, 'hr.new_hire_report'::character varying::text, 'hr.policies'::character varying::text, 'hr.credentials'::character varying::text, 'hr.final_pay_proof'::character varying::text, 'hr.w4_summary'::character varying::text, 'hr.w4_digital'::character varying::text, 'hr.pto_handoff'::character varying::text, 'payroll.remittance_estimates'::character varying::text, 'payroll.remittance_recording'::character varying::text, 'payroll.remittance_tax_dates'::character varying::text, 'payroll.remittance_client_view'::character varying::text, 'payroll.remittance_queue'::character varying::text, 'hr.signed_form_uploads'::character varying::text, 'hr.w9_digital'::character varying::text, 'hr.w4_assisted_signing'::character varying::text, 'payroll.filing_corrections_and_notices'::character varying::text, 'timekeeping.phone_clock'::character varying::text, 'payroll.firm_ops'::character varying::text, 'payroll.loan_deduction_schedules'::character varying::text, 'payroll.register_import'::character varying::text, 'company.website.publishing'::character varying::text, 'payroll.certified_payroll'::character varying::text])", name: "company_module_switches_key_check"
    t.check_constraint "turned_off_at IS NULL AND turned_off_by_id IS NULL AND off_reason IS NULL OR turned_off_at IS NOT NULL AND turned_off_at >= turned_on_at AND turned_off_by_id IS NOT NULL AND off_reason IS NOT NULL AND btrim(off_reason) <> ''::text", name: "company_module_switches_close_fields"
  end

  create_table "company_pay_schedules", force: :cascade do |t|
    t.integer "client_approval_due_days_before_payday"
    t.integer "client_files_due_days_before_payday"
    t.bigint "company_id", null: false
    t.string "confirmation_status", default: "needs_confirmation", null: false
    t.datetime "confirmed_at"
    t.bigint "confirmed_by_id"
    t.datetime "created_at", null: false
    t.date "effective_on", null: false
    t.date "ends_on"
    t.string "frequency", null: false
    t.text "notes"
    t.integer "pay_date_offset_days"
    t.string "pay_date_rule", default: "manual", null: false
    t.integer "payroll_cutoff_at_minutes", default: 1020, null: false
    t.integer "payroll_cutoff_days_before", default: 7, null: false
    t.date "period_anchor_date"
    t.string "period_rule", default: "manual", null: false
    t.integer "period_start_weekday"
    t.string "source", default: "legacy_system_default", null: false
    t.integer "time_tracking_cutoff_days", default: 7, null: false
    t.string "time_tracking_cutoff_rule", default: "before_pay_date", null: false
    t.string "timezone", default: "Pacific/Guam", null: false
    t.datetime "updated_at", null: false
    t.text "payday_exception_reason"
    t.date "payday_exception_ends_on"
    t.integer "semimonthly_weekday"
    t.integer "semimonthly_first_ordinal"
    t.integer "semimonthly_second_ordinal"
    t.index ["company_id", "effective_on"], name: "idx_company_pay_schedules_effective", unique: true
    t.index ["company_id"], name: "idx_company_pay_schedules_one_current", unique: true, where: "(ends_on IS NULL)"
    t.index ["company_id"], name: "index_company_pay_schedules_on_company_id"
    t.index ["confirmed_by_id"], name: "index_company_pay_schedules_on_confirmed_by_id"
    t.index ["id", "company_id"], name: "idx_company_pay_schedules_tenant_key", unique: true
    t.check_constraint "client_approval_due_days_before_payday IS NULL OR client_approval_due_days_before_payday >= 0 AND client_approval_due_days_before_payday <= 31", name: "company_pay_schedules_approval_due_offset_check"
    t.check_constraint "client_files_due_days_before_payday IS NULL OR client_approval_due_days_before_payday IS NULL OR client_files_due_days_before_payday >= client_approval_due_days_before_payday", name: "company_pay_schedules_deadline_offsets_ordered"
    t.check_constraint "client_files_due_days_before_payday IS NULL OR client_files_due_days_before_payday >= 0 AND client_files_due_days_before_payday <= 31", name: "company_pay_schedules_files_due_offset_check"
    t.check_constraint "confirmation_status::text = ANY (ARRAY['confirmed'::character varying::text, 'needs_confirmation'::character varying::text])", name: "company_pay_schedules_confirmation_check"
    t.check_constraint "ends_on IS NULL OR ends_on >= effective_on", name: "company_pay_schedules_dates_check"
    t.check_constraint "frequency::text = ANY (ARRAY['weekly'::character varying::text, 'biweekly'::character varying::text, 'semimonthly'::character varying::text, 'monthly'::character varying::text])", name: "company_pay_schedules_frequency_check"
    t.check_constraint "pay_date_rule::text <> 'semimonthly_15th_and_month_end'::text OR frequency::text = 'semimonthly'::text AND period_rule::text = 'semimonthly'::text", name: "company_pay_schedules_fixed_semimonthly_check"
    t.check_constraint "pay_date_rule::text = ANY (ARRAY['manual'::character varying::text, 'days_after_period_end'::character varying::text, 'semimonthly_15th_and_month_end'::character varying::text])", name: "company_pay_schedules_pay_date_rule_check"
    t.check_constraint "payroll_cutoff_at_minutes >= 0 AND payroll_cutoff_at_minutes <= 1439", name: "company_pay_schedules_cutoff_time_check"
    t.check_constraint "payroll_cutoff_days_before = 7", name: "company_pay_schedules_cutoff_days_check"
    t.check_constraint "period_anchor_date IS NULL OR period_start_weekday IS NULL OR EXTRACT(dow FROM period_anchor_date)::integer = period_start_weekday", name: "company_pay_schedules_anchor_weekday_check"
    t.check_constraint "period_rule::text <> 'biweekly'::text OR period_anchor_date IS NOT NULL", name: "company_pay_schedules_biweekly_anchor_check"
    t.check_constraint "period_rule::text <> 'semimonthly_nth_weekdays'::text AND semimonthly_weekday IS NULL AND semimonthly_first_ordinal IS NULL AND semimonthly_second_ordinal IS NULL OR period_rule::text = 'semimonthly_nth_weekdays'::text AND frequency::text = 'semimonthly'::text AND pay_date_rule::text = 'days_after_period_end'::text AND pay_date_offset_days IS NOT NULL AND semimonthly_weekday IS NOT NULL AND semimonthly_first_ordinal IS NOT NULL AND semimonthly_second_ordinal IS NOT NULL AND period_start_weekday IS NULL AND period_anchor_date IS NULL", name: "company_pay_schedules_semimonthly_nth_weekdays_check"
    t.check_constraint "period_rule::text = ANY (ARRAY['manual'::character varying::text, 'weekly'::character varying::text, 'biweekly'::character varying::text, 'semimonthly'::character varying::text, 'semimonthly_nth_weekdays'::character varying::text])", name: "company_pay_schedules_period_rule_check"
    t.check_constraint "period_start_weekday IS NULL OR period_start_weekday >= 0 AND period_start_weekday <= 6", name: "company_pay_schedules_weekday_check"
    t.check_constraint "semimonthly_first_ordinal IS NULL AND semimonthly_second_ordinal IS NULL OR (semimonthly_first_ordinal = ANY (ARRAY[1, 2])) AND (semimonthly_second_ordinal = ANY (ARRAY[3, 4, '-1'::integer])) AND (semimonthly_second_ordinal = '-1'::integer OR semimonthly_second_ordinal >= (semimonthly_first_ordinal + 2))", name: "company_pay_schedules_semimonthly_ordinals_check"
    t.check_constraint "semimonthly_weekday IS NULL OR semimonthly_weekday >= 0 AND semimonthly_weekday <= 6", name: "company_pay_schedules_semimonthly_weekday_check"
    t.check_constraint "source::text = ANY (ARRAY['operator_confirmed'::character varying::text, 'production_inferred'::character varying::text, 'legacy_system_default'::character varying::text])", name: "company_pay_schedules_source_check"
    t.check_constraint "time_tracking_cutoff_days >= 0 AND time_tracking_cutoff_days <= 31", name: "company_pay_schedules_time_cutoff_days_check"
    t.check_constraint "time_tracking_cutoff_rule::text = ANY (ARRAY['before_pay_date'::character varying::text, 'after_previous_regular_payday'::character varying::text])", name: "company_pay_schedules_time_cutoff_rule_check"
  end

  create_table "company_policies", force: :cascade do |t|
    t.bigint "company_id", null: false
    t.string "title", null: false
    t.string "owner_party", default: "client", null: false
    t.jsonb "audience_rule", default: {"scope"=>"all_active"}, null: false
    t.integer "ack_due_days", default: 14, null: false
    t.string "status", default: "active", null: false
    t.datetime "archived_at"
    t.bigint "archived_by_id"
    t.bigint "created_by_id"
    t.datetime "created_at", null: false
    t.datetime "updated_at", null: false
    t.index "company_id, lower(btrim((title)::text))", name: "idx_company_policies_unique_title", unique: true
    t.index ["archived_by_id"], name: "index_company_policies_on_archived_by_id"
    t.index ["company_id", "status"], name: "index_company_policies_on_company_id_and_status"
    t.index ["created_by_id"], name: "index_company_policies_on_created_by_id"
    t.index ["id", "company_id"], name: "index_company_policies_on_id_and_company_id", unique: true
    t.check_constraint "(status::text = 'archived'::text) = (archived_at IS NOT NULL)", name: "company_policies_archived_at"
    t.check_constraint "ack_due_days >= 0 AND ack_due_days <= 365", name: "company_policies_ack_due_days"
    t.check_constraint "jsonb_typeof(audience_rule) = 'object'::text", name: "company_policies_audience_rule_object"
    t.check_constraint "length(btrim(title::text)) > 0", name: "company_policies_title_present"
    t.check_constraint "owner_party::text = ANY (ARRAY['client'::character varying::text, 'cornerstone'::character varying::text])", name: "company_policies_owner_party"
    t.check_constraint "status::text = ANY (ARRAY['active'::character varying::text, 'archived'::character varying::text])", name: "company_policies_status"
  end

  create_table "company_policy_versions", force: :cascade do |t|
    t.bigint "company_id", null: false
    t.bigint "company_policy_id", null: false
    t.bigint "module_switch_id"
    t.integer "version_number", null: false
    t.string "version_label", null: false
    t.date "effective_on", null: false
    t.text "summary", null: false
    t.string "master_copy_location", null: false
    t.datetime "published_at", null: false
    t.bigint "published_by_id", null: false
    t.boolean "requires_reacknowledgment", default: true, null: false
    t.datetime "created_at", null: false
    t.datetime "updated_at", null: false
    t.index "company_id, company_policy_id, lower(btrim((version_label)::text))", name: "idx_policy_versions_label", unique: true
    t.index ["company_id", "company_policy_id", "version_number"], name: "idx_policy_versions_number", unique: true
    t.index ["company_id", "module_switch_id"], name: "idx_on_company_id_module_switch_id_1062028032"
    t.index ["id", "company_id"], name: "index_company_policy_versions_on_id_and_company_id", unique: true
    t.index ["published_by_id"], name: "index_company_policy_versions_on_published_by_id"
    t.check_constraint "length(btrim(master_copy_location::text)) > 0", name: "company_policy_versions_location_present"
    t.check_constraint "length(btrim(summary)) > 0", name: "company_policy_versions_summary_present"
    t.check_constraint "length(btrim(version_label::text)) > 0", name: "company_policy_versions_label_present"
    t.check_constraint "version_number > 0", name: "company_policy_versions_positive_number"
  end

  create_table "company_workweeks", force: :cascade do |t|
    t.bigint "company_id", null: false
    t.string "confirmation_status", default: "needs_confirmation", null: false
    t.datetime "confirmed_at"
    t.bigint "confirmed_by_id"
    t.datetime "created_at", null: false
    t.decimal "daily_overtime_threshold_hours", precision: 5, scale: 2
    t.date "effective_on", null: false
    t.date "ends_on"
    t.text "notes"
    t.string "source", default: "legacy_system_default", null: false
    t.integer "starts_at_minutes", default: 0, null: false
    t.integer "starts_on_weekday", default: 0, null: false
    t.string "timezone", default: "Pacific/Guam", null: false
    t.datetime "updated_at", null: false
    t.decimal "weekly_overtime_threshold_hours", precision: 5, scale: 2, default: "40.0", null: false
    t.index ["company_id", "effective_on"], name: "idx_company_workweeks_effective", unique: true
    t.index ["company_id"], name: "idx_company_workweeks_one_current", unique: true, where: "(ends_on IS NULL)"
    t.index ["company_id"], name: "index_company_workweeks_on_company_id"
    t.index ["confirmed_by_id"], name: "index_company_workweeks_on_confirmed_by_id"
    t.check_constraint "confirmation_status::text = ANY (ARRAY['confirmed'::character varying::text, 'needs_confirmation'::character varying::text])", name: "company_workweeks_confirmation_check"
    t.check_constraint "daily_overtime_threshold_hours IS NULL OR daily_overtime_threshold_hours > 0::numeric AND daily_overtime_threshold_hours <= 24::numeric", name: "company_workweeks_daily_ot_threshold_check"
    t.check_constraint "ends_on IS NULL OR ends_on >= effective_on", name: "company_workweeks_dates_check"
    t.check_constraint "source::text = ANY (ARRAY['operator_confirmed'::character varying::text, 'production_inferred'::character varying::text, 'legacy_system_default'::character varying::text])", name: "company_workweeks_source_check"
    t.check_constraint "starts_at_minutes >= 0 AND starts_at_minutes <= 1439", name: "company_workweeks_time_check"
    t.check_constraint "starts_on_weekday >= 0 AND starts_on_weekday <= 6", name: "company_workweeks_weekday_check"
    t.check_constraint "weekly_overtime_threshold_hours > 0::numeric AND weekly_overtime_threshold_hours <= 40::numeric", name: "company_workweeks_weekly_ot_threshold_check"
  end

  create_table "company_ytd_totals", force: :cascade do |t|
    t.integer "active_employees", default: 0
    t.bigint "company_id", null: false
    t.datetime "created_at", null: false
    t.decimal "employer_medicare", precision: 16, scale: 2, default: "0.0"
    t.decimal "employer_social_security", precision: 16, scale: 2, default: "0.0"
    t.decimal "gross_pay", precision: 16, scale: 2, default: "0.0"
    t.decimal "medicare_tax", precision: 16, scale: 2, default: "0.0"
    t.decimal "net_pay", precision: 16, scale: 2, default: "0.0"
    t.decimal "social_security_tax", precision: 16, scale: 2, default: "0.0"
    t.integer "total_employees", default: 0
    t.datetime "updated_at", null: false
    t.decimal "withholding_tax", precision: 16, scale: 2, default: "0.0"
    t.integer "year", null: false
    t.index ["company_id", "year"], name: "index_company_ytd_totals_on_company_id_and_year", unique: true
    t.index ["company_id"], name: "index_company_ytd_totals_on_company_id"
  end

  create_table "daily_time_records", force: :cascade do |t|
    t.decimal "actual_worked_hours", precision: 6, scale: 2
    t.bigint "company_id", null: false
    t.datetime "created_at", null: false
    t.bigint "employee_id", null: false
    t.bigint "employee_work_profile_id"
    t.text "exception_reason"
    t.decimal "holiday_hours", precision: 6, scale: 2, default: "0.0", null: false
    t.string "ledger_key", default: "authoritative", null: false
    t.text "override_reason"
    t.decimal "pto_hours", precision: 6, scale: 2, default: "0.0", null: false
    t.integer "revision", default: 1, null: false
    t.decimal "scheduled_hours", precision: 6, scale: 2, default: "0.0", null: false
    t.string "source", null: false
    t.datetime "superseded_at"
    t.bigint "supersedes_id"
    t.datetime "updated_at", null: false
    t.date "work_date", null: false
    t.date "workweek_started_on", null: false
    t.string "projection_fingerprint", limit: 64
    t.jsonb "projection_evidence", default: {}, null: false
    t.index ["company_id"], name: "index_daily_time_records_on_company_id"
    t.index ["employee_id", "work_date", "ledger_key", "revision"], name: "idx_daily_time_records_revision_lineage", unique: true, where: "((ledger_key)::text = 'native_clock'::text)"
    t.index ["employee_id", "work_date", "ledger_key"], name: "idx_daily_time_records_current_day", unique: true, where: "(superseded_at IS NULL)"
    t.index ["employee_id", "workweek_started_on", "ledger_key"], name: "idx_daily_time_records_workweek"
    t.index ["employee_id"], name: "index_daily_time_records_on_employee_id"
    t.index ["employee_work_profile_id"], name: "index_daily_time_records_on_employee_work_profile_id"
    t.index ["supersedes_id"], name: "index_daily_time_records_on_supersedes_id"
    t.check_constraint "ledger_key::text = 'native_clock'::text AND source::text = 'native_clock'::text AND actual_worked_hours IS NOT NULL AND projection_fingerprint IS NOT NULL AND projection_fingerprint::text ~ '^[0-9a-f]{64}$'::text OR ledger_key::text <> 'native_clock'::text AND source::text <> 'native_clock'::text AND projection_fingerprint IS NULL AND projection_evidence = '{}'::jsonb", name: "daily_time_records_native_clock_contract_check"
    t.check_constraint "ledger_key::text = ANY (ARRAY['authoritative'::character varying::text, 'parallel'::character varying::text, 'test'::character varying::text, 'historical'::character varying::text, 'native_clock'::character varying::text])", name: "daily_time_records_ledger_check"
    t.check_constraint "scheduled_hours >= 0::numeric AND scheduled_hours <= 24::numeric AND (actual_worked_hours IS NULL OR actual_worked_hours >= 0::numeric AND actual_worked_hours <= 24::numeric) AND pto_hours >= 0::numeric AND holiday_hours >= 0::numeric", name: "daily_time_records_hours_check"
    t.check_constraint "source::text = ANY (ARRAY['schedule'::character varying::text, 'import'::character varying::text, 'manual'::character varying::text, 'correction_reference'::character varying::text, 'production_backfill'::character varying::text, 'native_clock'::character varying::text])", name: "daily_time_records_source_check"
  end

  create_table "deduction_types", force: :cascade do |t|
    t.boolean "active", default: true
    t.string "category", null: false
    t.bigint "company_id", null: false
    t.datetime "created_at", null: false
    t.decimal "default_amount", precision: 10, scale: 2
    t.boolean "generates_check", default: false, null: false
    t.boolean "is_percentage", default: false
    t.string "name", null: false
    t.string "payee_name"
    t.string "reference_number"
    t.string "reporting_group"
    t.string "sub_category"
    t.datetime "updated_at", null: false
    t.index ["category"], name: "index_deduction_types_on_category"
    t.index ["company_id", "name"], name: "index_deduction_types_on_company_id_and_name", unique: true
    t.index ["company_id", "reporting_group"], name: "idx_deduction_types_company_reporting_group"
    t.index ["company_id", "sub_category"], name: "index_deduction_types_on_company_id_and_sub_category"
    t.index ["company_id"], name: "index_deduction_types_on_company_id"
  end

  create_table "delivery_consents", force: :cascade do |t|
    t.bigint "company_id", null: false
    t.bigint "user_id", null: false
    t.bigint "employee_id", null: false
    t.bigint "employee_account_link_id", null: false
    t.bigint "delivery_disclosure_id", null: false
    t.string "kind", null: false
    t.string "disclosure_version", null: false
    t.string "disclosure_digest", limit: 64, null: false
    t.datetime "given_at", null: false
    t.string "ip_address", limit: 64
    t.string "user_agent", limit: 512
    t.string "method", null: false
    t.datetime "access_proof_verified_at"
    t.datetime "withdrawn_at"
    t.bigint "withdrawn_by_user_id"
    t.string "withdrawn_ip_address", limit: 64
    t.string "withdrawn_user_agent", limit: 512
    t.datetime "created_at", null: false
    t.datetime "updated_at", null: false
    t.string "withdrawal_confirmation_status", limit: 20
    t.string "withdrawal_confirmation_skip_reason", limit: 40
    t.string "withdrawal_confirmation_recipient_email"
    t.integer "withdrawal_confirmation_attempts", default: 0, null: false
    t.datetime "withdrawal_confirmation_sent_at"
    t.index ["company_id", "employee_id", "kind", "given_at", "id"], name: "idx_delivery_consents_employee_kind"
    t.index ["company_id", "employee_id", "kind"], name: "idx_delivery_consents_active_unique", unique: true, where: "(withdrawn_at IS NULL)"
    t.index ["delivery_disclosure_id"], name: "index_delivery_consents_on_delivery_disclosure_id"
    t.index ["employee_account_link_id"], name: "index_delivery_consents_on_employee_account_link_id"
    t.index ["user_id"], name: "index_delivery_consents_on_user_id"
    t.index ["withdrawal_confirmation_status", "updated_at"], name: "idx_delivery_consents_withdrawal_confirmation_unsent", where: "((withdrawal_confirmation_status)::text = ANY (ARRAY[('pending'::character varying)::text, ('failed'::character varying)::text]))"
    t.index ["withdrawn_by_user_id"], name: "index_delivery_consents_on_withdrawn_by_user_id"
    t.check_constraint "disclosure_digest::text ~ '^[0-9a-f]{64}$'::text", name: "delivery_consents_digest_check"
    t.check_constraint "kind::text <> 'w2gu'::text OR access_proof_verified_at IS NOT NULL", name: "delivery_consents_w2gu_access_proof_check"
    t.check_constraint "kind::text = ANY (ARRAY['pay_statements'::character varying::text, 'w2gu'::character varying::text])", name: "delivery_consents_kind_check"
    t.check_constraint "method::text = ANY (ARRAY['employee_portal_checkbox'::character varying::text, 'employee_portal_pdf_verified'::character varying::text])", name: "delivery_consents_method_check"
    t.check_constraint "withdrawal_confirmation_attempts >= 0", name: "delivery_consents_withdrawal_confirmation_attempts_check"
    t.check_constraint "withdrawal_confirmation_status IS NULL OR (withdrawal_confirmation_status::text = ANY (ARRAY['pending'::character varying::text, 'sent'::character varying::text, 'skipped'::character varying::text, 'failed'::character varying::text]))", name: "delivery_consents_withdrawal_confirmation_status_check"
    t.check_constraint "withdrawn_at IS NULL OR withdrawn_at >= given_at", name: "delivery_consents_withdrawn_after_given_check"
  end

  create_table "delivery_disclosures", force: :cascade do |t|
    t.string "kind", null: false
    t.string "version", null: false
    t.string "title", null: false
    t.text "text", null: false
    t.string "digest", limit: 64, null: false
    t.string "status", default: "draft", null: false
    t.datetime "published_at"
    t.datetime "created_at", null: false
    t.datetime "updated_at", null: false
    t.index ["kind", "status", "published_at", "id"], name: "idx_delivery_disclosures_current"
    t.index ["kind", "version"], name: "idx_delivery_disclosures_kind_version", unique: true
    t.check_constraint "digest::text ~ '^[0-9a-f]{64}$'::text", name: "delivery_disclosures_digest_check"
    t.check_constraint "kind::text = ANY (ARRAY['pay_statements'::character varying::text, 'w2gu'::character varying::text])", name: "delivery_disclosures_kind_check"
    t.check_constraint "status::text = ANY (ARRAY['draft'::character varying::text, 'approved'::character varying::text])", name: "delivery_disclosures_status_check"
  end

  create_table "delivery_preferences", force: :cascade do |t|
    t.bigint "company_id", null: false
    t.bigint "employee_id", null: false
    t.bigint "employee_account_link_id", null: false
    t.bigint "user_id", null: false
    t.string "kind", null: false
    t.string "choice", default: "keep_paper", null: false
    t.datetime "recorded_at", null: false
    t.string "ip_address", limit: 64
    t.string "user_agent", limit: 512
    t.datetime "created_at", null: false
    t.datetime "updated_at", null: false
    t.index ["company_id", "employee_id", "kind"], name: "idx_delivery_preferences_employee_kind", unique: true
    t.index ["employee_account_link_id"], name: "index_delivery_preferences_on_employee_account_link_id"
    t.index ["user_id"], name: "index_delivery_preferences_on_user_id"
    t.check_constraint "choice::text = 'keep_paper'::text", name: "delivery_preferences_choice_check"
    t.check_constraint "kind::text = ANY (ARRAY['pay_statements'::character varying::text, 'w2gu'::character varying::text])", name: "delivery_preferences_kind_check"
  end

  create_table "demo_access_settings", force: :cascade do |t|
    t.bigint "company_id", null: false
    t.boolean "only_listed_addresses", default: false, null: false
    t.bigint "updated_by_id"
    t.datetime "created_at", null: false
    t.datetime "updated_at", null: false
    t.index ["company_id"], name: "idx_demo_access_settings_company", unique: true
    t.index ["updated_by_id"], name: "idx_demo_access_settings_updated_by", where: "(updated_by_id IS NOT NULL)"
  end

  create_table "demo_email_approvals", force: :cascade do |t|
    t.bigint "company_id", null: false
    t.string "email", null: false
    t.string "source", null: false
    t.bigint "created_by_id"
    t.datetime "created_at", null: false
    t.datetime "updated_at", null: false
    t.index ["company_id", "email"], name: "idx_demo_email_approvals_company_email", unique: true
    t.index ["created_by_id"], name: "idx_demo_email_approvals_created_by", where: "(created_by_id IS NOT NULL)"
    t.check_constraint "email::text = lower(btrim(email::text)) AND char_length(email::text) >= 3 AND char_length(email::text) <= 254 AND POSITION(('@'::text) IN (email)) > 1", name: "demo_email_approvals_email_check"
    t.check_constraint "source::text = ANY (ARRAY['admin_added'::character varying::text, 'client_invite'::character varying::text, 'supervisor_invite'::character varying::text])", name: "demo_email_approvals_source_check"
  end

  create_table "demo_organization_email_approvals", force: :cascade do |t|
    t.bigint "organization_id", null: false
    t.string "email", null: false
    t.string "source", null: false
    t.bigint "created_by_id"
    t.datetime "created_at", null: false
    t.datetime "updated_at", null: false
    t.index ["created_by_id"], name: "idx_demo_org_email_approvals_created_by", where: "(created_by_id IS NOT NULL)"
    t.index ["organization_id", "email"], name: "idx_demo_org_email_approvals_org_email", unique: true
    t.check_constraint "email::text = lower(btrim(email::text)) AND char_length(email::text) >= 3 AND char_length(email::text) <= 254 AND POSITION(('@'::text) IN (email)) > 1", name: "demo_org_email_approvals_email_check"
    t.check_constraint "source::text = ANY (ARRAY['admin_added'::character varying::text, 'org_admin_invite'::character varying::text, 'staff_invite'::character varying::text, 'tax_staff_invite'::character varying::text])", name: "demo_org_email_approvals_source_check"
  end

  create_table "demo_shape_conversions", force: :cascade do |t|
    t.bigint "organization_id", null: false
    t.bigint "company_id", null: false
    t.bigint "actor_id", null: false
    t.jsonb "before_company_shape", null: false
    t.jsonb "before_link_environments", default: {}, null: false
    t.jsonb "after_company_shape", null: false
    t.datetime "converted_at", null: false
    t.datetime "reverted_at"
    t.bigint "reverted_by_id"
    t.datetime "created_at", null: false
    t.datetime "updated_at", null: false
    t.index ["company_id"], name: "idx_demo_shape_conversions_active_company", unique: true, where: "(reverted_at IS NULL)"
    t.index ["company_id"], name: "index_demo_shape_conversions_on_company_id"
    t.index ["organization_id"], name: "index_demo_shape_conversions_on_organization_id"
  end

  create_table "department_ytd_totals", force: :cascade do |t|
    t.datetime "created_at", null: false
    t.bigint "department_id", null: false
    t.decimal "gross_pay", precision: 16, scale: 2, default: "0.0"
    t.decimal "medicare_tax", precision: 16, scale: 2, default: "0.0"
    t.decimal "net_pay", precision: 16, scale: 2, default: "0.0"
    t.decimal "social_security_tax", precision: 16, scale: 2, default: "0.0"
    t.integer "total_employees", default: 0
    t.datetime "updated_at", null: false
    t.decimal "withholding_tax", precision: 16, scale: 2, default: "0.0"
    t.integer "year", null: false
    t.bigint "company_id", null: false
    t.index ["company_id", "department_id"], name: "index_department_ytd_totals_on_company_id_and_department_id"
    t.index ["department_id", "year"], name: "index_department_ytd_totals_on_department_id_and_year", unique: true
    t.index ["department_id"], name: "index_department_ytd_totals_on_department_id"
  end

  create_table "departments", force: :cascade do |t|
    t.boolean "active", default: true
    t.bigint "company_id", null: false
    t.datetime "created_at", null: false
    t.string "name", null: false
    t.datetime "updated_at", null: false
    t.index ["company_id", "name"], name: "index_departments_on_company_id_and_name", unique: true
    t.index ["company_id"], name: "index_departments_on_company_id"
    t.index ["id", "company_id"], name: "index_departments_on_id_and_company_id", unique: true
  end

  create_table "direct_deposit_payment_confirmations", force: :cascade do |t|
    t.string "bank_reference", null: false
    t.datetime "created_at", null: false
    t.string "ip_address"
    t.text "note"
    t.bigint "payroll_item_id", null: false
    t.date "settled_on", null: false
    t.datetime "updated_at", null: false
    t.bigint "user_id", null: false
    t.bigint "company_id", null: false
    t.index ["company_id", "payroll_item_id"], name: "idx_on_company_id_payroll_item_id_6413410598"
    t.index ["payroll_item_id"], name: "index_direct_deposit_payment_confirmations_on_payroll_item_id", unique: true
    t.index ["user_id"], name: "index_direct_deposit_payment_confirmations_on_user_id"
  end

  create_table "email_provider_events", force: :cascade do |t|
    t.string "provider", default: "resend", null: false
    t.string "event_id", null: false
    t.string "event_type", null: false
    t.string "provider_message_id"
    t.string "delivery_status"
    t.string "bounce_type"
    t.datetime "occurred_at", null: false
    t.datetime "applied_at"
    t.datetime "created_at", null: false
    t.datetime "updated_at", null: false
    t.index ["created_at"], name: "idx_email_provider_events_unapplied", where: "((applied_at IS NULL) AND (delivery_status IS NOT NULL))"
    t.index ["provider", "event_id"], name: "idx_email_provider_events_once", unique: true
    t.index ["provider_message_id", "occurred_at"], name: "idx_email_provider_events_message"
    t.check_constraint "delivery_status IS NULL OR (delivery_status::text = ANY (ARRAY['delivered'::character varying::text, 'delayed'::character varying::text, 'bounced'::character varying::text, 'complained'::character varying::text]))", name: "email_provider_events_delivery_status"
  end

  create_table "employee_account_links", force: :cascade do |t|
    t.bigint "user_id"
    t.bigint "company_id", null: false
    t.bigint "employee_id", null: false
    t.string "payroll_environment", default: "live", null: false
    t.string "status", default: "invited", null: false
    t.string "invite_token_digest"
    t.datetime "invite_expires_at"
    t.bigint "invited_by_id"
    t.datetime "activated_at"
    t.datetime "former_at"
    t.datetime "former_access_until"
    t.datetime "revoked_at"
    t.bigint "revoked_by_id"
    t.string "revoked_reason"
    t.datetime "created_at", null: false
    t.datetime "updated_at", null: false
    t.string "invite_code_digest"
    t.boolean "invite_code_issued_by_staff"
    t.string "invite_delivery"
    t.string "invite_email"
    t.bigint "claim_user_id"
    t.integer "failed_activation_attempts", default: 0, null: false
    t.datetime "activation_locked_at"
    t.datetime "activation_locked_until"
    t.boolean "sign_up_email_for_notices", default: false, null: false
    t.datetime "last_invited_at"
    t.integer "invite_generation", default: 0, null: false
    t.datetime "sign_up_reset_requested_at"
    t.bigint "sign_up_reset_requested_by_id"
    t.string "sign_up_reset_reason", limit: 500
    t.text "profile_email_challenge"
    t.datetime "profile_email_sent_at"
    t.date "profile_email_usage_date"
    t.integer "profile_email_daily_codes", default: 0, null: false
    t.integer "profile_email_daily_failures", default: 0, null: false
    t.datetime "former_profile_access_until"
    t.string "activation_notice_email"
    t.string "activation_notice_status"
    t.integer "activation_notice_attempts", default: 0, null: false
    t.datetime "activation_notice_sent_at"
    t.jsonb "w9_signing_preview"
    t.index ["activation_notice_status"], name: "idx_employee_account_links_unsent_activation_notice", where: "((activation_notice_status)::text = ANY (ARRAY[('pending'::character varying)::text, ('failed'::character varying)::text]))"
    t.index ["claim_user_id"], name: "index_employee_account_links_on_claim_user_id"
    t.index ["company_id"], name: "index_employee_account_links_on_company_id"
    t.index ["employee_id"], name: "idx_employee_account_links_open", unique: true, where: "((status)::text = ANY (ARRAY[('invited'::character varying)::text, ('active'::character varying)::text]))"
    t.index ["employee_id"], name: "index_employee_account_links_on_employee_id"
    t.index ["id", "employee_id", "company_id", "user_id"], name: "idx_employee_account_links_actor_key", unique: true
    t.index ["id", "employee_id", "company_id"], name: "idx_employee_account_links_employee_key", unique: true
    t.index ["invite_code_digest"], name: "index_employee_account_links_on_invite_code_digest", unique: true, where: "(invite_code_digest IS NOT NULL)"
    t.index ["invite_token_digest"], name: "index_employee_account_links_on_invite_token_digest", unique: true
    t.index ["invited_by_id"], name: "index_employee_account_links_on_invited_by_id"
    t.index ["revoked_by_id"], name: "index_employee_account_links_on_revoked_by_id"
    t.index ["sign_up_reset_requested_by_id"], name: "index_employee_account_links_on_sign_up_reset_requested_by_id"
    t.index ["user_id"], name: "index_employee_account_links_on_user_id"
    t.check_constraint "(sign_up_reset_requested_at IS NULL) = (sign_up_reset_reason IS NULL)", name: "employee_account_links_sign_up_reset_check"
    t.check_constraint "failed_activation_attempts >= 0", name: "employee_account_links_failed_attempts_check"
    t.check_constraint "invite_delivery IS NULL OR (invite_delivery::text = ANY (ARRAY['email'::character varying::text, 'code'::character varying::text]))", name: "employee_account_links_invite_delivery_check"
    t.check_constraint "invite_generation >= 0", name: "employee_account_links_invite_generation_check"
    t.check_constraint "payroll_environment::text = ANY (ARRAY['live'::character varying::text, 'migration_rehearsal'::character varying::text])", name: "employee_account_links_live_or_demo"
    t.check_constraint "status::text = ANY (ARRAY['invited'::character varying::text, 'active'::character varying::text, 'former'::character varying::text, 'revoked'::character varying::text])", name: "employee_account_links_status_check"
  end

  create_table "employee_app_activations", force: :cascade do |t|
    t.datetime "activated_at", null: false
    t.bigint "activated_by_id", null: false
    t.jsonb "checks", default: [], null: false
    t.bigint "company_id", null: false
    t.datetime "created_at", null: false
    t.bigint "early_access_window_id"
    t.string "part", limit: 80, null: false
    t.string "revoke_reason", limit: 500
    t.datetime "revoked_at"
    t.bigint "revoked_by_id"
    t.datetime "updated_at", null: false
    t.index ["activated_by_id"], name: "index_employee_app_activations_on_activated_by_id"
    t.index ["company_id", "activated_at", "id"], name: "idx_employee_app_activations_history"
    t.index ["company_id", "part"], name: "idx_employee_app_activations_open", unique: true, where: "(revoked_at IS NULL)"
    t.index ["early_access_window_id"], name: "index_employee_app_activations_on_early_access_window_id"
    t.index ["revoked_by_id"], name: "index_employee_app_activations_on_revoked_by_id"
    t.check_constraint "jsonb_typeof(checks) = 'array'::text", name: "employee_app_activations_checks_check"
    t.check_constraint "part::text = ANY (ARRAY['employee_portal_enabled'::character varying::text, 'subdomain_enabled'::character varying::text, 'employee_portal.features.stubs'::character varying::text, 'employee_portal.features.tax_forms'::character varying::text, 'employee_portal.features.profile_requests'::character varying::text, 'employee_portal.features.delivery_consent'::character varying::text, 'employee_portal.features.w4_requests'::character varying::text])", name: "employee_app_activations_part_check"
    t.check_constraint "revoked_at IS NULL AND revoked_by_id IS NULL AND revoke_reason IS NULL OR revoked_at IS NOT NULL AND length(btrim(revoke_reason::text)) > 0", name: "employee_app_activations_revoke_shape_check"
  end

  create_table "employee_app_clerk_revocations", force: :cascade do |t|
    t.integer "attempts", default: 0, null: false
    t.bigint "company_id", null: false
    t.datetime "confirmed_at"
    t.datetime "created_at", null: false
    t.datetime "enqueued_at"
    t.datetime "follow_up_at"
    t.datetime "gave_up_at"
    t.string "job_id", limit: 64
    t.string "kind", limit: 20, null: false
    t.string "last_error", limit: 200
    t.string "lease_token", limit: 64
    t.datetime "leased_until"
    t.bigint "organization_id", null: false
    t.string "outcome", limit: 40
    t.datetime "requested_at", null: false
    t.bigint "requested_by_id"
    t.string "source", limit: 40, null: false
    t.datetime "submitted_at"
    t.string "target", limit: 255, null: false
    t.datetime "updated_at", null: false
    t.bigint "user_id"
    t.index ["company_id"], name: "index_employee_app_clerk_revocations_on_company_id"
    t.index ["enqueued_at", "id"], name: "idx_employee_app_clerk_revocations_sweep", where: "((confirmed_at IS NULL) AND (gave_up_at IS NULL) AND (follow_up_at IS NULL))"
    t.index ["kind", "target"], name: "idx_employee_app_clerk_revocations_pending", unique: true, where: "((confirmed_at IS NULL) AND (gave_up_at IS NULL) AND (follow_up_at IS NULL))"
    t.index ["organization_id"], name: "index_employee_app_clerk_revocations_on_organization_id"
    t.index ["requested_by_id"], name: "index_employee_app_clerk_revocations_on_requested_by_id"
    t.index ["user_id"], name: "index_employee_app_clerk_revocations_on_user_id"
    t.check_constraint "attempts >= 0", name: "employee_app_clerk_revocations_attempts_check"
    t.check_constraint "kind::text = ANY (ARRAY['invitation'::character varying::text, 'sessions'::character varying::text])", name: "employee_app_clerk_revocations_kind_check"
    t.check_constraint "num_nonnulls(confirmed_at, gave_up_at, follow_up_at) <= 1", name: "employee_app_clerk_revocations_outcome_check"
  end

  create_table "employee_app_early_access_windows", force: :cascade do |t|
    t.bigint "company_ids", null: false, array: true
    t.datetime "created_at", null: false
    t.string "end_reason", limit: 500
    t.datetime "ended_at"
    t.bigint "ended_by_id"
    t.date "expires_on", null: false
    t.bigint "organization_id", null: false
    t.string "reason", limit: 500, null: false
    t.datetime "retired_at"
    t.bigint "set_by_id", null: false
    t.datetime "updated_at", null: false
    t.index ["ended_by_id"], name: "index_employee_app_early_access_windows_on_ended_by_id"
    t.index ["organization_id", "created_at", "id"], name: "idx_employee_app_early_access_windows_history"
    t.index ["organization_id"], name: "idx_employee_app_early_access_windows_one_open", unique: true, where: "((ended_at IS NULL) AND (retired_at IS NULL))"
    t.index ["set_by_id"], name: "index_employee_app_early_access_windows_on_set_by_id"
    t.check_constraint "cardinality(company_ids) >= 1 AND cardinality(company_ids) <= 2 AND array_position(company_ids, NULL::bigint) IS NULL", name: "employee_app_early_access_windows_company_ids_check"
    t.check_constraint "ended_at IS NULL AND ended_by_id IS NULL AND end_reason IS NULL OR ended_at IS NOT NULL AND ended_by_id IS NOT NULL AND length(btrim(end_reason::text)) > 0", name: "employee_app_early_access_windows_end_shape_check"
    t.check_constraint "expires_on >= ((created_at AT TIME ZONE 'UTC'::text) AT TIME ZONE 'Pacific/Guam'::text)::date AND expires_on <= (((created_at AT TIME ZONE 'UTC'::text) AT TIME ZONE 'Pacific/Guam'::text)::date + 30)", name: "employee_app_early_access_windows_expiry_check"
    t.check_constraint "length(btrim(reason::text)) > 0", name: "employee_app_early_access_windows_reason_check"
  end

  create_table "employee_change_requests", force: :cascade do |t|
    t.bigint "company_id", null: false
    t.datetime "created_at", null: false
    t.jsonb "direct_changes_applied", default: {}, null: false
    t.bigint "employee_id", null: false
    t.jsonb "original_values", default: {}, null: false
    t.boolean "own_record", default: false, null: false
    t.jsonb "proposed_changes", default: {}, null: false
    t.string "request_kind", default: "update", null: false
    t.text "request_notes"
    t.bigint "requested_by_id"
    t.bigint "requested_by_link_id"
    t.text "review_notes"
    t.datetime "reviewed_at"
    t.bigint "reviewed_by_id"
    t.text "sensitive_payload_encrypted"
    t.integer "status", default: 0, null: false
    t.datetime "updated_at", null: false
    t.string "own_record_signal"
    t.bigint "employee_w4_signature_id"
    t.bigint "supersedes_w4_request_id"
    t.index ["company_id", "status"], name: "index_employee_change_requests_on_company_id_and_status"
    t.index ["company_id"], name: "index_employee_change_requests_on_company_id"
    t.index ["employee_id", "created_at"], name: "index_employee_change_requests_on_employee_id_and_created_at"
    t.index ["employee_id"], name: "idx_employee_change_requests_one_pending", unique: true, where: "((status = 0) AND ((request_kind)::text <> 'w4'::text))"
    t.index ["employee_id"], name: "idx_employee_change_requests_one_pending_w4", unique: true, where: "((status = 0) AND ((request_kind)::text = 'w4'::text))"
    t.index ["employee_id"], name: "index_employee_change_requests_on_employee_id"
    t.index ["employee_w4_signature_id"], name: "idx_change_requests_once_per_w4_signature", unique: true, where: "(employee_w4_signature_id IS NOT NULL)"
    t.index ["id", "company_id", "employee_id"], name: "idx_change_requests_same_worker_key", unique: true
    t.index ["id", "company_id"], name: "idx_change_requests_tenant_key", unique: true
    t.index ["requested_by_id"], name: "index_employee_change_requests_on_requested_by_id"
    t.index ["requested_by_link_id"], name: "index_employee_change_requests_on_requested_by_link_id"
    t.index ["reviewed_by_id"], name: "index_employee_change_requests_on_reviewed_by_id"
    t.check_constraint "own_record_signal IS NULL OR (own_record_signal::text = ANY (ARRAY['strong'::character varying::text, 'name_only'::character varying::text]))", name: "employee_change_requests_own_record_signal_check"
    t.check_constraint "request_kind::text = 'w4'::text AND (requested_by_link_id IS NULL OR employee_w4_signature_id IS NOT NULL) AND supersedes_w4_request_id IS DISTINCT FROM id OR request_kind::text <> 'w4'::text AND employee_w4_signature_id IS NULL AND supersedes_w4_request_id IS NULL", name: "change_requests_w4_signature_check"
    t.check_constraint "request_kind::text = ANY (ARRAY['create'::character varying::text, 'update'::character varying::text, 'w4'::character varying::text])", name: "employee_change_requests_kind_check"
    t.check_constraint "status = ANY (ARRAY[0, 1, 2, 3, 4])", name: "employee_change_requests_status_check"
  end

  create_table "employee_compensation_changes", force: :cascade do |t|
    t.bigint "company_id", null: false
    t.bigint "employee_id", null: false
    t.decimal "pay_rate", precision: 18, scale: 6, null: false
    t.string "employment_type", null: false
    t.string "salary_type"
    t.string "pay_frequency"
    t.string "contractor_pay_type"
    t.date "effective_on", null: false
    t.date "ends_on"
    t.text "reason", null: false
    t.string "source", null: false
    t.boolean "historical_correction", default: false, null: false
    t.bigint "created_by_id"
    t.datetime "created_at", null: false
    t.datetime "updated_at", null: false
    t.index ["company_id", "effective_on"], name: "idx_employee_compensation_changes_company_effective"
    t.index ["company_id"], name: "index_employee_compensation_changes_on_company_id"
    t.index ["created_by_id"], name: "index_employee_compensation_changes_on_created_by_id"
    t.index ["employee_id", "effective_on"], name: "idx_employee_compensation_changes_employee_effective", unique: true
    t.index ["employee_id"], name: "idx_employee_compensation_changes_one_current", unique: true, where: "(ends_on IS NULL)"
    t.check_constraint "ends_on IS NULL OR ends_on >= effective_on", name: "employee_compensation_changes_ends_after_start"
    t.check_constraint "pay_rate >= 0::numeric", name: "employee_compensation_changes_pay_rate_nonnegative"
  end

  create_table "employee_configuration_review_resolutions", force: :cascade do |t|
    t.bigint "company_id", null: false
    t.datetime "created_at", null: false
    t.date "effective_on"
    t.bigint "employee_id", null: false
    t.string "item_code", null: false
    t.jsonb "item_fields", default: [], null: false
    t.text "item_message", null: false
    t.text "resolution_note", null: false
    t.datetime "reviewed_at", null: false
    t.string "reviewed_by_email", null: false
    t.bigint "reviewed_by_id"
    t.string "reviewed_by_name", null: false
    t.string "reviewed_by_role", null: false
    t.string "source_reference"
    t.datetime "updated_at", null: false
    t.index ["company_id", "reviewed_at"], name: "idx_employee_configuration_review_resolutions_company_time"
    t.index ["company_id"], name: "index_employee_configuration_review_resolutions_on_company_id"
    t.index ["employee_id", "item_code"], name: "idx_employee_configuration_review_resolutions_unique", unique: true
    t.index ["employee_id"], name: "index_employee_configuration_review_resolutions_on_employee_id"
    t.index ["reviewed_by_id"], name: "idx_employee_config_reviews_reviewer"
    t.check_constraint "(item_code::text <> ALL (ARRAY['certify_employee_profile'::character varying::text, 'certify_variable_salary_pay'::character varying::text, 'certify_retirement_configuration'::character varying::text, 'certify_multiple_wage_rates'::character varying::text, 'certify_tipped_pay'::character varying::text, 'certify_contractor_setup'::character varying::text, 'loan_balance_not_transferred'::character varying::text])) OR source_reference IS NOT NULL AND btrim(source_reference::text) <> ''::text AND effective_on IS NOT NULL", name: "employee_config_review_certification_evidence"
    t.check_constraint "jsonb_typeof(item_fields) = 'array'::text", name: "employee_configuration_review_resolutions_fields_array"
    t.check_constraint "source_reference IS NULL OR char_length(source_reference::text) <= 255", name: "employee_config_review_source_reference_length"
  end

  create_table "employee_contact_changes_to_confirm", force: :cascade do |t|
    t.bigint "company_id", null: false
    t.bigint "employee_id", null: false
    t.bigint "changed_by_id"
    t.bigint "confirmed_by_id"
    t.datetime "confirmed_at"
    t.string "change_kind", null: false
    t.jsonb "before_values", default: {}, null: false
    t.jsonb "after_values", default: {}, null: false
    t.datetime "created_at", null: false
    t.datetime "updated_at", null: false
    t.index ["changed_by_id"], name: "index_employee_contact_changes_to_confirm_on_changed_by_id"
    t.index ["company_id", "confirmed_at", "id"], name: "idx_contact_changes_confirmation"
    t.index ["confirmed_by_id"], name: "index_employee_contact_changes_to_confirm_on_confirmed_by_id"
    t.index ["employee_id", "company_id"], name: "idx_contact_changes_employee"
    t.check_constraint "change_kind::text = ANY (ARRAY['contact'::character varying::text, 'address'::character varying::text, 'delivery_consent'::character varying::text])", name: "employee_contact_changes_kind_check"
  end

  create_table "employee_credentials", force: :cascade do |t|
    t.bigint "company_id", null: false
    t.bigint "employee_id", null: false
    t.bigint "company_credential_type_id", null: false
    t.bigint "module_switch_id", null: false
    t.date "issued_on", null: false
    t.date "expires_on"
    t.string "identifier_last4", limit: 4
    t.string "paper_location"
    t.bigint "client_document_id"
    t.bigint "verified_by_id"
    t.datetime "verified_at"
    t.bigint "recorded_by_id", null: false
    t.bigint "replaces_credential_id"
    t.string "state", default: "active", null: false
    t.text "state_reason"
    t.bigint "state_changed_by_id"
    t.datetime "state_changed_at"
    t.bigint "prior_termination_event_id"
    t.text "note"
    t.datetime "created_at", null: false
    t.datetime "updated_at", null: false
    t.index ["company_id", "client_document_id"], name: "idx_employee_credentials_document", where: "(client_document_id IS NOT NULL)"
    t.index ["company_id", "employee_id", "company_credential_type_id"], name: "idx_employee_credentials_emp_type"
    t.index ["company_id", "employee_id", "company_credential_type_id"], name: "idx_employee_credentials_one_active", unique: true, where: "((state)::text = 'active'::text)"
    t.index ["company_id", "module_switch_id"], name: "index_employee_credentials_on_company_id_and_module_switch_id"
    t.index ["company_id", "replaces_credential_id"], name: "idx_employee_credentials_unique_replaces", unique: true, where: "(replaces_credential_id IS NOT NULL)"
    t.index ["company_id", "state", "expires_on"], name: "idx_employee_credentials_expiry_scan"
    t.index ["id", "company_id"], name: "index_employee_credentials_on_id_and_company_id", unique: true
    t.index ["prior_termination_event_id", "employee_id", "company_id"], name: "idx_employee_credentials_prior_termination_event", where: "(prior_termination_event_id IS NOT NULL)"
    t.index ["recorded_by_id"], name: "index_employee_credentials_on_recorded_by_id"
    t.index ["state_changed_by_id"], name: "index_employee_credentials_on_state_changed_by_id"
    t.index ["verified_by_id"], name: "index_employee_credentials_on_verified_by_id"
    t.check_constraint "(state::text <> ALL (ARRAY['waived'::character varying::text, 'inactive'::character varying::text])) OR state_reason IS NOT NULL AND length(btrim(state_reason)) > 0", name: "employee_credentials_state_reason"
    t.check_constraint "(verified_by_id IS NULL) = (verified_at IS NULL)", name: "employee_credentials_verification"
    t.check_constraint "expires_on IS NULL OR expires_on >= issued_on", name: "employee_credentials_dates"
    t.check_constraint "identifier_last4 IS NULL OR identifier_last4::text ~ '^[A-Za-z0-9]{1,4}$'::text", name: "employee_credentials_identifier_last4"
    t.check_constraint "replaces_credential_id IS NULL OR replaces_credential_id <> id", name: "employee_credentials_not_self_replacing"
    t.check_constraint "state::text = ANY (ARRAY['active'::character varying::text, 'replaced'::character varying::text, 'waived'::character varying::text, 'inactive'::character varying::text])", name: "employee_credentials_state"
  end

  create_table "employee_deductions", force: :cascade do |t|
    t.boolean "active", default: true
    t.decimal "amount", precision: 10, scale: 2, null: false
    t.datetime "created_at", null: false
    t.bigint "deduction_type_id", null: false
    t.bigint "employee_id", null: false
    t.boolean "is_percentage", default: false
    t.datetime "updated_at", null: false
    t.bigint "company_id", null: false
    t.index ["company_id", "employee_id"], name: "index_employee_deductions_on_company_id_and_employee_id"
    t.index ["deduction_type_id"], name: "index_employee_deductions_on_deduction_type_id"
    t.index ["employee_id", "deduction_type_id"], name: "idx_employee_deductions_unique", unique: true
    t.index ["employee_id"], name: "index_employee_deductions_on_employee_id"
  end

  create_table "employee_document_notices", force: :cascade do |t|
    t.bigint "company_id", null: false
    t.bigint "employee_document_id", null: false
    t.bigint "employee_id", null: false
    t.string "kind", null: false
    t.string "status", default: "pending", null: false
    t.string "skip_reason"
    t.string "recipient_email"
    t.string "provider_message_id"
    t.string "delivery_status", default: "unknown", null: false
    t.string "bounce_type"
    t.datetime "sent_at"
    t.datetime "delivery_event_at"
    t.integer "attempts", default: 0, null: false
    t.datetime "created_at", null: false
    t.datetime "updated_at", null: false
    t.date "paper_bounced_on"
    t.date "paper_due_on"
    t.date "paper_mailed_on"
    t.bigint "paper_mailed_by_id"
    t.index ["company_id", "employee_document_id", "kind"], name: "idx_employee_document_notices_once", unique: true
    t.index ["company_id", "employee_id"], name: "idx_employee_document_notices_employee"
    t.index ["paper_mailed_by_id"], name: "index_employee_document_notices_on_paper_mailed_by_id"
    t.index ["provider_message_id"], name: "idx_employee_document_notices_provider_message", unique: true, where: "(provider_message_id IS NOT NULL)"
    t.check_constraint "delivery_status::text = ANY (ARRAY['unknown'::character varying::text, 'delivered'::character varying::text, 'delayed'::character varying::text, 'bounced'::character varying::text, 'complained'::character varying::text])", name: "employee_document_notices_delivery_status"
    t.check_constraint "kind::text = ANY (ARRAY['w2gu_available'::character varying::text, 'pay_stub_corrected'::character varying::text])", name: "employee_document_notices_kind"
    t.check_constraint "status::text = ANY (ARRAY['pending'::character varying::text, 'sent'::character varying::text, 'skipped'::character varying::text, 'failed'::character varying::text])", name: "employee_document_notices_status"
  end

  create_table "employee_document_requirement_events", force: :cascade do |t|
    t.bigint "actor_id"
    t.bigint "client_document_id"
    t.bigint "company_id", null: false
    t.datetime "created_at", null: false
    t.string "document_title"
    t.bigint "employee_document_requirement_id", null: false
    t.bigint "employee_id", null: false
    t.string "event_type", null: false
    t.string "from_status"
    t.text "note"
    t.string "to_status", null: false
    t.datetime "updated_at", null: false
    t.index ["actor_id"], name: "index_employee_document_requirement_events_on_actor_id"
    t.index ["client_document_id"], name: "idx_on_client_document_id_96591a9515"
    t.index ["company_id"], name: "index_employee_document_requirement_events_on_company_id"
    t.index ["employee_document_requirement_id", "created_at"], name: "index_employee_document_requirement_events_on_history"
    t.index ["employee_document_requirement_id"], name: "idx_on_employee_document_requirement_id_04b47c5045"
    t.index ["employee_id"], name: "index_employee_document_requirement_events_on_employee_id"
  end

  create_table "employee_document_requirements", force: :cascade do |t|
    t.bigint "client_document_id"
    t.bigint "company_id", null: false
    t.datetime "created_at", null: false
    t.bigint "created_by_id"
    t.date "due_on"
    t.bigint "employee_id", null: false
    t.string "label", null: false
    t.integer "lock_version", default: 0, null: false
    t.datetime "received_at"
    t.boolean "required_for_payroll", default: true, null: false
    t.string "requirement_type", null: false
    t.text "review_note"
    t.datetime "reviewed_at"
    t.bigint "reviewed_by_id"
    t.string "status", default: "missing", null: false
    t.datetime "updated_at", null: false
    t.bigint "employee_w9_submission_id"
    t.index ["client_document_id"], name: "index_employee_document_requirements_on_client_document_id"
    t.index ["company_id", "status"], name: "index_employee_document_requirements_on_company_and_status"
    t.index ["company_id"], name: "index_employee_document_requirements_on_company_id"
    t.index ["created_by_id"], name: "index_employee_document_requirements_on_created_by_id"
    t.index ["employee_id", "requirement_type"], name: "index_employee_document_requirements_on_employee_and_type", unique: true
    t.index ["employee_id"], name: "index_employee_document_requirements_on_employee_id"
    t.index ["id", "company_id"], name: "idx_employee_document_requirements_tenant_key", unique: true
    t.index ["reviewed_by_id"], name: "index_employee_document_requirements_on_reviewed_by_id"
  end

  create_table "employee_documents", force: :cascade do |t|
    t.bigint "company_id", null: false
    t.bigint "payroll_item_id"
    t.bigint "historical_paycheck_id"
    t.bigint "employee_id"
    t.integer "tax_year"
    t.integer "revision", null: false
    t.string "status", default: "posted", null: false
    t.string "storage_key", null: false
    t.string "sha256", null: false
    t.datetime "posted_at", null: false
    t.boolean "corrected", default: false, null: false
    t.bigint "replaces_document_id"
    t.string "payment_line"
    t.datetime "created_at", null: false
    t.datetime "updated_at", null: false
    t.string "payroll_facts_sha256"
    t.datetime "payroll_facts_checked_at"
    t.string "withdrawal_reason"
    t.datetime "withdrawn_at"
    t.bigint "withdrawn_by_id"
    t.text "withdrawal_note"
    t.string "printed_figures_sha256"
    t.boolean "money_changed"
    t.string "current_figures_sha256"
    t.boolean "correction_label"
    t.boolean "ytd_changed"
    t.index ["company_id"], name: "index_employee_documents_on_company_id"
    t.index ["employee_id", "tax_year", "revision"], name: "idx_on_employee_id_tax_year_revision_dbe51f3d5c", unique: true, where: "(tax_year IS NOT NULL)"
    t.index ["historical_paycheck_id", "revision"], name: "idx_on_historical_paycheck_id_revision_42100f7406", unique: true, where: "(historical_paycheck_id IS NOT NULL)"
    t.index ["id", "company_id"], name: "index_employee_documents_on_id_and_company_id", unique: true
    t.index ["payroll_item_id", "revision"], name: "index_employee_documents_on_payroll_item_id_and_revision", unique: true, where: "(payroll_item_id IS NOT NULL)"
    t.index ["replaces_document_id"], name: "index_employee_documents_on_replaces_document_id"
    t.index ["withdrawn_by_id"], name: "index_employee_documents_on_withdrawn_by_id", where: "(withdrawn_by_id IS NOT NULL)"
    t.check_constraint "corrected = (replaces_document_id IS NOT NULL) AND replaces_document_id IS DISTINCT FROM id", name: "employee_documents_correction_link"
    t.check_constraint "num_nonnulls(payroll_item_id, historical_paycheck_id, tax_year) = 1 AND (tax_year IS NULL) = (employee_id IS NULL)", name: "employee_documents_one_source"
    t.check_constraint "revision > 0", name: "employee_documents_positive_revision"
    t.check_constraint "sha256::text ~ '^[a-f0-9]{64}$'::text", name: "employee_documents_sha256"
    t.check_constraint "status::text = ANY (ARRAY['posted'::character varying::text, 'replaced'::character varying::text, 'withdrawn'::character varying::text])", name: "employee_documents_valid_status"
  end

  create_table "employee_email_change_notices", force: :cascade do |t|
    t.bigint "company_id", null: false
    t.bigint "employee_id", null: false
    t.string "change_id", limit: 36, null: false
    t.string "recipient_email", null: false
    t.string "status", limit: 20, default: "pending", null: false
    t.integer "attempts", default: 0, null: false
    t.datetime "sent_at"
    t.datetime "created_at", null: false
    t.datetime "updated_at", null: false
    t.index ["change_id"], name: "index_employee_email_change_notices_on_change_id", unique: true
    t.index ["company_id"], name: "index_employee_email_change_notices_on_company_id"
    t.index ["employee_id"], name: "index_employee_email_change_notices_on_employee_id"
    t.index ["status", "updated_at"], name: "idx_employee_email_change_notices_unsent", where: "((status)::text = ANY (ARRAY[('pending'::character varying)::text, ('failed'::character varying)::text]))"
    t.check_constraint "attempts >= 0", name: "employee_email_change_notices_attempts_check"
    t.check_constraint "status::text = ANY (ARRAY['pending'::character varying::text, 'sent'::character varying::text, 'skipped'::character varying::text, 'failed'::character varying::text])", name: "employee_email_change_notices_status_check"
  end

  create_table "employee_emergency_contacts", force: :cascade do |t|
    t.bigint "company_id", null: false
    t.bigint "employee_id", null: false
    t.string "name", null: false
    t.string "relationship"
    t.string "phone", null: false
    t.datetime "deleted_at"
    t.datetime "created_at", null: false
    t.datetime "updated_at", null: false
    t.index ["company_id", "employee_id", "id"], name: "idx_emergency_contacts_employee"
  end

  create_table "employee_hr_task_events", force: :cascade do |t|
    t.bigint "company_id", null: false
    t.bigint "employee_hr_task_id", null: false
    t.bigint "actor_id"
    t.string "status", null: false
    t.text "note"
    t.datetime "created_at", null: false
    t.index ["actor_id"], name: "index_employee_hr_task_events_on_actor_id"
    t.index ["company_id", "employee_hr_task_id"], name: "idx_on_company_id_employee_hr_task_id_1a527db50d"
    t.check_constraint "status::text = ANY (ARRAY['open'::character varying::text, 'done'::character varying::text, 'waived'::character varying::text, 'not_applicable'::character varying::text, 'cancelled'::character varying::text])", name: "employee_hr_task_events_status"
  end

  create_table "employee_hr_tasks", force: :cascade do |t|
    t.bigint "company_id", null: false
    t.bigint "employee_id", null: false
    t.bigint "module_switch_id", null: false
    t.string "lifecycle_kind", null: false
    t.string "task_key", null: false
    t.string "owner_party", null: false
    t.date "due_on"
    t.text "due_basis"
    t.string "status", default: "open", null: false
    t.date "completed_on"
    t.bigint "completed_by_id"
    t.text "note"
    t.string "source_type", null: false
    t.bigint "source_id", null: false
    t.integer "source_version"
    t.integer "lock_version", default: 0, null: false
    t.datetime "created_at", null: false
    t.datetime "updated_at", null: false
    t.text "instructions"
    t.index "company_id, employee_id, task_key, source_type, source_id, COALESCE(source_version, 0)", name: "idx_employee_hr_tasks_source", unique: true
    t.index ["company_id", "employee_id", "lifecycle_kind"], name: "idx_on_company_id_employee_id_lifecycle_kind_957fc0b8e7"
    t.index ["company_id", "module_switch_id"], name: "index_employee_hr_tasks_on_company_id_and_module_switch_id"
    t.index ["completed_by_id"], name: "index_employee_hr_tasks_on_completed_by_id"
    t.index ["id", "company_id"], name: "index_employee_hr_tasks_on_id_and_company_id", unique: true
    t.check_constraint "(status::text = 'open'::text) = (completed_on IS NULL)", name: "employee_hr_tasks_completion_date"
    t.check_constraint "lifecycle_kind::text = ANY (ARRAY['onboarding'::character varying::text, 'offboarding'::character varying::text, 'standing'::character varying::text])", name: "employee_hr_tasks_lifecycle"
    t.check_constraint "owner_party::text = ANY (ARRAY['client'::character varying::text, 'cornerstone'::character varying::text, 'employee'::character varying::text])", name: "employee_hr_tasks_owner"
    t.check_constraint "source_id > 0 AND (source_version IS NULL OR source_version > 0)", name: "employee_hr_tasks_source_ids"
    t.check_constraint "source_type::text = ANY (ARRAY['employee_created'::character varying::text, 'status_event'::character varying::text, 'policy_version'::character varying::text, 'credential'::character varying::text, 'withholding_letter'::character varying::text])", name: "employee_hr_tasks_source_type"
    t.check_constraint "status::text = ANY (ARRAY['open'::character varying::text, 'done'::character varying::text, 'waived'::character varying::text, 'not_applicable'::character varying::text, 'cancelled'::character varying::text])", name: "employee_hr_tasks_status"
  end

  create_table "employee_i9_records", force: :cascade do |t|
    t.bigint "company_id", null: false
    t.bigint "employee_id", null: false
    t.bigint "employment_event_id"
    t.date "employment_span_start"
    t.date "first_work_day"
    t.boolean "expected_short_employment", default: false, null: false
    t.string "form_choice"
    t.date "section1_completed_on"
    t.string "section1_completed_by_name"
    t.date "section2_completed_on"
    t.string "section2_completed_by_name"
    t.date "reverification_due_on"
    t.date "reverified_on"
    t.bigint "prior_i9_record_id"
    t.date "supplement_b_completed_on"
    t.string "paper_location"
    t.text "note"
    t.datetime "created_at", null: false
    t.datetime "updated_at", null: false
    t.index ["company_id", "employee_id", "employment_event_id"], name: "idx_employee_i9_records_span", unique: true, nulls_not_distinct: true
    t.index ["id", "company_id", "employee_id"], name: "idx_employee_i9_records_same_worker_key", unique: true
    t.index ["id", "company_id"], name: "index_employee_i9_records_on_id_and_company_id", unique: true
    t.check_constraint "form_choice::text = ANY (ARRAY['new_form'::character varying::text, 'supplement_b'::character varying::text])", name: "employee_i9_records_form_choice"
    t.check_constraint "form_choice::text IS DISTINCT FROM 'supplement_b'::text OR prior_i9_record_id IS NOT NULL", name: "employee_i9_records_supplement_prior"
  end

  create_table "employee_legal_texts", force: :cascade do |t|
    t.string "kind", limit: 30, null: false
    t.integer "version_number"
    t.string "status", limit: 20, default: "draft", null: false
    t.string "title", limit: 200, null: false
    t.text "body", null: false
    t.string "review_status", limit: 20, default: "pending", null: false
    t.text "review_notes"
    t.datetime "effective_at"
    t.datetime "published_at"
    t.bigint "created_by_id"
    t.bigint "updated_by_id"
    t.bigint "published_by_id"
    t.datetime "created_at", null: false
    t.datetime "updated_at", null: false
    t.index ["kind", "status", "effective_at", "id"], name: "idx_employee_legal_texts_current"
    t.index ["kind", "version_number"], name: "idx_employee_legal_texts_kind_version", unique: true
    t.index ["kind"], name: "idx_employee_legal_texts_one_draft", unique: true, where: "((status)::text = 'draft'::text)"
    t.check_constraint "kind::text = ANY (ARRAY['terms'::character varying::text, 'privacy'::character varying::text, 'pay_statements'::character varying::text, 'w2gu'::character varying::text])", name: "employee_legal_texts_kind_check"
    t.check_constraint "review_status::text = ANY (ARRAY['pending'::character varying::text, 'approved'::character varying::text])", name: "employee_legal_texts_review_status_check"
    t.check_constraint "status::text = 'draft'::text OR version_number IS NOT NULL AND effective_at IS NOT NULL AND published_at IS NOT NULL", name: "employee_legal_texts_published_dates"
    t.check_constraint "status::text = ANY (ARRAY['draft'::character varying::text, 'published'::character varying::text])", name: "employee_legal_texts_status_check"
    t.check_constraint "version_number > 0", name: "employee_legal_texts_version_positive"
  end

  create_table "employee_loan_schedule_entries", force: :cascade do |t|
    t.bigint "company_id", null: false
    t.bigint "employee_loan_id", null: false
    t.string "entry_type", null: false
    t.decimal "amount", precision: 10, scale: 2, null: false
    t.date "due_month"
    t.date "slot_pay_date"
    t.bigint "pay_period_id"
    t.bigint "payroll_item_id"
    t.bigint "loan_transaction_id"
    t.bigint "reverses_entry_id"
    t.text "reason"
    t.bigint "recorded_by_id"
    t.datetime "created_at", null: false
    t.index ["company_id", "employee_loan_id"], name: "idx_loan_schedule_entries_company_loan"
    t.index ["employee_loan_id", "due_month"], name: "idx_loan_schedule_one_due_per_month", unique: true, where: "((entry_type)::text = 'due'::text)"
    t.index ["id", "employee_loan_id", "company_id"], name: "idx_loan_schedule_entries_loan_key", unique: true
    t.index ["loan_transaction_id"], name: "idx_loan_schedule_entries_loan_transaction", unique: true, where: "(loan_transaction_id IS NOT NULL)"
    t.index ["pay_period_id"], name: "idx_loan_schedule_entries_pay_period"
    t.index ["payroll_item_id"], name: "idx_loan_schedule_entries_payroll_item"
    t.index ["recorded_by_id"], name: "idx_loan_schedule_entries_recorded_by"
    t.index ["reverses_entry_id"], name: "idx_loan_schedule_entries_reverses_entry", unique: true, where: "(reverses_entry_id IS NOT NULL)"
    t.check_constraint "(entry_type::text <> ALL (ARRAY['waiver'::character varying::text, 'waiver_reversal'::character varying::text])) OR reason IS NOT NULL AND char_length(btrim(reason)) >= 5 AND char_length(btrim(reason)) <= 500 AND recorded_by_id IS NOT NULL", name: "loan_schedule_entries_waiver_reason"
    t.check_constraint "(entry_type::text = ANY (ARRAY['payment'::character varying::text, 'payment_reversal'::character varying::text])) = (loan_transaction_id IS NOT NULL)", name: "loan_schedule_entries_payment_transaction"
    t.check_constraint "(entry_type::text = ANY (ARRAY['payment_reversal'::character varying::text, 'waiver_reversal'::character varying::text])) = (reverses_entry_id IS NOT NULL)", name: "loan_schedule_entries_reversal_link"
    t.check_constraint "amount > 0::numeric AND amount <> 'NaN'::numeric", name: "loan_schedule_entries_amount_positive"
    t.check_constraint "entry_type::text = 'due'::text AND due_month IS NOT NULL AND slot_pay_date IS NOT NULL AND pay_period_id IS NOT NULL AND EXTRACT(day FROM due_month) = 1::numeric AND date_trunc('month'::text, slot_pay_date::timestamp without time zone)::date = due_month OR entry_type::text <> 'due'::text AND due_month IS NULL AND slot_pay_date IS NULL", name: "loan_schedule_entries_due_shape"
    t.check_constraint "entry_type::text = ANY (ARRAY['due'::character varying::text, 'payment'::character varying::text, 'payment_reversal'::character varying::text, 'waiver'::character varying::text, 'waiver_reversal'::character varying::text])", name: "loan_schedule_entries_type_check"
    t.check_constraint "reverses_entry_id IS NULL OR reverses_entry_id <> id", name: "loan_schedule_entries_not_self_reversal"
  end

  create_table "employee_loans", force: :cascade do |t|
    t.date "balance_as_of"
    t.string "balance_source"
    t.bigint "company_id", null: false
    t.datetime "created_at", null: false
    t.bigint "created_by_id"
    t.decimal "current_balance", precision: 10, scale: 2, default: "0.0"
    t.bigint "deduction_type_id"
    t.bigint "employee_id", null: false
    t.date "first_deduction_date"
    t.string "name", null: false
    t.text "notes"
    t.decimal "opening_balance", precision: 10, scale: 2
    t.decimal "original_amount", precision: 10, scale: 2
    t.date "paid_off_date"
    t.decimal "payment_amount", precision: 10, scale: 2
    t.boolean "principal_amount_known", default: true, null: false
    t.date "start_date"
    t.string "status", default: "active", null: false
    t.datetime "stopped_at"
    t.bigint "stopped_by_id"
    t.string "tracking_mode", default: "balance_tracked", null: false
    t.datetime "updated_at", null: false
    t.string "deduction_schedule", default: "every_payday", null: false
    t.index ["company_id", "status"], name: "index_employee_loans_on_company_id_and_status"
    t.index ["company_id"], name: "index_employee_loans_on_company_id"
    t.index ["created_by_id"], name: "index_employee_loans_on_created_by_id"
    t.index ["deduction_type_id"], name: "index_employee_loans_on_deduction_type_id"
    t.index ["employee_id", "deduction_type_id"], name: "idx_employee_loans_unique_deduction", unique: true, where: "(deduction_type_id IS NOT NULL)"
    t.index ["employee_id", "status"], name: "index_employee_loans_on_employee_id_and_status"
    t.index ["employee_id"], name: "index_employee_loans_on_employee_id"
    t.index ["id", "company_id"], name: "index_employee_loans_on_id_and_company_id", unique: true
    t.index ["stopped_by_id"], name: "index_employee_loans_on_stopped_by_id"
    t.check_constraint "balance_source::text = ANY (ARRAY['new_loan'::character varying::text, 'quickbooks'::character varying::text, 'statement'::character varying::text, 'employee_confirmation'::character varying::text, 'other_verified'::character varying::text])", name: "employee_loans_balance_source_check"
    t.check_constraint "deduction_schedule::text = 'every_payday'::text OR payment_amount IS NOT NULL AND payment_amount > 0::numeric AND payment_amount <> 'NaN'::numeric", name: "employee_loans_scheduled_payment_amount"
    t.check_constraint "deduction_schedule::text = ANY (ARRAY['every_payday'::character varying::text, 'second_payday_of_month'::character varying::text])", name: "employee_loans_deduction_schedule_check"
    t.check_constraint "status::text = 'stopped'::text AND stopped_at IS NOT NULL OR status::text <> 'stopped'::text AND stopped_at IS NULL", name: "employee_loans_stopped_shape"
    t.check_constraint "status::text = ANY (ARRAY['active'::character varying::text, 'paid_off'::character varying::text, 'suspended'::character varying::text, 'stopped'::character varying::text])", name: "employee_loans_status_check"
    t.check_constraint "tracking_mode::text = 'balance_tracked'::text AND original_amount IS NOT NULL AND original_amount > 0::numeric AND opening_balance IS NOT NULL AND opening_balance > 0::numeric AND current_balance IS NOT NULL AND current_balance >= 0::numeric AND balance_as_of IS NOT NULL AND balance_source IS NOT NULL AND status::text <> 'stopped'::text OR tracking_mode::text = 'recurring_no_balance'::text AND original_amount IS NULL AND opening_balance IS NULL AND current_balance IS NULL AND balance_as_of IS NULL AND balance_source IS NULL AND principal_amount_known = false AND status::text <> 'paid_off'::text", name: "employee_loans_tracking_shape"
    t.check_constraint "tracking_mode::text = ANY (ARRAY['balance_tracked'::character varying::text, 'recurring_no_balance'::character varying::text])", name: "employee_loans_tracking_mode_check"
  end

  create_table "employee_notes", force: :cascade do |t|
    t.text "body", null: false
    t.bigint "company_id", null: false
    t.datetime "created_at", null: false
    t.bigint "created_by_id", null: false
    t.bigint "employee_id", null: false
    t.datetime "hidden_at"
    t.bigint "hidden_by_id"
    t.text "hidden_reason"
    t.datetime "updated_at", null: false
    t.index ["company_id", "employee_id", "created_at", "id"], name: "index_employee_notes_on_company_employee_created"
    t.index ["created_by_id"], name: "index_employee_notes_on_created_by_id"
    t.index ["employee_id"], name: "index_employee_notes_on_employee_id"
    t.index ["hidden_by_id"], name: "index_employee_notes_on_hidden_by_id"
    t.check_constraint "char_length(btrim(body)) >= 1 AND char_length(body) <= 2000", name: "employee_notes_body_length"
    t.check_constraint "hidden_at IS NULL AND hidden_by_id IS NULL AND hidden_reason IS NULL OR hidden_at IS NOT NULL AND hidden_by_id IS NOT NULL AND hidden_reason IS NOT NULL AND char_length(btrim(hidden_reason)) >= 1 AND char_length(hidden_reason) <= 500", name: "employee_notes_hidden_fields_consistent"
  end

  create_table "employee_payroll_fields", force: :cascade do |t|
    t.boolean "active", default: true, null: false
    t.decimal "amount", precision: 10, scale: 2
    t.datetime "created_at", null: false
    t.bigint "employee_id", null: false
    t.bigint "employee_loan_id"
    t.date "end_date"
    t.text "notes"
    t.bigint "payroll_field_definition_id", null: false
    t.decimal "percentage", precision: 8, scale: 4
    t.date "start_date"
    t.datetime "updated_at", null: false
    t.bigint "company_id", null: false
    t.index ["company_id", "employee_id"], name: "index_employee_payroll_fields_on_company_id_and_employee_id"
    t.index ["employee_id", "active"], name: "idx_employee_payroll_fields_employee_active"
    t.index ["employee_id", "payroll_field_definition_id"], name: "idx_employee_payroll_fields_unique", unique: true
    t.index ["employee_id"], name: "index_employee_payroll_fields_on_employee_id"
    t.index ["employee_loan_id"], name: "idx_employee_fields_unique_loan", unique: true, where: "(employee_loan_id IS NOT NULL)"
    t.index ["employee_loan_id"], name: "index_employee_payroll_fields_on_employee_loan_id"
    t.index ["payroll_field_definition_id"], name: "idx_employee_payroll_fields_definition"
  end

  create_table "employee_placeholder_emails", force: :cascade do |t|
    t.datetime "created_at", null: false
    t.string "email", null: false
    t.bigint "marked_by_id"
    t.bigint "organization_id", null: false
    t.string "reason"
    t.datetime "updated_at", null: false
    t.index ["marked_by_id"], name: "index_employee_placeholder_emails_on_marked_by_id"
    t.index ["organization_id", "email"], name: "idx_employee_placeholder_emails_org_email", unique: true
    t.index ["organization_id"], name: "index_employee_placeholder_emails_on_organization_id"
  end

  create_table "employee_readiness_overrides", force: :cascade do |t|
    t.bigint "company_id", null: false
    t.bigint "employee_id", null: false
    t.bigint "pay_period_id"
    t.date "expires_on"
    t.jsonb "missing_items_snapshot", default: [], null: false
    t.boolean "default_w4_acknowledged", default: false, null: false
    t.bigint "default_w4_election_id"
    t.text "reason", null: false
    t.bigint "granted_by_id", null: false
    t.datetime "granted_at", null: false
    t.bigint "revoked_by_id"
    t.datetime "revoked_at"
    t.text "revoke_reason"
    t.bigint "admin_override_id", null: false
    t.datetime "created_at", null: false
    t.datetime "updated_at", null: false
    t.index ["company_id", "admin_override_id"], name: "idx_employee_readiness_overrides_company_admin_override"
    t.index ["company_id", "employee_id"], name: "idx_employee_readiness_overrides_active", where: "(revoked_at IS NULL)"
    t.index ["default_w4_election_id"], name: "idx_employee_readiness_overrides_w4_election", where: "(default_w4_election_id IS NOT NULL)"
    t.index ["employee_id", "pay_period_id"], name: "idx_employee_readiness_overrides_active_period", unique: true, where: "((revoked_at IS NULL) AND (pay_period_id IS NOT NULL))"
    t.index ["granted_by_id"], name: "index_employee_readiness_overrides_on_granted_by_id"
    t.index ["revoked_by_id"], name: "index_employee_readiness_overrides_on_revoked_by_id"
    t.check_constraint "char_length(btrim(reason)) >= 10 AND char_length(btrim(reason)) <= 1000", name: "employee_readiness_overrides_reason_length_check"
    t.check_constraint "pay_period_id IS NOT NULL OR expires_on IS NOT NULL", name: "employee_readiness_overrides_scope_check"
  end

  create_table "employee_retirement_elections", force: :cascade do |t|
    t.boolean "catch_up_enabled", default: false, null: false
    t.bigint "company_id", null: false
    t.datetime "created_at", null: false
    t.bigint "created_by_id"
    t.date "effective_on", null: false
    t.boolean "eligible", default: true, null: false
    t.string "eligible_compensation", default: "gross_wages", null: false
    t.bigint "employee_id", null: false
    t.decimal "employer_match_annual_cap", precision: 14, scale: 2
    t.decimal "employer_match_deferral_cap_rate", precision: 8, scale: 6
    t.string "employer_match_destination", default: "traditional", null: false
    t.string "employer_match_mode", default: "none", null: false
    t.decimal "employer_match_period_cap", precision: 14, scale: 2
    t.decimal "employer_match_rate", precision: 8, scale: 6, default: "0.0", null: false
    t.decimal "employer_match_ytd_before_system", precision: 14, scale: 2, default: "0.0", null: false
    t.boolean "employer_roth_available", default: false, null: false
    t.string "limit_priority", default: "proportional", null: false
    t.string "limitation_year_type", default: "calendar", null: false
    t.boolean "participating", default: false, null: false
    t.decimal "plan_annual_employee_limit", precision: 14, scale: 2
    t.string "plan_name", default: "401(k)", null: false
    t.text "plan_source_reference"
    t.string "plan_type", default: "standard_401k", null: false
    t.text "reason", null: false
    t.decimal "regular_plan_deferral_limit", precision: 14, scale: 2
    t.boolean "related_plan_review_required", default: false, null: false
    t.decimal "roth_amount", precision: 14, scale: 2, default: "0.0", null: false
    t.boolean "roth_available", default: false, null: false
    t.string "roth_contribution_type", default: "percentage", null: false
    t.decimal "roth_rate", precision: 8, scale: 6, default: "0.0", null: false
    t.string "source", null: false
    t.decimal "traditional_amount", precision: 14, scale: 2, default: "0.0", null: false
    t.string "traditional_contribution_type", default: "percentage", null: false
    t.decimal "traditional_rate", precision: 8, scale: 6, default: "0.0", null: false
    t.string "true_up_policy", default: "none", null: false
    t.datetime "updated_at", null: false
    t.index ["company_id"], name: "index_employee_retirement_elections_on_company_id"
    t.index ["created_by_id"], name: "index_employee_retirement_elections_on_created_by_id"
    t.index ["employee_id", "effective_on"], name: "idx_employee_retirement_elections_effective", unique: true
    t.index ["employee_id"], name: "index_employee_retirement_elections_on_employee_id"
    t.check_constraint "(employer_match_destination::text = ANY (ARRAY['traditional'::character varying::text, 'roth'::character varying::text])) AND (true_up_policy::text = ANY (ARRAY['none'::character varying::text, 'year_to_date'::character varying::text]))", name: "retirement_elections_match_policy"
    t.check_constraint "(traditional_contribution_type::text = ANY (ARRAY['percentage'::character varying::text, 'fixed'::character varying::text])) AND (roth_contribution_type::text = ANY (ARRAY['percentage'::character varying::text, 'fixed'::character varying::text]))", name: "retirement_elections_contribution_types"
    t.check_constraint "eligible_compensation::text = ANY (ARRAY['gross_wages'::character varying::text, 'gross_excluding_tips'::character varying::text, 'base_pay'::character varying::text])", name: "retirement_elections_compensation"
    t.check_constraint "employer_match_mode::text = ANY (ARRAY['none'::character varying::text, 'compensation_percentage'::character varying::text, 'employee_deferral_percentage'::character varying::text])", name: "retirement_elections_match_mode"
    t.check_constraint "limit_priority::text = ANY (ARRAY['proportional'::character varying::text, 'traditional_first'::character varying::text, 'roth_first'::character varying::text])", name: "retirement_elections_limit_priority"
    t.check_constraint "participating = false OR eligible = true", name: "retirement_elections_participation_eligibility"
    t.check_constraint "traditional_amount >= 0::numeric AND roth_amount >= 0::numeric AND employer_match_ytd_before_system >= 0::numeric AND (plan_annual_employee_limit IS NULL OR plan_annual_employee_limit >= 0::numeric) AND (employer_match_period_cap IS NULL OR employer_match_period_cap >= 0::numeric) AND (employer_match_annual_cap IS NULL OR employer_match_annual_cap >= 0::numeric)", name: "retirement_elections_amount_ranges"
    t.check_constraint "traditional_rate >= 0::numeric AND traditional_rate <= 1::numeric AND roth_rate >= 0::numeric AND roth_rate <= 1::numeric AND employer_match_rate >= 0::numeric AND employer_match_rate <= 1::numeric AND (employer_match_deferral_cap_rate IS NULL OR employer_match_deferral_cap_rate >= 0::numeric AND employer_match_deferral_cap_rate <= 1::numeric)", name: "retirement_elections_rate_ranges"
    t.check_constraint "true_up_policy::text <> 'year_to_date'::text OR employer_match_mode::text <> 'compensation_percentage'::text OR eligible_compensation::text = 'gross_wages'::text", name: "retirement_elections_true_up_compensation"
  end

  create_table "employee_retirement_year_inputs", force: :cascade do |t|
    t.bigint "company_id", null: false
    t.datetime "created_at", null: false
    t.bigint "created_by_id"
    t.decimal "eligible_compensation_before_system", precision: 14, scale: 2, default: "0.0", null: false
    t.bigint "employee_id", null: false
    t.decimal "employer_additions_before_system", precision: 14, scale: 2, default: "0.0", null: false
    t.decimal "external_roth_deferrals", precision: 14, scale: 2, default: "0.0", null: false
    t.decimal "external_traditional_deferrals", precision: 14, scale: 2, default: "0.0", null: false
    t.jsonb "historical_retirement_review", default: {}, null: false
    t.decimal "non_roth_after_tax_before_system", precision: 14, scale: 2, default: "0.0", null: false
    t.boolean "opening_balances_verified", default: false, null: false
    t.decimal "prior_year_fica_wages", precision: 14, scale: 2
    t.text "prior_year_wage_source"
    t.string "prior_year_wage_status", default: "unknown", null: false
    t.text "reason", null: false
    t.text "source_reference", null: false
    t.integer "tax_year", null: false
    t.datetime "updated_at", null: false
    t.index ["company_id"], name: "index_employee_retirement_year_inputs_on_company_id"
    t.index ["created_by_id"], name: "index_employee_retirement_year_inputs_on_created_by_id"
    t.index ["employee_id", "tax_year", "created_at"], name: "idx_retirement_year_inputs_latest"
    t.index ["employee_id"], name: "index_employee_retirement_year_inputs_on_employee_id"
    t.check_constraint "external_traditional_deferrals >= 0::numeric AND external_roth_deferrals >= 0::numeric AND eligible_compensation_before_system >= 0::numeric AND employer_additions_before_system >= 0::numeric AND non_roth_after_tax_before_system >= 0::numeric AND (prior_year_fica_wages IS NULL OR prior_year_fica_wages >= 0::numeric)", name: "retirement_year_input_amounts"
    t.check_constraint "jsonb_typeof(historical_retirement_review) = 'object'::text", name: "retirement_year_inputs_review_object"
    t.check_constraint "opening_balances_verified OR eligible_compensation_before_system = 0::numeric AND employer_additions_before_system = 0::numeric AND non_roth_after_tax_before_system = 0::numeric", name: "retirement_year_input_opening_evidence"
    t.check_constraint "prior_year_wage_status::text = 'unknown'::text AND prior_year_fica_wages IS NULL OR prior_year_wage_status::text <> 'unknown'::text AND prior_year_fica_wages IS NOT NULL AND prior_year_wage_source IS NOT NULL AND btrim(prior_year_wage_source) <> ''::text AND (prior_year_wage_status::text <> 'no_prior_employer_wages'::text OR prior_year_fica_wages = 0::numeric)", name: "retirement_year_input_wage_evidence"
    t.check_constraint "prior_year_wage_status::text = ANY (ARRAY['unknown'::character varying::text, 'verified'::character varying::text, 'no_prior_employer_wages'::character varying::text])", name: "retirement_year_input_wage_status"
    t.check_constraint "tax_year >= 2000 AND tax_year <= 2200", name: "retirement_year_input_year"
  end

  create_table "employee_signed_form_upload_scans", force: :cascade do |t|
    t.bigint "company_id", null: false
    t.bigint "employee_signed_form_upload_id", null: false
    t.string "scan_status", default: "pending", null: false
    t.datetime "created_at", null: false
    t.datetime "updated_at", null: false
    t.index ["company_id"], name: "index_employee_signed_form_upload_scans_on_company_id"
    t.index ["employee_signed_form_upload_id"], name: "idx_signed_form_upload_scans_upload", unique: true
    t.index ["scan_status", "updated_at"], name: "idx_signed_form_upload_scans_status_updated"
    t.check_constraint "scan_status::text = ANY (ARRAY['not_scanned'::character varying::text, 'pending'::character varying::text, 'clean'::character varying::text, 'infected'::character varying::text, 'error'::character varying::text])", name: "signed_form_upload_scans_scan_status_check"
  end

  create_table "employee_signed_form_uploads", force: :cascade do |t|
    t.bigint "company_id", null: false
    t.bigint "employee_id", null: false
    t.string "form_kind", null: false
    t.bigint "employee_w4_election_id"
    t.bigint "employee_i9_record_id"
    t.bigint "replaces_upload_id"
    t.bigint "uploaded_by_id", null: false
    t.date "received_on", null: false
    t.integer "form_year"
    t.datetime "legibility_confirmed_at", null: false
    t.string "original_filename", null: false
    t.string "content_type", null: false
    t.bigint "byte_size", null: false
    t.string "sha256", null: false
    t.string "storage_key", null: false
    t.string "scan_status", default: "not_scanned", null: false
    t.text "notes"
    t.datetime "created_at", null: false
    t.datetime "updated_at", null: false
    t.bigint "employee_change_request_id"
    t.boolean "linked_to_legacy_source"
    t.index ["company_id", "employee_i9_record_id", "sha256"], name: "idx_signed_form_uploads_i9_unique_sha256", unique: true, where: "(employee_i9_record_id IS NOT NULL)"
    t.index ["company_id", "employee_i9_record_id"], name: "idx_signed_form_uploads_i9_record", where: "(employee_i9_record_id IS NOT NULL)"
    t.index ["company_id", "employee_id", "form_kind", "created_at"], name: "idx_signed_form_uploads_employee_form_created"
    t.index ["company_id", "employee_id", "sha256"], name: "idx_signed_form_uploads_w9_unique_sha256", unique: true, where: "((form_kind)::text = 'w9'::text)"
    t.index ["company_id", "employee_w4_election_id", "sha256"], name: "idx_signed_form_uploads_w4_unique_sha256", unique: true, where: "(employee_w4_election_id IS NOT NULL)"
    t.index ["company_id", "employee_w4_election_id"], name: "idx_signed_form_uploads_w4_election", where: "(employee_w4_election_id IS NOT NULL)"
    t.index ["employee_change_request_id", "sha256"], name: "idx_signed_form_uploads_request_unique_sha256", unique: true, where: "(employee_change_request_id IS NOT NULL)"
    t.index ["id", "company_id", "employee_id", "form_kind"], name: "idx_signed_form_uploads_same_worker_kind_key", unique: true
    t.index ["id", "company_id", "employee_id"], name: "idx_signed_form_uploads_same_worker_key", unique: true
    t.index ["id", "company_id"], name: "idx_signed_form_uploads_tenant_key", unique: true
    t.index ["replaces_upload_id"], name: "index_employee_signed_form_uploads_on_replaces_upload_id", where: "(replaces_upload_id IS NOT NULL)"
    t.index ["storage_key"], name: "index_employee_signed_form_uploads_on_storage_key", unique: true
    t.index ["uploaded_by_id"], name: "index_employee_signed_form_uploads_on_uploaded_by_id"
    t.check_constraint "byte_size > 0 AND byte_size <= 10485760", name: "signed_form_uploads_byte_size_check"
    t.check_constraint "content_type::text = ANY (ARRAY['application/pdf'::character varying::text, 'image/png'::character varying::text, 'image/jpeg'::character varying::text, 'image/webp'::character varying::text])", name: "signed_form_uploads_content_type_check"
    t.check_constraint "form_kind::text = 'w4'::text AND num_nonnulls(employee_w4_election_id, employee_change_request_id) = 1 AND employee_i9_record_id IS NULL OR form_kind::text = 'i9'::text AND employee_i9_record_id IS NOT NULL AND num_nonnulls(employee_w4_election_id, employee_change_request_id) = 0 OR form_kind::text = 'w9'::text AND num_nonnulls(employee_w4_election_id, employee_change_request_id, employee_i9_record_id) = 0", name: "signed_form_uploads_target_check"
    t.check_constraint "form_kind::text = ANY (ARRAY['w4'::character varying::text, 'w9'::character varying::text, 'i9'::character varying::text])", name: "signed_form_uploads_form_kind_check"
    t.check_constraint "form_year IS NULL OR form_kind::text = 'w4'::text AND form_year >= 1987", name: "signed_form_uploads_form_year_check"
    t.check_constraint "notes IS NULL OR char_length(notes) <= 500", name: "signed_form_uploads_notes_length_check"
    t.check_constraint "replaces_upload_id IS NULL OR replaces_upload_id <> id", name: "signed_form_uploads_replaces_distinct_check"
    t.check_constraint "scan_status::text = ANY (ARRAY['not_scanned'::character varying::text, 'pending'::character varying::text, 'clean'::character varying::text, 'infected'::character varying::text, 'error'::character varying::text])", name: "signed_form_uploads_scan_status_check"
    t.check_constraint "sha256::text ~ '^[0-9a-f]{64}$'::text", name: "signed_form_uploads_sha256_check"
    t.check_constraint "storage_key::text !~ '://'::text", name: "signed_form_uploads_storage_key_not_url_check"
  end

  add_check_constraint "employee_signed_form_uploads", "form_kind::text <> 'w4'::text OR linked_to_legacy_source IS NOT NULL", name: "signed_form_uploads_w4_legacy_flag_check", validate: false

  create_table "employee_status_events", force: :cascade do |t|
    t.bigint "actor_id"
    t.bigint "company_id", null: false
    t.datetime "created_at", null: false
    t.date "effective_date", null: false
    t.bigint "employee_id", null: false
    t.string "event_type", null: false
    t.text "internal_notes"
    t.date "last_worked_on"
    t.string "previous_status", null: false
    t.string "reason_category"
    t.string "resulting_status", null: false
    t.string "source", default: "operator", null: false
    t.datetime "updated_at", null: false
    t.index ["actor_id"], name: "index_employee_status_events_on_actor_id"
    t.index ["company_id"], name: "index_employee_status_events_on_company_id"
    t.index ["employee_id", "effective_date", "id"], name: "idx_employee_status_events_timeline"
    t.index ["employee_id"], name: "index_employee_status_events_on_employee_id"
    t.index ["id", "company_id"], name: "idx_employee_status_events_tenant_key", unique: true
    t.index ["id", "employee_id", "company_id"], name: "idx_employee_status_events_id_employee_company", unique: true
    t.check_constraint "event_type::text = ANY (ARRAY['terminated'::character varying::text, 'reactivated'::character varying::text, 'deactivated'::character varying::text])", name: "employee_status_events_type_check"
    t.check_constraint "last_worked_on IS NULL OR last_worked_on <= effective_date", name: "employee_status_events_last_worked_check"
    t.check_constraint "previous_status::text = ANY (ARRAY['active'::character varying::text, 'inactive'::character varying::text, 'terminated'::character varying::text])", name: "employee_status_events_previous_status_check"
    t.check_constraint "resulting_status::text = ANY (ARRAY['active'::character varying::text, 'inactive'::character varying::text, 'terminated'::character varying::text])", name: "employee_status_events_resulting_status_check"
    t.check_constraint "source::text = ANY (ARRAY['operator'::character varying::text, 'production_migration'::character varying::text, 'client_portal'::character varying::text])", name: "employee_status_events_source_check"
  end

  create_table "employee_tax_id_history", force: :cascade do |t|
    t.bigint "company_id", null: false
    t.bigint "employee_id", null: false
    t.string "tin_type", null: false
    t.string "tin_fingerprint", null: false
    t.integer "tin_fingerprint_key_version", null: false
    t.text "tin_encrypted", null: false
    t.datetime "recorded_at", null: false
    t.string "w9_tin_key"
    t.index ["company_id", "employee_id", "tin_type", "tin_fingerprint_key_version", "tin_fingerprint"], name: "idx_employee_tax_id_history_lookup"
    t.index ["employee_id", "company_id", "w9_tin_key"], name: "idx_w9_tin_version", unique: true
    t.check_constraint "(w9_tin_key IS NULL AND tin_type::text = 'ssn'::text OR w9_tin_key IS NOT NULL AND (tin_type::text = ANY (ARRAY['ssn'::character varying::text, 'ein'::character varying::text, 'itin'::character varying::text])) AND w9_tin_key::text = ((((tin_type::text || ':'::text) || tin_fingerprint_key_version) || ':'::text) || tin_fingerprint::text)) AND tin_fingerprint::text ~ '^[0-9a-f]{64}$'::text AND tin_fingerprint_key_version > 0", name: "employee_tax_id_history_fingerprint_check"
  end

  create_table "employee_terms_versions", force: :cascade do |t|
    t.datetime "created_at", null: false
    t.string "privacy_url", limit: 500, null: false
    t.datetime "published_at", null: false
    t.string "status", limit: 20, default: "draft", null: false
    t.string "terms_url", limit: 500, null: false
    t.datetime "updated_at", null: false
    t.string "version", limit: 80, null: false
    t.string "text_digest", limit: 64
    t.index ["status", "published_at", "id"], name: "idx_employee_terms_versions_current"
    t.index ["version"], name: "idx_employee_terms_versions_version", unique: true
    t.check_constraint "status::text = ANY (ARRAY['draft'::character varying::text, 'approved'::character varying::text])", name: "employee_terms_versions_status_check"
  end

  create_table "employee_tipped_occupations", force: :cascade do |t|
    t.datetime "created_at", null: false
    t.date "effective_from", null: false
    t.date "effective_to"
    t.bigint "employee_id", null: false
    t.text "notes"
    t.string "occupation_code", limit: 3, null: false
    t.string "source"
    t.datetime "updated_at", null: false
    t.bigint "company_id", null: false
    t.index ["company_id", "employee_id"], name: "idx_on_company_id_employee_id_0a2ee4b589"
    t.index ["employee_id", "occupation_code", "effective_from"], name: "idx_employee_tipped_occupations_unique_start", unique: true
    t.index ["employee_id"], name: "index_employee_tipped_occupations_on_employee_id"
    t.check_constraint "effective_to IS NULL OR effective_to >= effective_from", name: "employee_tipped_occupation_date_order"
    t.check_constraint "occupation_code::text ~ '^[0-9]{3}$'::text", name: "employee_tipped_occupation_code_format"
  end

  create_table "employee_verification_items", force: :cascade do |t|
    t.bigint "company_id", null: false
    t.bigint "employee_id", null: false
    t.string "event_kind", null: false
    t.string "status", default: "pending_verification", null: false
    t.boolean "affects_pay", default: true, null: false
    t.date "effective_on"
    t.bigint "source_actor_id"
    t.string "source_record_type"
    t.bigint "source_record_id"
    t.jsonb "changed_fields", default: [], null: false
    t.jsonb "before_values", default: {}, null: false
    t.jsonb "after_values", default: {}, null: false
    t.jsonb "metadata", default: {}, null: false
    t.bigint "verified_by_id"
    t.datetime "verified_at"
    t.text "verification_note"
    t.boolean "fixed_by_staff", default: false, null: false
    t.bigint "returned_by_id"
    t.datetime "returned_at"
    t.text "return_note"
    t.datetime "resubmitted_at"
    t.bigint "superseded_by_id"
    t.datetime "created_at", null: false
    t.datetime "updated_at", null: false
    t.index ["company_id", "employee_id", "event_kind"], name: "idx_employee_verification_items_open_by_kind", where: "((status)::text = ANY (ARRAY[('pending_verification'::character varying)::text, ('returned_to_client'::character varying)::text]))"
    t.index ["company_id", "employee_id", "status"], name: "idx_employee_verification_items_company_employee_status"
    t.index ["company_id", "status", "created_at"], name: "idx_employee_verification_items_company_status_created"
    t.index ["id", "company_id"], name: "idx_employee_verification_items_tenant_key", unique: true
    t.index ["returned_by_id"], name: "index_employee_verification_items_on_returned_by_id"
    t.index ["source_actor_id"], name: "index_employee_verification_items_on_source_actor_id"
    t.index ["superseded_by_id"], name: "idx_employee_verification_items_superseded_by", where: "(superseded_by_id IS NOT NULL)"
    t.index ["verified_by_id"], name: "index_employee_verification_items_on_verified_by_id"
    t.check_constraint "event_kind::text = ANY (ARRAY['new_hire'::character varying::text, 'compensation_change'::character varying::text, 'w4_change'::character varying::text, 'payment_method_change'::character varying::text, 'identity_tax_change'::character varying::text, 'contractor_tax_change'::character varying::text, 'termination'::character varying::text, 'rehire'::character varying::text, 'profile_change'::character varying::text])", name: "employee_verification_items_event_kind_check"
    t.check_constraint "status::text = ANY (ARRAY['pending_verification'::character varying::text, 'returned_to_client'::character varying::text, 'verified'::character varying::text, 'superseded'::character varying::text])", name: "employee_verification_items_status_check"
    t.check_constraint "superseded_by_id IS NULL OR superseded_by_id <> id", name: "employee_verification_items_not_self_superseded_check"
  end

  create_table "employee_w4_assisted_sessions", force: :cascade do |t|
    t.bigint "company_id", null: false
    t.bigint "employee_id", null: false
    t.string "form_kind", default: "w4", null: false
    t.integer "form_year", null: false
    t.bigint "assisted_by_user_id", null: false
    t.string "assisted_by_role", null: false
    t.string "launch_grant_digest", null: false
    t.datetime "launch_grant_expires_at", null: false
    t.datetime "redemption_attempted_at"
    t.datetime "launch_grant_redeemed_at"
    t.string "session_token_digest"
    t.string "assisted_id_type", null: false
    t.datetime "assisted_id_attested_at", null: false
    t.datetime "manager_step_up_at", null: false
    t.string "manager_auth_level", null: false
    t.text "manager_clerk_session_id"
    t.string "manager_session_ref_sha256", null: false
    t.inet "device_ip_address", null: false
    t.text "device_user_agent", null: false
    t.string "status", default: "pending_handoff", null: false
    t.datetime "started_at", null: false
    t.datetime "handoff_locked_at"
    t.datetime "acknowledged_at"
    t.datetime "last_activity_at"
    t.datetime "idle_expires_at"
    t.datetime "expires_at", null: false
    t.datetime "revoked_at"
    t.datetime "ended_at"
    t.string "end_reason"
    t.jsonb "visited_steps", default: {}, null: false
    t.string "reviewed_payload_sha256"
    t.string "ssn_last4"
    t.string "ssn_fingerprint"
    t.integer "ssn_fingerprint_key_version"
    t.datetime "ssn_checked_at"
    t.datetime "created_at", null: false
    t.datetime "updated_at", null: false
    t.index ["assisted_by_user_id", "manager_session_ref_sha256"], name: "idx_w4_assisted_sessions_facilitator_fence", where: "(redemption_attempted_at IS NOT NULL)"
    t.index ["assisted_by_user_id", "redemption_attempted_at"], name: "idx_w4_assisted_sessions_facilitator_fence_at", where: "(redemption_attempted_at IS NOT NULL)"
    t.index ["assisted_by_user_id"], name: "index_employee_w4_assisted_sessions_on_assisted_by_user_id"
    t.index ["company_id", "employee_id"], name: "idx_on_company_id_employee_id_8a7690efd0"
    t.index ["company_id", "employee_id"], name: "idx_w4_assisted_sessions_one_open", unique: true, where: "((status)::text = ANY (ARRAY[('pending_handoff'::character varying)::text, ('active'::character varying)::text]))"
    t.index ["company_id", "launch_grant_digest"], name: "idx_w4_assisted_sessions_company_launch_grant", unique: true
    t.index ["company_id", "session_token_digest"], name: "idx_w4_assisted_sessions_company_session_token", unique: true, where: "(session_token_digest IS NOT NULL)"
    t.index ["id", "company_id", "employee_id"], name: "idx_w4_assisted_sessions_same_worker_key", unique: true
    t.index ["id", "company_id"], name: "index_employee_w4_assisted_sessions_on_id_and_company_id", unique: true
    t.index ["launch_grant_digest"], name: "idx_w4_assisted_sessions_open_launch_grant", unique: true, where: "((status)::text = ANY (ARRAY[('pending_handoff'::character varying)::text, ('active'::character varying)::text]))"
    t.index ["session_token_digest"], name: "idx_w4_assisted_sessions_open_session_token", unique: true, where: "((session_token_digest IS NOT NULL) AND ((status)::text = 'active'::text))"
    t.check_constraint "assisted_by_role::text = ANY (ARRAY['client_manager'::character varying::text, 'cornerstone_staff'::character varying::text])", name: "w4_assisted_session_role_check"
    t.check_constraint "assisted_id_type::text = ANY (ARRAY['guam_driver_license'::character varying::text, 'guam_id'::character varying::text, 'us_passport'::character varying::text, 'passport_card'::character varying::text, 'military_id'::character varying::text, 'permanent_resident_card'::character varying::text, 'employment_authorization_card'::character varying::text, 'compact_passport_fsm_rmi_palau'::character varying::text, 'other_government_photo_id'::character varying::text])", name: "w4_assisted_session_id_type_check"
    t.check_constraint "form_kind::text = 'w4'::text", name: "w4_assisted_session_form_kind_check"
    t.check_constraint "jsonb_typeof(visited_steps) = 'object'::text AND (num_nonnulls(ssn_last4, ssn_fingerprint, ssn_fingerprint_key_version, ssn_checked_at) = 0 OR num_nonnulls(ssn_last4, ssn_fingerprint, ssn_fingerprint_key_version, ssn_checked_at) = 4 AND ssn_last4::text ~ '^[0-9]{4}$'::text AND ssn_fingerprint::text ~ '^[0-9a-f]{64}$'::text AND ssn_fingerprint_key_version > 0)", name: "w4_assisted_session_ssn_check"
    t.check_constraint "launch_grant_digest::text ~ '^[0-9a-f]{64}$'::text AND manager_session_ref_sha256::text ~ '^[0-9a-f]{64}$'::text AND (session_token_digest IS NULL OR session_token_digest::text ~ '^[0-9a-f]{64}$'::text) AND (reviewed_payload_sha256 IS NULL OR reviewed_payload_sha256::text ~ '^[0-9a-f]{64}$'::text)", name: "w4_assisted_session_digests_check"
    t.check_constraint "manager_auth_level::text = ANY (ARRAY['second_factor'::character varying::text, 'first_factor'::character varying::text])", name: "w4_assisted_session_auth_level_check"
    t.check_constraint "status::text = 'pending_handoff'::text AND launch_grant_redeemed_at IS NULL AND session_token_digest IS NULL AND reviewed_payload_sha256 IS NULL AND handoff_locked_at IS NULL AND acknowledged_at IS NULL AND revoked_at IS NULL AND ended_at IS NULL AND end_reason IS NULL OR status::text = 'active'::text AND launch_grant_redeemed_at IS NOT NULL AND session_token_digest IS NOT NULL AND handoff_locked_at IS NOT NULL AND (acknowledged_at IS NULL OR acknowledged_at >= handoff_locked_at) AND idle_expires_at IS NOT NULL AND revoked_at IS NULL AND ended_at IS NULL AND end_reason IS NULL OR status::text = 'completed'::text AND launch_grant_redeemed_at IS NOT NULL AND session_token_digest IS NOT NULL AND reviewed_payload_sha256 IS NOT NULL AND handoff_locked_at IS NOT NULL AND acknowledged_at IS NOT NULL AND revoked_at IS NOT NULL AND ended_at IS NOT NULL AND end_reason IS NOT NULL AND end_reason::text = 'signed'::text OR (status::text = ANY (ARRAY['cancelled'::character varying::text, 'expired'::character varying::text, 'replaced'::character varying::text])) AND revoked_at IS NOT NULL AND ended_at IS NOT NULL AND end_reason IS NOT NULL AND (end_reason::text = ANY (ARRAY['cancelled'::character varying::text, 'signout_failed'::character varying::text, 'facilitator_session_not_revoked'::character varying::text, 'handoff_unacknowledged'::character varying::text, 'idle_timeout'::character varying::text, 'hard_timeout'::character varying::text, 'grant_expired'::character varying::text, 'replaced'::character varying::text]))", name: "w4_assisted_session_status_check"
  end

  create_table "employee_w4_drafts", force: :cascade do |t|
    t.bigint "company_id", null: false
    t.bigint "employee_id", null: false
    t.bigint "employee_account_link_id", null: false
    t.bigint "user_id", null: false
    t.integer "form_year", null: false
    t.jsonb "entries", default: {}, null: false
    t.string "ssn_last4"
    t.string "ssn_fingerprint"
    t.integer "ssn_fingerprint_key_version"
    t.datetime "ssn_checked_at"
    t.jsonb "visited_steps", default: {}, null: false
    t.string "confirmation_session_sha256"
    t.datetime "expires_at", null: false
    t.datetime "created_at", null: false
    t.datetime "updated_at", null: false
    t.index ["company_id", "employee_id"], name: "index_employee_w4_drafts_on_company_id_and_employee_id"
    t.index ["employee_account_link_id"], name: "index_employee_w4_drafts_on_employee_account_link_id", unique: true
    t.index ["expires_at"], name: "index_employee_w4_drafts_on_expires_at"
    t.index ["id", "company_id"], name: "index_employee_w4_drafts_on_id_and_company_id", unique: true
    t.index ["user_id"], name: "index_employee_w4_drafts_on_user_id"
    t.check_constraint "jsonb_typeof(entries) = 'object'::text AND jsonb_typeof(visited_steps) = 'object'::text AND NOT entries ?| ARRAY['ssn'::text, 'ssn_encrypted'::text, 'ssn_last4'::text, 'ssn_fingerprint'::text, 'ssn_fingerprint_key_version'::text, 'tin'::text, 'tin_encrypted'::text] AND (num_nonnulls(ssn_last4, ssn_fingerprint, ssn_fingerprint_key_version, ssn_checked_at) = 0 OR num_nonnulls(ssn_last4, ssn_fingerprint, ssn_fingerprint_key_version, ssn_checked_at) = 4 AND ssn_last4::text ~ '^[0-9]{4}$'::text AND ssn_fingerprint::text ~ '^[0-9a-f]{64}$'::text AND ssn_fingerprint_key_version > 0) AND (confirmation_session_sha256 IS NULL OR confirmation_session_sha256::text ~ '^[0-9a-f]{64}$'::text)", name: "w4_draft_masked_entries_check"
  end

  create_table "employee_w4_elections", force: :cascade do |t|
    t.decimal "additional_withholding", precision: 10, scale: 2, default: "0.0", null: false
    t.integer "allowances", default: 0, null: false
    t.bigint "company_id", null: false
    t.datetime "created_at", null: false
    t.bigint "created_by_id"
    t.date "effective_on", null: false
    t.bigint "employee_id", null: false
    t.string "filing_status", null: false
    t.text "reason", null: false
    t.string "source", null: false
    t.datetime "updated_at", null: false
    t.decimal "w4_dependent_credit", precision: 10, scale: 2, default: "0.0", null: false
    t.integer "w4_form_version", default: 2020, null: false
    t.date "w4_signed_on"
    t.string "w4_source_reference"
    t.boolean "w4_step2_multiple_jobs", default: false, null: false
    t.decimal "w4_step4a_other_income", precision: 10, scale: 2, default: "0.0", null: false
    t.decimal "w4_step4b_deductions", precision: 10, scale: 2, default: "0.0", null: false
    t.date "received_on"
    t.string "receipt_method"
    t.boolean "withholding_exempt", default: false, null: false
    t.integer "exempt_tax_year"
    t.boolean "nonresident_alien", default: false, null: false
    t.bigint "employee_w4_signature_id"
    t.bigint "employee_change_request_id"
    t.bigint "corrects_election_id"
    t.bigint "employee_withholding_letter_id"
    t.index "employee_id, date_part('year'::text, effective_on)", name: "idx_employee_w4_elections_one_lapse_per_year", unique: true, where: "((source)::text = 'system_exempt_lapse'::text)"
    t.index ["company_id", "effective_on"], name: "idx_employee_w4_elections_company_effective"
    t.index ["company_id", "employee_id", "corrects_election_id"], name: "idx_employee_w4_elections_corrects_election", where: "(corrects_election_id IS NOT NULL)"
    t.index ["company_id"], name: "index_employee_w4_elections_on_company_id"
    t.index ["created_by_id"], name: "index_employee_w4_elections_on_created_by_id"
    t.index ["employee_change_request_id"], name: "idx_w4_elections_once_per_request", unique: true, where: "(employee_change_request_id IS NOT NULL)"
    t.index ["employee_id", "effective_on", "created_at"], name: "idx_employee_w4_elections_effective"
    t.index ["employee_id"], name: "index_employee_w4_elections_on_employee_id"
    t.index ["employee_withholding_letter_id"], name: "idx_w4_elections_once_per_withholding_letter", unique: true, where: "(employee_withholding_letter_id IS NOT NULL)"
    t.index ["id", "company_id", "employee_id"], name: "idx_employee_w4_elections_same_worker_key", unique: true
    t.index ["id", "company_id"], name: "idx_employee_w4_elections_tenant_key", unique: true
    t.check_constraint "((source::text <> ALL (ARRAY['employee_esigned'::character varying::text, 'paper'::character varying::text])) OR received_on IS NOT NULL AND effective_on >= received_on) AND (received_on IS NULL OR w4_signed_on IS NULL OR received_on >= w4_signed_on)", name: "employee_w4_elections_received_on_check"
    t.check_constraint "(source::text <> ALL (ARRAY['agency_lock_in'::character varying::text, 'agency_release'::character varying::text, 'system_exempt_lapse'::character varying::text])) OR w4_signed_on IS NULL", name: "employee_w4_elections_unsigned_sources_check"
    t.check_constraint "(source::text = ANY (ARRAY['agency_lock_in'::character varying::text, 'agency_release'::character varying::text])) = (employee_withholding_letter_id IS NOT NULL)", name: "w4_elections_agency_evidence"
    t.check_constraint "NOT nonresident_alien OR NOT withholding_exempt AND (filing_status::text = ANY (ARRAY['single'::character varying::text, 'married_separate'::character varying::text]))", name: "employee_w4_elections_nonresident_alien_check"
    t.check_constraint "NOT withholding_exempt OR filing_status::text = 'single'::text AND NOT w4_step2_multiple_jobs AND w4_dependent_credit = 0::numeric AND w4_step4a_other_income = 0::numeric AND w4_step4b_deductions = 0::numeric AND additional_withholding = 0::numeric AND exempt_tax_year IS NOT NULL AND NOT nonresident_alien", name: "employee_w4_elections_exempt_check"
    t.check_constraint "corrects_election_id IS NULL OR corrects_election_id <> id", name: "employee_w4_elections_corrects_distinct_check"
    t.check_constraint "exempt_tax_year IS NULL OR withholding_exempt AND exempt_tax_year >= 2020", name: "employee_w4_elections_exempt_year_check"
    t.check_constraint "filing_status::text = ANY (ARRAY['single'::character varying::text, 'married'::character varying::text, 'married_separate'::character varying::text, 'head_of_household'::character varying::text])", name: "employee_w4_elections_filing_status_check"
    t.check_constraint "receipt_method IS NULL OR (receipt_method::text = ANY (ARRAY['employee_esign'::character varying::text, 'assisted_esign'::character varying::text, 'paper'::character varying::text, 'agency_letter'::character varying::text, 'system'::character varying::text]))", name: "employee_w4_elections_receipt_method_check"
    t.check_constraint "source::text <> 'employee_esigned'::text OR employee_w4_signature_id IS NOT NULL", name: "w4_elections_signature_required"
    t.check_constraint "source::text = ANY (ARRAY['staff'::character varying::text, 'client_approved'::character varying::text, 'client_direct'::character varying::text, 'employee_creation'::character varying::text, 'legacy_profile'::character varying::text, 'quickbooks_history'::character varying::text, 'default_withholding'::character varying::text, 'employee_esigned'::character varying::text, 'paper'::character varying::text, 'agency_lock_in'::character varying::text, 'agency_release'::character varying::text, 'system_exempt_lapse'::character varying::text])", name: "employee_w4_elections_source_check"
  end

  create_table "employee_w4_signatures", force: :cascade do |t|
    t.bigint "company_id", null: false
    t.bigint "employee_id", null: false
    t.bigint "employee_account_link_id"
    t.bigint "user_id"
    t.integer "form_year", null: false
    t.string "form_template_sha256", null: false
    t.bigint "ceremony_version_id", null: false
    t.string "ceremony_digest", null: false
    t.jsonb "payload", null: false
    t.string "payload_sha256", null: false
    t.boolean "ssn_matched_record", null: false
    t.string "typed_name", null: false
    t.datetime "signed_at", null: false
    t.date "received_on", null: false
    t.inet "ip_address", null: false
    t.text "user_agent", null: false
    t.string "session_ref_sha256", null: false
    t.datetime "second_factor_verified_at"
    t.string "auth_level", default: "second_factor", null: false
    t.jsonb "visited_steps", null: false
    t.string "pdf_storage_key", null: false
    t.string "pdf_sha256", null: false
    t.string "renderer_version", null: false
    t.datetime "created_at", null: false
    t.string "signing_mode", default: "self_service", null: false
    t.bigint "assisted_session_id"
    t.bigint "assisted_by_user_id"
    t.string "assisted_by_role"
    t.string "assisted_id_type"
    t.datetime "assisted_id_attested_at"
    t.datetime "assisted_handoff_at"
    t.index ["assisted_by_user_id"], name: "index_employee_w4_signatures_on_assisted_by_user_id"
    t.index ["assisted_session_id"], name: "idx_w4_signatures_assisted_session", unique: true, where: "(assisted_session_id IS NOT NULL)"
    t.index ["company_id", "employee_id"], name: "index_employee_w4_signatures_on_company_id_and_employee_id"
    t.index ["employee_account_link_id"], name: "index_employee_w4_signatures_on_employee_account_link_id"
    t.index ["id", "company_id", "employee_id"], name: "idx_w4_signatures_same_worker_key", unique: true
    t.index ["id", "company_id"], name: "index_employee_w4_signatures_on_id_and_company_id", unique: true
    t.index ["pdf_storage_key"], name: "index_employee_w4_signatures_on_pdf_storage_key", unique: true
    t.index ["user_id"], name: "index_employee_w4_signatures_on_user_id"
    t.check_constraint "form_template_sha256::text ~ '^[0-9a-f]{64}$'::text AND payload_sha256::text ~ '^[0-9a-f]{64}$'::text AND pdf_sha256::text ~ '^[0-9a-f]{64}$'::text AND session_ref_sha256::text ~ '^[0-9a-f]{64}$'::text", name: "w4_signature_digests_check"
    t.check_constraint "jsonb_typeof(payload) = 'object'::text AND payload ?& ARRAY['ssn_last4'::text, 'ssn_fingerprint'::text, 'ssn_fingerprint_key_version'::text] AND COALESCE(payload ->> 'ssn_last4'::text, ''::text) ~ '^[0-9]{4}$'::text AND COALESCE(payload ->> 'ssn_fingerprint'::text, ''::text) ~ '^[0-9a-f]{64}$'::text AND COALESCE(payload ->> 'ssn_fingerprint_key_version'::text, ''::text) ~ '^[1-9][0-9]*$'::text AND NOT payload ?| ARRAY['ssn'::text, 'ssn_encrypted'::text, 'tin'::text, 'tin_encrypted'::text]", name: "w4_signature_masked_payload_check"
    t.check_constraint "pdf_storage_key::text !~ '://'::text", name: "w4_signature_pdf_key_check"
    t.check_constraint "signing_mode::text = 'self_service'::text AND auth_level::text = 'second_factor'::text AND employee_account_link_id IS NOT NULL AND user_id IS NOT NULL AND second_factor_verified_at IS NOT NULL AND second_factor_verified_at <= signed_at AND assisted_session_id IS NULL AND assisted_by_user_id IS NULL AND assisted_by_role IS NULL AND assisted_id_type IS NULL AND assisted_id_attested_at IS NULL AND assisted_handoff_at IS NULL OR signing_mode::text = 'assisted_in_person'::text AND auth_level::text = 'assisted_in_person_id_check'::text AND employee_account_link_id IS NULL AND user_id IS NULL AND second_factor_verified_at IS NULL AND assisted_session_id IS NOT NULL AND assisted_by_user_id IS NOT NULL AND assisted_by_role IS NOT NULL AND (assisted_by_role::text = ANY (ARRAY['client_manager'::character varying::text, 'cornerstone_staff'::character varying::text])) AND assisted_id_type IS NOT NULL AND (assisted_id_type::text = ANY (ARRAY['guam_driver_license'::character varying::text, 'guam_id'::character varying::text, 'us_passport'::character varying::text, 'passport_card'::character varying::text, 'military_id'::character varying::text, 'permanent_resident_card'::character varying::text, 'employment_authorization_card'::character varying::text, 'compact_passport_fsm_rmi_palau'::character varying::text, 'other_government_photo_id'::character varying::text])) AND assisted_id_attested_at IS NOT NULL AND assisted_handoff_at IS NOT NULL AND assisted_id_attested_at <= assisted_handoff_at AND assisted_handoff_at <= signed_at", name: "w4_signature_auth_check"
    t.check_constraint "ssn_matched_record", name: "w4_signature_ssn_matched_check"
  end

  create_table "employee_w9_invites", force: :cascade do |t|
    t.bigint "company_id", null: false
    t.bigint "employee_id", null: false
    t.bigint "invited_by_id", null: false
    t.string "recipient_email", null: false
    t.datetime "email_binding_confirmed_at", null: false
    t.bigint "email_binding_confirmed_by_id", null: false
    t.string "token_digest", null: false
    t.string "otp_digest"
    t.datetime "otp_sent_at"
    t.datetime "otp_expires_at"
    t.integer "otp_attempts", default: 0, null: false
    t.datetime "otp_verified_at"
    t.jsonb "w9_signing_preview"
    t.string "otp_session_digest"
    t.jsonb "access_events", default: [], null: false
    t.string "status", default: "pending", null: false
    t.datetime "expires_at", null: false
    t.datetime "completed_at"
    t.datetime "revoked_at"
    t.datetime "created_at", null: false
    t.datetime "updated_at", null: false
    t.index ["company_id", "employee_id", "created_at"], name: "idx_w9_invites_employee_created"
    t.index ["email_binding_confirmed_by_id"], name: "index_employee_w9_invites_on_email_binding_confirmed_by_id"
    t.index ["id", "company_id", "employee_id"], name: "idx_w9_invites_same_worker_key", unique: true
    t.index ["id", "company_id"], name: "idx_w9_invites_tenant_key", unique: true
    t.index ["invited_by_id"], name: "index_employee_w9_invites_on_invited_by_id"
    t.index ["otp_session_digest"], name: "index_employee_w9_invites_on_otp_session_digest", unique: true, where: "(otp_session_digest IS NOT NULL)"
    t.index ["token_digest"], name: "index_employee_w9_invites_on_token_digest", unique: true
    t.check_constraint "jsonb_typeof(access_events) = 'array'::text", name: "w9_invites_access_events_check"
    t.check_constraint "otp_attempts >= 0 AND otp_attempts <= 5", name: "w9_invites_otp_attempts_check"
    t.check_constraint "otp_digest IS NULL OR otp_digest::text ~ '^[0-9a-f]{64}$'::text", name: "w9_invites_otp_digest_check"
    t.check_constraint "otp_session_digest IS NULL OR otp_session_digest::text ~ '^[0-9a-f]{64}$'::text", name: "w9_invites_session_digest_check"
    t.check_constraint "status::text = ANY (ARRAY['pending'::character varying::text, 'completed'::character varying::text, 'revoked'::character varying::text, 'expired'::character varying::text])", name: "w9_invites_status_check"
    t.check_constraint "token_digest::text ~ '^[0-9a-f]{64}$'::text", name: "w9_invites_token_digest_check"
  end

  create_table "employee_w9_review_requests", force: :cascade do |t|
    t.bigint "company_id", null: false
    t.bigint "employee_id", null: false
    t.bigint "employee_w9_submission_id", null: false
    t.string "status", default: "pending", null: false
    t.bigint "reviewed_by_id"
    t.datetime "reviewed_at"
    t.string "review_reason_code"
    t.text "review_notes"
    t.datetime "applied_at"
    t.date "tin_follow_up_due_on"
    t.datetime "created_at", null: false
    t.datetime "updated_at", null: false
    t.index ["company_id", "status", "created_at"], name: "idx_w9_review_requests_company_status"
    t.index ["employee_id"], name: "idx_w9_review_requests_one_pending", unique: true, where: "((status)::text = 'pending'::text)"
    t.index ["employee_w9_submission_id"], name: "idx_w9_review_requests_once_per_submission", unique: true
    t.index ["id", "company_id"], name: "idx_w9_review_requests_tenant_key", unique: true
    t.index ["reviewed_by_id"], name: "index_employee_w9_review_requests_on_reviewed_by_id"
    t.check_constraint "review_notes IS NULL OR char_length(review_notes) <= 500", name: "w9_review_requests_notes_length_check"
    t.check_constraint "review_reason_code IS NULL OR (review_reason_code::text = ANY (ARRAY['tin_mismatch'::character varying::text, 'incomplete_or_illegible'::character varying::text, 'foreign_payee_w8_required'::character varying::text, 'identity_doubt'::character varying::text, 'payee_says_false'::character varying::text, 'other'::character varying::text]))", name: "w9_review_requests_reason_check"
    t.check_constraint "status::text = ANY (ARRAY['pending'::character varying::text, 'applied'::character varying::text, 'applied_for_pending_tin'::character varying::text, 'rejected'::character varying::text, 'superseded'::character varying::text])", name: "w9_review_requests_status_check"
  end

  create_table "employee_w9_submissions", force: :cascade do |t|
    t.bigint "company_id", null: false
    t.bigint "employee_id", null: false
    t.string "source", null: false
    t.string "form_revision", default: "2024-03", null: false
    t.bigint "signed_form_upload_id"
    t.string "upload_form_kind"
    t.bigint "ceremony_version_id"
    t.string "ceremony_digest"
    t.bigint "invite_id"
    t.bigint "employee_account_link_id"
    t.jsonb "payload", null: false
    t.string "payload_sha256", null: false
    t.string "w9_tin_key"
    t.text "requester_text"
    t.string "typed_name"
    t.string "signer_title"
    t.datetime "signed_at"
    t.date "received_on", null: false
    t.inet "ip_address"
    t.text "user_agent"
    t.string "session_ref_sha256"
    t.string "auth_method"
    t.datetime "verified_at"
    t.jsonb "access_events", default: [], null: false
    t.string "pdf_storage_key"
    t.string "pdf_sha256"
    t.string "renderer_version"
    t.datetime "created_at", null: false
    t.index ["company_id", "employee_id", "created_at"], name: "idx_w9_submissions_employee_created"
    t.index ["id", "company_id", "employee_id"], name: "idx_w9_submissions_same_worker_key", unique: true
    t.index ["id", "company_id"], name: "idx_w9_submissions_tenant_key", unique: true
    t.index ["invite_id"], name: "idx_w9_submissions_once_per_invite", unique: true, where: "(invite_id IS NOT NULL)"
    t.index ["pdf_storage_key"], name: "index_employee_w9_submissions_on_pdf_storage_key", unique: true, where: "(pdf_storage_key IS NOT NULL)"
    t.index ["signed_form_upload_id"], name: "idx_w9_submissions_once_per_upload", unique: true, where: "(signed_form_upload_id IS NOT NULL)"
    t.check_constraint "auth_method IS NULL OR (auth_method::text = ANY (ARRAY['invite_email_otp'::character varying::text, 'portal_step_up'::character varying::text]))", name: "w9_submissions_auth_method_check"
    t.check_constraint "jsonb_typeof(access_events) = 'array'::text", name: "w9_submissions_access_events_check"
    t.check_constraint "jsonb_typeof(payload) = 'object'::text AND NOT payload ?| ARRAY['ssn'::text, 'ssn_encrypted'::text, 'ein'::text, 'itin'::text, 'tin'::text, 'tin_encrypted'::text, 'raw_tin'::text]", name: "w9_submissions_masked_payload_check"
    t.check_constraint "payload_sha256::text ~ '^[0-9a-f]{64}$'::text", name: "w9_submissions_payload_sha256_check"
    t.check_constraint "pdf_sha256 IS NULL OR pdf_sha256::text ~ '^[0-9a-f]{64}$'::text", name: "w9_submissions_pdf_sha256_check"
    t.check_constraint "pdf_storage_key IS NULL OR pdf_storage_key::text !~ '://'::text", name: "w9_submissions_pdf_key_check"
    t.check_constraint "session_ref_sha256 IS NULL OR session_ref_sha256::text ~ '^[0-9a-f]{64}$'::text", name: "w9_submissions_session_ref_check"
    t.check_constraint "signed_form_upload_id IS NULL AND upload_form_kind IS NULL OR signed_form_upload_id IS NOT NULL AND upload_form_kind IS NOT NULL AND upload_form_kind::text = 'w9'::text", name: "w9_submissions_upload_kind_check"
    t.check_constraint "source::text = 'paper_upload'::text AND signed_form_upload_id IS NOT NULL AND upload_form_kind IS NOT NULL AND upload_form_kind::text = 'w9'::text AND ceremony_version_id IS NULL AND ceremony_digest IS NULL AND invite_id IS NULL AND employee_account_link_id IS NULL AND w9_tin_key IS NULL AND pdf_storage_key IS NULL AND pdf_sha256 IS NULL OR source::text = 'contractor_esigned'::text AND signed_form_upload_id IS NULL AND upload_form_kind IS NULL AND ceremony_version_id IS NOT NULL AND ceremony_digest IS NOT NULL AND num_nonnulls(invite_id, employee_account_link_id) = 1 AND typed_name IS NOT NULL AND signed_at IS NOT NULL AND ip_address IS NOT NULL AND user_agent IS NOT NULL AND session_ref_sha256 IS NOT NULL AND auth_method IS NOT NULL AND verified_at IS NOT NULL AND verified_at <= signed_at AND pdf_storage_key IS NOT NULL AND pdf_sha256 IS NOT NULL AND renderer_version IS NOT NULL AND requester_text IS NOT NULL AND (payload ->> 'tin_type'::text) IS NOT NULL AND ((payload ->> 'tin_type'::text) = ANY (ARRAY['ssn'::text, 'ein'::text, 'itin'::text, 'applied_for'::text])) AND ((payload ->> 'tin_type'::text) = 'applied_for'::text AND w9_tin_key IS NULL AND (payload ->> 'tin_last4'::text) IS NULL AND (payload ->> 'tin_fingerprint'::text) IS NULL OR ((payload ->> 'tin_type'::text) = ANY (ARRAY['ssn'::text, 'ein'::text, 'itin'::text])) AND w9_tin_key IS NOT NULL AND w9_tin_key::text = concat_ws(':'::text, payload ->> 'tin_type'::text, payload ->> 'tin_fingerprint_key_version'::text, payload ->> 'tin_fingerprint'::text) AND COALESCE(payload ->> 'tin_last4'::text, ''::text) ~ '^[0-9]{4}$'::text AND COALESCE(payload ->> 'tin_fingerprint'::text, ''::text) ~ '^[0-9a-f]{64}$'::text AND COALESCE(payload ->> 'tin_fingerprint_key_version'::text, ''::text) ~ '^[1-9][0-9]*$'::text)", name: "w9_submissions_source_fields_check"
    t.check_constraint "source::text = ANY (ARRAY['contractor_esigned'::character varying::text, 'paper_upload'::character varying::text])", name: "w9_submissions_source_check"
  end

  create_table "employee_wage_rate_versions", force: :cascade do |t|
    t.bigint "company_id", null: false
    t.bigint "employee_id", null: false
    t.bigint "employee_wage_rate_id", null: false
    t.string "label", null: false
    t.decimal "rate", precision: 12, scale: 6
    t.boolean "is_primary", default: false, null: false
    t.boolean "active", default: true, null: false
    t.date "effective_on", null: false
    t.date "ends_on"
    t.text "reason", null: false
    t.string "source", null: false
    t.boolean "historical_correction", default: false, null: false
    t.bigint "created_by_id"
    t.datetime "created_at", null: false
    t.datetime "updated_at", null: false
    t.index ["company_id", "effective_on"], name: "idx_employee_wage_rate_versions_company_effective"
    t.index ["company_id"], name: "index_employee_wage_rate_versions_on_company_id"
    t.index ["created_by_id"], name: "index_employee_wage_rate_versions_on_created_by_id"
    t.index ["employee_id"], name: "index_employee_wage_rate_versions_on_employee_id"
    t.index ["employee_wage_rate_id", "effective_on"], name: "idx_employee_wage_rate_versions_rate_effective", unique: true
    t.index ["employee_wage_rate_id"], name: "idx_employee_wage_rate_versions_one_current", unique: true, where: "(ends_on IS NULL)"
    t.check_constraint "ends_on IS NULL OR ends_on >= effective_on", name: "employee_wage_rate_versions_ends_after_start"
    t.check_constraint "rate IS NULL OR rate >= 0::numeric", name: "employee_wage_rate_versions_rate_nonnegative"
  end

  create_table "employee_wage_rates", force: :cascade do |t|
    t.boolean "active", default: true, null: false
    t.datetime "created_at", null: false
    t.bigint "employee_id", null: false
    t.boolean "is_primary", default: false, null: false
    t.string "label", null: false
    t.decimal "rate", precision: 12, scale: 6
    t.datetime "updated_at", null: false
    t.bigint "company_id", null: false
    t.index ["company_id", "employee_id"], name: "index_employee_wage_rates_on_company_id_and_employee_id"
    t.index ["employee_id", "label"], name: "index_employee_wage_rates_on_employee_id_and_label", unique: true
    t.index ["employee_id"], name: "index_employee_wage_rates_on_employee_id"
    t.index ["id", "employee_id"], name: "idx_employee_wage_rates_id_employee", unique: true
  end

  create_table "employee_withholding_letters", force: :cascade do |t|
    t.bigint "company_id", null: false
    t.bigint "employee_id", null: false
    t.bigint "recorded_by_id", null: false
    t.string "agency", null: false
    t.string "letter_type", null: false
    t.date "letter_date", null: false
    t.date "received_on", null: false
    t.date "begin_on"
    t.date "effective_on", null: false
    t.string "filing_status"
    t.jsonb "adjustments"
    t.string "outcome", null: false
    t.string "reference", limit: 60, null: false
    t.jsonb "comparison_grid"
    t.bigint "corrects_letter_id"
    t.datetime "created_at", null: false
    t.index ["company_id", "employee_id", "effective_on"], name: "idx_withholding_letters_timeline"
    t.index ["corrects_letter_id"], name: "index_employee_withholding_letters_on_corrects_letter_id", unique: true
    t.index ["id", "company_id", "employee_id", "letter_type"], name: "idx_withholding_letters_same_kind", unique: true
    t.index ["id", "company_id", "employee_id"], name: "idx_withholding_letters_same_worker", unique: true
    t.index ["id", "company_id"], name: "index_employee_withholding_letters_on_id_and_company_id", unique: true
    t.index ["recorded_by_id"], name: "index_employee_withholding_letters_on_recorded_by_id"
    t.check_constraint "(agency::text = ANY (ARRAY['irs'::character varying::text, 'drt'::character varying::text])) AND (letter_type::text = ANY (ARRAY['lock_in'::character varying::text, 'modification'::character varying::text, 'release'::character varying::text]))", name: "withholding_letter_kind"
    t.check_constraint "(letter_type::text = 'release'::text AND filing_status IS NULL AND adjustments IS NULL OR letter_type::text <> 'release'::text AND filing_status IS NOT NULL AND (filing_status::text = ANY (ARRAY['single'::character varying::text, 'married'::character varying::text, 'married_separate'::character varying::text, 'head_of_household'::character varying::text])) AND adjustments IS NOT NULL AND jsonb_typeof(adjustments) = 'object'::text) AND (outcome::text = 'election_appended'::text OR outcome::text = 'current_w4_kept'::text AND letter_type::text = 'lock_in'::text) AND corrects_letter_id IS DISTINCT FROM id", name: "withholding_letter_election_shape"
    t.check_constraint "received_on >= letter_date AND effective_on >= letter_date AND (begin_on IS NULL AND letter_type::text = 'modification'::text OR begin_on IS NOT NULL AND begin_on = effective_on)", name: "withholding_letter_dates"
    t.check_constraint "reference::text ~ '^[A-Za-z0-9][A-Za-z0-9 ./_-]{0,59}$'::text AND regexp_replace(reference::text, '[^0-9]'::text, ''::text, 'g'::text) !~ '[0-9]{9}'::text", name: "withholding_letter_reference"
  end

  create_table "employee_work_profiles", force: :cascade do |t|
    t.bigint "company_id", null: false
    t.string "confirmation_status", default: "needs_confirmation", null: false
    t.datetime "confirmed_at"
    t.bigint "confirmed_by_id"
    t.datetime "created_at", null: false
    t.jsonb "daily_schedule", default: {}, null: false
    t.date "effective_on", null: false
    t.bigint "employee_id", null: false
    t.date "ends_on"
    t.string "exemption_category"
    t.text "exemption_reason"
    t.string "mixed_rate_pay_basis"
    t.text "notes"
    t.string "overtime_status", default: "needs_review", null: false
    t.string "pay_basis", null: false
    t.text "salary_coverage_reason"
    t.decimal "salary_covers_weekly_hours", precision: 6, scale: 2
    t.string "source", default: "operator_confirmed", null: false
    t.decimal "standard_weekly_hours", precision: 6, scale: 2
    t.string "timekeeping_mode", default: "manual", null: false
    t.datetime "updated_at", null: false
    t.index ["company_id"], name: "index_employee_work_profiles_on_company_id"
    t.index ["confirmed_by_id"], name: "index_employee_work_profiles_on_confirmed_by_id"
    t.index ["employee_id", "effective_on"], name: "idx_employee_work_profiles_effective", unique: true
    t.index ["employee_id"], name: "idx_employee_work_profiles_one_current", unique: true, where: "(ends_on IS NULL)"
    t.index ["employee_id"], name: "index_employee_work_profiles_on_employee_id"
    t.check_constraint "confirmation_status::text = ANY (ARRAY['confirmed'::character varying::text, 'needs_confirmation'::character varying::text])", name: "employee_work_profiles_confirmation_check"
    t.check_constraint "ends_on IS NULL OR ends_on >= effective_on", name: "employee_work_profiles_dates_check"
    t.check_constraint "mixed_rate_pay_basis IS NULL OR mixed_rate_pay_basis::text = 'weighted_average_778_115'::text", name: "employee_work_profiles_mixed_rate_pay_basis_check"
    t.check_constraint "overtime_status::text = ANY (ARRAY['exempt'::character varying::text, 'nonexempt'::character varying::text, 'needs_review'::character varying::text])", name: "employee_work_profiles_overtime_status_check"
    t.check_constraint "pay_basis::text <> 'salary'::text OR overtime_status::text <> 'nonexempt'::text OR salary_covers_weekly_hours IS NOT NULL AND salary_coverage_reason IS NOT NULL", name: "employee_work_profiles_nonexempt_basis_check"
    t.check_constraint "pay_basis::text = ANY (ARRAY['hourly'::character varying::text, 'salary'::character varying::text, 'contractor'::character varying::text])", name: "employee_work_profiles_pay_basis_check"
    t.check_constraint "salary_covers_weekly_hours IS NULL OR salary_covers_weekly_hours >= 40::numeric AND salary_covers_weekly_hours <= 168::numeric", name: "employee_work_profiles_salary_coverage_check"
    t.check_constraint "source::text = ANY (ARRAY['operator_confirmed'::character varying::text, 'production_migration'::character varying::text, 'imported'::character varying::text, 'legacy_system_default'::character varying::text])", name: "employee_work_profiles_source_check"
    t.check_constraint "standard_weekly_hours IS NULL OR standard_weekly_hours > 0::numeric AND standard_weekly_hours <= 168::numeric", name: "employee_work_profiles_weekly_hours_check"
    t.check_constraint "timekeeping_mode::text = ANY (ARRAY['imported'::character varying::text, 'manual'::character varying::text, 'schedule_with_exceptions'::character varying::text])", name: "employee_work_profiles_mode_check"
  end

  create_table "employee_year_fica_source_reviews", force: :cascade do |t|
    t.bigint "company_id", null: false
    t.datetime "created_at", null: false
    t.bigint "created_by_id", null: false
    t.bigint "employee_id", null: false
    t.decimal "external_medicare_wage_bound", precision: 15, scale: 2, null: false
    t.decimal "external_ss_wage_bound", precision: 15, scale: 2, null: false
    t.string "review_reference", null: false
    t.integer "tax_year", null: false
    t.date "through_pay_date", null: false
    t.datetime "updated_at", null: false
    t.index ["company_id"], name: "index_employee_year_fica_source_reviews_on_company_id"
    t.index ["created_by_id"], name: "index_employee_year_fica_source_reviews_on_created_by_id"
    t.index ["employee_id", "tax_year", "id"], name: "idx_fica_source_reviews_employee_year"
    t.index ["employee_id"], name: "index_employee_year_fica_source_reviews_on_employee_id"
    t.check_constraint "external_ss_wage_bound >= 0::numeric AND external_medicare_wage_bound >= external_ss_wage_bound AND external_medicare_wage_bound < 'Infinity'::numeric", name: "fica_source_review_bounds"
  end

  create_table "employee_ytd_totals", force: :cascade do |t|
    t.decimal "bonus", precision: 14, scale: 2, default: "0.0"
    t.datetime "created_at", null: false
    t.bigint "employee_id", null: false
    t.decimal "gross_pay", precision: 14, scale: 2, default: "0.0"
    t.decimal "insurance", precision: 14, scale: 2, default: "0.0"
    t.decimal "loans", precision: 14, scale: 2, default: "0.0"
    t.decimal "medicare_tax", precision: 14, scale: 2, default: "0.0"
    t.decimal "net_pay", precision: 14, scale: 2, default: "0.0"
    t.decimal "overtime_pay", precision: 14, scale: 2, default: "0.0"
    t.decimal "retirement", precision: 14, scale: 2, default: "0.0"
    t.decimal "roth_retirement", precision: 14, scale: 2, default: "0.0"
    t.decimal "social_security_tax", precision: 14, scale: 2, default: "0.0"
    t.decimal "tips", precision: 14, scale: 2, default: "0.0"
    t.decimal "tips_paid_out", precision: 14, scale: 2, default: "0.0", null: false
    t.datetime "updated_at", null: false
    t.decimal "withholding_tax", precision: 14, scale: 2, default: "0.0"
    t.integer "year", null: false
    t.bigint "company_id", null: false
    t.index ["company_id", "employee_id"], name: "index_employee_ytd_totals_on_company_id_and_employee_id"
    t.index ["employee_id", "year"], name: "index_employee_ytd_totals_on_employee_id_and_year", unique: true
    t.index ["employee_id"], name: "index_employee_ytd_totals_on_employee_id"
  end

  create_table "employees", force: :cascade do |t|
    t.string "name_suffix"
    t.decimal "additional_withholding", precision: 10, scale: 2, default: "0.0"
    t.string "address_line1"
    t.string "address_line2"
    t.integer "allowances", default: 0
    t.string "bank_account_number_encrypted"
    t.string "bank_routing_number_encrypted"
    t.string "business_name"
    t.string "city"
    t.bigint "company_id", null: false
    t.jsonb "configuration_review_items", default: [], null: false
    t.string "configuration_review_status", default: "complete", null: false
    t.string "configuration_source"
    t.string "contractor_ein"
    t.string "contractor_pay_type", default: "flat_fee"
    t.string "contractor_type", default: "individual"
    t.datetime "created_at", null: false
    t.date "date_of_birth"
    t.jsonb "default_custom_earnings", default: [], null: false
    t.jsonb "default_payroll_adjustments", default: [], null: false
    t.bigint "department_id"
    t.boolean "document_readiness_required", default: false, null: false
    t.string "email"
    t.decimal "employer_retirement_match_rate", precision: 5, scale: 4, default: "0.0"
    t.decimal "employer_roth_match_rate", precision: 5, scale: 4, default: "0.0"
    t.string "employment_type", default: "hourly", null: false
    t.string "filing_status", default: "single"
    t.string "first_name", null: false
    t.date "hire_date"
    t.jsonb "intake_exception", default: {}, null: false
    t.date "intake_payroll_eligible_from"
    t.datetime "intake_payroll_confirmed_at"
    t.string "job_title"
    t.string "last_name", null: false
    t.string "middle_name"
    t.string "pay_frequency", default: "biweekly"
    t.decimal "pay_rate", precision: 18, scale: 6, null: false
    t.string "payment_delivery_method"
    t.string "phone"
    t.boolean "portal_pending_approval", default: false, null: false
    t.bigint "previous_employee_id"
    t.decimal "retirement_rate", precision: 5, scale: 4, default: "0.0"
    t.decimal "roth_retirement_rate", precision: 5, scale: 4, default: "0.0"
    t.string "salary_type", default: "annual", null: false
    t.string "ssn_encrypted"
    t.string "state"
    t.string "status", default: "active"
    t.date "termination_date"
    t.bigint "test_workspace_source_employee_id"
    t.datetime "updated_at", null: false
    t.decimal "w4_dependent_credit", precision: 10, scale: 2, default: "0.0", null: false
    t.date "w4_effective_on"
    t.integer "w4_form_version", default: 2020, null: false
    t.date "w4_signed_on"
    t.string "w4_source_reference"
    t.boolean "w4_step2_multiple_jobs", default: false, null: false
    t.decimal "w4_step4a_other_income", precision: 10, scale: 2, default: "0.0", null: false
    t.decimal "w4_step4b_deductions", precision: 10, scale: 2, default: "0.0", null: false
    t.boolean "w9_on_file", default: false, null: false
    t.string "zip"
    t.bigint "created_by_id"
    t.datetime "email_verified_at"
    t.datetime "phone_confirmed_by_employee_at"
    t.string "contact_source"
    t.bigint "company_job_role_id"
    t.string "legacy_stub_regular_wage_label"
    t.boolean "readiness_gate_enforced", default: false, null: false
    t.string "ssa_address_line1"
    t.string "ssa_address_line2"
    t.index "lower(btrim((email)::text, ' \t\n\v\f\r'::text))", name: "index_employees_on_lower_email", where: "(email IS NOT NULL)"
    t.index ["company_id", "id"], name: "idx_employees_readiness_gate_enforced", where: "(readiness_gate_enforced = true)"
    t.index ["company_id", "last_name", "first_name"], name: "index_employees_on_company_id_and_last_name_and_first_name"
    t.index ["company_id", "test_workspace_source_employee_id"], name: "idx_employees_training_source_unique", unique: true, where: "(test_workspace_source_employee_id IS NOT NULL)"
    t.index ["company_id"], name: "index_employees_on_company_id"
    t.index ["company_job_role_id"], name: "index_employees_on_company_job_role_id"
    t.index ["created_by_id"], name: "index_employees_on_created_by_id"
    t.index ["department_id"], name: "index_employees_on_department_id"
    t.index ["employment_type"], name: "index_employees_on_employment_type"
    t.index ["id", "company_id"], name: "idx_employees_document_readiness_tenant_key", unique: true
    t.index ["previous_employee_id"], name: "index_employees_on_previous_employee_id", unique: true
    t.index ["status"], name: "index_employees_on_status"
    t.index ["test_workspace_source_employee_id"], name: "idx_employees_training_source", where: "(test_workspace_source_employee_id IS NOT NULL)"
    t.check_constraint "configuration_review_status::text = ANY (ARRAY['complete'::character varying::text, 'needs_review'::character varying::text])", name: "employees_configuration_review_status_check"
    t.check_constraint "configuration_source IS NULL OR configuration_source::text = 'quickbooks_history'::text", name: "employees_configuration_source_check"
    t.check_constraint "contact_source IS NULL OR (contact_source::text = ANY (ARRAY['client'::character varying::text, 'staff'::character varying::text, 'employee'::character varying::text, 'import'::character varying::text]))", name: "employees_contact_source_check"
    t.check_constraint "jsonb_typeof(configuration_review_items) = 'array'::text", name: "employees_configuration_review_items_array"
    t.check_constraint "payment_delivery_method IS NULL OR (payment_delivery_method::text = ANY (ARRAY['paper_check'::character varying::text, 'direct_deposit'::character varying::text]))", name: "employees_payment_delivery_method_check"
    t.check_constraint "portal_pending_approval = false OR status::text = 'inactive'::text", name: "employees_portal_pending_inactive_check"
  end

  create_table "expense_artifacts", force: :cascade do |t|
    t.bigint "byte_size", null: false
    t.string "content_type", null: false
    t.datetime "created_at", null: false
    t.bigint "created_by_id"
    t.bigint "expense_id", null: false
    t.string "filename", null: false
    t.bigint "organization_id", null: false
    t.string "sha256", null: false
    t.string "storage_key", null: false
    t.datetime "updated_at", null: false
    t.string "scan_status", default: "not_scanned", null: false
    t.index ["created_by_id"], name: "index_expense_artifacts_on_created_by_id"
    t.index ["expense_id"], name: "index_expense_artifacts_on_expense_id"
    t.index ["organization_id"], name: "index_expense_artifacts_on_organization_id"
    t.index ["scan_status", "updated_at"], name: "idx_expense_artifacts_pending_scans", where: "((scan_status)::text = 'pending'::text)"
    t.index ["storage_key"], name: "index_expense_artifacts_on_storage_key", unique: true
    t.check_constraint "scan_status::text = ANY (ARRAY['not_scanned'::character varying::text, 'pending'::character varying::text, 'clean'::character varying::text, 'infected'::character varying::text, 'error'::character varying::text])", name: "expense_artifacts_scan_status_check"
  end

  create_table "expense_payments", force: :cascade do |t|
    t.decimal "amount", precision: 12, scale: 2, null: false
    t.datetime "created_at", null: false
    t.bigint "expense_id", null: false
    t.text "notes"
    t.bigint "organization_id", null: false
    t.date "paid_on", null: false
    t.string "payment_method", null: false
    t.bigint "recorded_by_id"
    t.string "reference_number"
    t.text "reversal_reason"
    t.datetime "reversed_at"
    t.bigint "reversed_by_id"
    t.datetime "updated_at", null: false
    t.index ["expense_id", "reversed_at"], name: "index_expense_payments_on_expense_id_and_reversed_at"
    t.index ["expense_id"], name: "index_expense_payments_on_expense_id"
    t.index ["organization_id"], name: "index_expense_payments_on_organization_id"
    t.index ["recorded_by_id"], name: "index_expense_payments_on_recorded_by_id"
    t.index ["reversed_by_id"], name: "index_expense_payments_on_reversed_by_id"
    t.check_constraint "amount > 0::numeric", name: "check_expense_payment_positive"
    t.check_constraint "payment_method::text = ANY (ARRAY['cash'::character varying::text, 'check'::character varying::text, 'ach'::character varying::text, 'card'::character varying::text, 'wire'::character varying::text, 'other'::character varying::text])", name: "check_expense_payment_method"
    t.check_constraint "reversed_at IS NULL AND reversed_by_id IS NULL AND reversal_reason IS NULL OR reversed_at IS NOT NULL AND reversal_reason IS NOT NULL", name: "check_expense_payment_reversal_fields"
  end

  create_table "expense_vendors", force: :cascade do |t|
    t.boolean "active", default: true, null: false
    t.datetime "created_at", null: false
    t.string "email"
    t.bigint "finance_book_id", null: false
    t.string "name", null: false
    t.text "notes"
    t.bigint "organization_id", null: false
    t.datetime "updated_at", null: false
    t.index ["finance_book_id", "name"], name: "index_expense_vendors_on_finance_book_id_and_name", unique: true
    t.index ["finance_book_id"], name: "index_expense_vendors_on_finance_book_id"
    t.index ["id", "finance_book_id"], name: "index_expense_vendors_on_id_and_finance_book_id", unique: true
    t.index ["organization_id"], name: "index_expense_vendors_on_organization_id"
  end

  create_table "expenses", force: :cascade do |t|
    t.string "category", null: false
    t.datetime "created_at", null: false
    t.bigint "created_by_id"
    t.string "currency", default: "USD", null: false
    t.text "description", null: false
    t.date "due_on"
    t.date "expense_on", null: false
    t.bigint "expense_vendor_id", null: false
    t.bigint "finance_book_id", null: false
    t.bigint "organization_id", null: false
    t.boolean "payment_included_at_creation", default: false, null: false
    t.string "reference_number"
    t.string "source_key"
    t.decimal "total_amount", precision: 12, scale: 2, null: false
    t.datetime "updated_at", null: false
    t.bigint "updated_by_id"
    t.text "void_reason"
    t.datetime "voided_at"
    t.index ["created_by_id"], name: "index_expenses_on_created_by_id"
    t.index ["expense_vendor_id"], name: "index_expenses_on_expense_vendor_id"
    t.index ["finance_book_id", "source_key"], name: "index_expenses_on_book_and_source_key", unique: true, where: "(source_key IS NOT NULL)"
    t.index ["finance_book_id"], name: "index_expenses_on_finance_book_id"
    t.index ["organization_id", "due_on"], name: "index_expenses_on_organization_id_and_due_on"
    t.index ["organization_id", "expense_on"], name: "index_expenses_on_organization_id_and_expense_on"
    t.index ["organization_id"], name: "index_expenses_on_organization_id"
    t.index ["updated_by_id"], name: "index_expenses_on_updated_by_id"
    t.check_constraint "currency::text ~ '^[A-Z]{3}$'::text", name: "check_expense_currency"
    t.check_constraint "total_amount > 0::numeric", name: "check_expense_total_positive"
  end

  create_table "federal_deposit_schedule_determinations", force: :cascade do |t|
    t.bigint "company_id", null: false
    t.integer "tax_year", null: false
    t.string "basis", null: false
    t.jsonb "lookback_quarters", default: {}, null: false
    t.decimal "form_944_line9", precision: 12, scale: 2
    t.text "basis_source"
    t.date "employer_started_on"
    t.string "schedule"
    t.date "next_day_trigger_on"
    t.text "next_day_trigger_source"
    t.date "prior_year_trigger_on"
    t.boolean "prior_year_no_trigger", default: false, null: false
    t.text "prior_year_trigger_source"
    t.bigint "last_edited_by_id"
    t.jsonb "confirmation_history", default: [], null: false
    t.integer "lock_version", default: 0, null: false
    t.jsonb "prior_quarter_overrides", default: {}, null: false
    t.bigint "reviewed_by_id"
    t.datetime "reviewed_at"
    t.datetime "created_at", null: false
    t.datetime "updated_at", null: false
    t.index ["company_id", "id"], name: "idx_federal_deposit_determinations_company_id", unique: true
    t.index ["company_id", "tax_year"], name: "idx_federal_deposit_determinations_company_year", unique: true
    t.index ["last_edited_by_id"], name: "idx_on_last_edited_by_id_3608f87a4b"
    t.index ["reviewed_by_id"], name: "idx_on_reviewed_by_id_d2e61a9743"
    t.check_constraint "basis::text = ANY (ARRAY['filed_941'::character varying::text, 'form_944'::character varying::text, 'new_employer'::character varying::text])", name: "federal_deposit_determinations_basis_check"
    t.check_constraint "schedule::text = ANY (ARRAY['monthly'::character varying::text, 'semiweekly'::character varying::text])", name: "federal_deposit_determinations_schedule_check"
  end

  create_table "federal_deposit_schedule_second_reviews", force: :cascade do |t|
    t.bigint "company_id", null: false
    t.bigint "determination_id", null: false
    t.integer "confirmation_index", null: false
    t.bigint "reviewer_id", null: false
    t.string "reviewer_name", null: false
    t.datetime "reviewed_at", null: false
    t.index ["company_id"], name: "index_federal_deposit_schedule_second_reviews_on_company_id"
    t.index ["determination_id", "confirmation_index"], name: "idx_deposit_second_reviews_confirmation", unique: true
    t.index ["reviewer_id"], name: "index_federal_deposit_schedule_second_reviews_on_reviewer_id"
    t.check_constraint "confirmation_index >= 0", name: "deposit_second_review_confirmation_index_check"
  end

  create_table "filing_status_configs", force: :cascade do |t|
    t.bigint "annual_tax_config_id", null: false
    t.datetime "created_at", null: false
    t.string "filing_status", null: false
    t.decimal "standard_deduction", precision: 12, scale: 2, null: false
    t.datetime "updated_at", null: false
    t.index ["annual_tax_config_id", "filing_status"], name: "idx_filing_status_configs_unique", unique: true
    t.index ["annual_tax_config_id"], name: "index_filing_status_configs_on_annual_tax_config_id"
  end

  create_table "filing_submitters", force: :cascade do |t|
    t.bigint "organization_id", null: false
    t.string "ein"
    t.string "name"
    t.string "address_line1"
    t.string "address_line2"
    t.string "city"
    t.string "state"
    t.string "zip"
    t.string "contact_name"
    t.string "contact_phone"
    t.string "contact_email"
    t.string "bso_user_id"
    t.datetime "created_at", null: false
    t.datetime "updated_at", null: false
    t.string "tcc", limit: 5
    t.index ["organization_id"], name: "index_filing_submitters_on_organization_id", unique: true
  end

  create_table "finance_api_requests", force: :cascade do |t|
    t.datetime "created_at", null: false
    t.bigint "finance_api_token_id", null: false
    t.bigint "finance_book_id", null: false
    t.string "idempotency_key", null: false
    t.bigint "invoice_id"
    t.bigint "organization_id", null: false
    t.string "request_digest", null: false
    t.jsonb "response_payload", default: {}, null: false
    t.datetime "updated_at", null: false
    t.index ["finance_api_token_id"], name: "index_finance_api_requests_on_finance_api_token_id"
    t.index ["finance_book_id", "idempotency_key"], name: "idx_finance_api_requests_book_key", unique: true
    t.index ["finance_book_id"], name: "index_finance_api_requests_on_finance_book_id"
    t.index ["invoice_id"], name: "index_finance_api_requests_on_invoice_id"
    t.index ["organization_id"], name: "index_finance_api_requests_on_organization_id"
  end

  create_table "finance_api_tokens", force: :cascade do |t|
    t.datetime "created_at", null: false
    t.bigint "created_by_id", null: false
    t.datetime "expires_at", null: false
    t.bigint "finance_book_id", null: false
    t.datetime "last_used_at"
    t.string "name", null: false
    t.bigint "organization_id", null: false
    t.datetime "revoked_at"
    t.string "scopes", default: ["read"], null: false, array: true
    t.string "token_digest", null: false
    t.datetime "updated_at", null: false
    t.index ["created_by_id"], name: "index_finance_api_tokens_on_created_by_id"
    t.index ["finance_book_id", "revoked_at"], name: "index_finance_api_tokens_on_finance_book_id_and_revoked_at"
    t.index ["finance_book_id"], name: "index_finance_api_tokens_on_finance_book_id"
    t.index ["id", "finance_book_id"], name: "idx_finance_api_tokens_id_book", unique: true
    t.index ["organization_id"], name: "index_finance_api_tokens_on_organization_id"
    t.index ["token_digest"], name: "index_finance_api_tokens_on_token_digest", unique: true
  end

  create_table "finance_books", force: :cascade do |t|
    t.boolean "active", default: true, null: false
    t.bigint "company_id"
    t.datetime "created_at", null: false
    t.boolean "is_default", default: false, null: false
    t.string "kind", default: "organization", null: false
    t.string "legal_name", null: false
    t.string "name", null: false
    t.bigint "organization_id", null: false
    t.bigint "owner_user_id"
    t.datetime "updated_at", null: false
    t.index ["company_id"], name: "index_finance_books_on_company_id", unique: true, where: "(company_id IS NOT NULL)"
    t.index ["id", "organization_id"], name: "index_finance_books_on_id_and_organization_id", unique: true
    t.index ["organization_id", "is_default"], name: "index_finance_books_one_default_per_organization", unique: true, where: "(is_default = true)"
    t.index ["organization_id", "name"], name: "index_finance_books_on_organization_id_and_name", unique: true, where: "((kind)::text <> 'personal'::text)"
    t.index ["organization_id", "owner_user_id"], name: "index_finance_books_one_personal_per_user", unique: true, where: "((kind)::text = 'personal'::text)"
    t.index ["organization_id"], name: "index_finance_books_on_organization_id"
    t.index ["owner_user_id"], name: "index_finance_books_on_owner_user_id"
    t.check_constraint "kind::text = 'client'::text AND company_id IS NOT NULL AND owner_user_id IS NULL OR kind::text = 'organization'::text AND owner_user_id IS NULL OR kind::text = 'personal'::text AND company_id IS NULL AND owner_user_id IS NOT NULL AND is_default = false", name: "finance_books_owner_shape_check"
    t.check_constraint "kind::text = ANY (ARRAY['organization'::character varying::text, 'client'::character varying::text, 'personal'::character varying::text])", name: "finance_books_kind_check"
  end

  create_table "form500_filings", force: :cascade do |t|
    t.bigint "company_id", null: false
    t.string "confirmation_number"
    t.datetime "created_at", null: false
    t.bigint "created_by_id"
    t.jsonb "fields", default: {}, null: false
    t.text "notes"
    t.bigint "pay_period_id", null: false
    t.decimal "payment_amount", precision: 12, scale: 2
    t.date "payment_date"
    t.boolean "receipt_attached", default: false, null: false
    t.string "status", default: "prepared", null: false
    t.datetime "updated_at", null: false
    t.bigint "updated_by_id"
    t.index ["company_id", "status"], name: "index_form500_filings_on_company_id_and_status"
    t.index ["company_id"], name: "index_form500_filings_on_company_id"
    t.index ["created_by_id"], name: "index_form500_filings_on_created_by_id"
    t.index ["pay_period_id"], name: "index_form500_filings_on_pay_period_id", unique: true
    t.index ["updated_by_id"], name: "index_form500_filings_on_updated_by_id"
  end

  create_table "form_1099_filing_readinesses", force: :cascade do |t|
    t.jsonb "attestation_history", default: [], null: false
    t.bigint "company_id", null: false
    t.datetime "created_at", null: false
    t.datetime "marked_ready_at"
    t.bigint "marked_ready_by_id"
    t.string "marked_ready_by_name"
    t.text "notes"
    t.integer "payee_count", default: 0, null: false
    t.string "ready_fingerprint"
    t.integer "tax_year", null: false
    t.decimal "total_compensation", precision: 14, scale: 2, default: "0.0", null: false
    t.datetime "updated_at", null: false
    t.index ["company_id", "tax_year"], name: "idx_form_1099_filing_readinesses_unique_year", unique: true
    t.index ["marked_ready_by_id"], name: "index_form_1099_filing_readinesses_on_marked_ready_by_id"
    t.check_constraint "(ready_fingerprint IS NULL) = (marked_ready_at IS NULL)", name: "form_1099_filing_readinesses_mark_check"
    t.check_constraint "tax_year >= 2000 AND tax_year <= 2200", name: "form_1099_filing_readinesses_year_check"
  end

  create_table "form_941x_corrections", force: :cascade do |t|
    t.bigint "company_id", null: false
    t.integer "tax_year", null: false
    t.integer "quarter", null: false
    t.integer "sequence_number", null: false
    t.string "process_type", null: false
    t.string "amendment_track", null: false
    t.string "status", default: "draft", null: false
    t.string "irs_disposition", default: "pending", null: false
    t.jsonb "verified_applied_deltas"
    t.jsonb "irs_disposition_metadata", default: {}, null: false
    t.datetime "irs_disposition_recorded_at"
    t.bigint "irs_disposition_recorded_by_id"
    t.bigint "original_filing_record_id"
    t.jsonb "external_original_reference"
    t.bigint "external_original_document_id"
    t.bigint "amendment_filing_record_id"
    t.bigint "linked_w2c_batch_id"
    t.bigint "paired_941x_correction_id"
    t.string "correction_group_id", limit: 36
    t.date "discovery_date"
    t.date "expected_filing_date"
    t.jsonb "qualifying_postmark_proof"
    t.string "overreporting_recovery_kind"
    t.text "unpaid_assessment_reference"
    t.boolean "prior_claim_for_same_overpayment", default: false, null: false
    t.text "prior_claim_reference"
    t.string "overpayment_category_key"
    t.text "distinct_overpayment_note"
    t.boolean "irs_adjustment_impermissible_notice", default: false, null: false
    t.text "irs_impermissible_notice_reference"
    t.date "overpayment_paid_on"
    t.decimal "lookback_eligible_payment_total", precision: 14, scale: 2
    t.date "underpayment_paid_on"
    t.text "underpayment_payment_reference"
    t.string "interest_free_exclusion_reason"
    t.date "three_year_expires_on"
    t.date "two_year_payment_expires_on"
    t.date "refund_statute_expires_on"
    t.date "assessment_statute_expires_on"
    t.boolean "has_statute_consent_agreement", default: false, null: false
    t.date "consent_executed_on"
    t.date "consent_assessment_expires_on"
    t.date "consent_refund_expires_on"
    t.text "statute_extension_authority"
    t.bigint "statute_extension_document_id"
    t.decimal "statute_extension_recoverable_cap", precision: 14, scale: 2
    t.boolean "includes_us_fit_withholding", default: false, null: false
    t.boolean "irc_3509_applicable", default: false, null: false
    t.boolean "manual_cpa_review_required", default: false, null: false
    t.jsonb "manual_cpa_review_reasons", default: [], null: false
    t.jsonb "line_values", default: {}, null: false
    t.decimal "total_tax_correction", precision: 14, scale: 2, default: "0.0", null: false
    t.datetime "baseline_verified_at"
    t.bigint "baseline_verified_by_id"
    t.string "schedule_b_mode"
    t.jsonb "amended_schedule_b"
    t.text "part4_explanation"
    t.jsonb "part2_certifications", default: {}, null: false
    t.jsonb "cawr_w2_certification", default: {}, null: false
    t.string "inputs_fingerprint"
    t.bigint "prepared_by_id"
    t.bigint "reviewed_by_id"
    t.datetime "reviewed_at"
    t.integer "lock_version", default: 0, null: false
    t.datetime "created_at", null: false
    t.datetime "updated_at", null: false
    t.index ["baseline_verified_by_id"], name: "index_form_941x_corrections_on_baseline_verified_by_id"
    t.index ["company_id", "amendment_filing_record_id"], name: "idx_form_941x_corrections_amendment_filing", unique: true, where: "(amendment_filing_record_id IS NOT NULL)"
    t.index ["company_id", "correction_group_id"], name: "idx_form_941x_corrections_group", where: "(correction_group_id IS NOT NULL)"
    t.index ["company_id", "external_original_document_id"], name: "idx_form_941x_corrections_external_original_document", where: "(external_original_document_id IS NOT NULL)"
    t.index ["company_id", "linked_w2c_batch_id"], name: "idx_form_941x_corrections_linked_w2c_batch", where: "(linked_w2c_batch_id IS NOT NULL)"
    t.index ["company_id", "original_filing_record_id"], name: "idx_form_941x_corrections_original_filing", where: "(original_filing_record_id IS NOT NULL)"
    t.index ["company_id", "paired_941x_correction_id"], name: "idx_form_941x_corrections_paired", where: "(paired_941x_correction_id IS NOT NULL)"
    t.index ["company_id", "statute_extension_document_id"], name: "idx_form_941x_corrections_statute_extension_document", where: "(statute_extension_document_id IS NOT NULL)"
    t.index ["company_id", "tax_year", "quarter", "amendment_track"], name: "idx_form_941x_corrections_pending_quarter_track", unique: true, where: "((irs_disposition)::text = 'pending'::text)"
    t.index ["company_id", "tax_year", "quarter", "sequence_number"], name: "idx_form_941x_corrections_quarter_sequence", unique: true
    t.index ["id", "company_id"], name: "idx_form_941x_corrections_tenant_key", unique: true
    t.index ["irs_disposition_recorded_by_id"], name: "index_form_941x_corrections_on_irs_disposition_recorded_by_id"
    t.index ["prepared_by_id"], name: "index_form_941x_corrections_on_prepared_by_id"
    t.index ["reviewed_by_id"], name: "index_form_941x_corrections_on_reviewed_by_id"
    t.check_constraint "(irs_disposition::text <> ALL (ARRAY['denied'::character varying::text, 'withdrawn_or_resolved'::character varying::text, 'abandoned_unfiled'::character varying::text])) OR verified_applied_deltas = '{}'::jsonb", name: "form_941x_corrections_zero_delta_dispositions_check"
    t.check_constraint "NOT (status::text = 'voided'::text AND irs_disposition::text = 'pending'::text)", name: "form_941x_corrections_voided_requires_disposition_check"
    t.check_constraint "amendment_track::text = ANY (ARRAY['adjustment'::character varying::text, 'claim'::character varying::text])", name: "form_941x_corrections_amendment_track_check"
    t.check_constraint "external_original_reference IS NULL OR jsonb_typeof(external_original_reference) = 'object'::text", name: "form_941x_corrections_external_reference_type_check"
    t.check_constraint "irs_disposition::text = 'pending'::text OR verified_applied_deltas IS NOT NULL", name: "form_941x_corrections_terminal_requires_deltas_check"
    t.check_constraint "irs_disposition::text = ANY (ARRAY['pending'::character varying::text, 'applied_as_filed'::character varying::text, 'partially_allowed'::character varying::text, 'denied'::character varying::text, 'withdrawn_or_resolved'::character varying::text, 'abandoned_unfiled'::character varying::text])", name: "form_941x_corrections_irs_disposition_check"
    t.check_constraint "jsonb_typeof(cawr_w2_certification) = 'object'::text", name: "form_941x_corrections_cawr_type_check"
    t.check_constraint "jsonb_typeof(irs_disposition_metadata) = 'object'::text", name: "form_941x_corrections_disposition_metadata_type_check"
    t.check_constraint "jsonb_typeof(line_values) = 'object'::text", name: "form_941x_corrections_line_values_type_check"
    t.check_constraint "jsonb_typeof(manual_cpa_review_reasons) = 'array'::text", name: "form_941x_corrections_cpa_reasons_type_check"
    t.check_constraint "jsonb_typeof(part2_certifications) = 'object'::text", name: "form_941x_corrections_part2_type_check"
    t.check_constraint "overreporting_recovery_kind IS NULL OR (overreporting_recovery_kind::text = ANY (ARRAY['paid_refund_or_credit'::character varying::text, 'unpaid_abatement'::character varying::text, 'mixed_or_uncertain'::character varying::text]))", name: "form_941x_corrections_recovery_kind_check"
    t.check_constraint "paired_941x_correction_id IS NULL OR paired_941x_correction_id <> id", name: "form_941x_corrections_not_self_paired_check"
    t.check_constraint "process_type::text = 'overreported_claim'::text AND amendment_track::text = 'claim'::text OR (process_type::text = ANY (ARRAY['underreported'::character varying::text, 'overreported_adjustment'::character varying::text])) AND amendment_track::text = 'adjustment'::text", name: "form_941x_corrections_process_track_alignment_check"
    t.check_constraint "process_type::text = ANY (ARRAY['underreported'::character varying::text, 'overreported_adjustment'::character varying::text, 'overreported_claim'::character varying::text])", name: "form_941x_corrections_process_type_check"
    t.check_constraint "quarter >= 1 AND quarter <= 4", name: "form_941x_corrections_quarter_check"
    t.check_constraint "schedule_b_mode IS NULL OR (schedule_b_mode::text = ANY (ARRAY['not_applicable_monthly'::character varying::text, 'omitted_timely_increase'::character varying::text, 'omitted_decrease_no_ftd_penalty'::character varying::text, 'reconciled_amended_schedule_b'::character varying::text, 'manual_cpa_schedule_b'::character varying::text]))", name: "form_941x_corrections_schedule_b_mode_check"
    t.check_constraint "sequence_number >= 1", name: "form_941x_corrections_sequence_check"
    t.check_constraint "status::text <> 'ready_to_file'::text OR manual_cpa_review_required = false", name: "form_941x_corrections_ready_requires_no_cpa_review_check"
    t.check_constraint "status::text = ANY (ARRAY['draft'::character varying::text, 'reviewed'::character varying::text, 'ready_to_file'::character varying::text, 'filed'::character varying::text, 'voided'::character varying::text])", name: "form_941x_corrections_status_check"
    t.check_constraint "tax_year >= 2000 AND tax_year <= 2100", name: "form_941x_corrections_tax_year_check"
    t.check_constraint "verified_applied_deltas IS NULL OR jsonb_typeof(verified_applied_deltas) = 'object'::text", name: "form_941x_corrections_verified_deltas_type_check"
  end

  create_table "general_transmittal_artifacts", force: :cascade do |t|
    t.bigint "byte_size", null: false
    t.bigint "company_id", null: false
    t.string "content_type", default: "application/pdf", null: false
    t.datetime "created_at", null: false
    t.bigint "created_by_id"
    t.string "filename", null: false
    t.bigint "general_transmittal_id", null: false
    t.string "sha256", null: false
    t.jsonb "snapshot", default: {}, null: false
    t.string "storage_key", null: false
    t.string "template_version", null: false
    t.datetime "updated_at", null: false
    t.integer "version_number", null: false
    t.index ["company_id"], name: "index_general_transmittal_artifacts_on_company_id"
    t.index ["created_by_id"], name: "index_general_transmittal_artifacts_on_created_by_id"
    t.index ["general_transmittal_id", "version_number"], name: "idx_transmittal_artifacts_on_transmittal_version", unique: true
    t.index ["storage_key"], name: "index_general_transmittal_artifacts_on_storage_key", unique: true
    t.check_constraint "byte_size > 0", name: "general_transmittal_artifacts_byte_size_positive"
    t.check_constraint "char_length(sha256::text) = 64", name: "general_transmittal_artifacts_sha256_length"
    t.check_constraint "version_number > 0", name: "general_transmittal_artifacts_version_positive"
  end

  create_table "general_transmittal_items", force: :cascade do |t|
    t.decimal "amount", precision: 10, scale: 2
    t.string "check_number"
    t.datetime "created_at", null: false
    t.jsonb "details", default: [], null: false
    t.bigint "general_transmittal_id", null: false
    t.boolean "included", default: true, null: false
    t.string "item_type", default: "manual", null: false
    t.jsonb "metadata", default: {}, null: false
    t.string "payable_to"
    t.integer "position", default: 0, null: false
    t.bigint "source_id"
    t.string "source_key"
    t.string "source_type"
    t.string "title", null: false
    t.datetime "updated_at", null: false
    t.bigint "company_id", null: false
    t.index ["company_id", "general_transmittal_id"], name: "idx_on_company_id_general_transmittal_id_f3b5b33f2a"
    t.index ["general_transmittal_id", "position"], name: "idx_general_transmittal_items_on_transmittal_position"
    t.index ["general_transmittal_id", "source_key"], name: "idx_transmittal_items_on_transmittal_source_key", unique: true, where: "(source_key IS NOT NULL)"
    t.index ["general_transmittal_id"], name: "idx_general_transmittal_items_on_transmittal"
    t.index ["source_type", "source_id"], name: "idx_general_transmittal_items_on_source"
    t.check_constraint "amount IS NULL OR amount >= 0::numeric", name: "general_transmittal_items_amount_nonnegative"
  end

  create_table "general_transmittals", force: :cascade do |t|
    t.bigint "company_id", null: false
    t.datetime "created_at", null: false
    t.bigint "created_by_id"
    t.datetime "generated_at"
    t.jsonb "notes", default: [], null: false
    t.bigint "pay_period_id"
    t.string "preparer_name"
    t.string "recipient_name"
    t.string "source_kind", default: "standalone", null: false
    t.string "status", default: "draft", null: false
    t.string "title", null: false
    t.date "transmittal_date", null: false
    t.datetime "updated_at", null: false
    t.bigint "updated_by_id"
    t.index ["company_id", "transmittal_date"], name: "idx_general_transmittals_on_company_date"
    t.index ["company_id"], name: "index_general_transmittals_on_company_id"
    t.index ["created_by_id"], name: "index_general_transmittals_on_created_by_id"
    t.index ["id", "company_id"], name: "index_general_transmittals_on_id_and_company_id", unique: true
    t.index ["pay_period_id"], name: "index_general_transmittals_on_pay_period_id", unique: true, where: "(pay_period_id IS NOT NULL)"
    t.index ["updated_by_id"], name: "index_general_transmittals_on_updated_by_id"
    t.check_constraint "source_kind::text = ANY (ARRAY['standalone'::character varying::text, 'pay_period'::character varying::text])", name: "general_transmittals_source_kind_check"
    t.check_constraint "status::text = ANY (ARRAY['draft'::character varying::text, 'generated'::character varying::text])", name: "general_transmittals_status_check"
  end

  create_table "historical_client_bootstrap_dispatches", force: :cascade do |t|
    t.string "attempt_token", null: false
    t.datetime "completed_at"
    t.datetime "created_at", null: false
    t.integer "dispatch_attempts", default: 0, null: false
    t.datetime "enqueued_at"
    t.bigint "historical_client_bootstrap_id", null: false
    t.text "last_error"
    t.bigint "requested_by_id"
    t.datetime "updated_at", null: false
    t.index ["completed_at", "enqueued_at"], name: "idx_historical_bootstrap_dispatch_due"
    t.index ["historical_client_bootstrap_id", "attempt_token"], name: "idx_historical_bootstrap_dispatch_attempt", unique: true
    t.index ["requested_by_id"], name: "index_historical_client_bootstrap_dispatches_on_requested_by_id"
  end

  create_table "historical_client_bootstraps", force: :cascade do |t|
    t.datetime "applied_at"
    t.bigint "applied_by_id"
    t.text "apply_error"
    t.datetime "apply_started_at"
    t.bigint "company_id", null: false
    t.datetime "created_at", null: false
    t.bigint "created_by_id"
    t.bigint "historical_import_batch_id", null: false
    t.string "plan_digest", null: false
    t.jsonb "preview_summary", default: {}, null: false
    t.jsonb "review_items", default: [], null: false
    t.string "status", default: "previewed", null: false
    t.datetime "updated_at", null: false
    t.jsonb "validation_errors", default: [], null: false
    t.jsonb "warnings", default: [], null: false
    t.index ["applied_by_id"], name: "index_historical_client_bootstraps_on_applied_by_id"
    t.index ["company_id", "status"], name: "index_historical_client_bootstraps_on_company_id_and_status"
    t.index ["created_by_id"], name: "index_historical_client_bootstraps_on_created_by_id"
    t.index ["historical_import_batch_id"], name: "idx_on_historical_import_batch_id_e2c1f62422", unique: true
    t.check_constraint "jsonb_typeof(preview_summary) = 'object'::text", name: "historical_client_bootstraps_summary_object"
    t.check_constraint "jsonb_typeof(warnings) = 'array'::text AND jsonb_typeof(validation_errors) = 'array'::text AND jsonb_typeof(review_items) = 'array'::text", name: "historical_client_bootstraps_arrays"
    t.check_constraint "status::text = ANY (ARRAY['previewed'::character varying::text, 'pending'::character varying::text, 'applied'::character varying::text, 'failed'::character varying::text])", name: "historical_client_bootstraps_status_check"
  end

  create_table "historical_employee_ytd_balances", force: :cascade do |t|
    t.decimal "additional_withholding", precision: 15, scale: 2, default: "0.0", null: false
    t.decimal "after_tax_deductions", precision: 15, scale: 2, default: "0.0", null: false
    t.bigint "company_id", null: false
    t.datetime "created_at", null: false
    t.bigint "employee_id", null: false
    t.decimal "employee_taxes", precision: 15, scale: 2, default: "0.0", null: false
    t.decimal "employer_contributions", precision: 15, scale: 2, default: "0.0", null: false
    t.decimal "employer_medicare_tax", precision: 15, scale: 2, default: "0.0", null: false
    t.decimal "employer_social_security_tax", precision: 15, scale: 2, default: "0.0", null: false
    t.decimal "employer_taxes", precision: 15, scale: 2, default: "0.0", null: false
    t.decimal "federal_income_tax", precision: 15, scale: 2, default: "0.0", null: false
    t.decimal "fit_taxable_wages", precision: 15, scale: 2, default: "0.0", null: false
    t.decimal "gross_pay", precision: 15, scale: 2, default: "0.0", null: false
    t.bigint "historical_ytd_bridge_id", null: false
    t.decimal "insurance", precision: 15, scale: 2, default: "0.0", null: false
    t.decimal "loans", precision: 15, scale: 2, default: "0.0", null: false
    t.decimal "medicare_tax", precision: 15, scale: 2, default: "0.0", null: false
    t.decimal "medicare_taxable_wages", precision: 15, scale: 2, default: "0.0", null: false
    t.decimal "net_pay", precision: 15, scale: 2, default: "0.0", null: false
    t.decimal "non_taxable_pay", precision: 15, scale: 2, default: "0.0", null: false
    t.decimal "pretax_deductions", precision: 15, scale: 2, default: "0.0", null: false
    t.decimal "reported_tips", precision: 15, scale: 2, default: "0.0", null: false
    t.decimal "retirement", precision: 15, scale: 2, default: "0.0", null: false
    t.decimal "roth_retirement", precision: 15, scale: 2, default: "0.0", null: false
    t.decimal "social_security_tax", precision: 15, scale: 2, default: "0.0", null: false
    t.decimal "social_security_taxable_tips", precision: 15, scale: 2, default: "0.0", null: false
    t.decimal "social_security_taxable_wages", precision: 15, scale: 2, default: "0.0", null: false
    t.jsonb "source_breakdown", default: {}, null: false
    t.integer "tax_year", null: false
    t.date "through_pay_date", null: false
    t.date "through_period_end", null: false
    t.decimal "tips_paid_out", precision: 15, scale: 2, default: "0.0", null: false
    t.datetime "updated_at", null: false
    t.index ["company_id", "employee_id", "tax_year"], name: "idx_on_company_id_employee_id_tax_year_ee7e837958"
    t.index ["employee_id", "tax_year"], name: "idx_historical_ytd_balances_employee_year"
    t.index ["historical_ytd_bridge_id", "employee_id", "tax_year"], name: "idx_historical_ytd_balances_unique_employee_year", unique: true
    t.index ["id", "company_id"], name: "idx_historical_ytd_balances_tenant_key", unique: true
    t.check_constraint "jsonb_typeof(source_breakdown) = 'object'::text", name: "historical_ytd_balances_source_object"
    t.check_constraint "tax_year >= 2000 AND tax_year <= 2200", name: "historical_ytd_balances_tax_year_check"
    t.check_constraint "through_pay_date >= through_period_end", name: "historical_ytd_balances_boundary_order"
  end

  create_table "historical_import_batches", force: :cascade do |t|
    t.datetime "applied_at"
    t.bigint "applied_by_id"
    t.text "apply_acknowledgement"
    t.string "bundle_digest", null: false
    t.bigint "company_id", null: false
    t.datetime "created_at", null: false
    t.bigint "created_by_id"
    t.string "importer_version", null: false
    t.datetime "locked_at"
    t.bigint "locked_by_id"
    t.jsonb "preview_summary", default: {}, null: false
    t.jsonb "reconciliation_summary", default: {}, null: false
    t.jsonb "source_file_manifest", default: [], null: false
    t.string "source_label", null: false
    t.string "source_system", default: "quickbooks_online", null: false
    t.string "status", default: "previewed", null: false
    t.jsonb "tax_wage_reconciliation", default: {}, null: false
    t.datetime "updated_at", null: false
    t.jsonb "validation_errors", default: [], null: false
    t.jsonb "warnings", default: [], null: false
    t.index ["applied_by_id"], name: "index_historical_import_batches_on_applied_by_id"
    t.index ["company_id", "source_system", "bundle_digest", "importer_version"], name: "idx_historical_batches_unique_bundle_version", unique: true
    t.index ["company_id"], name: "index_historical_import_batches_on_company_id"
    t.index ["created_by_id"], name: "index_historical_import_batches_on_created_by_id"
    t.index ["id", "company_id"], name: "idx_historical_import_batches_tenant_key", unique: true
    t.index ["locked_by_id"], name: "index_historical_import_batches_on_locked_by_id"
    t.check_constraint "jsonb_typeof(tax_wage_reconciliation) = 'object'::text", name: "historical_import_batches_tax_wage_object"
    t.check_constraint "source_system::text = ANY (ARRAY['quickbooks_online'::character varying::text, 'prior_provider'::character varying::text])", name: "historical_import_batches_source"
    t.check_constraint "status::text = ANY (ARRAY['previewed'::character varying::text, 'applied'::character varying::text, 'locked'::character varying::text, 'failed'::character varying::text, 'reversed'::character varying::text])", name: "historical_import_batches_status"
  end

  create_table "historical_import_cutover_reviews", force: :cascade do |t|
    t.text "approval_acknowledgement"
    t.text "approval_notes"
    t.datetime "approved_at"
    t.bigint "approved_by_id"
    t.jsonb "attestations", default: {}, null: false
    t.bigint "company_id", null: false
    t.datetime "created_at", null: false
    t.jsonb "evidence", default: {}, null: false
    t.string "evidence_digest"
    t.jsonb "exception_dispositions", default: {}, null: false
    t.bigint "historical_import_batch_id", null: false
    t.string "status", default: "pending", null: false
    t.datetime "updated_at", null: false
    t.text "verification_error"
    t.datetime "verification_started_at"
    t.datetime "verified_at"
    t.bigint "verified_by_id"
    t.index ["approved_by_id"], name: "index_historical_import_cutover_reviews_on_approved_by_id"
    t.index ["company_id"], name: "index_historical_import_cutover_reviews_on_company_id"
    t.index ["historical_import_batch_id"], name: "idx_historical_cutover_reviews_batch", unique: true
    t.index ["verified_by_id"], name: "index_historical_import_cutover_reviews_on_verified_by_id"
    t.check_constraint "status::text = ANY (ARRAY['pending'::character varying::text, 'verified'::character varying::text, 'approved'::character varying::text, 'failed'::character varying::text])", name: "historical_cutover_reviews_status"
  end

  create_table "historical_import_source_files", force: :cascade do |t|
    t.bigint "byte_size", null: false
    t.bigint "company_id", null: false
    t.string "content_type", null: false
    t.datetime "created_at", null: false
    t.bigint "historical_import_batch_id", null: false
    t.string "original_filename", null: false
    t.integer "position", null: false
    t.string "report_type", null: false
    t.string "sha256", null: false
    t.string "storage_key", null: false
    t.datetime "updated_at", null: false
    t.bigint "uploaded_by_id"
    t.string "verification_error"
    t.string "verification_status", default: "verified", null: false
    t.datetime "verified_at"
    t.string "scan_status", default: "not_scanned", null: false
    t.index ["company_id"], name: "index_historical_import_source_files_on_company_id"
    t.index ["historical_import_batch_id", "position"], name: "idx_historical_source_files_batch_position", unique: true
    t.index ["historical_import_batch_id"], name: "idx_on_historical_import_batch_id_77cd828a3a"
    t.index ["scan_status", "updated_at"], name: "idx_historical_import_source_files_pending_scans", where: "((scan_status)::text = 'pending'::text)"
    t.index ["storage_key"], name: "index_historical_import_source_files_on_storage_key", unique: true
    t.index ["uploaded_by_id"], name: "index_historical_import_source_files_on_uploaded_by_id"
    t.check_constraint "byte_size > 0", name: "historical_source_files_positive_size"
    t.check_constraint "scan_status::text = ANY (ARRAY['not_scanned'::character varying::text, 'pending'::character varying::text, 'clean'::character varying::text, 'infected'::character varying::text, 'error'::character varying::text])", name: "historical_import_source_files_scan_status_check"
    t.check_constraint "verification_status::text = ANY (ARRAY['verified'::character varying::text, 'failed'::character varying::text])", name: "historical_source_files_verification_status"
  end

  create_table "historical_pay_periods", force: :cascade do |t|
    t.bigint "company_id", null: false
    t.datetime "created_at", null: false
    t.date "end_date", null: false
    t.string "external_key", null: false
    t.bigint "historical_import_batch_id", null: false
    t.date "pay_date", null: false
    t.integer "paycheck_count", default: 0, null: false
    t.string "period_type", default: "regular", null: false
    t.string "source_label", null: false
    t.date "start_date", null: false
    t.jsonb "totals", default: {}, null: false
    t.datetime "updated_at", null: false
    t.index ["company_id", "pay_date"], name: "index_historical_pay_periods_on_company_id_and_pay_date"
    t.index ["company_id"], name: "index_historical_pay_periods_on_company_id"
    t.index ["historical_import_batch_id", "external_key"], name: "idx_historical_periods_unique_source", unique: true
    t.index ["historical_import_batch_id"], name: "index_historical_pay_periods_on_historical_import_batch_id"
    t.check_constraint "end_date >= start_date AND pay_date >= end_date", name: "historical_pay_periods_date_order"
    t.check_constraint "period_type::text = ANY (ARRAY['regular'::character varying::text, 'opening_summary'::character varying::text])", name: "historical_pay_periods_type"
  end

  create_table "historical_paycheck_adjustment_events", force: :cascade do |t|
    t.bigint "company_id", null: false
    t.datetime "created_at", null: false
    t.bigint "created_by_id", null: false
    t.string "event_type", null: false
    t.bigint "historical_paycheck_adjustment_id", null: false
    t.bigint "historical_ytd_bridge_id"
    t.jsonb "metadata", default: {}, null: false
    t.text "note"
    t.index ["company_id", "created_at"], name: "idx_historical_adjustment_events_company_time"
    t.index ["created_by_id"], name: "idx_historical_adjustment_events_creator"
    t.index ["historical_paycheck_adjustment_id"], name: "idx_historical_adjustment_events_adjustment"
    t.index ["historical_ytd_bridge_id"], name: "idx_historical_adjustment_events_bridge"
    t.check_constraint "event_type::text = ANY (ARRAY['filing_reviewed_no_amendment'::character varying::text, 'filing_amendment_required'::character varying::text, 'filing_amendment_filed_external'::character varying::text, 'filing_review_reopened'::character varying::text, 'downstream_impact_acknowledged'::character varying::text, 'ytd_revision_activated'::character varying::text])", name: "historical_adjustment_events_type_check"
    t.check_constraint "jsonb_typeof(metadata) = 'object'::text", name: "historical_adjustment_events_metadata_object"
  end

  create_table "historical_paycheck_adjustments", force: :cascade do |t|
    t.decimal "adjusted_gross", precision: 15, scale: 2, default: "0.0", null: false
    t.jsonb "after_tax_deduction_breakdown", default: [], null: false
    t.decimal "after_tax_deductions", precision: 15, scale: 2, default: "0.0", null: false
    t.bigint "company_id", null: false
    t.datetime "created_at", null: false
    t.bigint "created_by_id", null: false
    t.jsonb "earnings_breakdown", default: [], null: false
    t.date "effective_pay_date", null: false
    t.jsonb "employee_tax_breakdown", default: [], null: false
    t.decimal "employee_taxes", precision: 15, scale: 2, default: "0.0", null: false
    t.jsonb "employer_contribution_breakdown", default: [], null: false
    t.decimal "employer_contributions", precision: 15, scale: 2, default: "0.0", null: false
    t.jsonb "employer_tax_breakdown", default: [], null: false
    t.decimal "employer_taxes", precision: 15, scale: 2, default: "0.0", null: false
    t.jsonb "evidence_metadata", default: {}, null: false
    t.string "external_reference"
    t.decimal "federal_income_tax", precision: 15, scale: 2, default: "0.0", null: false
    t.integer "filing_quarter", null: false
    t.integer "filing_year", null: false
    t.decimal "gross_pay", precision: 15, scale: 2, default: "0.0", null: false
    t.bigint "historical_paycheck_id", null: false
    t.jsonb "hours_breakdown", default: [], null: false
    t.decimal "hours_total", precision: 12, scale: 4, default: "0.0", null: false
    t.string "idempotency_key", null: false
    t.string "kind", null: false
    t.decimal "medicare_tax", precision: 15, scale: 2, default: "0.0", null: false
    t.decimal "net_pay", precision: 15, scale: 2, default: "0.0", null: false
    t.jsonb "pretax_deduction_breakdown", default: [], null: false
    t.decimal "pretax_deductions", precision: 15, scale: 2, default: "0.0", null: false
    t.text "reason", null: false
    t.bigint "reverses_adjustment_id"
    t.decimal "social_security_tax", precision: 15, scale: 2, default: "0.0", null: false
    t.decimal "total_payroll_cost", precision: 15, scale: 2, default: "0.0", null: false
    t.datetime "updated_at", null: false
    t.index ["company_id", "effective_pay_date"], name: "idx_historical_adjustments_company_date"
    t.index ["company_id", "idempotency_key"], name: "idx_historical_adjustments_idempotency", unique: true
    t.index ["created_by_id"], name: "idx_historical_adjustments_creator"
    t.index ["historical_paycheck_id"], name: "idx_historical_adjustments_paycheck"
    t.index ["id", "company_id"], name: "idx_historical_adjustments_tenant_key", unique: true
    t.index ["reverses_adjustment_id"], name: "idx_historical_adjustments_one_reversal", unique: true, where: "(reverses_adjustment_id IS NOT NULL)"
    t.check_constraint "filing_year >= 2000 AND filing_year <= 2200 AND filing_quarter >= 1 AND filing_quarter <= 4", name: "historical_adjustments_filing_period_check"
    t.check_constraint "jsonb_typeof(after_tax_deduction_breakdown) = 'array'::text", name: "historical_adjustments_after_tax_deduction_array"
    t.check_constraint "jsonb_typeof(earnings_breakdown) = 'array'::text", name: "historical_adjustments_earnings_array"
    t.check_constraint "jsonb_typeof(employee_tax_breakdown) = 'array'::text", name: "historical_adjustments_employee_tax_array"
    t.check_constraint "jsonb_typeof(employer_contribution_breakdown) = 'array'::text", name: "historical_adjustments_employer_contribution_array"
    t.check_constraint "jsonb_typeof(employer_tax_breakdown) = 'array'::text", name: "historical_adjustments_employer_tax_array"
    t.check_constraint "jsonb_typeof(evidence_metadata) = 'object'::text", name: "historical_adjustments_evidence_object"
    t.check_constraint "jsonb_typeof(hours_breakdown) = 'array'::text", name: "historical_adjustments_hours_array"
    t.check_constraint "jsonb_typeof(pretax_deduction_breakdown) = 'array'::text", name: "historical_adjustments_pretax_deduction_array"
    t.check_constraint "kind::text = ANY (ARRAY['correction'::character varying::text, 'void'::character varying::text, 'reversal'::character varying::text])", name: "historical_adjustments_kind_check"
  end

  create_table "historical_paycheck_fica_basis_proofs", force: :cascade do |t|
    t.bigint "company_id", null: false
    t.datetime "created_at", null: false
    t.bigint "created_by_id", null: false
    t.jsonb "evidence", null: false
    t.bigint "historical_paycheck_id", null: false
    t.string "plan_digest", null: false
    t.string "review_reference", null: false
    t.integer "tax_year", null: false
    t.index ["company_id"], name: "index_historical_paycheck_fica_basis_proofs_on_company_id"
    t.index ["created_by_id"], name: "index_historical_paycheck_fica_basis_proofs_on_created_by_id"
    t.index ["historical_paycheck_id"], name: "idx_imported_fica_proof_paycheck", unique: true
  end

  create_table "historical_paychecks", force: :cascade do |t|
    t.decimal "adjusted_gross", precision: 15, scale: 2, default: "0.0", null: false
    t.jsonb "after_tax_deduction_breakdown", default: [], null: false
    t.decimal "after_tax_deductions", precision: 15, scale: 2, default: "0.0", null: false
    t.string "check_number"
    t.bigint "company_id", null: false
    t.datetime "created_at", null: false
    t.jsonb "earnings_breakdown", default: [], null: false
    t.bigint "employee_id"
    t.jsonb "employee_tax_breakdown", default: [], null: false
    t.decimal "employee_taxes", precision: 15, scale: 2, default: "0.0", null: false
    t.jsonb "employer_contribution_breakdown", default: [], null: false
    t.decimal "employer_contributions", precision: 15, scale: 2, default: "0.0", null: false
    t.jsonb "employer_tax_breakdown", default: [], null: false
    t.decimal "employer_taxes", precision: 15, scale: 2, default: "0.0", null: false
    t.string "external_key", null: false
    t.decimal "federal_income_tax", precision: 15, scale: 2, default: "0.0", null: false
    t.decimal "gross_pay", precision: 15, scale: 2, default: "0.0", null: false
    t.bigint "historical_import_batch_id", null: false
    t.bigint "historical_pay_period_id", null: false
    t.bigint "historical_worker_id", null: false
    t.jsonb "hours_breakdown", default: [], null: false
    t.decimal "hours_total", precision: 12, scale: 4, default: "0.0", null: false
    t.decimal "medicare_tax", precision: 15, scale: 2, default: "0.0", null: false
    t.decimal "net_pay", precision: 15, scale: 2, default: "0.0", null: false
    t.date "pay_date", null: false
    t.string "payment_method"
    t.date "period_end", null: false
    t.date "period_start", null: false
    t.jsonb "pretax_deduction_breakdown", default: [], null: false
    t.decimal "pretax_deductions", precision: 15, scale: 2, default: "0.0", null: false
    t.string "reconciliation_status", null: false
    t.decimal "social_security_tax", precision: 15, scale: 2, default: "0.0", null: false
    t.string "source_employee_name", null: false
    t.jsonb "source_metadata", default: {}, null: false
    t.integer "source_row_number", null: false
    t.string "source_status", default: "recorded", null: false
    t.decimal "total_payroll_cost", precision: 15, scale: 2, default: "0.0", null: false
    t.datetime "updated_at", null: false
    t.index ["company_id", "external_key"], name: "index_historical_paychecks_on_company_id_and_external_key"
    t.index ["company_id", "pay_date"], name: "index_historical_paychecks_on_company_id_and_pay_date"
    t.index ["company_id"], name: "index_historical_paychecks_on_company_id"
    t.index ["employee_id"], name: "index_historical_paychecks_on_employee_id"
    t.index ["historical_import_batch_id", "external_key"], name: "idx_historical_paychecks_unique_source", unique: true
    t.index ["historical_import_batch_id"], name: "index_historical_paychecks_on_historical_import_batch_id"
    t.index ["historical_pay_period_id"], name: "index_historical_paychecks_on_historical_pay_period_id"
    t.index ["historical_worker_id", "pay_date"], name: "idx_on_historical_worker_id_pay_date_085f957883"
    t.index ["historical_worker_id"], name: "index_historical_paychecks_on_historical_worker_id"
    t.index ["id", "company_id", "employee_id", "historical_import_batch_id"], name: "idx_historical_paychecks_overlap_identity", unique: true
    t.index ["id", "company_id"], name: "idx_historical_paychecks_tenant_key", unique: true
    t.check_constraint "period_end >= period_start AND pay_date >= period_end", name: "historical_paychecks_date_order"
    t.check_constraint "reconciliation_status::text = ANY (ARRAY['matched'::character varying::text, 'opening_summary'::character varying::text, 'unmatched'::character varying::text])", name: "historical_paychecks_reconciliation_status"
  end

  create_table "historical_tax_wage_reports", force: :cascade do |t|
    t.bigint "company_id", null: false
    t.datetime "created_at", null: false
    t.bigint "historical_import_batch_id", null: false
    t.bigint "historical_import_source_file_id", null: false
    t.date "period_end", null: false
    t.date "period_start", null: false
    t.string "report_digest", null: false
    t.string "scope", null: false
    t.integer "source_position", null: false
    t.jsonb "tax_lines", default: {}, null: false
    t.datetime "updated_at", null: false
    t.index ["company_id", "period_end"], name: "index_historical_tax_wage_reports_on_company_id_and_period_end"
    t.index ["historical_import_batch_id", "period_start", "period_end"], name: "idx_historical_tax_reports_unique_period", unique: true
    t.index ["historical_import_source_file_id"], name: "idx_historical_tax_reports_unique_source", unique: true
    t.check_constraint "jsonb_typeof(tax_lines) = 'object'::text", name: "historical_tax_wage_reports_lines_object"
    t.check_constraint "period_end >= period_start", name: "historical_tax_wage_reports_date_order"
    t.check_constraint "scope::text = ANY (ARRAY['quarterly'::character varying::text, 'quarterly_year_to_date'::character varying::text, 'annual'::character varying::text, 'year_to_date'::character varying::text, 'multi_year'::character varying::text])", name: "historical_tax_wage_reports_scope_check"
  end

  create_table "historical_workers", force: :cascade do |t|
    t.bigint "company_id", null: false
    t.datetime "created_at", null: false
    t.bigint "employee_id"
    t.string "external_key", null: false
    t.date "hire_date"
    t.bigint "historical_import_batch_id", null: false
    t.string "mapping_status", default: "needs_review", null: false
    t.decimal "match_confidence", precision: 5, scale: 4
    t.string "match_method"
    t.string "normalized_name", null: false
    t.text "private_snapshot"
    t.string "source_name", null: false
    t.string "source_status", default: "unknown", null: false
    t.datetime "updated_at", null: false
    t.index ["company_id", "normalized_name"], name: "index_historical_workers_on_company_id_and_normalized_name"
    t.index ["company_id"], name: "index_historical_workers_on_company_id"
    t.index ["employee_id"], name: "index_historical_workers_on_employee_id"
    t.index ["historical_import_batch_id", "external_key"], name: "idx_historical_workers_unique_source", unique: true
    t.index ["historical_import_batch_id"], name: "index_historical_workers_on_historical_import_batch_id"
    t.check_constraint "mapping_status::text = ANY (ARRAY['needs_review'::character varying::text, 'exact_match'::character varying::text, 'manual_match'::character varying::text, 'archive_only'::character varying::text])", name: "historical_workers_mapping_status"
    t.check_constraint "source_status::text = ANY (ARRAY['active'::character varying::text, 'inactive'::character varying::text, 'unknown'::character varying::text])", name: "historical_workers_source_status"
  end

  create_table "historical_ytd_bridges", force: :cascade do |t|
    t.datetime "applied_at"
    t.bigint "applied_by_id"
    t.text "apply_acknowledgement"
    t.bigint "company_id", null: false
    t.datetime "created_at", null: false
    t.bigint "created_by_id"
    t.bigint "historical_client_bootstrap_id"
    t.bigint "historical_import_batch_id", null: false
    t.string "plan_digest", null: false
    t.jsonb "preview_summary", default: {}, null: false
    t.bigint "prior_provider_history_onboarding_id"
    t.jsonb "reconciliation_summary", default: {}, null: false
    t.integer "revision", default: 1, null: false
    t.string "status", default: "previewed", null: false
    t.bigint "supersedes_historical_ytd_bridge_id"
    t.datetime "updated_at", null: false
    t.jsonb "validation_errors", default: [], null: false
    t.jsonb "warnings", default: [], null: false
    t.index ["applied_by_id"], name: "index_historical_ytd_bridges_on_applied_by_id"
    t.index ["company_id", "status"], name: "index_historical_ytd_bridges_on_company_id_and_status"
    t.index ["created_by_id"], name: "index_historical_ytd_bridges_on_created_by_id"
    t.index ["historical_client_bootstrap_id"], name: "idx_historical_ytd_bridges_bootstrap"
    t.index ["historical_import_batch_id", "revision"], name: "idx_historical_ytd_bridges_batch_revision", unique: true
    t.index ["id", "company_id", "historical_import_batch_id", "revision"], name: "idx_historical_ytd_bridges_overlap_revision", unique: true
    t.index ["id", "company_id"], name: "idx_historical_ytd_bridges_tenant_key", unique: true
    t.index ["prior_provider_history_onboarding_id"], name: "idx_historical_bridge_existing_roster"
    t.index ["supersedes_historical_ytd_bridge_id"], name: "idx_historical_ytd_bridges_one_successor", unique: true, where: "(supersedes_historical_ytd_bridge_id IS NOT NULL)"
    t.check_constraint "(status::text = ANY (ARRAY['applied'::character varying::text, 'reversed'::character varying::text])) AND applied_at IS NOT NULL AND applied_by_id IS NOT NULL AND apply_acknowledgement IS NOT NULL OR status::text = 'previewed'::text AND applied_at IS NULL AND applied_by_id IS NULL AND apply_acknowledgement IS NULL", name: "historical_ytd_bridges_status_audit_fields"
    t.check_constraint "jsonb_typeof(preview_summary) = 'object'::text AND jsonb_typeof(reconciliation_summary) = 'object'::text", name: "historical_ytd_bridges_summary_objects"
    t.check_constraint "jsonb_typeof(warnings) = 'array'::text AND jsonb_typeof(validation_errors) = 'array'::text", name: "historical_ytd_bridges_arrays"
    t.check_constraint "num_nonnulls(historical_client_bootstrap_id, prior_provider_history_onboarding_id) = 1", name: "historical_bridge_roster_contract"
    t.check_constraint "preview_summary ? 'through_period_end'::text AND preview_summary ? 'through_pay_date'::text AND (preview_summary ->> 'through_period_end'::text) ~ '^[0-9]{4}-(0[1-9]|1[0-2])-(0[1-9]|[12][0-9]|3[01])$'::text AND (preview_summary ->> 'through_pay_date'::text) ~ '^[0-9]{4}-(0[1-9]|1[0-2])-(0[1-9]|[12][0-9]|3[01])$'::text AND (preview_summary ->> 'through_pay_date'::text) >= (preview_summary ->> 'through_period_end'::text)", name: "historical_ytd_bridges_boundary_order"
    t.check_constraint "revision > 0", name: "historical_ytd_bridges_revision_positive"
    t.check_constraint "status::text = ANY (ARRAY['previewed'::character varying::text, 'applied'::character varying::text, 'reversed'::character varying::text])", name: "historical_ytd_bridges_status_check"
  end

  create_table "information_return_thresholds", force: :cascade do |t|
    t.datetime "created_at", null: false
    t.date "effective_on", null: false
    t.string "form_type", null: false
    t.string "source_url", null: false
    t.integer "tax_year", null: false
    t.decimal "threshold_amount", precision: 14, scale: 2, null: false
    t.datetime "updated_at", null: false
    t.index ["form_type", "tax_year"], name: "idx_information_return_thresholds_form_year", unique: true
    t.check_constraint "threshold_amount >= 0::numeric", name: "information_return_threshold_nonnegative"
  end

  create_table "invoice_artifacts", force: :cascade do |t|
    t.bigint "byte_size", null: false
    t.string "content_type", null: false
    t.datetime "created_at", null: false
    t.bigint "created_by_id"
    t.string "filename", null: false
    t.bigint "invoice_id", null: false
    t.string "kind", null: false
    t.jsonb "metadata", default: {}, null: false
    t.bigint "organization_id", null: false
    t.string "renderer_version"
    t.string "sha256", null: false
    t.string "storage_key", null: false
    t.string "template_version"
    t.datetime "updated_at", null: false
    t.index ["created_by_id"], name: "index_invoice_artifacts_on_created_by_id"
    t.index ["invoice_id", "kind", "created_at"], name: "idx_invoice_artifacts_on_invoice_kind_created"
    t.index ["invoice_id"], name: "index_invoice_artifacts_on_invoice_id"
    t.index ["organization_id"], name: "index_invoice_artifacts_on_organization_id"
    t.index ["storage_key"], name: "index_invoice_artifacts_on_storage_key", unique: true
    t.check_constraint "byte_size >= 0", name: "check_invoice_artifacts_byte_size"
    t.check_constraint "kind::text = ANY (ARRAY['issued_pdf'::character varying::text, 'imported_original'::character varying::text, 'legacy_snapshot'::character varying::text, 'credit_note'::character varying::text, 'payment_receipt'::character varying::text])", name: "check_invoice_artifacts_kind"
  end

  create_table "invoice_billing_profiles", force: :cascade do |t|
    t.boolean "active", default: true, null: false
    t.text "address"
    t.datetime "created_at", null: false
    t.text "default_payment_terms"
    t.string "email"
    t.bigint "finance_book_id", null: false
    t.text "footer_note"
    t.string "invoice_prefix"
    t.integer "invoice_number_width"
    t.boolean "is_default", default: false, null: false
    t.string "legal_name"
    t.integer "logo_byte_size"
    t.string "logo_content_type"
    t.string "logo_sha256"
    t.string "logo_storage_key"
    t.string "name", null: false
    t.bigint "organization_id", null: false
    t.text "payment_instructions"
    t.string "phone"
    t.string "remit_to"
    t.datetime "updated_at", null: false
    t.string "website"
    t.string "numbering_style", default: "yearly", null: false
    t.integer "next_invoice_number", default: 1, null: false
    t.jsonb "service_catalog", default: [], null: false
    t.string "invoice_theme", default: "classic", null: false
    t.string "accent_color"
    t.string "logo_size", default: "medium", null: false
    t.boolean "show_service_period", default: true, null: false
    t.boolean "show_item_column", default: true, null: false
    t.boolean "show_how_to_pay", default: true, null: false
    t.string "logo_scan_status", default: "not_scanned", null: false
    t.index ["finance_book_id", "is_default"], name: "index_invoice_billing_profiles_one_default_per_book", unique: true, where: "(is_default = true)"
    t.index ["finance_book_id", "name"], name: "index_invoice_billing_profiles_on_finance_book_id_and_name", unique: true
    t.index ["finance_book_id"], name: "index_invoice_billing_profiles_on_finance_book_id"
    t.index ["id", "finance_book_id"], name: "index_invoice_billing_profiles_on_id_and_finance_book_id", unique: true
    t.index ["logo_scan_status", "updated_at"], name: "idx_invoice_billing_profiles_pending_scans", where: "((logo_scan_status)::text = 'pending'::text)"
    t.index ["logo_storage_key"], name: "index_invoice_billing_profiles_on_logo_storage_key", unique: true
    t.index ["organization_id"], name: "index_invoice_billing_profiles_on_organization_id"
    t.check_constraint "(numbering_style::text = ANY (ARRAY['yearly'::character varying::text, 'continuing'::character varying::text])) AND next_invoice_number > 0", name: "invoice_numbering_valid"
    t.check_constraint "accent_color IS NULL OR accent_color::text ~ '^#[0-9A-F]{6}$'::text", name: "invoice_billing_profile_accent_color_valid"
    t.check_constraint "invoice_number_width IS NULL OR invoice_number_width >= 1 AND invoice_number_width <= 12", name: "invoice_billing_profile_number_width_valid"
    t.check_constraint "invoice_theme::text = ANY (ARRAY['classic'::character varying::text, 'modern'::character varying::text, 'professional'::character varying::text, 'banner'::character varying::text])", name: "invoice_billing_profile_theme_valid"
    t.check_constraint "logo_scan_status::text = ANY (ARRAY['not_scanned'::character varying::text, 'pending'::character varying::text, 'clean'::character varying::text, 'infected'::character varying::text, 'error'::character varying::text])", name: "invoice_billing_profiles_logo_scan_status_check"
    t.check_constraint "logo_size::text = ANY (ARRAY['small'::character varying::text, 'medium'::character varying::text, 'large'::character varying::text])", name: "invoice_billing_profile_logo_size_valid"
  end

  create_table "invoice_chat_messages", force: :cascade do |t|
    t.text "content", null: false
    t.datetime "created_at", null: false
    t.boolean "has_preview", default: false, null: false
    t.jsonb "image_urls", default: [], null: false
    t.bigint "invoice_chat_session_id", null: false
    t.jsonb "preview", default: {}, null: false
    t.integer "preview_version"
    t.string "role", null: false
    t.datetime "updated_at", null: false
    t.string "scan_status", default: "not_scanned", null: false
    t.index ["invoice_chat_session_id", "created_at"], name: "idx_invoice_chat_messages_on_session_created"
    t.index ["invoice_chat_session_id"], name: "index_invoice_chat_messages_on_invoice_chat_session_id"
    t.index ["scan_status", "updated_at"], name: "idx_invoice_chat_messages_pending_scans", where: "((scan_status)::text = 'pending'::text)"
    t.check_constraint "role::text = ANY (ARRAY['user'::character varying::text, 'assistant'::character varying::text])", name: "check_invoice_chat_messages_role"
    t.check_constraint "scan_status::text = ANY (ARRAY['not_scanned'::character varying::text, 'pending'::character varying::text, 'clean'::character varying::text, 'infected'::character varying::text, 'error'::character varying::text])", name: "invoice_chat_messages_scan_status_check"
  end

  create_table "invoice_chat_sessions", force: :cascade do |t|
    t.boolean "archived", default: false, null: false
    t.bigint "company_id"
    t.datetime "created_at", null: false
    t.bigint "created_by_id"
    t.jsonb "current_preview", default: {}, null: false
    t.integer "current_preview_version", default: 0, null: false
    t.bigint "finance_book_id", null: false
    t.bigint "invoice_id"
    t.bigint "invoice_recipient_id"
    t.bigint "organization_id", null: false
    t.string "status", default: "active", null: false
    t.string "title", null: false
    t.datetime "updated_at", null: false
    t.bigint "updated_by_id"
    t.index ["company_id", "archived", "updated_at"], name: "idx_invoice_chat_sessions_on_company_archive_updated"
    t.index ["company_id"], name: "index_invoice_chat_sessions_on_company_id"
    t.index ["created_by_id"], name: "index_invoice_chat_sessions_on_created_by_id"
    t.index ["finance_book_id"], name: "index_invoice_chat_sessions_on_finance_book_id"
    t.index ["invoice_id"], name: "index_invoice_chat_sessions_on_invoice_id"
    t.index ["invoice_recipient_id"], name: "index_invoice_chat_sessions_on_invoice_recipient_id"
    t.index ["organization_id", "archived", "updated_at"], name: "idx_invoice_chat_sessions_on_org_archive_updated"
    t.index ["organization_id"], name: "index_invoice_chat_sessions_on_organization_id"
    t.index ["updated_by_id"], name: "index_invoice_chat_sessions_on_updated_by_id"
    t.check_constraint "status::text = ANY (ARRAY['active'::character varying::text, 'invoice_created'::character varying::text, 'archived'::character varying::text])", name: "check_invoice_chat_sessions_status"
  end

  create_table "invoice_credit_notes", force: :cascade do |t|
    t.datetime "created_at", null: false
    t.string "credit_number", null: false
    t.string "currency", default: "USD", null: false
    t.bigint "invoice_id", null: false
    t.date "issue_date", null: false
    t.bigint "issued_by_id"
    t.bigint "organization_id", null: false
    t.text "reason", null: false
    t.string "status", default: "issued", null: false
    t.decimal "total_amount", precision: 14, scale: 2, null: false
    t.datetime "updated_at", null: false
    t.text "void_reason"
    t.datetime "voided_at"
    t.bigint "voided_by_id"
    t.index ["invoice_id", "issue_date"], name: "idx_invoice_credit_notes_invoice_date"
    t.index ["invoice_id"], name: "index_invoice_credit_notes_on_invoice_id"
    t.index ["issued_by_id"], name: "index_invoice_credit_notes_on_issued_by_id"
    t.index ["organization_id", "credit_number"], name: "idx_invoice_credit_notes_unique_number", unique: true
    t.index ["organization_id"], name: "index_invoice_credit_notes_on_organization_id"
    t.index ["voided_by_id"], name: "index_invoice_credit_notes_on_voided_by_id"
    t.check_constraint "status::text = ANY (ARRAY['issued'::character varying::text, 'voided'::character varying::text])", name: "check_invoice_credit_notes_status"
    t.check_constraint "total_amount > 0::numeric", name: "check_invoice_credit_notes_positive_amount"
  end

  create_table "invoice_deliveries", force: :cascade do |t|
    t.string "channel", null: false
    t.datetime "created_at", null: false
    t.datetime "delivered_at", null: false
    t.text "email_body"
    t.text "email_subject"
    t.bigint "invoice_artifact_id"
    t.bigint "invoice_id", null: false
    t.text "notes"
    t.bigint "organization_id", null: false
    t.string "provider_reference"
    t.string "recipient"
    t.bigint "recorded_by_id"
    t.datetime "updated_at", null: false
    t.index ["invoice_artifact_id"], name: "index_invoice_deliveries_on_invoice_artifact_id"
    t.index ["invoice_id", "delivered_at"], name: "idx_invoice_deliveries_invoice_date"
    t.index ["invoice_id"], name: "index_invoice_deliveries_on_invoice_id"
    t.index ["organization_id"], name: "index_invoice_deliveries_on_organization_id"
    t.index ["recorded_by_id"], name: "index_invoice_deliveries_on_recorded_by_id"
    t.check_constraint "channel::text = ANY (ARRAY['email'::character varying::text, 'mail'::character varying::text, 'hand_delivery'::character varying::text, 'portal'::character varying::text, 'other'::character varying::text])", name: "check_invoice_deliveries_channel"
  end

  create_table "invoice_events", force: :cascade do |t|
    t.bigint "actor_id"
    t.datetime "created_at", null: false
    t.string "event_type", null: false
    t.bigint "invoice_id", null: false
    t.jsonb "metadata", default: {}, null: false
    t.datetime "occurred_at", null: false
    t.bigint "organization_id", null: false
    t.datetime "updated_at", null: false
    t.index ["actor_id"], name: "index_invoice_events_on_actor_id"
    t.index ["invoice_id", "occurred_at", "id"], name: "idx_invoice_events_timeline"
    t.index ["invoice_id"], name: "index_invoice_events_on_invoice_id"
    t.index ["organization_id"], name: "index_invoice_events_on_organization_id"
  end

  create_table "invoice_line_items", force: :cascade do |t|
    t.decimal "amount", precision: 12, scale: 2, default: "0.0", null: false
    t.datetime "created_at", null: false
    t.text "description", null: false
    t.bigint "invoice_id", null: false
    t.integer "position", default: 0, null: false
    t.decimal "quantity", precision: 12, scale: 2, default: "1.0", null: false
    t.decimal "rate", precision: 12, scale: 2, default: "0.0", null: false
    t.date "service_date"
    t.datetime "updated_at", null: false
    t.string "line_kind", default: "service_fee", null: false
    t.string "item_name", default: "", null: false
    t.text "description_template"
    t.boolean "reimbursement_review_required", default: false, null: false
    t.index ["invoice_id", "position"], name: "index_invoice_line_items_on_invoice_id_and_position"
    t.index ["invoice_id"], name: "index_invoice_line_items_on_invoice_id"
    t.check_constraint "line_kind::text = ANY (ARRAY['service_fee'::character varying::text, 'reimbursement'::character varying::text])", name: "invoice_line_kind_valid"
  end

  create_table "invoice_number_sequences", force: :cascade do |t|
    t.datetime "created_at", null: false
    t.bigint "invoice_billing_profile_id", null: false
    t.integer "last_number", default: 0, null: false
    t.integer "sequence_year", null: false
    t.datetime "updated_at", null: false
    t.index ["invoice_billing_profile_id", "sequence_year"], name: "idx_invoice_number_sequences_unique_year", unique: true
    t.index ["invoice_billing_profile_id"], name: "index_invoice_number_sequences_on_invoice_billing_profile_id"
    t.check_constraint "last_number >= 0", name: "check_invoice_number_sequence_last_number"
    t.check_constraint "sequence_year >= 1900 AND sequence_year <= 9999", name: "check_invoice_number_sequence_year"
  end

  create_table "invoice_payments", force: :cascade do |t|
    t.decimal "amount", precision: 14, scale: 2, null: false
    t.datetime "created_at", null: false
    t.string "currency", default: "USD", null: false
    t.bigint "invoice_id", null: false
    t.text "notes"
    t.bigint "organization_id", null: false
    t.string "payment_method", null: false
    t.date "received_on", null: false
    t.bigint "recorded_by_id"
    t.string "reference_number"
    t.text "reversal_reason"
    t.datetime "reversed_at"
    t.bigint "reversed_by_id"
    t.boolean "system_generated", default: false, null: false
    t.datetime "updated_at", null: false
    t.index ["invoice_id", "received_on"], name: "idx_invoice_payments_on_invoice_received"
    t.index ["invoice_id"], name: "index_invoice_payments_on_invoice_id"
    t.index ["organization_id"], name: "index_invoice_payments_on_organization_id"
    t.index ["recorded_by_id"], name: "index_invoice_payments_on_recorded_by_id"
    t.index ["reversed_by_id"], name: "index_invoice_payments_on_reversed_by_id"
    t.check_constraint "amount > 0::numeric", name: "check_invoice_payments_positive_amount"
    t.check_constraint "payment_method::text = ANY (ARRAY['cash'::character varying::text, 'check'::character varying::text, 'ach'::character varying::text, 'card'::character varying::text, 'wire'::character varying::text, 'adjustment'::character varying::text, 'legacy'::character varying::text, 'other'::character varying::text])", name: "check_invoice_payments_method"
    t.check_constraint "reversed_at IS NULL AND reversed_by_id IS NULL AND reversal_reason IS NULL OR reversed_at IS NOT NULL AND reversal_reason IS NOT NULL", name: "check_invoice_payments_reversal_fields"
  end

  create_table "invoice_recipients", force: :cascade do |t|
    t.boolean "active", default: true, null: false
    t.text "address"
    t.bigint "company_id"
    t.datetime "created_at", null: false
    t.decimal "default_rate", precision: 12, scale: 2
    t.string "email"
    t.bigint "finance_book_id", null: false
    t.string "invoice_prefix"
    t.string "name", null: false
    t.text "notes"
    t.bigint "organization_id", null: false
    t.text "payment_terms"
    t.string "template_type", default: "standard", null: false
    t.datetime "updated_at", null: false
    t.boolean "tax_practice_origin", default: false, null: false
    t.index ["company_id", "name"], name: "index_invoice_recipients_on_company_id_and_name"
    t.index ["company_id"], name: "index_invoice_recipients_on_company_id"
    t.index ["finance_book_id"], name: "index_invoice_recipients_on_finance_book_id"
    t.index ["id", "finance_book_id"], name: "index_invoice_recipients_on_id_and_finance_book_id", unique: true
    t.index ["id"], name: "idx_invoice_recipients_tax_practice_origin", where: "tax_practice_origin"
    t.index ["organization_id", "name"], name: "index_invoice_recipients_on_org_name"
    t.index ["organization_id"], name: "index_invoice_recipients_on_organization_id"
  end

  create_table "invoice_recurrences", force: :cascade do |t|
    t.boolean "active", default: true, null: false
    t.datetime "created_at", null: false
    t.bigint "created_by_id"
    t.integer "due_after_days", default: 30, null: false
    t.date "ends_on"
    t.bigint "finance_book_id", null: false
    t.integer "interval_count", default: 1, null: false
    t.string "interval_unit", null: false
    t.date "next_on", null: false
    t.integer "occurrence_index", default: 0, null: false
    t.bigint "organization_id", null: false
    t.bigint "source_invoice_id", null: false
    t.date "start_on", null: false
    t.string "time_zone", default: "Pacific/Guam", null: false
    t.datetime "updated_at", null: false
    t.index ["active", "next_on"], name: "index_invoice_recurrences_on_active_and_next_on"
    t.index ["created_by_id"], name: "index_invoice_recurrences_on_created_by_id"
    t.index ["finance_book_id"], name: "index_invoice_recurrences_on_finance_book_id"
    t.index ["organization_id"], name: "index_invoice_recurrences_on_organization_id"
    t.index ["source_invoice_id"], name: "index_active_invoice_recurrences_on_source", unique: true, where: "(active = true)"
    t.index ["source_invoice_id"], name: "index_invoice_recurrences_on_source_invoice_id"
    t.check_constraint "interval_count > 0 AND due_after_days >= 0 AND occurrence_index >= 0", name: "check_invoice_recurrence_numbers"
    t.check_constraint "interval_unit::text = ANY (ARRAY['week'::character varying::text, 'month'::character varying::text])", name: "check_invoice_recurrence_unit"
  end

  create_table "invoice_send_schedules", force: :cascade do |t|
    t.integer "attempts", default: 0, null: false
    t.datetime "claimed_at"
    t.datetime "created_at", null: false
    t.bigint "created_by_id"
    t.bigint "finance_book_id", null: false
    t.datetime "first_claimed_at"
    t.bigint "invoice_id", null: false
    t.text "last_error"
    t.bigint "organization_id", null: false
    t.string "provider_reference"
    t.jsonb "recipients", default: [], null: false
    t.text "rendered_body"
    t.text "rendered_subject"
    t.string "reply_to_email"
    t.datetime "send_at", null: false
    t.string "sender_email"
    t.datetime "sent_at"
    t.string "status", default: "pending", null: false
    t.datetime "updated_at", null: false
    t.index ["created_by_id"], name: "index_invoice_send_schedules_on_created_by_id"
    t.index ["finance_book_id"], name: "index_invoice_send_schedules_on_finance_book_id"
    t.index ["invoice_id"], name: "index_invoice_send_schedules_on_invoice_id"
    t.index ["organization_id"], name: "index_invoice_send_schedules_on_organization_id"
    t.index ["status", "send_at"], name: "index_invoice_send_schedules_on_status_and_send_at"
    t.check_constraint "status::text = ANY (ARRAY['pending'::character varying::text, 'queued'::character varying::text, 'sending'::character varying::text, 'sent'::character varying::text, 'failed'::character varying::text, 'cancelled'::character varying::text])", name: "check_invoice_send_schedule_status"
  end

  create_table "invoices", force: :cascade do |t|
    t.boolean "archived", default: false, null: false
    t.datetime "archived_at"
    t.bigint "company_id"
    t.datetime "created_at", null: false
    t.bigint "created_by_id"
    t.string "currency", default: "USD", null: false
    t.string "customer_reference"
    t.string "discount_type", default: "none", null: false
    t.decimal "discount_value", precision: 12, scale: 2, default: "0.0", null: false
    t.date "due_date"
    t.text "email_body"
    t.string "email_subject"
    t.bigint "finance_book_id", null: false
    t.datetime "generated_at"
    t.bigint "invoice_billing_profile_id", null: false
    t.date "invoice_date", null: false
    t.string "invoice_number", null: false
    t.bigint "invoice_recipient_id", null: false
    t.bigint "invoice_recurrence_id"
    t.datetime "issued_at"
    t.string "legacy_status"
    t.integer "lock_version", default: 0, null: false
    t.text "notes"
    t.bigint "organization_id", null: false
    t.string "origin", default: "native", null: false
    t.datetime "paid_at"
    t.text "payment_terms"
    t.date "recurrence_on"
    t.datetime "sent_at"
    t.date "service_period_end"
    t.date "service_period_start"
    t.jsonb "snapshot", default: {}, null: false
    t.integer "snapshot_version", default: 1, null: false
    t.jsonb "source_metadata", default: {}, null: false
    t.string "status", default: "draft", null: false
    t.decimal "total_amount", precision: 12, scale: 2, default: "0.0", null: false
    t.datetime "updated_at", null: false
    t.bigint "updated_by_id"
    t.datetime "voided_at"
    t.boolean "due_date_manual", default: false, null: false
    t.boolean "service_period_manual", default: false, null: false
    t.boolean "tax_practice_origin", default: false, null: false
    t.index "invoice_billing_profile_id, ltrim((invoice_number)::text, '0'::text)", name: "index_invoices_on_billing_profile_normalized_number", unique: true, where: "((invoice_number)::text ~ '^[0-9]+$'::text)"
    t.index ["company_id", "invoice_date"], name: "index_invoices_on_company_id_and_invoice_date"
    t.index ["company_id", "status"], name: "index_invoices_on_company_id_and_status"
    t.index ["company_id"], name: "index_invoices_on_company_id"
    t.index ["created_by_id"], name: "index_invoices_on_created_by_id"
    t.index ["finance_book_id"], name: "index_invoices_on_finance_book_id"
    t.index ["id", "finance_book_id"], name: "index_invoices_on_id_and_finance_book_id", unique: true
    t.index ["id", "organization_id"], name: "idx_invoices_tenant_key", unique: true
    t.index ["id"], name: "idx_invoices_tax_practice_origin", where: "tax_practice_origin"
    t.index ["invoice_billing_profile_id", "invoice_number"], name: "index_invoices_on_billing_profile_invoice_number", unique: true
    t.index ["invoice_billing_profile_id", "status", "due_date"], name: "idx_invoices_on_profile_status_due_date"
    t.index ["invoice_billing_profile_id"], name: "index_invoices_on_invoice_billing_profile_id"
    t.index ["invoice_recipient_id"], name: "index_invoices_on_invoice_recipient_id"
    t.index ["invoice_recurrence_id", "recurrence_on"], name: "index_invoices_on_recurrence_occurrence", unique: true, where: "(invoice_recurrence_id IS NOT NULL)"
    t.index ["invoice_recurrence_id"], name: "index_invoices_on_invoice_recurrence_id"
    t.index ["organization_id", "archived", "invoice_date"], name: "idx_invoices_on_org_archive_invoice_date"
    t.index ["organization_id", "invoice_date"], name: "index_invoices_on_org_invoice_date"
    t.index ["organization_id", "status"], name: "index_invoices_on_org_status"
    t.index ["organization_id"], name: "index_invoices_on_organization_id"
    t.index ["updated_by_id"], name: "index_invoices_on_updated_by_id"
    t.check_constraint "discount_type::text = ANY (ARRAY['none'::character varying::text, 'percent'::character varying::text, 'amount'::character varying::text])", name: "check_invoices_discount_type"
    t.check_constraint "discount_value >= 0::numeric", name: "check_invoices_discount_value"
    t.check_constraint "origin::text = ANY (ARRAY['native'::character varying::text, 'imported'::character varying::text])", name: "check_invoices_origin"
    t.check_constraint "status::text = ANY (ARRAY['draft'::character varying::text, 'open'::character varying::text, 'voided'::character varying::text, 'uncollectible'::character varying::text])", name: "check_invoices_status"
  end

  create_table "legacy_tax_id_mappings", force: :cascade do |t|
    t.bigint "organization_id", null: false
    t.string "entity_type", null: false
    t.bigint "legacy_id", null: false
    t.bigint "native_id", null: false
    t.datetime "created_at", null: false
    t.datetime "updated_at", null: false
    t.index ["organization_id", "entity_type", "legacy_id"], name: "idx_legacy_tax_id_mappings_legacy", unique: true
    t.index ["organization_id", "entity_type", "native_id"], name: "idx_legacy_tax_id_mappings_native"
    t.index ["organization_id", "entity_type", "native_id"], name: "idx_legacy_tax_id_mappings_native_unique", unique: true, where: "((entity_type)::text <> 'tax_user'::text)"
    t.check_constraint "entity_type::text = ANY (ARRAY['tax_client'::character varying, 'practice_service_type'::character varying, 'practice_service_task'::character varying, 'practice_operation_template_task'::character varying, 'tax_return'::character varying, 'tax_user'::character varying]::text[])", name: "legacy_tax_id_mappings_entity_type_check"
    t.check_constraint "legacy_id > 0", name: "legacy_tax_id_mappings_legacy_id_check"
    t.check_constraint "native_id > 0", name: "legacy_tax_id_mappings_native_id_check"
  end

  create_table "loan_transactions", force: :cascade do |t|
    t.decimal "amount", precision: 10, scale: 2, null: false
    t.decimal "balance_after", precision: 10, scale: 2
    t.decimal "balance_before", precision: 10, scale: 2
    t.datetime "created_at", null: false
    t.bigint "employee_loan_id", null: false
    t.text "notes"
    t.bigint "pay_period_id"
    t.bigint "payroll_item_id"
    t.bigint "recorded_by_id"
    t.bigint "reverses_transaction_id"
    t.string "source", null: false
    t.date "transaction_date", null: false
    t.string "transaction_type", null: false
    t.datetime "updated_at", null: false
    t.bigint "company_id", null: false
    t.index ["company_id", "employee_loan_id"], name: "index_loan_transactions_on_company_id_and_employee_loan_id"
    t.index ["employee_loan_id", "pay_period_id"], name: "idx_loan_txns_on_loan_and_pp"
    t.index ["employee_loan_id", "payroll_item_id"], name: "idx_loan_txns_unique_payroll_payment", unique: true, where: "(((source)::text = 'payroll'::text) AND ((transaction_type)::text = 'payment'::text) AND (payroll_item_id IS NOT NULL))"
    t.index ["employee_loan_id"], name: "index_loan_transactions_on_employee_loan_id"
    t.index ["id", "employee_loan_id", "company_id"], name: "idx_loan_transactions_loan_key", unique: true
    t.index ["pay_period_id"], name: "index_loan_transactions_on_pay_period_id"
    t.index ["payroll_item_id"], name: "index_loan_transactions_on_payroll_item_id"
    t.index ["recorded_by_id"], name: "index_loan_transactions_on_recorded_by_id"
    t.index ["reverses_transaction_id"], name: "index_loan_transactions_on_reverses_transaction_id", unique: true
    t.index ["transaction_type"], name: "index_loan_transactions_on_transaction_type"
    t.check_constraint "balance_before IS NULL AND balance_after IS NULL OR balance_before IS NOT NULL AND balance_after IS NOT NULL", name: "loan_transactions_balance_pair"
    t.check_constraint "source::text = ANY (ARRAY['opening_balance'::character varying::text, 'payroll'::character varying::text, 'manual'::character varying::text])", name: "loan_transactions_source_check"
  end

  create_table "new_hire_report_submission_items", force: :cascade do |t|
    t.bigint "company_id", null: false
    t.bigint "new_hire_report_submission_id"
    t.bigint "employee_hr_task_id", null: false
    t.bigint "employment_event_id"
    t.date "first_work_day", null: false
    t.date "first_compensated_on", null: false
    t.string "result"
    t.datetime "created_at", null: false
    t.datetime "updated_at", null: false
    t.index ["company_id", "employee_hr_task_id"], name: "idx_on_company_id_employee_hr_task_id_7ae461f7d8"
    t.index ["company_id", "new_hire_report_submission_id", "employee_hr_task_id"], name: "idx_csed_item_once_per_submission", unique: true, nulls_not_distinct: true
    t.check_constraint "(result IS NULL) = (new_hire_report_submission_id IS NULL)", name: "csed_submission_items_evidence"
    t.check_constraint "result::text = ANY (ARRAY['submitted'::character varying::text, 'accepted'::character varying::text, 'rejected'::character varying::text, 'resubmit'::character varying::text])", name: "csed_submission_items_result"
  end

  create_table "new_hire_report_submissions", force: :cascade do |t|
    t.bigint "company_id", null: false
    t.date "submitted_on", null: false
    t.string "channel", null: false
    t.string "submitted_by_name", null: false
    t.string "reference"
    t.bigint "recorded_by_id", null: false
    t.datetime "created_at", null: false
    t.datetime "updated_at", null: false
    t.index ["id", "company_id"], name: "index_new_hire_report_submissions_on_id_and_company_id", unique: true
    t.index ["recorded_by_id"], name: "index_new_hire_report_submissions_on_recorded_by_id"
    t.check_constraint "channel::text = ANY (ARRAY['mail'::character varying::text, 'fax'::character varying::text, 'electronic'::character varying::text, 'other'::character varying::text])", name: "new_hire_report_submissions_channel"
  end

  create_table "non_employee_check_edits", force: :cascade do |t|
    t.jsonb "after", default: {}, null: false
    t.jsonb "before", default: {}, null: false
    t.jsonb "changed_fields", default: [], null: false
    t.datetime "created_at", null: false
    t.bigint "edited_by_id"
    t.bigint "non_employee_check_id", null: false
    t.string "reason"
    t.bigint "company_id", null: false
    t.index ["company_id", "non_employee_check_id"], name: "idx_on_company_id_non_employee_check_id_0192afa711"
    t.index ["created_at"], name: "index_non_employee_check_edits_on_created_at"
    t.index ["edited_by_id"], name: "index_non_employee_check_edits_on_edited_by_id"
    t.index ["non_employee_check_id"], name: "index_non_employee_check_edits_on_non_employee_check_id"
  end

  create_table "non_employee_check_line_items", force: :cascade do |t|
    t.decimal "amount", precision: 10, scale: 2, null: false
    t.datetime "created_at", null: false
    t.string "description", null: false
    t.bigint "non_employee_check_id", null: false
    t.integer "position", default: 0, null: false
    t.string "reference_number"
    t.string "service_period"
    t.datetime "updated_at", null: false
    t.bigint "company_id", null: false
    t.index ["company_id", "non_employee_check_id"], name: "idx_on_company_id_non_employee_check_id_26324526eb"
    t.index ["non_employee_check_id", "position"], name: "idx_ne_check_line_items_on_check_position"
    t.index ["non_employee_check_id"], name: "idx_ne_check_line_items_on_check"
    t.check_constraint "amount > 0::numeric", name: "non_employee_check_line_items_amount_positive"
  end

  create_table "non_employee_check_supersessions", force: :cascade do |t|
    t.bigint "company_id", null: false
    t.datetime "created_at", null: false
    t.bigint "non_employee_check_id", null: false
    t.bigint "payroll_item_id", null: false
    t.text "reason", null: false
    t.bigint "user_id", null: false
    t.jsonb "verified_facts", default: {}, null: false
    t.index ["company_id"], name: "index_non_employee_check_supersessions_on_company_id"
    t.index ["non_employee_check_id"], name: "idx_on_non_employee_check_id_9b0b859cc0", unique: true
    t.index ["payroll_item_id"], name: "index_non_employee_check_supersessions_on_payroll_item_id", unique: true
    t.index ["user_id"], name: "index_non_employee_check_supersessions_on_user_id"
  end

  create_table "non_employee_checks", force: :cascade do |t|
    t.decimal "amount", precision: 10, scale: 2, null: false
    t.string "auto_generated_type"
    t.string "check_number"
    t.string "check_type", null: false
    t.bigint "company_id", null: false
    t.string "confirmation_number"
    t.datetime "created_at", null: false
    t.bigint "created_by_id"
    t.text "description"
    t.date "due_date"
    t.string "memo"
    t.datetime "paid_at"
    t.bigint "paid_by_id"
    t.bigint "pay_period_id"
    t.string "payable_to", null: false
    t.bigint "payee_employee_id"
    t.date "payment_date"
    t.string "payment_method", default: "check", null: false
    t.string "payment_period_type", default: "none", null: false
    t.datetime "prepared_at"
    t.datetime "prepared_source_updated_at"
    t.integer "print_count", default: 0, null: false
    t.datetime "printed_at"
    t.string "reference_number"
    t.integer "tax_month"
    t.integer "tax_quarter"
    t.integer "tax_year"
    t.datetime "updated_at", null: false
    t.string "void_reason"
    t.boolean "voided", default: false, null: false
    t.datetime "voided_at"
    t.index ["auto_generated_type"], name: "index_non_employee_checks_on_auto_generated_type", where: "(auto_generated_type IS NOT NULL)"
    t.index ["check_type"], name: "index_non_employee_checks_on_check_type"
    t.index ["company_id", "check_number"], name: "idx_ne_checks_on_company_check_num", unique: true, where: "(check_number IS NOT NULL)"
    t.index ["company_id", "payee_employee_id"], name: "idx_ne_checks_on_company_payee_employee", where: "(payee_employee_id IS NOT NULL)"
    t.index ["company_id", "payment_date"], name: "idx_ne_checks_on_company_payment_date"
    t.index ["company_id", "payment_period_type", "tax_year", "tax_month"], name: "idx_ne_checks_on_company_month"
    t.index ["company_id", "payment_period_type", "tax_year", "tax_quarter"], name: "idx_ne_checks_on_company_quarter"
    t.index ["company_id"], name: "index_non_employee_checks_on_company_id"
    t.index ["created_by_id"], name: "index_non_employee_checks_on_created_by_id"
    t.index ["id", "company_id"], name: "index_non_employee_checks_on_id_and_company_id", unique: true
    t.index ["paid_by_id"], name: "index_non_employee_checks_on_paid_by_id"
    t.index ["pay_period_id", "company_id", "auto_generated_type"], name: "idx_unique_non_voided_auto_generated_per_period", unique: true, where: "((auto_generated_type IS NOT NULL) AND (voided = false))"
    t.index ["pay_period_id"], name: "index_non_employee_checks_on_pay_period_id"
    t.check_constraint "paid_at IS NULL AND paid_by_id IS NULL OR paid_at IS NOT NULL AND paid_by_id IS NOT NULL", name: "non_employee_checks_paid_actor_check"
    t.check_constraint "paid_at IS NULL OR NOT (payment_method::text = ANY (ARRAY['ach'::character varying::text, 'eftps'::character varying::text, 'wire'::character varying::text, 'card'::character varying::text])) OR NULLIF(btrim(confirmation_number::text), ''::text) IS NOT NULL", name: "non_employee_checks_paid_electronic_confirmation_check"
    t.check_constraint "paid_at IS NULL OR payment_date IS NOT NULL", name: "non_employee_checks_paid_date_check"
    t.check_constraint "paid_at IS NULL OR payment_method::text <> 'check'::text OR printed_at IS NOT NULL OR prepared_at IS NOT NULL", name: "non_employee_checks_paid_paper_prepared_check"
    t.check_constraint "payment_method::text = ANY (ARRAY['check'::character varying::text, 'ach'::character varying::text, 'eftps'::character varying::text, 'wire'::character varying::text, 'card'::character varying::text, 'cash'::character varying::text, 'other'::character varying::text])", name: "non_employee_checks_payment_method_check"
    t.check_constraint "payment_period_type::text = ANY (ARRAY['none'::character varying::text, 'pay_period'::character varying::text, 'month'::character varying::text, 'quarter'::character varying::text, 'year'::character varying::text])", name: "non_employee_checks_payment_period_type_check"
    t.check_constraint "tax_month IS NULL OR tax_month >= 1 AND tax_month <= 12", name: "non_employee_checks_tax_month_check"
    t.check_constraint "tax_quarter IS NULL OR tax_quarter >= 1 AND tax_quarter <= 4", name: "non_employee_checks_tax_quarter_check"
  end

  create_table "operational_queue_probes", force: :cascade do |t|
    t.integer "attempt_count", default: 0, null: false
    t.datetime "completed_at"
    t.datetime "created_at", null: false
    t.integer "effect_count", default: 0, null: false
    t.datetime "expires_at", null: false
    t.uuid "probe_id", null: false
    t.datetime "updated_at", null: false
    t.index ["probe_id"], name: "index_operational_queue_probes_on_probe_id", unique: true
    t.check_constraint "attempt_count >= 0", name: "operational_queue_probes_attempt_count_nonnegative"
    t.check_constraint "effect_count = 0 AND completed_at IS NULL OR effect_count = 1 AND completed_at IS NOT NULL", name: "operational_queue_probes_completion_consistent"
    t.check_constraint "effect_count >= 0 AND effect_count <= 1", name: "operational_queue_probes_effect_count_range"
  end

  create_table "organization_compliance_clearances", force: :cascade do |t|
    t.bigint "organization_id", null: false
    t.string "kind", null: false
    t.bigint "granted_by_id", null: false
    t.timestamptz "granted_at", null: false
    t.timestamptz "revoked_at"
    t.bigint "revoked_by_id"
    t.text "reason", null: false
    t.text "revoke_reason"
    t.text "reference_note"
    t.datetime "created_at", null: false
    t.datetime "updated_at", null: false
    t.index ["granted_by_id"], name: "index_organization_compliance_clearances_on_granted_by_id"
    t.index ["organization_id", "kind", "granted_at"], name: "idx_organization_compliance_clearances_history"
    t.index ["organization_id", "kind"], name: "idx_organization_compliance_clearances_one_active", unique: true, where: "(revoked_at IS NULL)"
    t.index ["revoked_by_id"], name: "index_organization_compliance_clearances_on_revoked_by_id"
    t.check_constraint "char_length(btrim(reason)) >= 1 AND char_length(btrim(reason)) <= 2000", name: "organization_compliance_clearances_reason_check"
    t.check_constraint "kind::text = 'tax_practice_counsel'::text", name: "organization_compliance_clearances_kind_check"
    t.check_constraint "revoked_at IS NULL AND revoked_by_id IS NULL AND revoke_reason IS NULL OR revoked_at IS NOT NULL AND revoked_at >= granted_at AND revoked_by_id IS NOT NULL AND revoke_reason IS NOT NULL AND char_length(btrim(revoke_reason)) >= 1 AND char_length(btrim(revoke_reason)) <= 2000", name: "organization_compliance_clearances_revoke_fields"
  end

  create_table "organization_config_defaults", force: :cascade do |t|
    t.bigint "organization_id", null: false
    t.date "effective_on", null: false
    t.date "ends_on"
    t.datetime "superseded_at"
    t.integer "version", null: false
    t.integer "lock_version", default: 0, null: false
    t.jsonb "options", default: {}, null: false
    t.bigint "changed_by_id"
    t.string "reason", limit: 500, null: false
    t.datetime "created_at", null: false
    t.datetime "updated_at", null: false
    t.index ["changed_by_id"], name: "index_organization_config_defaults_on_changed_by_id"
    t.index ["organization_id", "effective_on"], name: "idx_organization_config_defaults_timeline"
    t.index ["organization_id", "version"], name: "idx_organization_config_defaults_org_version", unique: true
    t.check_constraint "char_length(btrim(reason::text)) >= 1 AND char_length(btrim(reason::text)) <= 500", name: "organization_config_defaults_reason_check"
    t.check_constraint "ends_on IS NULL OR ends_on >= effective_on", name: "organization_config_defaults_ends_on_check"
    t.check_constraint "jsonb_typeof(options) = 'object'::text", name: "organization_config_defaults_options_object"
    t.check_constraint "version > 0", name: "organization_config_defaults_version_check"
    t.exclusion_constraint "organization_id WITH =, daterange(effective_on, ends_on, '[]'::text) WITH &&", where: "superseded_at IS NULL", using: :gist, name: "organization_config_defaults_no_overlap"
  end

  create_table "organization_entitlements", force: :cascade do |t|
    t.bigint "organization_id", null: false
    t.date "effective_on", null: false
    t.date "ends_on"
    t.datetime "superseded_at"
    t.integer "version", null: false
    t.integer "lock_version", default: 0, null: false
    t.string "enforcement_mode", default: "advisory", null: false
    t.jsonb "enabled_module_keys", default: [], null: false
    t.jsonb "limits", default: {}, null: false
    t.date "seasonal_seats_active_until"
    t.bigint "changed_by_id"
    t.string "reason", limit: 500, null: false
    t.datetime "created_at", null: false
    t.datetime "updated_at", null: false
    t.index ["changed_by_id"], name: "index_organization_entitlements_on_changed_by_id"
    t.index ["organization_id", "version"], name: "idx_organization_entitlements_org_version", unique: true
    t.index ["organization_id"], name: "idx_organization_entitlements_one_current", unique: true, where: "(superseded_at IS NULL)"
    t.check_constraint "char_length(btrim(reason::text)) >= 1 AND char_length(btrim(reason::text)) <= 500", name: "organization_entitlements_reason_check"
    t.check_constraint "ends_on IS NULL OR ends_on >= effective_on", name: "organization_entitlements_ends_on_check"
    t.check_constraint "enforcement_mode::text = ANY (ARRAY['advisory'::character varying::text, 'enforced'::character varying::text])", name: "organization_entitlements_enforcement_mode_check"
    t.check_constraint "jsonb_typeof(enabled_module_keys) = 'array'::text", name: "organization_entitlements_module_keys_array"
    t.check_constraint "jsonb_typeof(limits) = 'object'::text", name: "organization_entitlements_limits_object"
    t.check_constraint "version > 0", name: "organization_entitlements_version_check"
  end

  create_table "organization_fulfillment_step_defaults", force: :cascade do |t|
    t.bigint "organization_id", null: false
    t.jsonb "core_step_defaults", default: {}, null: false
    t.jsonb "custom_item_templates", default: [], null: false
    t.bigint "updated_by_id"
    t.datetime "created_at", null: false
    t.datetime "updated_at", null: false
    t.index ["organization_id"], name: "idx_organization_fulfillment_step_defaults_org", unique: true
    t.index ["updated_by_id"], name: "index_organization_fulfillment_step_defaults_on_updated_by_id"
    t.check_constraint "jsonb_typeof(core_step_defaults) = 'object'::text", name: "organization_fulfillment_step_defaults_core_object"
    t.check_constraint "jsonb_typeof(custom_item_templates) = 'array'::text", name: "organization_fulfillment_step_defaults_templates_array"
  end

  create_table "organization_module_switches", force: :cascade do |t|
    t.bigint "organization_id", null: false
    t.string "key", null: false
    t.datetime "turned_on_at", null: false
    t.bigint "turned_on_by_id"
    t.datetime "turned_off_at"
    t.bigint "turned_off_by_id"
    t.text "off_reason"
    t.jsonb "checks", default: {}, null: false
    t.datetime "created_at", null: false
    t.datetime "updated_at", null: false
    t.index ["organization_id", "key", "turned_on_at"], name: "idx_organization_module_switches_history"
    t.index ["organization_id", "key"], name: "idx_organization_module_switches_open", unique: true, where: "(turned_off_at IS NULL)"
    t.index ["turned_off_by_id"], name: "index_organization_module_switches_on_turned_off_by_id"
    t.index ["turned_on_by_id"], name: "index_organization_module_switches_on_turned_on_by_id"
    t.check_constraint "jsonb_typeof(checks) = 'object'::text", name: "organization_module_switches_checks_object"
    t.check_constraint "key::text = ANY (ARRAY['org.firm_ops.enabled'::character varying::text, 'org.tax_staff_shared_login'::character varying::text, 'org.tax_practice.workspace'::character varying::text, 'org.tax_practice.client_portal'::character varying::text, 'org.tax_practice.public_intake'::character varying::text, 'org.website.publishing'::character varying::text, 'org.tax_practice.native_clock_master'::character varying::text])", name: "organization_module_switches_key_check"
    t.check_constraint "turned_off_at IS NULL AND turned_off_by_id IS NULL AND off_reason IS NULL OR turned_off_at IS NOT NULL AND turned_off_at >= turned_on_at AND off_reason IS NOT NULL AND char_length(btrim(off_reason)) >= 1 AND char_length(btrim(off_reason)) <= 500", name: "organization_module_switches_close_fields"
  end

  create_table "organizations", force: :cascade do |t|
    t.integer "client_limit", default: 3
    t.datetime "created_at", null: false
    t.string "name", null: false
    t.bigint "primary_company_id"
    t.string "slug", null: false
    t.string "status", default: "active", null: false
    t.boolean "tax_staff_shared_login_enabled", default: false, null: false
    t.datetime "updated_at", null: false
    t.boolean "demo", default: false, null: false
    t.string "portal_host_label"
    t.index "lower((portal_host_label)::text)", name: "index_organizations_on_lower_portal_host_label", unique: true, where: "(portal_host_label IS NOT NULL)"
    t.index ["primary_company_id"], name: "index_organizations_on_primary_company_id"
    t.index ["slug"], name: "index_organizations_on_slug", unique: true
    t.index ["status"], name: "index_organizations_on_status"
    t.check_constraint "portal_host_label IS NULL OR portal_host_label::text ~ '^[a-z0-9]([a-z0-9-]{0,61}[a-z0-9])?$'::text AND \"left\"(portal_host_label::text, 4) <> 'xn--'::text", name: "organizations_portal_host_label_check"
  end

  create_table "pay_component_tax_rules", force: :cascade do |t|
    t.boolean "active", default: true, null: false
    t.string "additional_medicare_treatment", null: false
    t.datetime "approved_at"
    t.bigint "approved_by_id"
    t.bigint "company_id"
    t.string "component_key", null: false
    t.string "component_kind", null: false
    t.datetime "created_at", null: false
    t.string "display_name", null: false
    t.date "effective_from", null: false
    t.date "effective_to"
    t.string "fit_treatment", null: false
    t.jsonb "form_941_mapping", default: {}, null: false
    t.string "gl_account_code"
    t.string "medicare_treatment", null: false
    t.string "register_presentation", default: "separate", null: false
    t.string "reimbursement_treatment", null: false
    t.string "retirement_treatment", null: false
    t.string "social_security_treatment", null: false
    t.string "source_name", null: false
    t.string "source_url"
    t.string "swica_treatment", null: false
    t.datetime "updated_at", null: false
    t.string "version", null: false
    t.jsonb "w2_gu_mapping", default: {}, null: false
    t.index ["approved_by_id"], name: "index_pay_component_tax_rules_on_approved_by_id"
    t.index ["company_id", "component_key", "effective_from"], name: "idx_component_rules_company_key_effective"
    t.index ["company_id"], name: "index_pay_component_tax_rules_on_company_id"
    t.index ["component_key", "effective_from"], name: "idx_component_rules_global_key_effective", where: "(company_id IS NULL)"
    t.check_constraint "effective_to IS NULL OR effective_to >= effective_from", name: "component_rules_effective_date_range"
  end

  create_table "pay_period_correction_events", force: :cascade do |t|
    t.string "action_type", null: false
    t.bigint "actor_id"
    t.string "actor_name"
    t.bigint "company_id", null: false
    t.datetime "created_at", null: false
    t.jsonb "financial_snapshot", default: {}, null: false
    t.jsonb "metadata", default: {}, null: false
    t.bigint "pay_period_id", null: false
    t.text "reason", null: false
    t.bigint "resulting_pay_period_id"
    t.datetime "updated_at", null: false
    t.index ["action_type"], name: "index_pay_period_correction_events_on_action_type"
    t.index ["actor_id"], name: "index_pay_period_correction_events_on_actor_id"
    t.index ["company_id"], name: "index_pay_period_correction_events_on_company_id"
    t.index ["created_at"], name: "index_pay_period_correction_events_on_created_at"
    t.index ["pay_period_id", "action_type"], name: "idx_ppce_pay_period_action"
    t.index ["pay_period_id"], name: "index_pay_period_correction_events_on_pay_period_id"
    t.index ["resulting_pay_period_id"], name: "index_pay_period_correction_events_on_resulting_pay_period_id"
  end

  create_table "pay_period_custom_checklist_items", force: :cascade do |t|
    t.bigint "company_id", null: false
    t.bigint "pay_period_id", null: false
    t.string "item_key", null: false
    t.string "label", null: false
    t.string "category", null: false
    t.string "auto_check_signal", default: "none", null: false
    t.bigint "assignee_id"
    t.date "due_on"
    t.boolean "proof_required", default: false, null: false
    t.string "status", default: "pending", null: false
    t.datetime "completed_at"
    t.bigint "completed_by_id"
    t.string "completed_by_name"
    t.text "proof_notes"
    t.integer "position", default: 0, null: false
    t.datetime "created_at", null: false
    t.datetime "updated_at", null: false
    t.index ["assignee_id"], name: "index_pay_period_custom_checklist_items_on_assignee_id"
    t.index ["company_id"], name: "index_pay_period_custom_checklist_items_on_company_id"
    t.index ["completed_by_id"], name: "index_pay_period_custom_checklist_items_on_completed_by_id"
    t.index ["pay_period_id", "item_key"], name: "idx_pay_period_custom_checklist_items_key", unique: true
    t.check_constraint "auto_check_signal::text = ANY (ARRAY['none'::character varying::text, 'eftps_recorded'::character varying::text, 'guam_withholding_recorded'::character varying::text])", name: "pay_period_custom_checklist_items_signal_check"
    t.check_constraint "status::text <> 'completed'::text OR completed_at IS NOT NULL AND completed_by_name IS NOT NULL", name: "pay_period_custom_checklist_items_completed_fields_check"
    t.check_constraint "status::text = 'completed'::text OR completed_at IS NULL AND completed_by_id IS NULL AND completed_by_name IS NULL", name: "pay_period_custom_checklist_items_completion_check"
    t.check_constraint "status::text = ANY (ARRAY['pending'::character varying::text, 'completed'::character varying::text, 'cancelled'::character varying::text])", name: "pay_period_custom_checklist_items_status_check"
  end

  create_table "pay_period_excluded_employees", force: :cascade do |t|
    t.datetime "created_at", null: false
    t.bigint "employee_id", null: false
    t.bigint "excluded_by_id"
    t.bigint "pay_period_id", null: false
    t.string "reason"
    t.datetime "updated_at", null: false
    t.bigint "company_id", null: false
    t.index ["company_id", "pay_period_id"], name: "idx_on_company_id_pay_period_id_239402a9b7"
    t.index ["employee_id"], name: "index_pay_period_excluded_employees_on_employee_id"
    t.index ["excluded_by_id"], name: "index_pay_period_excluded_employees_on_excluded_by_id"
    t.index ["pay_period_id", "employee_id"], name: "idx_pay_period_exclusions_on_period_employee", unique: true
    t.index ["pay_period_id"], name: "index_pay_period_excluded_employees_on_pay_period_id"
  end

  create_table "pay_period_fulfillment_step_events", force: :cascade do |t|
    t.bigint "company_id", null: false
    t.bigint "pay_period_fulfillment_step_id", null: false
    t.bigint "actor_id"
    t.string "event_type", null: false
    t.bigint "client_document_id"
    t.string "from_status"
    t.string "to_status"
    t.text "note"
    t.datetime "occurred_at", null: false
    t.datetime "created_at", null: false
    t.datetime "updated_at", null: false
    t.index ["actor_id"], name: "index_pay_period_fulfillment_step_events_on_actor_id"
    t.index ["company_id", "client_document_id"], name: "idx_pay_period_fulfillment_step_events_document", where: "(client_document_id IS NOT NULL)"
    t.index ["company_id"], name: "index_pay_period_fulfillment_step_events_on_company_id"
    t.index ["pay_period_fulfillment_step_id", "occurred_at"], name: "idx_pay_period_fulfillment_step_events_step"
    t.check_constraint "event_type::text = ANY (ARRAY['generated'::character varying::text, 'assigned'::character varying::text, 'status_changed'::character varying::text, 'proof_attached'::character varying::text, 'proof_replaced'::character varying::text, 'completed'::character varying::text, 'reopened'::character varying::text, 'cancelled'::character varying::text])", name: "pay_period_fulfillment_step_events_event_type_check"
    t.check_constraint "from_status IS NULL OR (from_status::text = ANY (ARRAY['not_started'::character varying::text, 'in_progress'::character varying::text, 'blocked'::character varying::text, 'done'::character varying::text, 'not_applicable'::character varying::text, 'cancelled'::character varying::text]))", name: "pay_period_fulfillment_step_events_from_status_check"
    t.check_constraint "to_status IS NULL OR (to_status::text = ANY (ARRAY['not_started'::character varying::text, 'in_progress'::character varying::text, 'blocked'::character varying::text, 'done'::character varying::text, 'not_applicable'::character varying::text, 'cancelled'::character varying::text]))", name: "pay_period_fulfillment_step_events_to_status_check"
  end

  create_table "pay_period_fulfillment_steps", force: :cascade do |t|
    t.bigint "company_id", null: false
    t.bigint "pay_period_id", null: false
    t.string "step_key", null: false
    t.integer "position", null: false
    t.string "status", default: "not_started", null: false
    t.bigint "assigned_to_id"
    t.date "due_on"
    t.text "calendar_warning"
    t.boolean "proof_required", default: false, null: false
    t.bigint "proof_document_id"
    t.text "proof_note"
    t.text "blocker_reason"
    t.datetime "started_at"
    t.datetime "completed_at"
    t.bigint "completed_by_id"
    t.integer "lock_version", default: 0, null: false
    t.datetime "created_at", null: false
    t.datetime "updated_at", null: false
    t.index ["assigned_to_id"], name: "index_pay_period_fulfillment_steps_on_assigned_to_id"
    t.index ["company_id", "proof_document_id"], name: "idx_pay_period_fulfillment_steps_proof_document", where: "(proof_document_id IS NOT NULL)"
    t.index ["company_id"], name: "index_pay_period_fulfillment_steps_on_company_id"
    t.index ["completed_by_id"], name: "index_pay_period_fulfillment_steps_on_completed_by_id"
    t.index ["id", "company_id"], name: "idx_pay_period_fulfillment_steps_tenant_key", unique: true
    t.index ["pay_period_id", "step_key"], name: "idx_pay_period_fulfillment_steps_key", unique: true
    t.check_constraint "\"position\" =\nCASE step_key\n    WHEN 'prep_tax_checks'::text THEN 1\n    WHEN 'drop_tax_checks'::text THEN 2\n    WHEN 'prep_payroll_checks'::text THEN 3\n    WHEN 'deliver_payroll_checks'::text THEN 4\n    ELSE NULL::integer\nEND", name: "pay_period_fulfillment_steps_position_order_check"
    t.check_constraint "\"position\" >= 1 AND \"position\" <= 4", name: "pay_period_fulfillment_steps_position_check"
    t.check_constraint "status::text <> 'blocked'::text OR length(btrim(COALESCE(blocker_reason, ''::text))) > 0", name: "pay_period_fulfillment_steps_blocker_reason_check"
    t.check_constraint "status::text = ANY (ARRAY['not_started'::character varying::text, 'in_progress'::character varying::text, 'blocked'::character varying::text, 'done'::character varying::text, 'not_applicable'::character varying::text, 'cancelled'::character varying::text])", name: "pay_period_fulfillment_steps_status_check"
    t.check_constraint "step_key::text = ANY (ARRAY['prep_tax_checks'::character varying::text, 'drop_tax_checks'::character varying::text, 'prep_payroll_checks'::character varying::text, 'deliver_payroll_checks'::character varying::text])", name: "pay_period_fulfillment_steps_step_key_check"
  end

  create_table "pay_period_loan_schedule_decisions", force: :cascade do |t|
    t.bigint "company_id", null: false
    t.bigint "pay_period_id", null: false
    t.string "decision", null: false
    t.jsonb "covers", default: [], null: false
    t.text "reason", null: false
    t.bigint "decided_by_id", null: false
    t.datetime "revoked_at"
    t.bigint "revoked_by_id"
    t.text "revoke_reason"
    t.datetime "created_at", null: false
    t.datetime "updated_at", null: false
    t.index ["company_id", "pay_period_id"], name: "idx_loan_schedule_decisions_company_pay_period"
    t.index ["decided_by_id"], name: "idx_loan_schedule_decisions_decided_by"
    t.index ["id", "company_id"], name: "idx_loan_schedule_decisions_tenant_key", unique: true
    t.index ["id", "pay_period_id", "company_id"], name: "idx_loan_schedule_decisions_period_key", unique: true
    t.index ["pay_period_id"], name: "idx_loan_schedule_one_active_decision", unique: true, where: "((revoked_at IS NULL) AND ((decision)::text <> 'take_missed_month'::text))"
    t.index ["revoked_by_id"], name: "idx_loan_schedule_decisions_revoked_by"
    t.check_constraint "char_length(btrim(reason)) >= 5 AND char_length(btrim(reason)) <= 500", name: "loan_schedule_decisions_reason_length"
    t.check_constraint "decision::text = 'take_missed_month'::text AND jsonb_typeof(covers) = 'array'::text AND jsonb_array_length(covers) > 0 OR decision::text <> 'take_missed_month'::text AND covers = '[]'::jsonb", name: "loan_schedule_decisions_covers_shape"
    t.check_constraint "decision::text = ANY (ARRAY['scheduled_payday'::character varying::text, 'not_scheduled_payday'::character varying::text, 'take_missed_month'::character varying::text, 'collect_carried_on_run'::character varying::text])", name: "loan_schedule_decisions_decision_check"
    t.check_constraint "revoked_at IS NULL AND revoked_by_id IS NULL AND revoke_reason IS NULL OR revoked_at IS NOT NULL AND revoked_by_id IS NOT NULL AND revoke_reason IS NOT NULL AND char_length(btrim(revoke_reason)) >= 5 AND char_length(btrim(revoke_reason)) <= 500", name: "loan_schedule_decisions_revoke_shape"
  end

  create_table "pay_period_verification_acknowledgements", force: :cascade do |t|
    t.bigint "company_id", null: false
    t.bigint "pay_period_id", null: false
    t.bigint "employee_verification_item_id", null: false
    t.bigint "employee_id", null: false
    t.bigint "acknowledged_by_id", null: false
    t.datetime "acknowledged_at", null: false
    t.string "item_status_snapshot", null: false
    t.datetime "item_updated_at_snapshot", null: false
    t.datetime "created_at", null: false
    t.datetime "updated_at", null: false
    t.index ["acknowledged_by_id"], name: "idx_on_acknowledged_by_id_0db1e315ae"
    t.index ["company_id", "employee_id"], name: "idx_pp_verification_acks_company_employee"
    t.index ["company_id", "employee_verification_item_id"], name: "idx_pp_verification_acks_company_item"
    t.index ["pay_period_id", "employee_verification_item_id"], name: "idx_pp_verification_acks_period_item", unique: true
    t.check_constraint "item_status_snapshot::text = ANY (ARRAY['pending_verification'::character varying::text, 'returned_to_client'::character varying::text])", name: "pay_period_verification_acks_status_snapshot_check"
  end

  create_table "pay_period_worksheet_drafts", force: :cascade do |t|
    t.bigint "company_id", null: false
    t.bigint "pay_period_id", null: false
    t.jsonb "payload", default: {}, null: false
    t.integer "lock_version", default: 0, null: false
    t.bigint "updated_by_id"
    t.string "base_calculation_fingerprint"
    t.datetime "created_at", null: false
    t.datetime "updated_at", null: false
    t.index ["company_id"], name: "idx_pay_period_worksheet_drafts_company"
    t.index ["pay_period_id"], name: "idx_pay_period_worksheet_drafts_pay_period", unique: true
    t.index ["updated_by_id"], name: "index_pay_period_worksheet_drafts_on_updated_by_id"
    t.check_constraint "jsonb_typeof(payload) = 'object'::text", name: "pay_period_worksheet_drafts_payload_object"
    t.check_constraint "lock_version >= 0", name: "pay_period_worksheet_drafts_lock_version_check"
  end

  create_table "pay_periods", force: :cascade do |t|
    t.datetime "approved_at"
    t.bigint "approved_by_id"
    t.datetime "calculated_at"
    t.bigint "calculated_by_id"
    t.datetime "committed_at"
    t.bigint "committed_by_id"
    t.bigint "company_id", null: false
    t.bigint "company_pay_schedule_id"
    t.bigint "company_workweek_id"
    t.string "correction_status"
    t.bigint "corrects_pay_period_id"
    t.datetime "created_at", null: false
    t.bigint "created_by_id"
    t.string "cycle", default: "regular", null: false
    t.date "end_date", null: false
    t.boolean "includes_base_salary", default: true, null: false
    t.boolean "includes_recurring_items", default: true, null: false
    t.datetime "intake_stale_at"
    t.text "intake_stale_reason"
    t.bigint "intake_stale_session_id"
    t.text "notes"
    t.boolean "parallel_run", default: false, null: false
    t.date "pay_date", null: false
    t.datetime "promoted_payment_prepared_at"
    t.bigint "promoted_payment_prepared_by_id"
    t.string "promotion_payment_disposition"
    t.bigint "promotion_source_pay_period_id"
    t.bigint "retired_to_historical_import_batch_id"
    t.string "run_purpose", default: "regular", null: false
    t.string "run_purpose_source", default: "legacy_system_default", null: false
    t.bigint "source_pay_period_id"
    t.date "start_date", null: false
    t.string "status", default: "draft"
    t.bigint "superseded_by_id"
    t.string "supplemental_withholding_method"
    t.text "supplemental_withholding_method_reason"
    t.datetime "supplemental_withholding_method_set_at"
    t.bigint "supplemental_withholding_method_set_by_id"
    t.integer "tax_sync_attempts", default: 0, null: false, comment: "Retired: Cornerstone Tax payroll push was removed; not read or written."
    t.string "tax_sync_idempotency_key", comment: "Retired: Cornerstone Tax payroll push was removed; not read or written."
    t.text "tax_sync_last_error", comment: "Retired: Cornerstone Tax payroll push was removed; not read or written."
    t.string "tax_sync_status", comment: "Retired: Cornerstone Tax payroll push was removed; not read or written."
    t.datetime "tax_synced_at", comment: "Retired: Cornerstone Tax payroll push was removed; not read or written."
    t.string "test_workspace_role"
    t.bigint "test_workspace_source_pay_period_id"
    t.datetime "unapproved_at"
    t.bigint "unapproved_by_id"
    t.datetime "updated_at", null: false
    t.text "void_reason"
    t.datetime "voided_at"
    t.bigint "voided_by_id"
    t.boolean "client_approval_retained", default: false, null: false
    t.boolean "rollback_review_required", default: false, null: false
    t.string "primary_hours_source"
    t.date "scheduled_pay_date"
    t.text "pay_date_shift_reason"
    t.integer "worksheet_revision", default: 0, null: false
    t.index ["calculated_by_id"], name: "index_pay_periods_on_calculated_by_id"
    t.index ["committed_by_id"], name: "index_pay_periods_on_committed_by_id"
    t.index ["company_id", "end_date"], name: "index_pay_periods_on_company_id_and_end_date"
    t.index ["company_id", "parallel_run", "pay_date"], name: "idx_pay_periods_parallel_runs"
    t.index ["company_id", "promotion_source_pay_period_id"], name: "idx_pay_periods_promotion_source_unique", unique: true, where: "(promotion_source_pay_period_id IS NOT NULL)"
    t.index ["company_id", "run_purpose"], name: "idx_pay_periods_company_purpose"
    t.index ["company_id", "start_date"], name: "index_pay_periods_on_company_id_and_start_date"
    t.index ["company_id", "status"], name: "index_pay_periods_on_company_id_and_status"
    t.index ["company_id", "test_workspace_role"], name: "idx_pay_periods_training_role"
    t.index ["company_id", "test_workspace_source_pay_period_id"], name: "idx_pay_periods_training_source_unique", unique: true, where: "(test_workspace_source_pay_period_id IS NOT NULL)"
    t.index ["company_id"], name: "index_pay_periods_on_company_id"
    t.index ["company_pay_schedule_id"], name: "index_pay_periods_on_company_pay_schedule_id"
    t.index ["company_workweek_id"], name: "index_pay_periods_on_company_workweek_id"
    t.index ["correction_status"], name: "index_pay_periods_on_correction_status"
    t.index ["corrects_pay_period_id"], name: "index_pay_periods_on_corrects_pay_period_id"
    t.index ["created_by_id"], name: "index_pay_periods_on_created_by_id"
    t.index ["cycle"], name: "index_pay_periods_on_cycle"
    t.index ["id", "company_id"], name: "idx_pay_periods_aire_calendar_tenant_key", unique: true
    t.index ["intake_stale_session_id"], name: "idx_pay_periods_intake_stale_session"
    t.index ["promoted_payment_prepared_by_id"], name: "index_pay_periods_on_promoted_payment_prepared_by_id"
    t.index ["promotion_source_pay_period_id"], name: "idx_pay_periods_promotion_source", where: "(promotion_source_pay_period_id IS NOT NULL)"
    t.index ["retired_to_historical_import_batch_id"], name: "idx_pay_periods_retired_history"
    t.index ["source_pay_period_id"], name: "idx_pay_periods_unique_source_correction_run", unique: true, where: "((source_pay_period_id IS NOT NULL) AND ((correction_status)::text <> 'voided'::text))"
    t.index ["status"], name: "index_pay_periods_on_status"
    t.index ["superseded_by_id"], name: "idx_pay_periods_unique_superseded_by", unique: true, where: "(superseded_by_id IS NOT NULL)"
    t.index ["tax_sync_idempotency_key"], name: "index_pay_periods_on_tax_sync_idempotency_key", unique: true
    t.index ["tax_sync_status"], name: "index_pay_periods_on_tax_sync_status"
    t.index ["test_workspace_source_pay_period_id"], name: "idx_pay_periods_training_source", where: "(test_workspace_source_pay_period_id IS NOT NULL)"
    t.index ["unapproved_by_id"], name: "index_pay_periods_on_unapproved_by_id"
    t.index ["voided_by_id"], name: "index_pay_periods_on_voided_by_id"
    t.check_constraint "(promoted_payment_prepared_at IS NULL) = (promoted_payment_prepared_by_id IS NULL)", name: "pay_periods_promoted_payment_preparer_complete"
    t.check_constraint "(status::text = 'retired_history'::text) = (retired_to_historical_import_batch_id IS NOT NULL)", name: "pay_periods_history_retirement"
    t.check_constraint "(test_workspace_role IS NULL) = (test_workspace_source_pay_period_id IS NULL)", name: "pay_periods_training_lineage_complete"
    t.check_constraint "cycle::text = ANY (ARRAY['regular'::character varying::text, 'supplemental'::character varying::text])", name: "pay_periods_cycle_check"
    t.check_constraint "intake_stale_at IS NULL AND intake_stale_reason IS NULL AND intake_stale_session_id IS NULL OR intake_stale_at IS NOT NULL AND NULLIF(btrim(intake_stale_reason), ''::text) IS NOT NULL AND intake_stale_session_id IS NOT NULL", name: "pay_periods_intake_stale_complete"
    t.check_constraint "parallel_run = false OR status::text <> 'committed'::text", name: "pay_periods_parallel_runs_not_committed"
    t.check_constraint "promoted_payment_prepared_at IS NULL OR promotion_payment_disposition::text = 'process_in_cornerstone'::text", name: "pay_periods_promoted_payment_prepared_disposition"
    t.check_constraint "promotion_source_pay_period_id IS NULL AND promotion_payment_disposition IS NULL OR promotion_source_pay_period_id IS NOT NULL AND (promotion_payment_disposition::text = ANY (ARRAY['record_only'::character varying::text, 'process_in_cornerstone'::character varying::text]))", name: "pay_periods_promotion_payment_disposition_complete"
    t.check_constraint "run_purpose::text <> 'off_cycle_tips'::text OR includes_base_salary = false", name: "pay_periods_off_cycle_tips_salary_check"
    t.check_constraint "run_purpose::text = ANY (ARRAY['regular'::character varying::text, 'off_cycle_tips'::character varying::text, 'bonus'::character varying::text, 'commission'::character varying::text, 'correction'::character varying::text, 'final'::character varying::text, 'adjustment'::character varying::text])", name: "pay_periods_run_purpose_check"
    t.check_constraint "run_purpose_source::text = ANY (ARRAY['operator_selected'::character varying::text, 'system_correction'::character varying::text, 'production_migration'::character varying::text, 'legacy_system_default'::character varying::text])", name: "pay_periods_run_purpose_source_check"
    t.check_constraint "supplemental_withholding_method IS NULL AND supplemental_withholding_method_reason IS NULL OR supplemental_withholding_method IS NOT NULL AND length(btrim(supplemental_withholding_method_reason)) > 0", name: "pay_periods_supplemental_withholding_reason_check"
    t.check_constraint "supplemental_withholding_method IS NULL OR (supplemental_withholding_method::text = ANY (ARRAY['flat_rate'::character varying::text, 'aggregate'::character varying::text]))", name: "pay_periods_supplemental_withholding_method_check"
    t.check_constraint "test_workspace_role IS NULL OR (test_workspace_role::text = ANY (ARRAY['baseline'::character varying::text, 'practice'::character varying::text]))", name: "pay_periods_test_workspace_role_check"
  end

  create_table "payroll_bridge_overlap_decisions", force: :cascade do |t|
    t.bigint "company_id", null: false
    t.bigint "employee_id", null: false
    t.bigint "payroll_item_id", null: false
    t.bigint "historical_import_batch_id", null: false
    t.bigint "historical_ytd_bridge_id", null: false
    t.integer "bridge_revision", null: false
    t.integer "tax_year", null: false
    t.bigint "historical_paycheck_id"
    t.bigint "reviewed_paycheck_ids", default: [], null: false, array: true
    t.bigint "supersedes_id"
    t.bigint "recorded_by_id", null: false
    t.string "recorded_by_name", null: false
    t.string "disposition", null: false
    t.text "reason", null: false
    t.string "evidence_digest", null: false
    t.jsonb "evidence", null: false
    t.datetime "created_at", null: false
    t.index ["company_id", "tax_year", "employee_id"], name: "idx_bridge_overlap_decisions_company_year"
    t.index ["id", "company_id", "payroll_item_id", "historical_import_batch_id"], name: "idx_bridge_overlap_decisions_chain_key", unique: true
    t.index ["id", "company_id", "payroll_item_id", "historical_paycheck_id"], name: "idx_bridge_overlap_decisions_target_key", unique: true
    t.index ["id", "company_id"], name: "index_payroll_bridge_overlap_decisions_on_id_and_company_id", unique: true
    t.index ["payroll_item_id", "historical_import_batch_id"], name: "idx_bridge_overlap_decisions_chain"
    t.index ["payroll_item_id", "historical_import_batch_id"], name: "idx_bridge_overlap_decisions_root", unique: true, where: "(supersedes_id IS NULL)"
    t.index ["recorded_by_id"], name: "index_payroll_bridge_overlap_decisions_on_recorded_by_id"
    t.index ["supersedes_id"], name: "index_payroll_bridge_overlap_decisions_on_supersedes_id", unique: true
    t.check_constraint "(disposition::text = ANY (ARRAY['distinct'::character varying::text, 'duplicate'::character varying::text, 'pending'::character varying::text])) AND (disposition::text = 'duplicate'::text) = (historical_paycheck_id IS NOT NULL) AND (disposition::text = 'distinct'::text OR cardinality(reviewed_paycheck_ids) = 0) AND (supersedes_id IS NULL OR supersedes_id < id) AND evidence_digest::text ~ '^[0-9a-f]{64}$'::text AND jsonb_typeof(evidence) = 'object'::text AND char_length(btrim(reason)) >= 1 AND char_length(btrim(reason)) <= 2000", name: "bridge_overlap_decision_shape"
  end

  create_table "payroll_bridge_overlap_heads", primary_key: "decision_id", force: :cascade do |t|
    t.bigint "company_id", null: false
    t.bigint "payroll_item_id", null: false
    t.bigint "historical_paycheck_id"
    t.index ["company_id"], name: "index_payroll_bridge_overlap_heads_on_company_id"
    t.index ["historical_paycheck_id"], name: "idx_bridge_overlap_active_duplicate", unique: true, where: "(historical_paycheck_id IS NOT NULL)"
    t.index ["payroll_item_id"], name: "idx_bridge_overlap_active_native", unique: true, where: "(historical_paycheck_id IS NOT NULL)"
    t.index ["payroll_item_id"], name: "index_payroll_bridge_overlap_heads_on_payroll_item_id"
  end

  create_table "payroll_entry_resolutions", force: :cascade do |t|
    t.bigint "pay_period_id", null: false
    t.bigint "employee_id", null: false
    t.bigint "payroll_standing_change_id"
    t.string "note", limit: 500
    t.datetime "created_at", null: false
    t.datetime "updated_at", null: false
    t.jsonb "source_evidence", default: {}, null: false
    t.bigint "company_id", null: false
    t.index ["company_id", "pay_period_id"], name: "idx_on_company_id_pay_period_id_cf5f1a862c"
    t.index ["employee_id"], name: "index_payroll_entry_resolutions_on_employee_id"
    t.index ["pay_period_id", "employee_id"], name: "idx_entry_resolution_regular", unique: true, where: "(payroll_standing_change_id IS NULL)"
    t.index ["pay_period_id", "payroll_standing_change_id"], name: "idx_entry_resolution_field", unique: true, where: "(payroll_standing_change_id IS NOT NULL)"
    t.index ["pay_period_id"], name: "index_payroll_entry_resolutions_on_pay_period_id"
    t.index ["payroll_standing_change_id"], name: "index_payroll_entry_resolutions_on_payroll_standing_change_id"
  end

  create_table "payroll_field_definitions", force: :cascade do |t|
    t.boolean "active", default: true, null: false
    t.string "amount_type", default: "fixed", null: false
    t.string "category", default: "other", null: false
    t.bigint "company_id", null: false
    t.datetime "created_at", null: false
    t.decimal "default_amount", precision: 10, scale: 2
    t.decimal "default_percentage", precision: 8, scale: 4
    t.text "description"
    t.string "kind", null: false
    t.string "name", null: false
    t.bigint "owner_employee_id"
    t.string "payee_name"
    t.string "reference_number"
    t.string "reporting_group"
    t.boolean "show_in_payroll_grid", default: true, null: false
    t.integer "sort_order", default: 0, null: false
    t.string "tax_treatment", null: false
    t.datetime "updated_at", null: false
    t.index ["company_id", "active", "sort_order"], name: "idx_payroll_fields_company_active_order"
    t.index ["company_id", "name"], name: "idx_payroll_fields_company_name", unique: true, where: "(owner_employee_id IS NULL)"
    t.index ["company_id", "reporting_group"], name: "idx_payroll_fields_company_reporting_group"
    t.index ["company_id"], name: "index_payroll_field_definitions_on_company_id"
    t.index ["owner_employee_id", "name"], name: "idx_payroll_fields_employee_name", unique: true, where: "(owner_employee_id IS NOT NULL)"
    t.index ["owner_employee_id"], name: "index_payroll_field_definitions_on_owner_employee_id"
  end

  create_table "payroll_filing_events", force: :cascade do |t|
    t.bigint "company_id", null: false
    t.datetime "created_at", null: false
    t.string "event_type", null: false
    t.bigint "evidence_document_id"
    t.string "from_status"
    t.string "idempotency_key", null: false
    t.text "notes"
    t.datetime "occurred_at", null: false
    t.bigint "payroll_filing_record_id", null: false
    t.string "preparer_name", null: false
    t.bigint "recorded_by_id", null: false
    t.string "reference_number", null: false
    t.string "signer_name"
    t.string "signer_title"
    t.string "source_fingerprint", null: false
    t.jsonb "source_snapshot", default: {}, null: false
    t.string "to_status", null: false
    t.datetime "updated_at", null: false
    t.bigint "download_audit_id"
    t.string "file_digest"
    t.bigint "request_target_record_id"
    t.boolean "request_target_omitted", default: false, null: false
    t.string "request_filing_kind"
    t.string "request_amendment_track", default: "", null: false
    t.bigint "request_expected_head_id"
    t.bigint "request_expected_effective_baseline_id"
    t.integer "request_sequence_number"
    t.string "correction_record_type"
    t.bigint "correction_record_id"
    t.jsonb "request_external_original_reference"
    t.bigint "request_external_original_document_id"
    t.boolean "request_occurred_at_omitted"
    t.string "request_correction_group_id", limit: 36
    t.string "request_evidence_digest"
    t.index ["company_id", "correction_record_type", "correction_record_id"], name: "idx_payroll_filing_events_correction_record", where: "(correction_record_id IS NOT NULL)"
    t.index ["company_id", "idempotency_key"], name: "idx_payroll_filing_events_idempotency", unique: true
    t.index ["company_id"], name: "index_payroll_filing_events_on_company_id"
    t.index ["download_audit_id"], name: "index_payroll_filing_events_on_download_audit_id"
    t.index ["evidence_document_id"], name: "index_payroll_filing_events_on_evidence_document_id"
    t.index ["payroll_filing_record_id", "occurred_at", "id"], name: "idx_payroll_filing_events_timeline"
    t.index ["payroll_filing_record_id"], name: "index_payroll_filing_events_on_payroll_filing_record_id"
    t.index ["recorded_by_id"], name: "index_payroll_filing_events_on_recorded_by_id"
    t.check_constraint "NOT (request_target_omitted AND request_target_record_id IS NOT NULL)", name: "payroll_filing_events_request_target_consistency"
    t.check_constraint "correction_record_type IS NULL AND correction_record_id IS NULL OR correction_record_type IS NOT NULL AND correction_record_id IS NOT NULL", name: "payroll_filing_events_correction_record_pair"
    t.check_constraint "correction_record_type IS NULL OR (correction_record_type::text = ANY (ARRAY['W2cCorrectionBatch'::character varying::text, 'Form941xCorrection'::character varying::text]))", name: "payroll_filing_events_correction_record_type"
    t.check_constraint "event_type::text = ANY (ARRAY['submitted'::character varying::text, 'resubmitted'::character varying::text, 'accepted'::character varying::text, 'accepted_with_errors'::character varying::text, 'rejected'::character varying::text, 'correction_needed'::character varying::text])", name: "payroll_filing_events_type"
    t.check_constraint "from_status IS NULL OR (from_status::text = ANY (ARRAY['submitted'::character varying::text, 'accepted'::character varying::text, 'accepted_with_errors'::character varying::text, 'rejected'::character varying::text, 'needs_correction'::character varying::text]))", name: "payroll_filing_events_from_status"
    t.check_constraint "request_amendment_track::text = ANY (ARRAY[''::character varying::text, 'adjustment'::character varying::text, 'claim'::character varying::text])", name: "payroll_filing_events_request_amendment_track"
    t.check_constraint "request_evidence_digest IS NULL OR request_evidence_digest::text ~ '^[0-9a-f]{64}$'::text", name: "payroll_filing_events_request_evidence_digest"
    t.check_constraint "request_filing_kind IS NULL OR (request_filing_kind::text = ANY (ARRAY['original'::character varying::text, 'amendment'::character varying::text]))", name: "payroll_filing_events_request_filing_kind"
    t.check_constraint "request_sequence_number IS NULL OR request_sequence_number >= 1", name: "payroll_filing_events_request_sequence_number"
    t.check_constraint "to_status::text = ANY (ARRAY['submitted'::character varying::text, 'accepted'::character varying::text, 'accepted_with_errors'::character varying::text, 'rejected'::character varying::text, 'needs_correction'::character varying::text])", name: "payroll_filing_events_to_status"
  end

  create_table "payroll_filing_records", force: :cascade do |t|
    t.bigint "company_id", null: false
    t.string "confirmation_number", null: false
    t.datetime "created_at", null: false
    t.string "filing_type", null: false
    t.integer "lock_version", default: 0, null: false
    t.integer "quarter"
    t.datetime "resolved_at"
    t.string "source_fingerprint", null: false
    t.jsonb "source_snapshot", default: {}, null: false
    t.string "status", default: "submitted", null: false
    t.datetime "submitted_at", null: false
    t.integer "tax_year", null: false
    t.datetime "updated_at", null: false
    t.string "agency", default: "", null: false
    t.string "filing_kind", default: "original", null: false
    t.integer "sequence_number", default: 1, null: false
    t.string "amendment_track", default: "", null: false
    t.boolean "lineage_preserved", default: false, null: false
    t.datetime "superseded_at"
    t.string "correction_group_id", limit: 36
    t.bigint "supersedes_filing_record_id"
    t.bigint "effective_baseline_filing_record_id"
    t.jsonb "external_original_reference"
    t.bigint "external_original_document_id"
    t.index ["company_id", "correction_group_id"], name: "idx_payroll_filings_correction_group", where: "(correction_group_id IS NOT NULL)"
    t.index ["company_id", "filing_type", "tax_year", "agency", "amendment_track"], name: "idx_payroll_filings_inflight_amendment_annual", unique: true, where: "((quarter IS NULL) AND ((filing_kind)::text = 'amendment'::text) AND ((status)::text = 'submitted'::text))"
    t.index ["company_id", "filing_type", "tax_year", "agency", "amendment_track"], name: "idx_payroll_filings_unique_external_root_annual", unique: true, where: "((quarter IS NULL) AND ((filing_kind)::text = 'amendment'::text) AND (supersedes_filing_record_id IS NULL))"
    t.index ["company_id", "filing_type", "tax_year", "agency", "filing_kind", "amendment_track", "sequence_number"], name: "idx_payroll_filings_sequence_annual", unique: true, where: "(quarter IS NULL)"
    t.index ["company_id", "filing_type", "tax_year", "agency"], name: "idx_payroll_filings_active_original_annual", unique: true, where: "((quarter IS NULL) AND ((filing_kind)::text = 'original'::text) AND ((status)::text <> 'rejected'::text) AND (superseded_at IS NULL))"
    t.index ["company_id", "filing_type", "tax_year", "quarter", "agency", "amendment_track"], name: "idx_payroll_filings_unique_external_root_quarterly", unique: true, where: "((quarter IS NOT NULL) AND ((filing_kind)::text = 'amendment'::text) AND (supersedes_filing_record_id IS NULL))"
    t.index ["company_id", "filing_type", "tax_year", "quarter", "amendment_track"], name: "idx_payroll_filings_inflight_amendment_quarterly", unique: true, where: "((quarter IS NOT NULL) AND ((filing_kind)::text = 'amendment'::text) AND ((status)::text = 'submitted'::text))"
    t.index ["company_id", "filing_type", "tax_year", "quarter", "filing_kind", "amendment_track", "sequence_number"], name: "idx_payroll_filings_sequence_quarterly", unique: true, where: "(quarter IS NOT NULL)"
    t.index ["company_id", "filing_type", "tax_year", "quarter"], name: "idx_payroll_filings_active_original_quarterly", unique: true, where: "((quarter IS NOT NULL) AND ((filing_kind)::text = 'original'::text) AND ((status)::text <> 'rejected'::text) AND (superseded_at IS NULL))"
    t.index ["company_id", "supersedes_filing_record_id", "agency", "amendment_track"], name: "idx_payroll_filings_non_forking_parent", unique: true, where: "((supersedes_filing_record_id IS NOT NULL) AND ((status)::text <> 'rejected'::text))"
    t.index ["company_id", "supersedes_filing_record_id", "agency", "amendment_track"], name: "idx_payroll_filings_unique_amendment_parent", unique: true, where: "((supersedes_filing_record_id IS NOT NULL) AND ((filing_kind)::text = 'amendment'::text))"
    t.index ["company_id"], name: "index_payroll_filing_records_on_company_id"
    t.index ["effective_baseline_filing_record_id"], name: "idx_payroll_filings_effective_baseline", where: "(effective_baseline_filing_record_id IS NOT NULL)"
    t.index ["external_original_document_id"], name: "idx_payroll_filings_external_original_doc", where: "(external_original_document_id IS NOT NULL)"
    t.index ["id", "company_id"], name: "idx_payroll_filing_records_tenant_key", unique: true
    t.index ["supersedes_filing_record_id"], name: "idx_payroll_filings_supersedes_record", where: "(supersedes_filing_record_id IS NOT NULL)"
    t.check_constraint "(filing_type::text = ANY (ARRAY['w2_gu_w3_ss'::character varying::text, 'form_1099_nec'::character varying::text])) AND quarter IS NULL OR (filing_type::text = ANY (ARRAY['form_500_payment'::character varying::text, 'w1'::character varying::text, 'swica'::character varying::text, 'federal_941'::character varying::text])) AND quarter >= 1 AND quarter <= 4", name: "payroll_filing_records_identity"
    t.check_constraint "NOT (filing_kind::text = 'original'::text AND sequence_number > 1) OR supersedes_filing_record_id IS NOT NULL", name: "payroll_filing_records_replacement_original_parent"
    t.check_constraint "amendment_track::text = ''::text OR filing_type::text = 'federal_941'::text AND filing_kind::text = 'amendment'::text AND (amendment_track::text = ANY (ARRAY['adjustment'::character varying::text, 'claim'::character varying::text]))", name: "payroll_filing_records_amendment_track"
    t.check_constraint "filing_kind::text <> 'amendment'::text OR supersedes_filing_record_id IS NOT NULL OR external_original_reference IS NOT NULL", name: "payroll_filing_records_amendment_origin"
    t.check_constraint "filing_kind::text = 'original'::text AND sequence_number = 1 AND superseded_at IS NULL OR lineage_preserved = true", name: "payroll_filing_records_lineage_preserved_required"
    t.check_constraint "filing_kind::text = ANY (ARRAY['original'::character varying::text, 'amendment'::character varying::text])", name: "payroll_filing_records_filing_kind"
    t.check_constraint "filing_type::text = 'w2_gu_w3_ss'::text AND (agency::text = ANY (ARRAY['ssa'::character varying::text, 'drt'::character varying::text, 'legacy'::character varying::text])) OR filing_type::text = 'form_1099_nec'::text AND agency::text = 'drt'::text OR quarter IS NOT NULL AND agency::text = ''::text", name: "payroll_filing_records_agency"
    t.check_constraint "sequence_number >= 1", name: "payroll_filing_records_sequence_number"
    t.check_constraint "status::text = ANY (ARRAY['submitted'::character varying::text, 'accepted'::character varying::text, 'accepted_with_errors'::character varying::text, 'rejected'::character varying::text, 'needs_correction'::character varying::text])", name: "payroll_filing_records_status"
    t.check_constraint "supersedes_filing_record_id IS NULL OR supersedes_filing_record_id <> id", name: "payroll_filing_records_no_self_supersede"
    t.check_constraint "tax_year >= 2000 AND tax_year <= 2200", name: "payroll_filing_records_tax_year"
  end

  create_table "payroll_filing_responsibilities", force: :cascade do |t|
    t.bigint "company_id", null: false
    t.datetime "created_at", null: false
    t.string "filing_type", null: false
    t.string "imported_payroll_inclusion", null: false
    t.text "notes"
    t.date "prior_provider_through"
    t.integer "quarter"
    t.string "responsible_party", null: false
    t.datetime "reviewed_at", null: false
    t.string "reviewed_by_email", null: false
    t.bigint "reviewed_by_id"
    t.string "reviewed_by_name", null: false
    t.string "reviewed_by_role", null: false
    t.date "source_cutoff_date"
    t.integer "tax_year", null: false
    t.datetime "updated_at", null: false
    t.index ["company_id", "tax_year", "filing_type"], name: "idx_payroll_filing_responsibilities_annual", unique: true, where: "(quarter IS NULL)"
    t.index ["company_id", "tax_year", "quarter", "filing_type"], name: "idx_payroll_filing_responsibilities_quarterly", unique: true, where: "(quarter IS NOT NULL)"
    t.index ["company_id"], name: "index_payroll_filing_responsibilities_on_company_id"
    t.index ["reviewed_by_id"], name: "index_payroll_filing_responsibilities_on_reviewed_by_id"
    t.check_constraint "(filing_type::text = ANY (ARRAY['w2_gu'::character varying::text, 'form_1099'::character varying::text])) AND quarter IS NULL OR (filing_type::text = ANY (ARRAY['form_941'::character varying::text, 'guam_withholding'::character varying::text, 'swica'::character varying::text])) AND quarter >= 1 AND quarter <= 4", name: "payroll_filing_responsibilities_period_check"
    t.check_constraint "(responsible_party::text = ANY (ARRAY['external_provider'::character varying::text, 'cornerstone'::character varying::text])) OR (responsible_party::text = ANY (ARRAY['client'::character varying::text, 'no_filing'::character varying::text])) AND (filing_type::text = ANY (ARRAY['w2_gu'::character varying::text, 'form_1099'::character varying::text]))", name: "payroll_filing_responsibilities_party_check"
    t.check_constraint "filing_type::text = ANY (ARRAY['form_941'::character varying::text, 'guam_withholding'::character varying::text, 'swica'::character varying::text, 'w2_gu'::character varying::text, 'form_1099'::character varying::text])", name: "payroll_filing_responsibilities_type_check"
    t.check_constraint "imported_payroll_inclusion::text = ANY (ARRAY['included'::character varying::text, 'excluded'::character varying::text])", name: "payroll_filing_responsibilities_inclusion_check"
    t.check_constraint "prior_provider_through IS NULL OR (filing_type::text = ANY (ARRAY['w2_gu'::character varying::text, 'form_1099'::character varying::text])) AND responsible_party::text = 'cornerstone'::text", name: "payroll_filing_responsibilities_prior_provider_check"
    t.check_constraint "tax_year >= 2000 AND tax_year <= 2200", name: "payroll_filing_responsibilities_year_check"
  end

  create_table "payroll_go_live_reviews", force: :cascade do |t|
    t.datetime "approved_at"
    t.jsonb "attestations", default: {}, null: false
    t.bigint "company_id", null: false
    t.string "company_setup_digest"
    t.text "company_setup_review_notes"
    t.datetime "company_setup_reviewed_at"
    t.string "company_setup_reviewed_by_email"
    t.bigint "company_setup_reviewed_by_id"
    t.string "company_setup_reviewed_by_name"
    t.string "company_setup_reviewed_by_role"
    t.datetime "created_at", null: false
    t.bigint "created_by_id"
    t.date "effective_on", null: false
    t.bigint "historical_import_batch_id", null: false
    t.datetime "operations_signed_at"
    t.bigint "operations_signed_by_id"
    t.string "plan_digest", null: false
    t.text "review_notes"
    t.datetime "setup_applied_at"
    t.bigint "setup_applied_by_id"
    t.jsonb "setup_plan", default: {}, null: false
    t.jsonb "setup_summary", default: {}, null: false
    t.bigint "source_company_id", null: false
    t.string "status", default: "draft", null: false
    t.datetime "technical_signed_at"
    t.bigint "technical_signed_by_id"
    t.datetime "updated_at", null: false
    t.jsonb "validation_errors", default: [], null: false
    t.jsonb "warnings", default: [], null: false
    t.index ["company_id"], name: "index_payroll_go_live_reviews_on_company_id", unique: true
    t.index ["company_setup_reviewed_by_id"], name: "idx_go_live_reviews_company_setup_reviewer"
    t.index ["created_by_id"], name: "index_payroll_go_live_reviews_on_created_by_id"
    t.index ["historical_import_batch_id"], name: "index_payroll_go_live_reviews_on_historical_import_batch_id", unique: true
    t.index ["operations_signed_by_id"], name: "index_payroll_go_live_reviews_on_operations_signed_by_id"
    t.index ["setup_applied_by_id"], name: "index_payroll_go_live_reviews_on_setup_applied_by_id"
    t.index ["source_company_id"], name: "index_payroll_go_live_reviews_on_source_company_id"
    t.index ["technical_signed_by_id"], name: "index_payroll_go_live_reviews_on_technical_signed_by_id"
    t.check_constraint "jsonb_typeof(setup_summary) = 'object'::text AND jsonb_typeof(setup_plan) = 'object'::text AND jsonb_typeof(attestations) = 'object'::text", name: "payroll_go_live_reviews_object_json_check"
    t.check_constraint "jsonb_typeof(warnings) = 'array'::text AND jsonb_typeof(validation_errors) = 'array'::text", name: "payroll_go_live_reviews_array_json_check"
    t.check_constraint "status::text = ANY (ARRAY['draft'::character varying::text, 'setup_applied'::character varying::text, 'approved'::character varying::text])", name: "payroll_go_live_reviews_status_check"
  end

  create_table "payroll_history_review_items", force: :cascade do |t|
    t.bigint "company_id", null: false
    t.bigint "pay_period_id"
    t.bigint "payroll_item_id"
    t.bigint "employee_id"
    t.bigint "historical_import_batch_id"
    t.bigint "resolved_by_id"
    t.integer "tax_year", null: false
    t.string "subject_type", null: false
    t.string "subject_digest", null: false
    t.string "status", default: "open", null: false
    t.string "resolution_code"
    t.text "resolution_reference"
    t.datetime "resolved_at"
    t.datetime "reopened_at"
    t.datetime "created_at", null: false
    t.datetime "updated_at", null: false
    t.index ["company_id", "tax_year", "employee_id"], name: "idx_payroll_history_review_gap", unique: true, where: "((subject_type)::text = 'legacy_basis_gap'::text)"
    t.index ["company_id", "tax_year", "subject_type", "pay_period_id", "payroll_item_id", "historical_import_batch_id"], name: "idx_payroll_history_review_subject", unique: true, where: "((subject_type)::text <> 'legacy_basis_gap'::text)", nulls_not_distinct: true
    t.index ["company_id"], name: "index_payroll_history_review_items_on_company_id"
    t.index ["employee_id"], name: "index_payroll_history_review_items_on_employee_id"
    t.index ["historical_import_batch_id"], name: "idx_on_historical_import_batch_id_48322a42e5"
    t.index ["pay_period_id"], name: "index_payroll_history_review_items_on_pay_period_id"
    t.index ["payroll_item_id"], name: "index_payroll_history_review_items_on_payroll_item_id"
    t.index ["resolved_by_id"], name: "index_payroll_history_review_items_on_resolved_by_id"
    t.check_constraint "\nCASE\n    WHEN subject_type::text = 'voided_pay_period'::text THEN pay_period_id IS NOT NULL AND num_nonnulls(payroll_item_id, employee_id, historical_import_batch_id) = 0\n    WHEN subject_type::text = ANY (ARRAY['reversed_payroll_item'::character varying::text, 'legacy_disposition'::character varying::text]) THEN payroll_item_id IS NOT NULL AND employee_id IS NOT NULL AND num_nonnulls(pay_period_id, historical_import_batch_id) = 0\n    WHEN subject_type::text = 'legacy_basis_gap'::text THEN employee_id IS NOT NULL AND num_nonnulls(pay_period_id, payroll_item_id, historical_import_batch_id) = 0\n    WHEN subject_type::text = 'imported_history'::text THEN historical_import_batch_id IS NOT NULL AND num_nonnulls(pay_period_id, payroll_item_id, employee_id) = 0\n    ELSE false\nEND", name: "payroll_history_review_subject_shape"
    t.check_constraint "status::text = 'open'::text AND num_nonnulls(resolution_code, resolution_reference, resolved_at, resolved_by_id) = 0 OR status::text = 'resolved'::text AND num_nonnulls(resolution_code, resolution_reference, resolved_at) = 3 AND (resolved_by_id IS NOT NULL OR resolution_code::text = 'legacy_basis_proven'::text) AND char_length(btrim(resolution_reference)) >= 10 AND char_length(btrim(resolution_reference)) <= 1000", name: "payroll_history_review_resolution_shape"
  end

  create_table "payroll_imports", force: :cascade do |t|
    t.datetime "created_at", null: false
    t.string "excel_filename"
    t.jsonb "matched_data", default: []
    t.bigint "pay_period_id", null: false
    t.bigint "payroll_intake_session_id"
    t.string "pdf_filename"
    t.jsonb "raw_data", default: {}
    t.string "status", default: "pending", null: false
    t.jsonb "unmatched_pdf_names", default: []
    t.datetime "updated_at", null: false
    t.jsonb "validation_errors", default: []
    t.bigint "company_id", null: false
    t.jsonb "import_origin", default: {}, null: false
    t.index ["company_id", "pay_period_id"], name: "index_payroll_imports_on_company_id_and_pay_period_id"
    t.index ["pay_period_id", "status"], name: "index_payroll_imports_on_pay_period_id_and_status"
    t.index ["pay_period_id"], name: "index_payroll_imports_on_pay_period_id"
    t.index ["payroll_intake_session_id"], name: "idx_payroll_imports_intake_session", unique: true
    t.check_constraint "jsonb_typeof(import_origin) = 'object'::text", name: "payroll_imports_import_origin_object"
  end

  create_table "payroll_intake_documents", force: :cascade do |t|
    t.bigint "byte_size"
    t.string "content_type"
    t.datetime "created_at", null: false
    t.string "document_type", null: false
    t.text "extracted_text"
    t.string "filename"
    t.jsonb "metadata", default: {}, null: false
    t.bigint "payroll_intake_session_id", null: false
    t.integer "position", default: 0, null: false
    t.jsonb "raw_response", default: {}, null: false
    t.bigint "payroll_submission_document_id"
    t.string "sha256"
    t.string "source_role", default: "legacy_source", null: false
    t.text "storage_reference"
    t.text "text_content"
    t.datetime "updated_at", null: false
    t.string "verification_error"
    t.string "verification_status", default: "legacy_unverified", null: false
    t.datetime "verified_at"
    t.bigint "company_id", null: false
    t.string "scan_status", default: "not_scanned", null: false
    t.index ["company_id", "payroll_intake_session_id"], name: "idx_on_company_id_payroll_intake_session_id_bb029a98a5"
    t.index ["payroll_intake_session_id", "document_type"], name: "idx_payroll_intake_documents_session_type"
    t.index ["payroll_intake_session_id", "position"], name: "idx_payroll_intake_documents_session_position", unique: true
    t.index ["payroll_intake_session_id"], name: "idx_payroll_intake_documents_session"
    t.index ["payroll_submission_document_id"], name: "idx_intake_document_portal_source"
    t.index ["scan_status", "updated_at"], name: "idx_payroll_intake_documents_pending_scans", where: "((scan_status)::text = 'pending'::text)"
    t.index ["storage_reference"], name: "idx_payroll_intake_documents_storage_reference", unique: true, where: "(storage_reference IS NOT NULL)"
    t.check_constraint "\"position\" >= 0", name: "payroll_intake_documents_position_nonnegative"
    t.check_constraint "scan_status::text = ANY (ARRAY['not_scanned'::character varying::text, 'pending'::character varying::text, 'clean'::character varying::text, 'infected'::character varying::text, 'error'::character varying::text])", name: "payroll_intake_documents_scan_status_check"
    t.check_constraint "source_role::text ~ '^[a-z][a-z0-9_]{0,63}$'::text", name: "payroll_intake_documents_source_role"
    t.check_constraint "verification_status::text <> 'verified'::text OR byte_size > 0 AND sha256::text ~ '^[0-9a-f]{64}$'::text AND verified_at IS NOT NULL", name: "payroll_intake_documents_verified_fingerprint"
    t.check_constraint "verification_status::text = ANY (ARRAY['verified'::character varying::text, 'failed'::character varying::text, 'legacy_unverified'::character varying::text])", name: "payroll_intake_documents_verification_status"
  end

  create_table "payroll_intake_rows", force: :cascade do |t|
    t.bigint "applied_payroll_item_id"
    t.decimal "confidence", precision: 5, scale: 4
    t.datetime "created_at", null: false
    t.string "disposition", default: "pending", null: false
    t.text "disposition_reason"
    t.datetime "dispositioned_at"
    t.bigint "dispositioned_by_id"
    t.bigint "employee_id"
    t.boolean "excluded", default: false, null: false
    t.decimal "loan_deduction", precision: 10, scale: 2, default: "0.0", null: false
    t.decimal "match_confidence", precision: 5, scale: 4
    t.string "match_method"
    t.decimal "overtime_hours", precision: 8, scale: 2, default: "0.0", null: false
    t.bigint "payroll_intake_session_id", null: false
    t.integer "position", default: 0, null: false
    t.decimal "regular_hours", precision: 8, scale: 2, default: "0.0", null: false
    t.decimal "reported_tips", precision: 10, scale: 2, default: "0.0", null: false
    t.string "source_employee_name", null: false
    t.jsonb "source_payload", default: {}, null: false
    t.jsonb "staff_overrides", default: {}, null: false
    t.string "status", default: "pending", null: false
    t.bigint "target_pay_period_id"
    t.decimal "tips_paid_out", precision: 10, scale: 2, default: "0.0", null: false
    t.datetime "updated_at", null: false
    t.jsonb "validation_errors", default: [], null: false
    t.jsonb "warnings", default: [], null: false
    t.decimal "week1_hours", precision: 8, scale: 2, default: "0.0", null: false
    t.decimal "week1_tips", precision: 10, scale: 2, default: "0.0", null: false
    t.decimal "week2_hours", precision: 8, scale: 2, default: "0.0", null: false
    t.decimal "week2_tips", precision: 10, scale: 2, default: "0.0", null: false
    t.bigint "company_id", null: false
    t.index ["applied_payroll_item_id"], name: "index_payroll_intake_rows_on_applied_payroll_item_id"
    t.index ["company_id", "payroll_intake_session_id"], name: "idx_on_company_id_payroll_intake_session_id_75cec87bce"
    t.index ["dispositioned_by_id"], name: "idx_payroll_intake_rows_dispositioned_by"
    t.index ["employee_id"], name: "index_payroll_intake_rows_on_employee_id"
    t.index ["payroll_intake_session_id", "disposition"], name: "idx_payroll_intake_rows_session_disposition"
    t.index ["payroll_intake_session_id", "employee_id"], name: "idx_payroll_intake_rows_session_employee"
    t.index ["payroll_intake_session_id", "position"], name: "idx_payroll_intake_rows_session_position"
    t.index ["payroll_intake_session_id"], name: "idx_payroll_intake_rows_session"
    t.index ["status", "excluded"], name: "idx_payroll_intake_rows_status_excluded"
    t.index ["target_pay_period_id"], name: "idx_payroll_intake_rows_target_period"
    t.check_constraint "(disposition::text = ANY (ARRAY['pending'::character varying::text, 'included'::character varying::text])) OR NULLIF(btrim(disposition_reason), ''::text) IS NOT NULL", name: "payroll_intake_rows_reason_required"
    t.check_constraint "disposition::text = 'deferred'::text AND target_pay_period_id IS NOT NULL OR disposition::text <> 'deferred'::text AND target_pay_period_id IS NULL", name: "payroll_intake_rows_deferred_target"
    t.check_constraint "disposition::text = 'pending'::text OR dispositioned_at IS NOT NULL", name: "payroll_intake_rows_dispositioned_at"
    t.check_constraint "disposition::text = ANY (ARRAY['pending'::character varying::text, 'included'::character varying::text, 'excluded'::character varying::text, 'deferred'::character varying::text, 'informational'::character varying::text])", name: "payroll_intake_rows_disposition"
  end

  create_table "payroll_intake_sessions", force: :cascade do |t|
    t.datetime "applied_at"
    t.bigint "applied_by_id"
    t.bigint "company_id", null: false
    t.datetime "created_at", null: false
    t.bigint "created_by_id"
    t.text "error_message"
    t.jsonb "evidence_snapshot", default: {}, null: false
    t.string "import_hash", null: false
    t.string "package_id", null: false
    t.integer "package_revision", null: false
    t.string "package_schema_version", default: "legacy", null: false
    t.string "parser_version", null: false
    t.bigint "pay_period_id", null: false
    t.datetime "reviewed_at"
    t.bigint "reviewed_by_id"
    t.string "source_label"
    t.string "source_type", null: false
    t.string "status", default: "draft", null: false
    t.datetime "superseded_at"
    t.bigint "superseded_by_user_id"
    t.bigint "supersedes_id"
    t.text "supersession_reason"
    t.jsonb "totals", default: {}, null: false
    t.datetime "updated_at", null: false
    t.jsonb "warnings", default: [], null: false
    t.index ["applied_by_id"], name: "index_payroll_intake_sessions_on_applied_by_id"
    t.index ["company_id", "pay_period_id", "status"], name: "idx_payroll_intake_sessions_company_period_status"
    t.index ["company_id"], name: "index_payroll_intake_sessions_on_company_id"
    t.index ["created_by_id"], name: "index_payroll_intake_sessions_on_created_by_id"
    t.index ["id", "company_id"], name: "index_payroll_intake_sessions_on_id_and_company_id", unique: true
    t.index ["package_id"], name: "index_payroll_intake_sessions_on_package_id", unique: true
    t.index ["pay_period_id", "package_revision"], name: "idx_payroll_intake_sessions_period_revision", unique: true
    t.index ["pay_period_id", "source_type", "import_hash"], name: "idx_payroll_intake_sessions_idempotency", unique: true
    t.index ["pay_period_id", "source_type"], name: "idx_payroll_intake_sessions_current_source", unique: true, where: "(superseded_at IS NULL)"
    t.index ["pay_period_id"], name: "index_payroll_intake_sessions_on_pay_period_id"
    t.index ["reviewed_by_id"], name: "index_payroll_intake_sessions_on_reviewed_by_id"
    t.index ["source_type", "status"], name: "idx_payroll_intake_sessions_source_status"
    t.index ["superseded_by_user_id"], name: "idx_payroll_intake_sessions_superseded_user"
    t.index ["supersedes_id"], name: "idx_payroll_intake_sessions_one_successor", unique: true, where: "(supersedes_id IS NOT NULL)"
    t.check_constraint "package_revision > 0", name: "payroll_intake_sessions_revision_positive"
    t.check_constraint "supersedes_id IS NULL AND supersession_reason IS NULL OR supersedes_id IS NOT NULL AND NULLIF(btrim(supersession_reason), ''::text) IS NOT NULL", name: "payroll_intake_sessions_supersession_complete"
  end

  create_table "payroll_item_deductions", force: :cascade do |t|
    t.decimal "amount", precision: 10, scale: 2, null: false
    t.string "category", null: false
    t.datetime "created_at", null: false
    t.bigint "deduction_type_id", null: false
    t.bigint "employee_loan_id"
    t.string "label", null: false
    t.jsonb "loan_schedule_snapshot", default: {}, null: false
    t.bigint "payroll_item_id", null: false
    t.string "reporting_group"
    t.datetime "updated_at", null: false
    t.bigint "company_id", null: false
    t.index ["company_id", "payroll_item_id"], name: "idx_on_company_id_payroll_item_id_d57c3ce395"
    t.index ["deduction_type_id"], name: "index_payroll_item_deductions_on_deduction_type_id"
    t.index ["employee_loan_id"], name: "index_payroll_item_deductions_on_employee_loan_id"
    t.index ["payroll_item_id", "deduction_type_id"], name: "idx_pi_deductions_on_pi_and_dt", unique: true
    t.index ["payroll_item_id"], name: "index_payroll_item_deductions_on_payroll_item_id"
    t.index ["reporting_group"], name: "idx_payroll_item_deductions_reporting_group"
  end

  create_table "payroll_item_earnings", force: :cascade do |t|
    t.decimal "amount", precision: 10, scale: 2, null: false
    t.string "category", null: false
    t.datetime "created_at", null: false
    t.decimal "hours", precision: 8, scale: 2, default: "0.0"
    t.string "label", null: false
    t.bigint "payroll_item_id", null: false
    t.decimal "rate", precision: 12, scale: 6
    t.datetime "updated_at", null: false
    t.bigint "company_id", null: false
    t.index ["company_id", "payroll_item_id"], name: "index_payroll_item_earnings_on_company_id_and_payroll_item_id"
    t.index ["payroll_item_id", "category", "label"], name: "idx_pi_earnings_on_pi_cat_label", unique: true
    t.index ["payroll_item_id"], name: "index_payroll_item_earnings_on_payroll_item_id"
  end

  create_table "payroll_item_fica_basis_proofs", force: :cascade do |t|
    t.bigint "company_id", null: false
    t.datetime "created_at", null: false
    t.bigint "created_by_id", null: false
    t.jsonb "evidence", null: false
    t.bigint "payroll_item_id", null: false
    t.string "plan_digest", null: false
    t.string "review_reference", null: false
    t.integer "tax_year", null: false
    t.index ["company_id"], name: "index_payroll_item_fica_basis_proofs_on_company_id"
    t.index ["created_by_id"], name: "index_payroll_item_fica_basis_proofs_on_created_by_id"
    t.index ["payroll_item_id"], name: "index_payroll_item_fica_basis_proofs_on_payroll_item_id", unique: true
  end

  create_table "payroll_item_field_entries", force: :cascade do |t|
    t.boolean "active", default: true, null: false
    t.decimal "amount", precision: 10, scale: 2, default: "0.0", null: false
    t.string "category", default: "other", null: false
    t.datetime "created_at", null: false
    t.boolean "employee_paid", default: true, null: false
    t.boolean "employer_paid", default: false, null: false
    t.string "kind", null: false
    t.string "label", null: false
    t.jsonb "metadata", default: {}, null: false
    t.text "notes"
    t.bigint "payroll_field_definition_id"
    t.bigint "payroll_item_id", null: false
    t.string "reporting_group"
    t.string "source", default: "employee_default", null: false
    t.string "tax_treatment", null: false
    t.datetime "updated_at", null: false
    t.bigint "company_id", null: false
    t.index ["company_id", "payroll_item_id"], name: "idx_on_company_id_payroll_item_id_f881080e0a"
    t.index ["payroll_field_definition_id"], name: "idx_payroll_item_field_entries_definition"
    t.index ["payroll_item_id", "payroll_field_definition_id"], name: "idx_payroll_item_field_entries_unique_definition", unique: true
    t.index ["payroll_item_id", "tax_treatment"], name: "idx_payroll_item_field_entries_treatment"
    t.index ["payroll_item_id"], name: "idx_payroll_item_field_entries_item"
    t.index ["reporting_group"], name: "idx_payroll_item_field_entries_reporting_group"
  end

  create_table "payroll_item_legacy_dispositions", force: :cascade do |t|
    t.bigint "company_id", null: false
    t.datetime "created_at", null: false
    t.bigint "created_by_id", null: false
    t.jsonb "evidence", default: {}, null: false
    t.string "evidence_digest", null: false
    t.bigint "payroll_item_id", null: false
    t.string "reason", null: false
    t.datetime "updated_at", null: false
    t.index ["company_id"], name: "index_payroll_item_legacy_dispositions_on_company_id"
    t.index ["created_by_id"], name: "index_payroll_item_legacy_dispositions_on_created_by_id"
    t.index ["payroll_item_id"], name: "index_payroll_item_legacy_dispositions_on_payroll_item_id", unique: true
  end

  create_table "payroll_item_loan_schedule_lines", force: :cascade do |t|
    t.bigint "company_id", null: false
    t.bigint "pay_period_id", null: false
    t.bigint "payroll_item_id", null: false
    t.bigint "employee_loan_id", null: false
    t.string "slot_status", null: false
    t.string "blocked_reason"
    t.string "slot_basis", null: false
    t.date "slot_month", null: false
    t.integer "payday_position"
    t.jsonb "month_paydays", default: [], null: false
    t.bigint "company_pay_schedule_id"
    t.bigint "decision_id"
    t.bigint "switch_activation_id", null: false
    t.decimal "scheduled_amount", precision: 10, scale: 2, null: false
    t.jsonb "missed", default: [], null: false
    t.decimal "missed_amount", precision: 10, scale: 2, default: "0.0", null: false
    t.decimal "carried_in", precision: 10, scale: 2, null: false
    t.jsonb "carried_from", default: [], null: false
    t.decimal "target", precision: 10, scale: 2, null: false
    t.decimal "requested", precision: 10, scale: 2
    t.decimal "taken", precision: 10, scale: 2, null: false
    t.boolean "balance_capped", default: false, null: false
    t.datetime "created_at", null: false
    t.datetime "updated_at", null: false
    t.index ["company_id", "pay_period_id"], name: "idx_loan_schedule_lines_company_pay_period"
    t.index ["company_pay_schedule_id"], name: "idx_loan_schedule_lines_pay_schedule"
    t.index ["decision_id"], name: "idx_loan_schedule_lines_decision"
    t.index ["employee_loan_id", "slot_month"], name: "idx_loan_schedule_lines_loan_month"
    t.index ["payroll_item_id", "employee_loan_id"], name: "idx_loan_schedule_lines_item_loan", unique: true
    t.index ["switch_activation_id"], name: "idx_loan_schedule_lines_activation"
    t.check_constraint "EXTRACT(day FROM slot_month) = 1::numeric", name: "loan_schedule_lines_month_start"
    t.check_constraint "jsonb_typeof(month_paydays) = 'array'::text AND jsonb_typeof(missed) = 'array'::text AND jsonb_typeof(carried_from) = 'array'::text", name: "loan_schedule_lines_json_arrays"
    t.check_constraint "scheduled_amount <> 'NaN'::numeric AND missed_amount <> 'NaN'::numeric AND carried_in <> 'NaN'::numeric AND target <> 'NaN'::numeric AND taken <> 'NaN'::numeric AND (requested IS NULL OR requested <> 'NaN'::numeric)", name: "loan_schedule_lines_amounts_finite"
    t.check_constraint "scheduled_amount >= 0::numeric AND missed_amount >= 0::numeric AND carried_in >= 0::numeric AND target >= 0::numeric AND taken >= 0::numeric AND (requested IS NULL OR requested >= 0::numeric) AND taken <= target", name: "loan_schedule_lines_amounts"
    t.check_constraint "slot_basis::text = ANY (ARRAY['schedule'::character varying::text, 'staff_decision'::character varying::text, 'run_override'::character varying::text])", name: "loan_schedule_lines_basis_check"
    t.check_constraint "slot_status::text = 'blocked'::text AND blocked_reason IS NOT NULL AND (blocked_reason::text = ANY (ARRAY['already_recorded'::character varying::text, 'later_month_recorded'::character varying::text, 'missed_month'::character varying::text, 'duplicate_period'::character varying::text])) OR slot_status::text <> 'blocked'::text AND blocked_reason IS NULL", name: "loan_schedule_lines_blocked_reason"
    t.check_constraint "slot_status::text = ANY (ARRAY['scheduled'::character varying::text, 'not_scheduled'::character varying::text, 'collect_only'::character varying::text, 'needs_review'::character varying::text, 'blocked'::character varying::text])", name: "loan_schedule_lines_status_check"
  end

  create_table "payroll_items", force: :cascade do |t|
    t.decimal "additional_medicare_tax", precision: 12, scale: 2
    t.decimal "additional_medicare_taxable_wages", precision: 14, scale: 2
    t.decimal "additional_withholding", precision: 10, scale: 2, default: "0.0"
    t.decimal "additional_withholding_override", precision: 10, scale: 2
    t.bigint "annual_tax_config_id"
    t.decimal "bonus", precision: 10, scale: 2, default: "0.0"
    t.string "bonus_source"
    t.jsonb "calculation_context_snapshot", default: {}, null: false
    t.decimal "cash_tips_reported", precision: 14, scale: 2
    t.date "check_date"
    t.string "check_memo"
    t.string "check_number"
    t.datetime "check_prepared_at"
    t.datetime "check_prepared_source_updated_at"
    t.integer "check_print_count", default: 0, null: false
    t.datetime "check_printed_at"
    t.bigint "company_id", null: false
    t.bigint "correction_for_payroll_item_id"
    t.text "correction_reason"
    t.datetime "created_at", null: false
    t.jsonb "custom_columns_data", default: {}
    t.jsonb "custom_deductions", default: [], null: false
    t.jsonb "custom_earnings", default: []
    t.bigint "employee_id", null: false
    t.decimal "employer_medicare_tax", precision: 10, scale: 2, default: "0.0", null: false
    t.decimal "employer_retirement_match", precision: 10, scale: 2, default: "0.0"
    t.decimal "employer_roth_retirement_match", precision: 10, scale: 2, default: "0.0"
    t.decimal "employer_social_security_tax", precision: 10, scale: 2, default: "0.0", null: false
    t.string "employment_type", null: false
    t.decimal "fit_taxable_wages", precision: 14, scale: 2
    t.decimal "gross_pay", precision: 12, scale: 2, default: "0.0"
    t.decimal "holiday_hours", precision: 8, scale: 2, default: "0.0"
    t.decimal "hours_worked", precision: 8, scale: 2, default: "0.0"
    t.string "import_source"
    t.decimal "imported_bonus", precision: 10, scale: 2
    t.decimal "insurance_payment", precision: 10, scale: 2, default: "0.0"
    t.decimal "loan_deduction", precision: 10, scale: 2, default: "0.0"
    t.decimal "loan_payment", precision: 10, scale: 2, default: "0.0"
    t.decimal "medicare_tax", precision: 10, scale: 2, default: "0.0"
    t.decimal "medicare_taxable_wages", precision: 14, scale: 2
    t.jsonb "named_loan_payments", default: {}, null: false
    t.decimal "net_pay", precision: 12, scale: 2, default: "0.0"
    t.decimal "non_taxable_pay", precision: 12, scale: 2, default: "0.0"
    t.decimal "overtime_hours", precision: 8, scale: 2, default: "0.0"
    t.bigint "pay_period_id", null: false
    t.decimal "pay_rate", precision: 18, scale: 6, null: false
    t.string "payment_delivery_method"
    t.jsonb "payroll_adjustments", default: [], null: false
    t.decimal "pto_hours", precision: 8, scale: 2, default: "0.0"
    t.decimal "qualified_overtime_compensation", precision: 14, scale: 2
    t.string "replaced_check_number"
    t.decimal "reported_tips", precision: 10, scale: 2, default: "0.0"
    t.string "reprint_of_check_number"
    t.decimal "retirement_payment", precision: 10, scale: 2, default: "0.0"
    t.jsonb "retirement_rule_snapshot", default: {}, null: false
    t.decimal "roth_retirement_payment", precision: 10, scale: 2, default: "0.0"
    t.decimal "salary_override", precision: 12, scale: 2
    t.decimal "scheduled_hours", precision: 8, scale: 2, default: "0.0", null: false
    t.decimal "service_charge_wages", precision: 14, scale: 2
    t.decimal "social_security_tax", precision: 10, scale: 2, default: "0.0"
    t.decimal "social_security_taxable_tips", precision: 14, scale: 2
    t.decimal "social_security_taxable_wages", precision: 14, scale: 2
    t.jsonb "tax_rule_snapshot", default: {}, null: false
    t.jsonb "timekeeping_context_snapshot", default: {}, null: false
    t.string "timekeeping_source"
    t.string "tip_pool"
    t.decimal "tips", precision: 10, scale: 2, default: "0.0"
    t.decimal "tips_paid_out", precision: 10, scale: 2, default: "0.0", null: false
    t.decimal "total_additions", precision: 12, scale: 2, default: "0.0"
    t.decimal "total_deductions", precision: 12, scale: 2, default: "0.0"
    t.datetime "updated_at", null: false
    t.string "void_reason"
    t.text "payroll_reversal_reason"
    t.datetime "payroll_reversed_at"
    t.bigint "payroll_reversed_by_id"
    t.boolean "voided", default: false, null: false
    t.datetime "voided_at"
    t.bigint "voided_by_user_id"
    t.decimal "withholding_tax", precision: 10, scale: 2, default: "0.0"
    t.decimal "withholding_tax_adjustment", precision: 10, scale: 2
    t.decimal "withholding_tax_override", precision: 10, scale: 2
    t.decimal "ytd_gross", precision: 14, scale: 2, default: "0.0"
    t.decimal "ytd_medicare_tax", precision: 14, scale: 2, default: "0.0"
    t.decimal "ytd_net", precision: 14, scale: 2, default: "0.0"
    t.decimal "ytd_retirement", precision: 14, scale: 2, default: "0.0"
    t.decimal "ytd_roth_retirement", precision: 14, scale: 2, default: "0.0"
    t.decimal "ytd_social_security_tax", precision: 14, scale: 2, default: "0.0"
    t.decimal "ytd_withholding_tax", precision: 14, scale: 2, default: "0.0"
    t.bigint "financial_correction_origin_item_id"
    t.string "import_origin"
    t.string "hours_source_key"
    t.index ["annual_tax_config_id"], name: "index_payroll_items_on_annual_tax_config_id"
    t.index ["check_number"], name: "index_payroll_items_on_check_number"
    t.index ["company_id", "check_number"], name: "index_payroll_items_on_company_check_number_unique", unique: true, where: "(check_number IS NOT NULL)"
    t.index ["company_id"], name: "index_payroll_items_on_company_id"
    t.index ["correction_for_payroll_item_id"], name: "index_payroll_items_on_correction_for_payroll_item_id"
    t.index ["employee_id"], name: "index_payroll_items_on_employee_id"
    t.index ["financial_correction_origin_item_id"], name: "index_payroll_items_on_financial_correction_origin_item_id"
    t.index ["id", "company_id", "employee_id"], name: "idx_payroll_items_overlap_identity", unique: true
    t.index ["id", "company_id"], name: "index_payroll_items_on_id_and_company_id", unique: true
    t.index ["pay_period_id", "employee_id"], name: "index_payroll_items_on_pay_period_id_and_employee_id", unique: true
    t.index ["pay_period_id"], name: "index_payroll_items_on_pay_period_id"
    t.index ["payroll_reversed_by_id"], name: "index_payroll_items_on_payroll_reversed_by_id"
    t.index ["replaced_check_number"], name: "index_payroll_items_on_replaced_check_number", where: "(replaced_check_number IS NOT NULL)"
    t.index ["reprint_of_check_number"], name: "index_payroll_items_on_reprint_of_check_number"
    t.index ["retirement_rule_snapshot"], name: "index_payroll_items_on_retirement_rule_snapshot", using: :gin
    t.index ["tax_rule_snapshot"], name: "index_payroll_items_on_tax_rule_snapshot", using: :gin
    t.index ["voided"], name: "index_payroll_items_on_voided"
    t.check_constraint "bonus_source IS NULL OR (bonus_source::text = ANY (ARRAY['manual'::character varying::text, 'mosa_revel'::character varying::text, 'import'::character varying::text]))", name: "payroll_items_bonus_source_check"
    t.check_constraint "import_origin IS NULL OR (import_origin::text = ANY (ARRAY['intake'::character varying::text, 'time_tracking'::character varying::text, 'timecard_ocr'::character varying::text, 'correction'::character varying::text]))", name: "payroll_items_import_origin_check"
    t.check_constraint "imported_bonus IS NULL OR imported_bonus >= 0::numeric", name: "payroll_items_imported_bonus_check"
    t.check_constraint "jsonb_typeof(named_loan_payments) = 'object'::text", name: "payroll_items_named_loan_payments_object"
    t.check_constraint "payment_delivery_method IS NULL OR (payment_delivery_method::text = ANY (ARRAY['paper_check'::character varying::text, 'direct_deposit'::character varying::text]))", name: "payroll_items_payment_delivery_method_check"
    t.check_constraint "payment_delivery_method::text IS DISTINCT FROM 'direct_deposit'::text OR check_number IS NULL", name: "payroll_items_direct_deposit_no_check_number"
    t.check_constraint "payroll_reversed_at IS NULL AND payroll_reversed_by_id IS NULL AND payroll_reversal_reason IS NULL OR payroll_reversed_at IS NOT NULL AND payroll_reversed_by_id IS NOT NULL AND payroll_reversal_reason IS NOT NULL", name: "check_payroll_item_reversal_fields"
    t.check_constraint "timekeeping_source IS NULL OR (timekeeping_source::text = ANY (ARRAY['schedule'::character varying::text, 'import'::character varying::text, 'manual'::character varying::text, 'correction_reference'::character varying::text, 'production_backfill'::character varying::text]))", name: "payroll_items_timekeeping_source_check"
  end

  create_table "payroll_late_correction_deliveries", force: :cascade do |t|
    t.bigint "company_id", null: false
    t.bigint "pay_period_id", null: false
    t.bigint "payroll_late_correction_disposition_id", null: false
    t.bigint "target_pay_period_id", null: false
    t.bigint "linked_by_id", null: false
    t.datetime "linked_at", null: false
    t.datetime "created_at", null: false
    t.index ["company_id", "target_pay_period_id"], name: "idx_payroll_late_correction_deliveries_target"
    t.index ["linked_by_id"], name: "index_payroll_late_correction_deliveries_on_linked_by_id"
    t.index ["payroll_late_correction_disposition_id", "id"], name: "idx_payroll_late_correction_deliveries_disposition"
    t.check_constraint "target_pay_period_id <> pay_period_id", name: "payroll_late_correction_deliveries_target_check"
  end

  create_table "payroll_late_correction_dispositions", force: :cascade do |t|
    t.bigint "company_id", null: false
    t.bigint "pay_period_id", null: false
    t.bigint "payroll_source_seal_id", null: false
    t.string "base_source_digest", null: false
    t.string "observed_source_digest", null: false
    t.datetime "observed_watermark_at"
    t.string "paying_path", null: false
    t.date "deliver_by", null: false
    t.bigint "target_pay_period_id"
    t.jsonb "changes_summary", default: [], null: false
    t.string "reason", null: false
    t.bigint "approved_by_id", null: false
    t.datetime "approved_at", null: false
    t.datetime "created_at", null: false
    t.index ["approved_by_id"], name: "index_payroll_late_correction_dispositions_on_approved_by_id"
    t.index ["company_id", "pay_period_id", "id"], name: "idx_payroll_late_corrections_period"
    t.index ["id", "company_id", "pay_period_id"], name: "idx_payroll_late_corrections_tenant_period_key", unique: true
    t.index ["payroll_source_seal_id", "base_source_digest"], name: "idx_payroll_late_corrections_single_payer", unique: true
    t.index ["target_pay_period_id"], name: "idx_payroll_late_corrections_target", where: "(target_pay_period_id IS NOT NULL)"
    t.check_constraint "base_source_digest::text ~ '^[0-9a-f]{64}$'::text AND observed_source_digest::text ~ '^[0-9a-f]{64}$'::text AND base_source_digest::text <> observed_source_digest::text", name: "payroll_late_corrections_digest_check"
    t.check_constraint "char_length(btrim(reason::text)) >= 10 AND char_length(btrim(reason::text)) <= 1000", name: "payroll_late_corrections_reason_check"
    t.check_constraint "jsonb_typeof(changes_summary) = 'array'::text", name: "payroll_late_corrections_summary_check"
    t.check_constraint "paying_path::text = ANY (ARRAY['next_regular_payroll'::character varying, 'corrective_paycheck'::character varying]::text[])", name: "payroll_late_corrections_paying_path_check"
    t.check_constraint "target_pay_period_id IS NULL OR target_pay_period_id <> pay_period_id", name: "payroll_late_corrections_target_check"
  end

  create_table "payroll_liability_check_allocations", force: :cascade do |t|
    t.decimal "amount", precision: 14, scale: 2, null: false
    t.bigint "company_id", null: false
    t.datetime "created_at", null: false
    t.jsonb "metadata", default: {}, null: false
    t.bigint "non_employee_check_id", null: false
    t.bigint "payroll_liability_entry_id", null: false
    t.datetime "updated_at", null: false
    t.index ["company_id"], name: "index_payroll_liability_check_allocations_on_company_id"
    t.index ["non_employee_check_id", "payroll_liability_entry_id"], name: "idx_liability_check_allocations_unique_entry", unique: true
    t.index ["non_employee_check_id"], name: "idx_liability_check_allocations_payment"
    t.index ["payroll_liability_entry_id"], name: "idx_liability_check_allocations_entry"
    t.check_constraint "amount > 0::numeric", name: "liability_check_allocations_amount_positive"
  end

  create_table "payroll_liability_entries", force: :cascade do |t|
    t.decimal "amount", precision: 14, scale: 2, null: false
    t.string "authority", null: false
    t.string "category", null: false
    t.bigint "company_id", null: false
    t.string "component_key", null: false
    t.datetime "created_at", null: false
    t.jsonb "metadata", default: {}, null: false
    t.bigint "pay_component_tax_rule_id"
    t.bigint "payroll_item_id"
    t.bigint "payroll_liability_posting_id", null: false
    t.datetime "updated_at", null: false
    t.index ["company_id", "category"], name: "idx_liability_entries_company_category"
    t.index ["company_id"], name: "index_payroll_liability_entries_on_company_id"
    t.index ["pay_component_tax_rule_id"], name: "idx_liability_entries_component_rule"
    t.index ["payroll_item_id"], name: "index_payroll_liability_entries_on_payroll_item_id"
    t.index ["payroll_liability_posting_id", "payroll_item_id", "component_key"], name: "idx_liability_entries_unique_component", unique: true
    t.index ["payroll_liability_posting_id"], name: "idx_liability_entries_posting"
    t.check_constraint "amount <> 0::numeric", name: "liability_entries_nonzero_amount"
  end

  create_table "payroll_liability_obligation_due_dates", force: :cascade do |t|
    t.string "authority", null: false
    t.bigint "company_id", null: false
    t.datetime "created_at", null: false
    t.date "due_date", null: false
    t.bigint "pay_period_id", null: false
    t.datetime "updated_at", null: false
    t.bigint "updated_by_id"
    t.index ["company_id", "due_date"], name: "idx_liability_obligation_due_dates_company_due"
    t.index ["company_id"], name: "index_payroll_liability_obligation_due_dates_on_company_id"
    t.index ["pay_period_id", "authority"], name: "idx_liability_obligation_due_dates_unique", unique: true
    t.index ["pay_period_id"], name: "index_payroll_liability_obligation_due_dates_on_pay_period_id"
    t.index ["updated_by_id"], name: "index_payroll_liability_obligation_due_dates_on_updated_by_id"
  end

  create_table "payroll_liability_postings", force: :cascade do |t|
    t.bigint "company_id", null: false
    t.jsonb "component_rule_snapshot", default: {}, null: false
    t.datetime "created_at", null: false
    t.string "idempotency_key", null: false
    t.date "liability_date", null: false
    t.jsonb "metadata", default: {}, null: false
    t.bigint "pay_period_id", null: false
    t.datetime "posted_at", null: false
    t.bigint "posted_by_id"
    t.string "posting_type", null: false
    t.text "reason"
    t.bigint "source_posting_id"
    t.datetime "updated_at", null: false
    t.index ["company_id", "liability_date"], name: "idx_liability_postings_company_date"
    t.index ["company_id"], name: "index_payroll_liability_postings_on_company_id"
    t.index ["idempotency_key"], name: "idx_liability_postings_idempotency", unique: true
    t.index ["pay_period_id", "posting_type"], name: "idx_liability_postings_period_type"
    t.index ["pay_period_id"], name: "index_payroll_liability_postings_on_pay_period_id"
    t.index ["posted_by_id"], name: "index_payroll_liability_postings_on_posted_by_id"
    t.index ["source_posting_id"], name: "idx_liability_postings_one_reversal", unique: true, where: "(source_posting_id IS NOT NULL)"
    t.index ["source_posting_id"], name: "index_payroll_liability_postings_on_source_posting_id"
  end

  create_table "payroll_parallel_run_reviews", force: :cascade do |t|
    t.bigint "company_id", null: false
    t.decimal "cornerstone_deductions", precision: 15, scale: 2, null: false
    t.integer "cornerstone_employee_count", null: false
    t.decimal "cornerstone_gross_pay", precision: 15, scale: 2, null: false
    t.decimal "cornerstone_net_pay", precision: 15, scale: 2, null: false
    t.decimal "cornerstone_taxes", precision: 15, scale: 2, null: false
    t.datetime "created_at", null: false
    t.jsonb "differences", default: {}, null: false
    t.text "notes"
    t.bigint "pay_period_id", null: false
    t.bigint "payroll_go_live_review_id", null: false
    t.bigint "recorded_by_id"
    t.string "result", null: false
    t.decimal "source_deductions", precision: 15, scale: 2, null: false
    t.integer "source_employee_count", null: false
    t.decimal "source_gross_pay", precision: 15, scale: 2, null: false
    t.decimal "source_net_pay", precision: 15, scale: 2, null: false
    t.string "source_system", default: "quickbooks", null: false
    t.decimal "source_taxes", precision: 15, scale: 2, null: false
    t.datetime "updated_at", null: false
    t.index ["company_id"], name: "index_payroll_parallel_run_reviews_on_company_id"
    t.index ["pay_period_id"], name: "index_payroll_parallel_run_reviews_on_pay_period_id", unique: true
    t.index ["payroll_go_live_review_id", "id"], name: "idx_parallel_reviews_chronological"
    t.index ["payroll_go_live_review_id"], name: "idx_parallel_reviews_go_live"
    t.index ["recorded_by_id"], name: "index_payroll_parallel_run_reviews_on_recorded_by_id"
    t.check_constraint "jsonb_typeof(differences) = 'object'::text", name: "payroll_parallel_run_reviews_differences_check"
    t.check_constraint "result::text = ANY (ARRAY['pass'::character varying::text, 'fail'::character varying::text])", name: "payroll_parallel_run_reviews_result_check"
    t.check_constraint "source_system::text = 'quickbooks'::text", name: "payroll_parallel_run_reviews_source_check"
  end

  create_table "payroll_reminder_configs", force: :cascade do |t|
    t.bigint "company_id", null: false
    t.datetime "created_at", null: false
    t.integer "days_before_due", default: 3, null: false
    t.boolean "enabled", default: false, null: false
    t.jsonb "recipients", default: [], null: false
    t.boolean "send_overdue_alerts", default: true, null: false
    t.datetime "updated_at", null: false
    t.index ["company_id"], name: "index_payroll_reminder_configs_on_company_id", unique: true
  end

  create_table "payroll_reminder_logs", force: :cascade do |t|
    t.bigint "company_id", null: false
    t.datetime "created_at", null: false
    t.date "expected_pay_date"
    t.bigint "pay_period_id"
    t.jsonb "recipients_snapshot", default: [], null: false
    t.string "reminder_type", null: false
    t.datetime "sent_at", null: false
    t.datetime "updated_at", null: false
    t.date "cycle_start_date"
    t.date "cycle_end_date"
    t.date "scheduled_pay_date"
    t.index ["company_id", "pay_period_id", "reminder_type"], name: "idx_reminder_logs_period_unique", unique: true, where: "(pay_period_id IS NOT NULL)"
    t.index ["company_id", "reminder_type", "cycle_start_date", "cycle_end_date"], name: "idx_reminder_logs_cycle_unique", unique: true, where: "(((reminder_type)::text = ANY (ARRAY[('files_due'::character varying)::text, ('approval_due'::character varying)::text])) AND (cycle_start_date IS NOT NULL) AND (cycle_end_date IS NOT NULL))"
    t.index ["company_id", "reminder_type", "expected_pay_date"], name: "idx_reminder_logs_create_unique", unique: true, where: "((pay_period_id IS NULL) AND (expected_pay_date IS NOT NULL))"
    t.index ["company_id"], name: "index_payroll_reminder_logs_on_company_id"
    t.index ["pay_period_id"], name: "index_payroll_reminder_logs_on_pay_period_id"
  end

  create_table "payroll_review_packages", force: :cascade do |t|
    t.text "approval_acknowledgement"
    t.string "approval_evidence_reference"
    t.string "approval_method"
    t.text "approval_notes"
    t.bigint "approval_recorded_by_id"
    t.datetime "approved_at"
    t.bigint "approved_by_id"
    t.string "calculation_checksum", null: false
    t.jsonb "calculation_snapshot", default: {}, null: false
    t.boolean "client_review_history_unknown", default: true, null: false
    t.bigint "company_id", null: false
    t.datetime "created_at", null: false
    t.datetime "generated_at", null: false
    t.bigint "generated_by_id"
    t.bigint "pay_period_id", null: false
    t.integer "revision", null: false
    t.string "schema_version", default: "v1", null: false
    t.jsonb "source_manifest", default: {}, null: false
    t.datetime "sent_for_client_approval_at"
    t.string "status", default: "pending", null: false
    t.datetime "superseded_at"
    t.text "supersession_reason"
    t.datetime "updated_at", null: false
    t.datetime "published_at"
    t.bigint "changes_requested_by_id"
    t.datetime "changes_requested_at"
    t.text "change_request_note"
    t.text "override_reason"
    t.boolean "self_override", default: false, null: false
    t.index ["approval_recorded_by_id"], name: "index_payroll_review_packages_on_approval_recorded_by_id"
    t.index ["approved_by_id"], name: "index_payroll_review_packages_on_approved_by_id"
    t.index ["calculation_checksum"], name: "idx_payroll_review_packages_checksum"
    t.index ["changes_requested_by_id"], name: "index_payroll_review_packages_on_changes_requested_by_id"
    t.index ["company_id"], name: "index_payroll_review_packages_on_company_id"
    t.index ["generated_by_id"], name: "index_payroll_review_packages_on_generated_by_id"
    t.index ["id", "company_id", "pay_period_id"], name: "idx_payroll_review_packages_tenant_period_key", unique: true
    t.index ["pay_period_id", "revision"], name: "idx_payroll_review_packages_period_revision", unique: true
    t.index ["pay_period_id"], name: "idx_payroll_review_packages_current", unique: true, where: "(superseded_at IS NULL)"
    t.index ["pay_period_id"], name: "index_payroll_review_packages_on_pay_period_id"
    t.check_constraint "(status::text = 'approved'::text AND approved_at IS NOT NULL AND approved_by_id IS NOT NULL AND approval_recorded_by_id IS NOT NULL AND approval_method IS NOT NULL AND approval_acknowledgement IS NOT NULL OR status::text = 'pending'::text AND approved_at IS NULL AND approved_by_id IS NULL AND approval_recorded_by_id IS NULL AND approval_method IS NULL AND approval_acknowledgement IS NULL OR status::text = 'superseded'::text) AND (status::text <> 'approved'::text OR approval_method::text <> 'email_attestation'::text OR NULLIF(btrim(approval_evidence_reference::text), ''::text) IS NOT NULL) AND (status::text <> 'approved'::text OR approval_method::text <> 'client_portal'::text OR approved_by_id = approval_recorded_by_id) AND\nCASE\n    WHEN approval_method::text = 'cornerstone_override'::text THEN char_length(btrim(override_reason)) >= 10 AND char_length(btrim(override_reason)) <= 500 AND approved_by_id = approval_recorded_by_id AND approval_acknowledgement = 'I am approving this exact payroll revision for the client under Cornerstone authority.'::text\n    ELSE override_reason IS NULL AND NOT self_override AND (status::text <> 'approved'::text OR approval_acknowledgement = 'I approve this exact payroll review revision for processing.'::text)\nEND IS TRUE", name: "payroll_review_packages_approval_shape"
    t.check_constraint "approval_method IS NULL OR (approval_method::text = ANY (ARRAY['client_portal'::character varying::text, 'email_attestation'::character varying::text, 'cornerstone_override'::character varying::text]))", name: "payroll_review_packages_approval_method_check"
    t.check_constraint "changes_requested_at IS NULL AND changes_requested_by_id IS NULL AND change_request_note IS NULL OR changes_requested_at IS NOT NULL AND changes_requested_by_id IS NOT NULL AND NULLIF(btrim(change_request_note), ''::text) IS NOT NULL AND length(change_request_note) <= 2000 AND status::text <> 'approved'::text", name: "payroll_review_change_request_shape"
    t.check_constraint "revision > 0", name: "payroll_review_packages_revision_positive"
    t.check_constraint "status::text = 'superseded'::text AND superseded_at IS NOT NULL AND NULLIF(btrim(supersession_reason), ''::text) IS NOT NULL OR status::text <> 'superseded'::text AND superseded_at IS NULL AND supersession_reason IS NULL", name: "payroll_review_packages_supersession_shape"
    t.check_constraint "status::text = ANY (ARRAY['pending'::character varying::text, 'approved'::character varying::text, 'superseded'::character varying::text])", name: "payroll_review_packages_status_check"
  end

  create_table "payroll_run_receipts", force: :cascade do |t|
    t.bigint "company_id", null: false
    t.bigint "pay_period_id", null: false
    t.string "receipt_number", null: false
    t.string "run_kind", null: false
    t.integer "review_revision"
    t.string "review_calculation_checksum"
    t.jsonb "snapshot", default: {}, null: false
    t.boolean "enqueue_staff_notification", default: false, null: false
    t.jsonb "staff_notification_plan", default: {}, null: false
    t.datetime "issued_at", null: false
    t.datetime "created_at", null: false
    t.datetime "updated_at", null: false
    t.index ["company_id", "id"], name: "idx_payroll_run_receipts_pending_notify", where: "(enqueue_staff_notification = true)"
    t.index ["company_id", "issued_at"], name: "idx_payroll_run_receipts_company_issued_at"
    t.index ["company_id", "pay_period_id"], name: "idx_payroll_run_receipts_company_pay_period_unique", unique: true
    t.index ["company_id", "receipt_number"], name: "idx_payroll_run_receipts_company_receipt_number_unique", unique: true
    t.index ["company_id"], name: "index_payroll_run_receipts_on_company_id"
    t.index ["pay_period_id"], name: "idx_payroll_run_receipts_pay_period_unique", unique: true
    t.check_constraint "jsonb_typeof(snapshot) = 'object'::text", name: "payroll_run_receipts_snapshot_object"
    t.check_constraint "jsonb_typeof(staff_notification_plan) = 'object'::text", name: "payroll_run_receipts_staff_notification_plan_object"
    t.check_constraint "receipt_number::text ~ '^RCP-[0-9]{4}-[0-9]{4,}$'::text", name: "payroll_run_receipts_receipt_number_format"
    t.check_constraint "run_kind::text = ANY (ARRAY['regular'::character varying::text, 'off_cycle'::character varying::text, 'corrective_paycheck'::character varying::text])", name: "payroll_run_receipts_run_kind_check"
  end

  create_table "payroll_source_seals", force: :cascade do |t|
    t.bigint "company_id", null: false
    t.bigint "pay_period_id", null: false
    t.bigint "payroll_review_package_id"
    t.string "stage", null: false
    t.string "payable_revision_digest", null: false
    t.string "source_digest", null: false
    t.string "native_manifest_digest"
    t.datetime "source_watermark_at"
    t.date "spanning_started_on", null: false
    t.date "spanning_ended_on", null: false
    t.date "material_ended_on", null: false
    t.jsonb "evidence", default: {}, null: false
    t.bigint "sealed_by_id"
    t.datetime "sealed_at", null: false
    t.datetime "created_at", null: false
    t.index ["company_id", "pay_period_id", "stage", "id"], name: "idx_payroll_source_seals_period_stage"
    t.index ["id", "company_id", "pay_period_id"], name: "idx_payroll_source_seals_tenant_period_key", unique: true
    t.index ["payroll_review_package_id"], name: "idx_payroll_source_seals_review_package", where: "(payroll_review_package_id IS NOT NULL)"
    t.index ["sealed_by_id"], name: "index_payroll_source_seals_on_sealed_by_id"
    t.check_constraint "(stage::text = 'client_approval'::text) = (payroll_review_package_id IS NOT NULL)", name: "payroll_source_seals_review_package_check"
    t.check_constraint "jsonb_typeof(evidence) = 'object'::text", name: "payroll_source_seals_evidence_check"
    t.check_constraint "payable_revision_digest::text ~ '^[0-9a-f]{64}$'::text AND source_digest::text ~ '^[0-9a-f]{64}$'::text AND (native_manifest_digest IS NULL OR native_manifest_digest::text ~ '^[0-9a-f]{64}$'::text)", name: "payroll_source_seals_digest_check"
    t.check_constraint "spanning_started_on <= material_ended_on AND material_ended_on <= spanning_ended_on", name: "payroll_source_seals_range_check"
    t.check_constraint "stage::text = ANY (ARRAY['staff_approval'::character varying, 'client_approval'::character varying, 'commit'::character varying]::text[])", name: "payroll_source_seals_stage_check"
  end

  create_table "payroll_standing_changes", force: :cascade do |t|
    t.bigint "company_id", null: false
    t.bigint "employee_id", null: false
    t.bigint "employee_wage_rate_id"
    t.string "kind", null: false
    t.integer "position", default: 0, null: false
    t.boolean "active", default: true, null: false
    t.datetime "created_at", null: false
    t.datetime "updated_at", null: false
    t.string "label"
    t.text "help_text"
    t.boolean "required", default: false, null: false
    t.boolean "allow_none", default: true, null: false
    t.index ["company_id", "kind", "employee_id"], name: "idx_standing_changes_active_employee_kind", unique: true, where: "active"
    t.index ["company_id"], name: "index_payroll_standing_changes_on_company_id"
    t.index ["employee_id"], name: "index_payroll_standing_changes_on_employee_id"
    t.index ["employee_wage_rate_id"], name: "index_payroll_standing_changes_on_employee_wage_rate_id"
    t.check_constraint "\"position\" >= 0", name: "standing_change_position"
    t.check_constraint "kind::text = ANY (ARRAY['owner_pay'::character varying::text, 'extra_hours'::character varying::text])", name: "standing_change_kind"
  end

  create_table "payroll_submission_documents", force: :cascade do |t|
    t.bigint "company_id", null: false
    t.bigint "payroll_submission_id", null: false
    t.bigint "client_document_id", null: false
    t.string "role", null: false
    t.integer "position", default: 0, null: false
    t.string "sha256", limit: 64, null: false
    t.string "file_name_snapshot", null: false
    t.bigint "file_size_snapshot", null: false
    t.datetime "created_at", null: false
    t.datetime "updated_at", null: false
    t.index ["client_document_id"], name: "index_payroll_submission_documents_on_client_document_id"
    t.index ["company_id"], name: "index_payroll_submission_documents_on_company_id"
    t.index ["payroll_submission_id", "client_document_id"], name: "idx_payroll_submission_documents_once", unique: true
    t.index ["payroll_submission_id"], name: "idx_payroll_submission_documents_one_payroll_workbook", unique: true, where: "((role)::text = 'payroll_workbook'::text)"
    t.index ["payroll_submission_id"], name: "idx_payroll_submission_documents_one_revel", unique: true, where: "((role)::text = 'revel_payroll'::text)"
    t.index ["payroll_submission_id"], name: "idx_payroll_submission_documents_one_workbook", unique: true, where: "((role)::text = 'changes_workbook'::text)"
    t.check_constraint "role::text ~ '^[a-z][a-z0-9_]{0,63}$'::text", name: "payroll_submission_documents_role"
  end

  create_table "payroll_submission_drafts", force: :cascade do |t|
    t.bigint "company_id", null: false
    t.bigint "payroll_submission_period_id", null: false
    t.string "request_fingerprint", null: false
    t.integer "revision", null: false
    t.bigint "paycheck_document_id"
    t.bigint "direct_deposit_document_id"
    t.text "note"
    t.bigint "created_by_id"
    t.datetime "posted_at"
    t.bigint "posted_by_id"
    t.string "idempotency_key"
    t.datetime "created_at", null: false
    t.datetime "updated_at", null: false
    t.index ["company_id"], name: "index_payroll_submission_drafts_on_company_id"
    t.index ["created_by_id"], name: "index_payroll_submission_drafts_on_created_by_id"
    t.index ["direct_deposit_document_id"], name: "index_payroll_submission_drafts_on_direct_deposit_document_id"
    t.index ["id", "company_id"], name: "idx_payroll_submission_drafts_tenant_key", unique: true
    t.index ["paycheck_document_id"], name: "index_payroll_submission_drafts_on_paycheck_document_id"
    t.index ["payroll_submission_period_id", "created_by_id", "idempotency_key"], name: "idx_payroll_submission_drafts_retry_key", unique: true, where: "(idempotency_key IS NOT NULL)"
    t.index ["payroll_submission_period_id", "revision"], name: "idx_payroll_submission_drafts_revision", unique: true
    t.index ["posted_by_id"], name: "index_payroll_submission_drafts_on_posted_by_id"
    t.check_constraint "(posted_at IS NULL) = (posted_by_id IS NULL)", name: "payroll_submission_drafts_posted_actor"
    t.check_constraint "paycheck_document_id IS NOT NULL OR direct_deposit_document_id IS NOT NULL", name: "payroll_submission_drafts_has_file"
  end

  create_table "payroll_submission_imports", force: :cascade do |t|
    t.bigint "payroll_submission_id", null: false
    t.bigint "payroll_import_id", null: false
    t.bigint "current_submission_id", null: false
    t.bigint "selected_by_id", null: false
    t.text "superseded_reason"
    t.datetime "applied_at"
    t.datetime "created_at", null: false
    t.datetime "updated_at", null: false
    t.string "source_route", default: "portal", null: false
    t.bigint "staff_workbook_document_id"
    t.bigint "staff_workbook_attached_by_id"
    t.datetime "staff_workbook_attached_at"
    t.bigint "company_id", null: false
    t.index ["company_id", "payroll_submission_id"], name: "idx_on_company_id_payroll_submission_id_d3a93dc0e2"
    t.index ["current_submission_id"], name: "index_payroll_submission_imports_on_current_submission_id"
    t.index ["payroll_import_id"], name: "index_payroll_submission_imports_on_payroll_import_id"
    t.index ["payroll_submission_id", "payroll_import_id", "current_submission_id"], name: "idx_portal_import_selection", unique: true
    t.index ["payroll_submission_id"], name: "index_payroll_submission_imports_on_payroll_submission_id"
    t.index ["selected_by_id"], name: "index_payroll_submission_imports_on_selected_by_id"
    t.index ["staff_workbook_attached_by_id"], name: "idx_on_staff_workbook_attached_by_id_7f3bdc1b01"
    t.index ["staff_workbook_document_id"], name: "index_payroll_submission_imports_on_staff_workbook_document_id"
  end

  create_table "payroll_submission_period_read_receipts", force: :cascade do |t|
    t.bigint "last_seen_event_id", default: 0, null: false
    t.bigint "payroll_submission_period_id", null: false
    t.bigint "user_id", null: false
    t.datetime "seen_at", null: false
    t.index ["payroll_submission_period_id", "user_id"], name: "idx_payroll_submission_period_reads_unique", unique: true
    t.index ["user_id"], name: "index_payroll_submission_period_read_receipts_on_user_id"
  end

  create_table "payroll_submission_periods", force: :cascade do |t|
    t.bigint "company_id", null: false
    t.date "start_date", null: false
    t.date "end_date", null: false
    t.date "pay_date"
    t.bigint "pay_period_id"
    t.bigint "company_pay_schedule_id"
    t.string "source", null: false
    t.string "status", default: "waiting_for_files", null: false
    t.datetime "status_changed_at"
    t.bigint "status_changed_by_id"
    t.bigint "client_portal_thread_id"
    t.integer "lock_version", default: 0, null: false
    t.datetime "created_at", null: false
    t.datetime "updated_at", null: false
    t.date "files_due_on"
    t.date "approval_due_on"
    t.index ["client_portal_thread_id"], name: "idx_payroll_submission_periods_thread", unique: true, where: "(client_portal_thread_id IS NOT NULL)"
    t.index ["company_id", "start_date", "end_date"], name: "idx_payroll_submission_periods_dates", unique: true
    t.index ["company_id"], name: "index_payroll_submission_periods_on_company_id"
    t.index ["company_pay_schedule_id"], name: "index_payroll_submission_periods_on_company_pay_schedule_id"
    t.index ["id", "company_id"], name: "idx_payroll_submission_periods_tenant_key", unique: true
    t.index ["pay_period_id"], name: "idx_payroll_submission_periods_pay_period", unique: true, where: "(pay_period_id IS NOT NULL)"
    t.index ["status_changed_by_id"], name: "index_payroll_submission_periods_on_status_changed_by_id"
    t.check_constraint "(files_due_on IS NULL OR files_due_on >= end_date AND (pay_date IS NULL OR files_due_on <= pay_date)) AND (approval_due_on IS NULL OR approval_due_on >= end_date AND (pay_date IS NULL OR approval_due_on <= pay_date)) AND (files_due_on IS NULL OR approval_due_on IS NULL OR files_due_on <= approval_due_on)", name: "payroll_submission_periods_deadlines_ordered"
    t.check_constraint "end_date >= start_date", name: "payroll_submission_periods_dates_ordered"
    t.check_constraint "source::text = ANY (ARRAY['pay_period'::character varying::text, 'schedule'::character varying::text])", name: "payroll_submission_periods_source"
    t.check_constraint "status::text = ANY (ARRAY['waiting_for_files'::character varying::text, 'submitted'::character varying::text, 'received'::character varying::text, 'in_review'::character varying::text, 'draft_ready'::character varying::text, 'approved'::character varying::text, 'changes_requested'::character varying::text, 'paid'::character varying::text])", name: "payroll_submission_periods_status"
  end

  create_table "payroll_submission_status_events", force: :cascade do |t|
    t.bigint "company_id", null: false
    t.bigint "payroll_submission_period_id", null: false
    t.string "event", null: false
    t.string "from_status", null: false
    t.string "to_status", null: false
    t.bigint "actor_id"
    t.string "actor_audience", null: false
    t.string "actor_name_snapshot"
    t.bigint "payroll_submission_id"
    t.bigint "payroll_submission_draft_id"
    t.text "note"
    t.datetime "created_at", null: false
    t.index ["actor_id"], name: "index_payroll_submission_status_events_on_actor_id"
    t.index ["company_id"], name: "index_payroll_submission_status_events_on_company_id"
    t.index ["payroll_submission_period_id", "id"], name: "idx_payroll_submission_status_events_period"
    t.check_constraint "actor_audience::text = ANY (ARRAY['client'::character varying::text, 'staff'::character varying::text])", name: "payroll_submission_status_events_audience"
  end

  create_table "payroll_submissions", force: :cascade do |t|
    t.bigint "company_id", null: false
    t.bigint "payroll_submission_period_id", null: false
    t.integer "revision", null: false
    t.bigint "submitted_by_id"
    t.string "submitted_by_name_snapshot"
    t.datetime "submitted_at", null: false
    t.boolean "no_changes", default: false, null: false
    t.jsonb "change_rows", default: [], null: false
    t.string "changes_link_url"
    t.text "notes"
    t.string "content_fingerprint", null: false
    t.string "request_fingerprint", null: false
    t.string "idempotency_key"
    t.bigint "acknowledged_by_id"
    t.datetime "acknowledged_at"
    t.datetime "created_at", null: false
    t.datetime "updated_at", null: false
    t.string "workbook_choice"
    t.index ["acknowledged_by_id"], name: "index_payroll_submissions_on_acknowledged_by_id"
    t.index ["company_id"], name: "index_payroll_submissions_on_company_id"
    t.index ["id", "company_id"], name: "idx_payroll_submissions_tenant_key", unique: true
    t.index ["payroll_submission_period_id", "revision"], name: "idx_payroll_submissions_revision", unique: true
    t.index ["payroll_submission_period_id", "submitted_by_id", "idempotency_key"], name: "idx_payroll_submissions_retry_key", unique: true, where: "(idempotency_key IS NOT NULL)"
    t.index ["submitted_by_id"], name: "index_payroll_submissions_on_submitted_by_id"
    t.check_constraint "NOT no_changes OR jsonb_array_length(jsonb_path_query_array(change_rows, '$[*]?(@.\"skipped\" == true || exists (@.\"standing_change_id\"))'::jsonpath)) = jsonb_array_length(change_rows)", name: "payroll_submissions_no_changes_is_empty"
    t.check_constraint "jsonb_typeof(change_rows) = 'array'::text", name: "payroll_submissions_changes_array"
    t.check_constraint "revision > 0", name: "payroll_submissions_revision_positive"
    t.check_constraint "workbook_choice IS NULL OR (workbook_choice::text = ANY (ARRAY['attach'::character varying::text, 'link'::character varying::text, 'none'::character varying::text]))", name: "submission_workbook_choice"
  end

  create_table "payroll_time_allocations", force: :cascade do |t|
    t.bigint "company_id", null: false
    t.datetime "created_at", null: false
    t.bigint "daily_time_record_id", null: false
    t.bigint "employee_id", null: false
    t.decimal "holiday_hours", precision: 6, scale: 2, default: "0.0", null: false
    t.string "ledger_key", default: "authoritative", null: false
    t.decimal "overtime_hours", precision: 6, scale: 2, default: "0.0", null: false
    t.bigint "payroll_item_id", null: false
    t.decimal "pto_hours", precision: 6, scale: 2, default: "0.0", null: false
    t.decimal "regular_hours", precision: 6, scale: 2, default: "0.0", null: false
    t.decimal "scheduled_hours", precision: 6, scale: 2, default: "0.0", null: false
    t.string "source", null: false
    t.datetime "updated_at", null: false
    t.date "work_date", null: false
    t.index ["company_id"], name: "index_payroll_time_allocations_on_company_id"
    t.index ["daily_time_record_id"], name: "index_payroll_time_allocations_on_daily_time_record_id"
    t.index ["employee_id", "work_date", "ledger_key"], name: "idx_payroll_time_allocations_employee_day"
    t.index ["employee_id"], name: "index_payroll_time_allocations_on_employee_id"
    t.index ["payroll_item_id", "daily_time_record_id"], name: "idx_payroll_time_allocations_unique", unique: true
    t.index ["payroll_item_id"], name: "index_payroll_time_allocations_on_payroll_item_id"
    t.check_constraint "ledger_key::text = ANY (ARRAY['authoritative'::character varying::text, 'parallel'::character varying::text, 'test'::character varying::text, 'historical'::character varying::text])", name: "payroll_time_allocations_ledger_check"
    t.check_constraint "scheduled_hours >= 0::numeric AND regular_hours >= 0::numeric AND overtime_hours >= 0::numeric AND pto_hours >= 0::numeric AND holiday_hours >= 0::numeric", name: "payroll_time_allocations_hours_check"
    t.check_constraint "source::text = ANY (ARRAY['schedule'::character varying::text, 'import'::character varying::text, 'manual'::character varying::text, 'correction_reference'::character varying::text, 'production_backfill'::character varying::text])", name: "payroll_time_allocations_source_check"
  end

  create_table "policy_acknowledgments", force: :cascade do |t|
    t.bigint "company_id", null: false
    t.bigint "company_policy_version_id", null: false
    t.bigint "employee_id", null: false
    t.bigint "module_switch_id", null: false
    t.string "method", default: "paper_recorded", null: false
    t.date "acknowledged_on", null: false
    t.bigint "recorded_by_id", null: false
    t.string "paper_location", null: false
    t.text "note"
    t.datetime "created_at", null: false
    t.datetime "updated_at", null: false
    t.index ["company_id", "company_policy_version_id", "employee_id"], name: "idx_policy_acks_version_employee", unique: true
    t.index ["company_id", "employee_id"], name: "index_policy_acknowledgments_on_company_id_and_employee_id"
    t.index ["company_id", "module_switch_id"], name: "idx_on_company_id_module_switch_id_f64ec18c8d"
    t.index ["recorded_by_id"], name: "index_policy_acknowledgments_on_recorded_by_id"
    t.check_constraint "length(btrim(paper_location::text)) > 0", name: "policy_acknowledgments_paper_location"
    t.check_constraint "method::text = 'paper_recorded'::text", name: "policy_acknowledgments_method"
  end

  create_table "portal_document_read_receipts", force: :cascade do |t|
    t.bigint "client_document_id", null: false
    t.bigint "user_id", null: false
    t.datetime "opened_at", null: false
    t.index ["client_document_id", "user_id"], name: "idx_portal_document_reads_unique", unique: true
    t.index ["client_document_id"], name: "index_portal_document_read_receipts_on_client_document_id"
    t.index ["user_id"], name: "index_portal_document_read_receipts_on_user_id"
  end

  create_table "portal_file_requests", force: :cascade do |t|
    t.bigint "company_id", null: false
    t.bigint "client_portal_thread_id", null: false
    t.bigint "requested_by_id"
    t.string "requested_by_name_snapshot"
    t.string "title", limit: 200, null: false
    t.string "category", null: false
    t.bigint "employee_id"
    t.bigint "payroll_submission_period_id"
    t.date "due_on"
    t.string "status", default: "requested", null: false
    t.bigint "request_message_id"
    t.bigint "last_response_message_id"
    t.bigint "responded_by_id"
    t.datetime "responded_at"
    t.bigint "resolved_by_id"
    t.datetime "resolved_at"
    t.string "idempotency_key", limit: 128
    t.string "request_fingerprint", limit: 64
    t.integer "lock_version", default: 0, null: false
    t.datetime "created_at", null: false
    t.datetime "updated_at", null: false
    t.index ["client_portal_thread_id", "status"], name: "idx_portal_file_requests_thread"
    t.index ["company_id", "requested_by_id", "idempotency_key"], name: "idx_portal_file_requests_retry_key", unique: true, where: "(idempotency_key IS NOT NULL)"
    t.index ["company_id", "status", "updated_at"], name: "idx_portal_file_requests_company_status"
    t.index ["company_id"], name: "index_portal_file_requests_on_company_id"
    t.index ["employee_id"], name: "index_portal_file_requests_on_employee_id"
    t.index ["id", "company_id"], name: "idx_portal_file_requests_tenant_key", unique: true
    t.index ["payroll_submission_period_id", "status"], name: "idx_portal_file_requests_period", where: "(payroll_submission_period_id IS NOT NULL)"
    t.index ["requested_by_id"], name: "index_portal_file_requests_on_requested_by_id"
    t.index ["resolved_by_id"], name: "index_portal_file_requests_on_resolved_by_id"
    t.index ["responded_by_id"], name: "index_portal_file_requests_on_responded_by_id"
    t.check_constraint "(status::text = ANY (ARRAY['accepted'::character varying::text, 'withdrawn'::character varying::text])) = (resolved_at IS NOT NULL)", name: "portal_file_requests_resolved_state"
    t.check_constraint "status::text = ANY (ARRAY['requested'::character varying::text, 'responded'::character varying::text, 'accepted'::character varying::text, 'withdrawn'::character varying::text])", name: "portal_file_requests_status"
  end

  create_table "portal_message_attachments", force: :cascade do |t|
    t.bigint "company_id", null: false
    t.bigint "client_portal_message_id", null: false
    t.bigint "client_document_id", null: false
    t.integer "position", default: 0, null: false
    t.datetime "created_at", null: false
    t.index ["client_document_id"], name: "idx_portal_message_attachments_document"
    t.index ["client_portal_message_id", "client_document_id"], name: "idx_portal_message_attachments_once", unique: true
  end

  create_table "portal_notification_deliveries", force: :cascade do |t|
    t.bigint "portal_notification_event_id", null: false
    t.bigint "user_id"
    t.string "recipient_email"
    t.string "recipient_key", null: false
    t.bigint "company_id", null: false
    t.string "channel", default: "email", null: false
    t.string "delivery_mode", null: false
    t.string "status", default: "pending", null: false
    t.datetime "deliver_after", null: false
    t.datetime "next_attempt_at"
    t.datetime "claimed_at"
    t.integer "attempts", default: 0, null: false
    t.string "batch_key"
    t.string "skip_reason"
    t.string "last_error_class"
    t.string "provider_message_id"
    t.datetime "sent_at"
    t.datetime "completed_at"
    t.datetime "created_at", null: false
    t.datetime "updated_at", null: false
    t.string "intended_recipient_email"
    t.string "claimed_by", limit: 64
    t.text "attempted_payload"
    t.string "module_send_authorization_key"
    t.string "recipient_source"
    t.index ["batch_key"], name: "index_portal_notification_deliveries_on_batch_key"
    t.index ["company_id"], name: "index_portal_notification_deliveries_on_company_id"
    t.index ["deliver_after", "recipient_key"], name: "idx_portal_notification_deliveries_due", where: "((status)::text = 'pending'::text)"
    t.index ["module_send_authorization_key"], name: "idx_portal_notification_module_send", unique: true, where: "((module_send_authorization_key IS NOT NULL) AND ((status)::text = 'pending'::text))"
    t.index ["portal_notification_event_id", "channel", "recipient_key"], name: "idx_portal_notification_deliveries_once", unique: true
    t.index ["portal_notification_event_id"], name: "idx_portal_notification_deliveries_event"
    t.index ["user_id", "created_at"], name: "index_portal_notification_deliveries_on_user_id_and_created_at"
    t.check_constraint "recipient_source IS NULL OR (recipient_source::text = ANY (ARRAY['explicit_list'::character varying::text, 'fallback_staff'::character varying::text]))", name: "portal_notification_deliveries_recipient_source_check"
  end

  create_table "portal_notification_events", force: :cascade do |t|
    t.bigint "organization_id", null: false
    t.bigint "company_id", null: false
    t.bigint "actor_id"
    t.string "event_type", null: false
    t.string "category", null: false
    t.string "subject_type", null: false
    t.bigint "subject_id", null: false
    t.string "dedupe_key", null: false
    t.string "recipient_status", null: false
    t.jsonb "metadata", default: {}, null: false
    t.datetime "occurred_at", null: false
    t.datetime "created_at", null: false
    t.datetime "updated_at", null: false
    t.bigint "module_switch_id"
    t.index ["actor_id"], name: "index_portal_notification_events_on_actor_id"
    t.index ["company_id"], name: "index_portal_notification_events_on_company_id"
    t.index ["dedupe_key"], name: "index_portal_notification_events_on_dedupe_key", unique: true
    t.index ["module_switch_id"], name: "idx_portal_notification_events_module_switch", where: "(module_switch_id IS NOT NULL)"
    t.index ["organization_id", "recipient_status", "occurred_at"], name: "idx_portal_notification_events_recipient_warning"
    t.index ["organization_id"], name: "index_portal_notification_events_on_organization_id"
    t.index ["subject_type", "subject_id"], name: "idx_portal_notification_events_subject"
  end

  create_table "portal_notification_preferences", force: :cascade do |t|
    t.bigint "user_id", null: false
    t.string "category", null: false
    t.string "delivery_mode", null: false
    t.datetime "created_at", null: false
    t.datetime "updated_at", null: false
    t.index ["user_id", "category"], name: "index_portal_notification_preferences_on_user_id_and_category", unique: true
    t.index ["user_id"], name: "index_portal_notification_preferences_on_user_id"
  end

  create_table "portal_notification_recipients", force: :cascade do |t|
    t.bigint "company_id", null: false
    t.bigint "user_id"
    t.string "email"
    t.bigint "added_by_id"
    t.datetime "created_at", null: false
    t.datetime "updated_at", null: false
    t.string "team_role", limit: 20
    t.index ["added_by_id"], name: "index_portal_notification_recipients_on_added_by_id"
    t.index ["company_id", "email"], name: "idx_portal_notification_recipients_email", unique: true, where: "(email IS NOT NULL)"
    t.index ["company_id", "user_id"], name: "idx_portal_notification_recipients_user", unique: true, where: "(user_id IS NOT NULL)"
    t.index ["company_id"], name: "idx_portal_notification_recipients_backup", unique: true, where: "((team_role)::text = 'backup'::text)"
    t.index ["company_id"], name: "idx_portal_notification_recipients_lead", unique: true, where: "((team_role)::text = 'lead'::text)"
    t.index ["company_id"], name: "index_portal_notification_recipients_on_company_id"
    t.index ["user_id"], name: "index_portal_notification_recipients_on_user_id"
    t.check_constraint "(user_id IS NULL) <> (email IS NULL)", name: "portal_notification_recipients_one_target"
    t.check_constraint "team_role IS NULL OR (team_role::text = ANY (ARRAY['lead'::character varying::text, 'backup'::character varying::text]))", name: "portal_notification_recipients_team_role_check"
    t.check_constraint "team_role IS NULL OR user_id IS NOT NULL", name: "portal_notification_recipients_team_role_user_check"
  end

  create_table "portal_thread_read_receipts", force: :cascade do |t|
    t.bigint "client_portal_thread_id", null: false
    t.bigint "user_id", null: false
    t.bigint "last_displayed_message_id", null: false
    t.datetime "opened_at", null: false
    t.datetime "created_at", null: false
    t.datetime "updated_at", null: false
    t.index ["client_portal_thread_id", "user_id"], name: "index_portal_receipts_on_thread_user", unique: true
    t.index ["user_id"], name: "index_portal_thread_read_receipts_on_user_id"
  end

  create_table "portal_upload_cleanups", force: :cascade do |t|
    t.bigint "company_id", null: false
    t.string "file_key", null: false
    t.integer "attempts", default: 0, null: false
    t.string "last_error_class"
    t.datetime "completed_at"
    t.datetime "created_at", null: false
    t.datetime "updated_at", null: false
    t.index ["completed_at"], name: "index_portal_upload_cleanups_on_completed_at"
    t.index ["file_key"], name: "index_portal_upload_cleanups_on_file_key", unique: true
  end

  create_table "practice_client_operation_assignments", force: :cascade do |t|
    t.bigint "organization_id", null: false
    t.bigint "tax_client_id", null: false
    t.bigint "practice_operation_template_id", null: false
    t.string "cadence_type"
    t.integer "cadence_interval"
    t.date "cadence_anchor"
    t.bigint "excluded_template_task_ids", default: [], null: false, array: true
    t.date "active_from"
    t.date "active_until"
    t.boolean "is_active", default: true, null: false
    t.boolean "auto_generate", default: true, null: false
    t.bigint "created_by_id"
    t.boolean "legacy_readonly", default: false, null: false
    t.string "legacy_source_id"
    t.datetime "created_at", null: false
    t.datetime "updated_at", null: false
    t.index ["id", "organization_id"], name: "idx_practice_client_operation_assignments_tenant_key", unique: true
    t.index ["organization_id", "is_active", "auto_generate"], name: "idx_practice_client_operation_assignments_auto"
    t.index ["organization_id", "legacy_source_id"], name: "idx_practice_client_operation_assignments_legacy_source", unique: true, where: "(legacy_source_id IS NOT NULL)"
    t.index ["organization_id", "tax_client_id", "practice_operation_template_id"], name: "idx_practice_client_operation_assignments_unique", unique: true
    t.index ["practice_operation_template_id", "organization_id"], name: "idx_practice_client_operation_assignments_template"
    t.index ["tax_client_id", "organization_id"], name: "idx_practice_client_operation_assignments_client"
    t.check_constraint "NOT legacy_readonly OR NOT is_active AND NOT auto_generate", name: "practice_client_operation_assignments_legacy_inactive"
    t.check_constraint "active_from IS NULL OR active_until IS NULL OR active_until >= active_from", name: "practice_client_operation_assignments_window_check"
    t.check_constraint "cadence_interval IS NULL OR cadence_interval >= 1 AND cadence_interval <= 366", name: "practice_client_operation_assignments_interval_check"
    t.check_constraint "cadence_type IS NULL OR (cadence_type::text = ANY (ARRAY['weekly'::character varying::text, 'biweekly'::character varying::text, 'monthly'::character varying::text, 'quarterly'::character varying::text, 'annually'::character varying::text, 'custom'::character varying::text]))", name: "practice_client_operation_assignments_cadence_check"
    t.check_constraint "cadence_type::text IS DISTINCT FROM 'custom'::text OR cadence_interval IS NOT NULL", name: "practice_client_operation_assignments_custom_interval"
    t.check_constraint "cardinality(excluded_template_task_ids) <= 200", name: "practice_client_operation_assignments_excluded_check"
    t.check_constraint "legacy_source_id IS NULL OR char_length(btrim(legacy_source_id::text)) >= 1 AND char_length(btrim(legacy_source_id::text)) <= 200", name: "practice_client_operation_assignments_legacy_source_id_check"
  end

  create_table "practice_daily_tasks", force: :cascade do |t|
    t.bigint "organization_id", null: false
    t.date "task_date", null: false
    t.string "title", null: false
    t.text "description"
    t.string "priority", default: "normal", null: false
    t.string "status", default: "not_started", null: false
    t.integer "position", default: 0, null: false
    t.date "due_on"
    t.bigint "assigned_to_id"
    t.bigint "created_by_id"
    t.timestamptz "completed_at"
    t.bigint "completed_by_id"
    t.bigint "tax_client_id"
    t.bigint "practice_service_type_id"
    t.bigint "tax_return_id"
    t.bigint "copied_from_id"
    t.string "legacy_source_id"
    t.datetime "created_at", null: false
    t.datetime "updated_at", null: false
    t.index ["completed_by_id", "organization_id"], name: "idx_practice_daily_tasks_completed_by", where: "(completed_by_id IS NOT NULL)"
    t.index ["created_by_id", "organization_id"], name: "idx_practice_daily_tasks_creator", where: "(created_by_id IS NOT NULL)"
    t.index ["id", "organization_id"], name: "idx_practice_daily_tasks_tenant_key", unique: true
    t.index ["organization_id", "assigned_to_id", "task_date"], name: "idx_practice_daily_tasks_assignee"
    t.index ["organization_id", "copied_from_id", "task_date"], name: "idx_practice_daily_tasks_copy_once", unique: true, where: "(copied_from_id IS NOT NULL)"
    t.index ["organization_id", "legacy_source_id"], name: "idx_practice_daily_tasks_legacy_source", unique: true, where: "(legacy_source_id IS NOT NULL)"
    t.index ["organization_id", "status", "due_on"], name: "idx_practice_daily_tasks_status_due"
    t.index ["organization_id", "task_date", "position"], name: "idx_practice_daily_tasks_board"
    t.index ["practice_service_type_id", "organization_id"], name: "idx_practice_daily_tasks_service_type", where: "(practice_service_type_id IS NOT NULL)"
    t.index ["tax_client_id", "organization_id"], name: "idx_practice_daily_tasks_client", where: "(tax_client_id IS NOT NULL)"
    t.index ["tax_return_id", "organization_id"], name: "idx_practice_daily_tasks_return", where: "(tax_return_id IS NOT NULL)"
    t.check_constraint "(status::text = ANY (ARRAY['completed'::character varying::text, 'filed_with_drt'::character varying::text, 'filed_with_irs'::character varying::text])) = (completed_at IS NOT NULL)", name: "practice_daily_tasks_completed_check"
    t.check_constraint "\"position\" >= 0 AND \"position\" <= 100000", name: "practice_daily_tasks_position_check"
    t.check_constraint "char_length(btrim(title::text)) >= 1 AND char_length(btrim(title::text)) <= 300", name: "practice_daily_tasks_title_check"
    t.check_constraint "completed_by_id IS NULL OR completed_at IS NOT NULL", name: "practice_daily_tasks_completed_by_check"
    t.check_constraint "copied_from_id IS NULL OR copied_from_id <> id", name: "practice_daily_tasks_copied_not_self"
    t.check_constraint "description IS NULL OR char_length(description) <= 5000", name: "practice_daily_tasks_description_check"
    t.check_constraint "due_on IS NULL OR due_on >= '2000-01-01'::date AND due_on <= '2100-12-31'::date", name: "practice_daily_tasks_due_on_check"
    t.check_constraint "legacy_source_id IS NULL OR char_length(btrim(legacy_source_id::text)) >= 1 AND char_length(btrim(legacy_source_id::text)) <= 200", name: "practice_daily_tasks_legacy_source_id_check"
    t.check_constraint "priority::text = ANY (ARRAY['low'::character varying::text, 'normal'::character varying::text, 'high'::character varying::text, 'urgent'::character varying::text])", name: "practice_daily_tasks_priority_check"
    t.check_constraint "status::text = ANY (ARRAY['not_started'::character varying::text, 'in_progress'::character varying::text, 'in_review'::character varying::text, 'pending_info'::character varying::text, 'ready_to_file'::character varying::text, 'ready_for_signature'::character varying::text, 'filed_with_drt'::character varying::text, 'filed_with_irs'::character varying::text, 'completed'::character varying::text, 'other'::character varying::text])", name: "practice_daily_tasks_status_check"
    t.check_constraint "task_date >= '2000-01-01'::date AND task_date <= '2100-12-31'::date", name: "practice_daily_tasks_task_date_check"
  end

  create_table "practice_operation_cycles", force: :cascade do |t|
    t.bigint "organization_id", null: false
    t.bigint "tax_client_id", null: false
    t.bigint "practice_operation_template_id", null: false
    t.bigint "practice_client_operation_assignment_id"
    t.string "category", null: false
    t.string "cycle_label", null: false
    t.date "period_start", null: false
    t.date "period_end", null: false
    t.string "period_key", null: false
    t.date "due_on"
    t.string "status", default: "active", null: false
    t.string "generation_mode", default: "manual", null: false
    t.timestamptz "generated_at"
    t.bigint "generated_by_id"
    t.boolean "legacy_readonly", default: false, null: false
    t.string "legacy_source_id"
    t.datetime "created_at", null: false
    t.datetime "updated_at", null: false
    t.index ["id", "organization_id"], name: "idx_practice_operation_cycles_tenant_key", unique: true
    t.index ["organization_id", "legacy_source_id"], name: "idx_practice_operation_cycles_legacy_source", unique: true, where: "(legacy_source_id IS NOT NULL)"
    t.index ["organization_id", "status", "category", "due_on"], name: "idx_practice_operation_cycles_board"
    t.index ["organization_id", "tax_client_id", "practice_operation_template_id", "period_key"], name: "idx_practice_operation_cycles_unique_period", unique: true
    t.index ["practice_client_operation_assignment_id", "organization_id"], name: "idx_practice_operation_cycles_assignment", where: "(practice_client_operation_assignment_id IS NOT NULL)"
    t.index ["practice_operation_template_id", "organization_id"], name: "idx_practice_operation_cycles_template"
    t.index ["tax_client_id", "organization_id", "period_start"], name: "idx_practice_operation_cycles_client"
    t.check_constraint "category::text <> 'payroll'::text OR legacy_readonly", name: "practice_operation_cycles_payroll_legacy_only"
    t.check_constraint "category::text = ANY (ARRAY['payroll'::character varying::text, 'bookkeeping'::character varying::text, 'compliance'::character varying::text, 'general'::character varying::text, 'custom'::character varying::text])", name: "practice_operation_cycles_category_check"
    t.check_constraint "char_length(btrim(cycle_label::text)) >= 1 AND char_length(btrim(cycle_label::text)) <= 300", name: "practice_operation_cycles_label_check"
    t.check_constraint "generation_mode::text <> 'legacy_import'::text OR legacy_readonly OR legacy_source_id IS NOT NULL", name: "practice_operation_cycles_legacy_mode"
    t.check_constraint "generation_mode::text = ANY (ARRAY['auto'::character varying::text, 'manual'::character varying::text, 'legacy_import'::character varying::text])", name: "practice_operation_cycles_mode_check"
    t.check_constraint "legacy_source_id IS NULL OR char_length(btrim(legacy_source_id::text)) >= 1 AND char_length(btrim(legacy_source_id::text)) <= 200", name: "practice_operation_cycles_legacy_source_id_check"
    t.check_constraint "period_end >= period_start", name: "practice_operation_cycles_period_check"
    t.check_constraint "period_key::text ~ '^[0-9]{4}-[0-9]{2}-[0-9]{2}[.][.][0-9]{4}-[0-9]{2}-[0-9]{2}$'::text", name: "practice_operation_cycles_period_key_check"
    t.check_constraint "status::text = ANY (ARRAY['active'::character varying::text, 'completed'::character varying::text, 'cancelled'::character varying::text])", name: "practice_operation_cycles_status_check"
  end

  create_table "practice_operation_tasks", force: :cascade do |t|
    t.bigint "organization_id", null: false
    t.bigint "practice_operation_cycle_id", null: false
    t.bigint "practice_operation_template_task_id"
    t.string "title", null: false
    t.text "description"
    t.integer "position", default: 0, null: false
    t.bigint "dependency_task_ids", default: [], null: false, array: true
    t.date "due_on"
    t.bigint "assigned_to_id"
    t.string "status", default: "not_started", null: false
    t.timestamptz "started_at"
    t.timestamptz "completed_at"
    t.bigint "completed_by_id"
    t.boolean "evidence_required", default: false, null: false
    t.text "evidence_note"
    t.string "proof_url"
    t.text "notes"
    t.bigint "linked_time_entry_id"
    t.bigint "legacy_time_entry_id"
    t.boolean "legacy_readonly", default: false, null: false
    t.string "legacy_source_id"
    t.datetime "created_at", null: false
    t.datetime "updated_at", null: false
    t.index ["completed_by_id", "organization_id"], name: "idx_practice_operation_tasks_completed_by", where: "(completed_by_id IS NOT NULL)"
    t.index ["id", "organization_id"], name: "idx_practice_operation_tasks_tenant_key", unique: true
    t.index ["organization_id", "assigned_to_id", "status"], name: "idx_practice_operation_tasks_assignee"
    t.index ["organization_id", "legacy_source_id"], name: "idx_practice_operation_tasks_legacy_source", unique: true, where: "(legacy_source_id IS NOT NULL)"
    t.index ["organization_id", "legacy_time_entry_id"], name: "idx_practice_operation_tasks_legacy_time_entry", where: "(legacy_time_entry_id IS NOT NULL)"
    t.index ["organization_id", "linked_time_entry_id"], name: "idx_practice_operation_tasks_time_entry", unique: true, where: "(linked_time_entry_id IS NOT NULL)"
    t.index ["practice_operation_cycle_id", "organization_id", "position"], name: "idx_practice_operation_tasks_cycle_order"
    t.index ["practice_operation_template_task_id", "organization_id"], name: "idx_practice_operation_tasks_template_task", where: "(practice_operation_template_task_id IS NOT NULL)"
    t.check_constraint "(status::text = 'done'::text) = (completed_at IS NOT NULL)", name: "practice_operation_tasks_completed_check"
    t.check_constraint "\"position\" >= 0 AND \"position\" <= 10000", name: "practice_operation_tasks_position_check"
    t.check_constraint "char_length(btrim(title::text)) >= 1 AND char_length(btrim(title::text)) <= 200", name: "practice_operation_tasks_title_check"
    t.check_constraint "completed_by_id IS NULL OR status::text = 'done'::text", name: "practice_operation_tasks_completed_by_check"
    t.check_constraint "description IS NULL OR char_length(description) <= 2000", name: "practice_operation_tasks_description_check"
    t.check_constraint "evidence_note IS NULL OR char_length(evidence_note) <= 5000", name: "practice_operation_tasks_evidence_note_check"
    t.check_constraint "legacy_readonly OR NOT evidence_required OR status::text <> 'done'::text OR COALESCE(char_length(btrim(evidence_note)), 0) >= 1 OR proof_url IS NOT NULL", name: "practice_operation_tasks_evidence_required"
    t.check_constraint "legacy_source_id IS NULL OR char_length(btrim(legacy_source_id::text)) >= 1 AND char_length(btrim(legacy_source_id::text)) <= 200", name: "practice_operation_tasks_legacy_source_id_check"
    t.check_constraint "legacy_time_entry_id IS NULL OR legacy_time_entry_id > 0", name: "practice_operation_tasks_legacy_time_entry_check"
    t.check_constraint "linked_time_entry_id IS NULL OR linked_time_entry_id > 0", name: "practice_operation_tasks_time_entry_check"
    t.check_constraint "notes IS NULL OR char_length(notes) <= 10000", name: "practice_operation_tasks_notes_check"
    t.check_constraint "proof_url IS NULL OR char_length(proof_url::text) <= 2000 AND proof_url::text ~ '^https://[^[:space:]]+$'::text", name: "practice_operation_tasks_proof_url_check"
    t.check_constraint "status::text = ANY (ARRAY['not_started'::character varying::text, 'in_progress'::character varying::text, 'blocked'::character varying::text, 'done'::character varying::text])", name: "practice_operation_tasks_status_check"
  end

  create_table "practice_operation_template_tasks", force: :cascade do |t|
    t.bigint "organization_id", null: false
    t.bigint "practice_operation_template_id", null: false
    t.string "title", null: false
    t.text "description"
    t.integer "position", default: 0, null: false
    t.bigint "dependency_template_task_ids", default: [], null: false, array: true
    t.integer "due_offset_value"
    t.string "due_offset_unit"
    t.string "due_offset_from"
    t.bigint "default_assignee_id"
    t.boolean "evidence_required", default: false, null: false
    t.boolean "is_active", default: true, null: false
    t.boolean "legacy_readonly", default: false, null: false
    t.string "legacy_source_id"
    t.datetime "created_at", null: false
    t.datetime "updated_at", null: false
    t.index "practice_operation_template_id, organization_id, lower((title)::text)", name: "idx_practice_operation_template_tasks_template_title", unique: true
    t.index ["default_assignee_id", "organization_id"], name: "idx_practice_operation_template_tasks_assignee", where: "(default_assignee_id IS NOT NULL)"
    t.index ["id", "organization_id"], name: "idx_practice_operation_template_tasks_tenant_key", unique: true
    t.index ["organization_id", "legacy_source_id"], name: "idx_practice_operation_template_tasks_legacy_source", unique: true, where: "(legacy_source_id IS NOT NULL)"
    t.index ["organization_id", "practice_operation_template_id", "position"], name: "idx_practice_operation_template_tasks_order"
    t.check_constraint "\"position\" >= 0 AND \"position\" <= 10000", name: "practice_operation_template_tasks_position_check"
    t.check_constraint "char_length(btrim(title::text)) >= 1 AND char_length(btrim(title::text)) <= 200", name: "practice_operation_template_tasks_title_check"
    t.check_constraint "description IS NULL OR char_length(description) <= 2000", name: "practice_operation_template_tasks_description_check"
    t.check_constraint "due_offset_from IS NULL OR (due_offset_from::text = ANY (ARRAY['period_start'::character varying::text, 'period_end'::character varying::text]))", name: "practice_operation_template_tasks_offset_from_check"
    t.check_constraint "due_offset_unit IS NULL OR (due_offset_unit::text = ANY (ARRAY['days'::character varying::text, 'business_days'::character varying::text]))", name: "practice_operation_template_tasks_offset_unit_check"
    t.check_constraint "due_offset_value IS NULL AND due_offset_unit IS NULL AND due_offset_from IS NULL OR due_offset_value IS NOT NULL AND due_offset_unit IS NOT NULL AND due_offset_from IS NOT NULL", name: "practice_operation_template_tasks_offset_together"
    t.check_constraint "due_offset_value IS NULL OR due_offset_value >= '-366'::integer AND due_offset_value <= 366", name: "practice_operation_template_tasks_offset_value_check"
    t.check_constraint "legacy_source_id IS NULL OR char_length(btrim(legacy_source_id::text)) >= 1 AND char_length(btrim(legacy_source_id::text)) <= 200", name: "practice_operation_template_tasks_legacy_source_id_check"
  end

  create_table "practice_operation_templates", force: :cascade do |t|
    t.bigint "organization_id", null: false
    t.string "name", null: false
    t.text "description"
    t.string "category", default: "general", null: false
    t.string "recurrence_type", default: "monthly", null: false
    t.integer "recurrence_interval"
    t.boolean "auto_generate", default: true, null: false
    t.boolean "is_active", default: true, null: false
    t.bigint "created_by_id"
    t.boolean "legacy_readonly", default: false, null: false
    t.string "legacy_source_id"
    t.datetime "created_at", null: false
    t.datetime "updated_at", null: false
    t.index "organization_id, lower((name)::text)", name: "idx_practice_operation_templates_org_name", unique: true
    t.index ["id", "organization_id"], name: "idx_practice_operation_templates_tenant_key", unique: true
    t.index ["organization_id", "category", "is_active"], name: "idx_practice_operation_templates_org_category"
    t.index ["organization_id", "legacy_source_id"], name: "idx_practice_operation_templates_legacy_source", unique: true, where: "(legacy_source_id IS NOT NULL)"
    t.check_constraint "NOT legacy_readonly OR NOT is_active AND NOT auto_generate", name: "practice_operation_templates_legacy_inactive"
    t.check_constraint "category::text <> 'payroll'::text OR legacy_readonly", name: "practice_operation_templates_payroll_legacy_only"
    t.check_constraint "category::text = ANY (ARRAY['payroll'::character varying::text, 'bookkeeping'::character varying::text, 'compliance'::character varying::text, 'general'::character varying::text, 'custom'::character varying::text])", name: "practice_operation_templates_category_check"
    t.check_constraint "char_length(btrim(name::text)) >= 1 AND char_length(btrim(name::text)) <= 120", name: "practice_operation_templates_name_check"
    t.check_constraint "description IS NULL OR char_length(description) <= 2000", name: "practice_operation_templates_description_check"
    t.check_constraint "legacy_source_id IS NULL OR char_length(btrim(legacy_source_id::text)) >= 1 AND char_length(btrim(legacy_source_id::text)) <= 200", name: "practice_operation_templates_legacy_source_id_check"
    t.check_constraint "recurrence_interval IS NULL OR recurrence_interval >= 1 AND recurrence_interval <= 366", name: "practice_operation_templates_interval_check"
    t.check_constraint "recurrence_type::text <> 'custom'::text OR recurrence_interval IS NOT NULL", name: "practice_operation_templates_custom_interval"
    t.check_constraint "recurrence_type::text = ANY (ARRAY['weekly'::character varying::text, 'biweekly'::character varying::text, 'monthly'::character varying::text, 'quarterly'::character varying::text, 'annually'::character varying::text, 'custom'::character varying::text])", name: "practice_operation_templates_recurrence_check"
  end

  create_table "practice_service_tasks", force: :cascade do |t|
    t.bigint "organization_id", null: false
    t.bigint "practice_service_type_id", null: false
    t.string "name", null: false
    t.text "description"
    t.integer "position", default: 0, null: false
    t.boolean "is_active", default: true, null: false
    t.datetime "created_at", null: false
    t.datetime "updated_at", null: false
    t.index "practice_service_type_id, lower(btrim((name)::text))", name: "idx_practice_service_tasks_type_name", unique: true
    t.index ["id", "organization_id"], name: "idx_practice_service_tasks_tenant_key", unique: true
    t.index ["organization_id", "practice_service_type_id", "position"], name: "idx_practice_service_tasks_org_type"
    t.check_constraint "\"position\" >= 0 AND \"position\" <= 10000", name: "practice_service_tasks_position_check"
    t.check_constraint "char_length(btrim(name::text)) >= 1 AND char_length(btrim(name::text)) <= 120", name: "practice_service_tasks_name_check"
    t.check_constraint "description IS NULL OR char_length(description) <= 2000", name: "practice_service_tasks_description_check"
  end

  create_table "practice_service_types", force: :cascade do |t|
    t.bigint "organization_id", null: false
    t.string "name", null: false
    t.text "description"
    t.string "color"
    t.integer "position", default: 0, null: false
    t.boolean "is_active", default: true, null: false
    t.datetime "created_at", null: false
    t.datetime "updated_at", null: false
    t.index "organization_id, lower(btrim((name)::text))", name: "idx_practice_service_types_org_name", unique: true
    t.index ["id", "organization_id"], name: "idx_practice_service_types_tenant_key", unique: true
    t.index ["organization_id", "is_active", "position"], name: "idx_practice_service_types_org_active"
    t.check_constraint "\"position\" >= 0 AND \"position\" <= 10000", name: "practice_service_types_position_check"
    t.check_constraint "char_length(btrim(name::text)) >= 1 AND char_length(btrim(name::text)) <= 120", name: "practice_service_types_name_check"
    t.check_constraint "color IS NULL OR color::text ~ '^#[0-9A-Fa-f]{6}$'::text", name: "practice_service_types_color_check"
    t.check_constraint "description IS NULL OR char_length(description) <= 2000", name: "practice_service_types_description_check"
  end

  create_table "printer_profiles", force: :cascade do |t|
    t.datetime "archived_at"
    t.jsonb "check_layout_config", default: {}, null: false
    t.decimal "check_offset_x", precision: 5, scale: 3, default: "0.0", null: false
    t.decimal "check_offset_y", precision: 5, scale: 3, default: "0.0", null: false
    t.string "check_stock_type", default: "top_check", null: false
    t.datetime "created_at", null: false
    t.bigint "created_by_id"
    t.text "description"
    t.boolean "is_default", default: false, null: false
    t.integer "lock_version", default: 0, null: false
    t.string "name", null: false
    t.text "notes"
    t.bigint "organization_id", null: false
    t.integer "revision_number", default: 1, null: false
    t.bigint "source_profile_id"
    t.datetime "updated_at", null: false
    t.bigint "updated_by_id"
    t.index ["created_by_id"], name: "index_printer_profiles_on_created_by_id"
    t.index ["id", "organization_id", "check_stock_type"], name: "idx_printer_profiles_identity_scope", unique: true
    t.index ["organization_id", "name"], name: "index_printer_profiles_on_organization_id_and_name", unique: true, where: "(archived_at IS NULL)"
    t.index ["organization_id"], name: "index_printer_profiles_on_organization_id"
    t.index ["organization_id"], name: "index_printer_profiles_one_default_per_organization", unique: true, where: "(is_default = true)"
    t.index ["source_profile_id", "revision_number"], name: "idx_printer_profiles_unique_source_revision", unique: true, where: "(source_profile_id IS NOT NULL)"
    t.index ["source_profile_id"], name: "index_printer_profiles_on_source_profile_id"
    t.index ["updated_by_id"], name: "index_printer_profiles_on_updated_by_id"
    t.check_constraint "revision_number >= 1", name: "printer_profiles_revision_number_positive"
  end

  create_table "prior_provider_history_drafts", force: :cascade do |t|
    t.bigint "company_id", null: false
    t.datetime "created_at", null: false
    t.integer "lock_version", default: 0, null: false
    t.jsonb "payload", default: {}, null: false
    t.integer "step", default: 0, null: false
    t.datetime "updated_at", null: false
    t.bigint "updated_by_id", null: false
    t.integer "tax_year", null: false
    t.index ["company_id", "tax_year"], name: "idx_prior_provider_history_drafts_company_tax_year", unique: true
    t.index ["updated_by_id"], name: "index_prior_provider_history_drafts_on_updated_by_id"
    t.check_constraint "step >= 0 AND step <= 3", name: "prior_provider_draft_step"
    t.check_constraint "tax_year >= 2000 AND tax_year <= 2200", name: "prior_provider_draft_tax_year"
  end

  create_table "prior_provider_history_onboardings", force: :cascade do |t|
    t.datetime "activated_at"
    t.bigint "activated_by_id"
    t.bigint "company_id", null: false
    t.datetime "created_at", null: false
    t.bigint "created_by_id", null: false
    t.jsonb "evidence", default: {}, null: false
    t.jsonb "filing_after", default: [], null: false
    t.jsonb "filing_before", default: [], null: false
    t.bigint "historical_import_batch_id", null: false
    t.string "idempotency_key", null: false
    t.string "preview_digest", null: false
    t.text "reversal_reason"
    t.datetime "reversed_at"
    t.bigint "reversed_by_id"
    t.string "status", default: "converted", null: false
    t.date "takeover_on", null: false
    t.integer "tax_year", null: false
    t.datetime "updated_at", null: false
    t.boolean "requires_admin_activation", default: false, null: false
    t.string "takeover_quarter_filing_party"
    t.string "takeover_quarter_deposit_custody"
    t.text "takeover_quarter_receipt_notes"
    t.datetime "takeover_quarter_confirmed_at"
    t.bigint "takeover_quarter_confirmed_by_id"
    t.index ["activated_by_id"], name: "index_prior_provider_history_onboardings_on_activated_by_id"
    t.index ["company_id", "idempotency_key"], name: "idx_prior_provider_idempotency", unique: true
    t.index ["company_id", "tax_year"], name: "idx_prior_provider_one_active_year", unique: true, where: "((status)::text <> 'reversed'::text)"
    t.index ["company_id"], name: "index_prior_provider_history_onboardings_on_company_id"
    t.index ["created_by_id"], name: "index_prior_provider_history_onboardings_on_created_by_id"
    t.index ["historical_import_batch_id"], name: "idx_prior_provider_batch", unique: true
    t.index ["id", "company_id"], name: "idx_prior_provider_tenant_key", unique: true
    t.index ["reversed_by_id"], name: "index_prior_provider_history_onboardings_on_reversed_by_id"
    t.index ["takeover_quarter_confirmed_by_id"], name: "idx_prior_provider_quarter_confirmed_by"
    t.check_constraint "status::text = ANY (ARRAY['converted'::character varying::text, 'active'::character varying::text, 'reversed'::character varying::text])", name: "prior_provider_status"
    t.check_constraint "takeover_quarter_filing_party IS NULL AND takeover_quarter_deposit_custody IS NULL AND takeover_quarter_receipt_notes IS NULL AND takeover_quarter_confirmed_at IS NULL AND takeover_quarter_confirmed_by_id IS NULL OR takeover_quarter_filing_party IS NOT NULL AND (takeover_quarter_filing_party::text = ANY (ARRAY['external_provider'::character varying::text, 'cornerstone'::character varying::text])) AND takeover_quarter_deposit_custody IS NOT NULL AND (takeover_quarter_deposit_custody::text = ANY (ARRAY['prior_provider'::character varying::text, 'client'::character varying::text])) AND takeover_quarter_receipt_notes IS NOT NULL AND char_length(btrim(takeover_quarter_receipt_notes)) >= 1 AND char_length(btrim(takeover_quarter_receipt_notes)) <= 2000 AND takeover_quarter_confirmed_at IS NOT NULL AND takeover_quarter_confirmed_by_id IS NOT NULL", name: "prior_provider_takeover_quarter_confirmation"
    t.check_constraint "tax_year >= 2000 AND tax_year <= 2200 AND EXTRACT(year FROM takeover_on) = tax_year::numeric", name: "prior_provider_year"
  end

  create_table "punch_entries", force: :cascade do |t|
    t.integer "card_day"
    t.time "clock_in"
    t.time "clock_out"
    t.float "confidence"
    t.datetime "created_at", null: false
    t.date "date"
    t.string "day_of_week", limit: 3
    t.float "hours_worked"
    t.time "in3"
    t.time "lunch_in"
    t.time "lunch_out"
    t.boolean "manually_edited", default: false
    t.text "notes"
    t.time "out3"
    t.integer "review_state", default: 0, null: false
    t.datetime "reviewed_at"
    t.string "reviewed_by_name"
    t.bigint "timecard_id", null: false
    t.datetime "updated_at", null: false
    t.bigint "company_id", null: false
    t.index ["company_id", "timecard_id"], name: "index_punch_entries_on_company_id_and_timecard_id"
    t.index ["timecard_id"], name: "index_punch_entries_on_timecard_id"
  end

  create_table "quarterly_compliance_packets", force: :cascade do |t|
    t.bigint "assigned_to_id"
    t.bigint "company_id", null: false
    t.datetime "created_at", null: false
    t.date "internal_target_date", null: false
    t.jsonb "metadata", default: {}, null: false
    t.text "notes"
    t.date "official_due_date", null: false
    t.integer "quarter", null: false
    t.datetime "reviewed_at"
    t.bigint "reviewed_by_id"
    t.string "status", default: "not_started", null: false
    t.datetime "updated_at", null: false
    t.integer "year", null: false
    t.index ["assigned_to_id"], name: "index_quarterly_compliance_packets_on_assigned_to_id"
    t.index ["company_id", "year", "quarter"], name: "idx_qc_packets_company_year_quarter", unique: true
    t.index ["company_id"], name: "index_quarterly_compliance_packets_on_company_id"
    t.index ["reviewed_by_id"], name: "index_quarterly_compliance_packets_on_reviewed_by_id"
    t.check_constraint "quarter >= 1 AND quarter <= 4", name: "qc_packets_quarter_check"
  end

  create_table "quarterly_compliance_tasks", force: :cascade do |t|
    t.bigint "assigned_to_id"
    t.datetime "created_at", null: false
    t.jsonb "data", default: {}, null: false
    t.date "due_date"
    t.datetime "filed_at"
    t.string "filing_confirmation_number"
    t.date "internal_target_date"
    t.text "notes"
    t.datetime "paid_at"
    t.decimal "payment_amount", precision: 12, scale: 2
    t.string "payment_confirmation_number"
    t.boolean "proof_attached", default: false, null: false
    t.bigint "quarterly_compliance_packet_id", null: false
    t.datetime "reviewed_at"
    t.bigint "reviewed_by_id"
    t.string "status", default: "not_started", null: false
    t.string "task_type", null: false
    t.datetime "updated_at", null: false
    t.index ["assigned_to_id"], name: "index_quarterly_compliance_tasks_on_assigned_to_id"
    t.index ["quarterly_compliance_packet_id", "task_type"], name: "idx_qc_tasks_packet_type", unique: true
    t.index ["quarterly_compliance_packet_id"], name: "idx_qc_tasks_packet"
    t.index ["reviewed_by_id"], name: "index_quarterly_compliance_tasks_on_reviewed_by_id"
  end

  create_table "release_note_reads", force: :cascade do |t|
    t.bigint "organization_id", null: false
    t.bigint "user_id", null: false
    t.bigint "release_note_id", null: false
    t.datetime "read_at"
    t.datetime "dismissed_at"
    t.datetime "created_at", null: false
    t.datetime "updated_at", null: false
    t.index ["organization_id", "user_id"], name: "idx_release_note_reads_org_user"
    t.index ["release_note_id"], name: "index_release_note_reads_on_release_note_id"
    t.index ["user_id", "release_note_id"], name: "idx_release_note_reads_user_note", unique: true
    t.check_constraint "read_at IS NOT NULL OR dismissed_at IS NOT NULL", name: "release_note_reads_state_present_check"
  end

  create_table "release_note_screenshot_cleanups", force: :cascade do |t|
    t.bigint "organization_id", null: false
    t.string "storage_key", limit: 500, null: false
    t.integer "attempts", default: 0, null: false
    t.string "last_error_class", limit: 255
    t.datetime "completed_at"
    t.datetime "created_at", null: false
    t.datetime "updated_at", null: false
    t.index ["completed_at"], name: "idx_rn_screenshot_cleanups_completed_at"
    t.index ["organization_id", "completed_at"], name: "idx_rn_screenshot_cleanups_org_completed"
    t.index ["storage_key"], name: "idx_rn_screenshot_cleanups_storage_key", unique: true
    t.check_constraint "attempts >= 0", name: "release_note_screenshot_cleanups_attempts_check"
    t.check_constraint "char_length(btrim(storage_key::text)) >= 1", name: "release_note_screenshot_cleanups_storage_key_check"
  end

  create_table "release_note_screenshots", force: :cascade do |t|
    t.bigint "organization_id", null: false
    t.bigint "release_note_id", null: false
    t.bigint "uploaded_by_id"
    t.string "caption", limit: 300, null: false
    t.integer "position", default: 0, null: false
    t.string "storage_key", limit: 500, null: false
    t.string "content_type", limit: 100, null: false
    t.integer "byte_size", null: false
    t.string "sha256", limit: 64, null: false
    t.string "original_filename", limit: 255, null: false
    t.integer "width"
    t.integer "height"
    t.datetime "created_at", null: false
    t.datetime "updated_at", null: false
    t.index ["organization_id", "release_note_id"], name: "idx_release_note_screenshots_org_note"
    t.index ["release_note_id", "position", "id"], name: "idx_release_note_screenshots_note_order"
    t.index ["storage_key"], name: "idx_release_note_screenshots_storage_key", unique: true
    t.check_constraint "\"position\" >= 0", name: "release_note_screenshots_position_check"
    t.check_constraint "byte_size > 0 AND byte_size <= 5242880", name: "release_note_screenshots_byte_size_check"
    t.check_constraint "char_length(btrim(caption::text)) >= 1 AND char_length(btrim(caption::text)) <= 300", name: "release_note_screenshots_caption_check"
    t.check_constraint "char_length(btrim(original_filename::text)) >= 1 AND char_length(btrim(original_filename::text)) <= 255", name: "release_note_screenshots_filename_check"
    t.check_constraint "char_length(btrim(storage_key::text)) >= 1", name: "release_note_screenshots_storage_key_check"
    t.check_constraint "content_type::text = ANY (ARRAY['image/png'::character varying::text, 'image/jpeg'::character varying::text, 'image/webp'::character varying::text])", name: "release_note_screenshots_content_type_check"
    t.check_constraint "sha256::text ~ '^[0-9a-f]{64}$'::text", name: "release_note_screenshots_sha256_check"
  end

  create_table "release_notes", force: :cascade do |t|
    t.bigint "organization_id", null: false
    t.string "title", limit: 200, null: false
    t.text "what_changed", null: false
    t.text "why", null: false
    t.string "where_label", limit: 120
    t.string "where_path", limit: 300
    t.string "who_it_affects", limit: 200
    t.string "audience", null: false
    t.string "category", default: "new", null: false
    t.date "released_on", null: false
    t.string "status", default: "draft", null: false
    t.datetime "published_at"
    t.bigint "approved_by_id"
    t.datetime "approved_at"
    t.bigint "created_by_id"
    t.bigint "updated_by_id"
    t.bigint "published_by_id"
    t.string "module_switch_key", limit: 120
    t.string "platform_module_key", limit: 120
    t.string "required_capability", limit: 120
    t.boolean "major", default: false, null: false
    t.jsonb "screenshots", default: [], null: false
    t.datetime "created_at", null: false
    t.datetime "updated_at", null: false
    t.string "external_key", limit: 120
    t.integer "lock_version", default: 0, null: false
    t.datetime "archived_at"
    t.index ["approved_by_id"], name: "idx_release_notes_approved_by", where: "(approved_by_id IS NOT NULL)"
    t.index ["created_by_id"], name: "idx_release_notes_created_by", where: "(created_by_id IS NOT NULL)"
    t.index ["organization_id", "archived_at"], name: "idx_release_notes_org_active", where: "(archived_at IS NULL)"
    t.index ["organization_id", "audience", "status", "released_on", "published_at"], name: "idx_release_notes_org_audience_feed"
    t.index ["organization_id", "external_key"], name: "idx_release_notes_org_external_key", unique: true, where: "(external_key IS NOT NULL)"
    t.index ["organization_id", "id"], name: "idx_release_notes_org_id_id", unique: true
    t.check_constraint "NOT (audience::text = 'client_portal'::text AND status::text = 'published'::text) OR approved_at IS NOT NULL AND approved_by_id IS NOT NULL", name: "release_notes_client_portal_approval_check"
    t.check_constraint "approved_at IS NULL AND approved_by_id IS NULL OR approved_at IS NOT NULL AND approved_by_id IS NOT NULL", name: "release_notes_approval_pair_check"
    t.check_constraint "archived_at IS NULL OR status::text = 'draft'::text AND published_at IS NULL AND approved_at IS NULL AND approved_by_id IS NULL", name: "release_notes_archived_draft_check"
    t.check_constraint "audience::text = ANY (ARRAY['firm_staff'::character varying::text, 'client_portal'::character varying::text, 'employee'::character varying::text])", name: "release_notes_audience_check"
    t.check_constraint "category::text <> 'summary'::text OR major = false", name: "release_notes_summary_not_major_check"
    t.check_constraint "category::text = ANY (ARRAY['new'::character varying::text, 'changed'::character varying::text, 'fixed'::character varying::text, 'moved'::character varying::text, 'summary'::character varying::text])", name: "release_notes_category_check"
    t.check_constraint "char_length(btrim(title::text)) >= 1 AND char_length(btrim(title::text)) <= 200", name: "release_notes_title_check"
    t.check_constraint "char_length(btrim(what_changed)) >= 1", name: "release_notes_what_changed_check"
    t.check_constraint "char_length(btrim(why)) >= 1", name: "release_notes_why_check"
    t.check_constraint "external_key IS NULL OR char_length(btrim(external_key::text)) >= 1 AND char_length(btrim(external_key::text)) <= 120 AND external_key::text ~ '^[A-Za-z0-9._:/-]+$'::text", name: "release_notes_external_key_check"
    t.check_constraint "jsonb_typeof(screenshots) = 'array'::text", name: "release_notes_screenshots_array_check"
    t.check_constraint "status::text <> 'approved'::text OR approved_at IS NOT NULL AND approved_by_id IS NOT NULL", name: "release_notes_approved_status_check"
    t.check_constraint "status::text <> 'published'::text OR published_at IS NOT NULL", name: "release_notes_published_at_check"
    t.check_constraint "status::text = ANY (ARRAY['draft'::character varying::text, 'approved'::character varying::text, 'published'::character varying::text])", name: "release_notes_status_check"
    t.check_constraint "where_label IS NULL AND where_path IS NULL OR where_label IS NOT NULL AND char_length(btrim(where_label::text)) >= 1 AND char_length(btrim(where_label::text)) <= 120 AND where_path IS NOT NULL AND \"left\"(where_path::text, 2) <> '//'::text AND where_path::text ~ '^/[A-Za-z0-9/_.?=&:%~+-]+$'::text AND POSITION((':'::text) IN (replace(where_path::text, ':companyId'::text, ''::text))) = 0 AND split_part(where_path::text, '?'::text, 1) !~ '(^|/)\\.\\.(/|$)'::text", name: "release_notes_where_pair_check"
  end

  create_table "remittance_settlement_applications", force: :cascade do |t|
    t.bigint "company_id", null: false
    t.bigint "settlement_id", null: false
    t.bigint "non_employee_check_id", null: false
    t.decimal "amount", precision: 14, scale: 2, null: false
    t.string "state", default: "active", null: false
    t.string "released_reason"
    t.datetime "released_at"
    t.bigint "released_by_id"
    t.datetime "created_at", null: false
    t.datetime "updated_at", null: false
    t.index ["company_id", "settlement_id"], name: "idx_on_company_id_settlement_id_ef75c5419a"
    t.index ["non_employee_check_id"], name: "idx_on_non_employee_check_id_eff2c80a6a"
    t.index ["released_by_id"], name: "index_remittance_settlement_applications_on_released_by_id"
    t.index ["settlement_id", "non_employee_check_id"], name: "idx_active_remittance_applications", unique: true, where: "((state)::text = 'active'::text)"
    t.check_constraint "amount > 0::numeric", name: "remittance_application_positive"
    t.check_constraint "state::text = 'active'::text AND released_reason IS NULL AND released_at IS NULL AND released_by_id IS NULL OR state::text = 'released'::text AND released_reason IS NOT NULL AND (released_reason::text = ANY (ARRAY['bookkeeping_reallocation'::character varying::text, 'payment_returned'::character varying::text])) AND released_at IS NOT NULL AND released_by_id IS NOT NULL", name: "remittance_application_release"
  end

  create_table "remittance_settlements", force: :cascade do |t|
    t.bigint "company_id", null: false
    t.string "authority", null: false
    t.string "payer", null: false
    t.string "payer_name", null: false
    t.decimal "amount", precision: 14, scale: 2, null: false
    t.date "settled_on", null: false
    t.string "method", null: false
    t.string "reference", null: false
    t.bigint "instrument_check_id"
    t.bigint "issued_reservation_id"
    t.string "evidence_kind", null: false
    t.bigint "verified_by_id"
    t.date "verified_on"
    t.string "verification_source"
    t.bigint "date_attested_by_id"
    t.jsonb "intended_allocation", null: false
    t.string "idempotency_key", null: false
    t.bigint "recorded_by_id", null: false
    t.bigint "module_switch_id"
    t.bigint "superseded_by_id"
    t.string "review_message"
    t.datetime "withdrawn_at"
    t.string "withdrawal_reason"
    t.string "request_fingerprint"
    t.datetime "returned_at"
    t.text "note"
    t.datetime "created_at", null: false
    t.datetime "updated_at", null: false
    t.index ["company_id", "idempotency_key"], name: "index_remittance_settlements_on_company_id_and_idempotency_key", unique: true
    t.index ["company_id", "issued_reservation_id"], name: "idx_on_company_id_issued_reservation_id_03c8252a97", where: "(superseded_by_id IS NULL)"
    t.index ["company_id", "superseded_by_id"], name: "idx_on_company_id_superseded_by_id_aae40cc035", unique: true, where: "(superseded_by_id IS NOT NULL)"
    t.index ["date_attested_by_id"], name: "index_remittance_settlements_on_date_attested_by_id"
    t.index ["id", "company_id"], name: "index_remittance_settlements_on_id_and_company_id", unique: true
    t.index ["instrument_check_id"], name: "index_remittance_settlements_on_instrument_check_id"
    t.index ["intended_allocation"], name: "index_remittance_settlements_on_intended_allocation", using: :gin
    t.index ["recorded_by_id"], name: "index_remittance_settlements_on_recorded_by_id"
    t.index ["verified_by_id"], name: "index_remittance_settlements_on_verified_by_id"
    t.check_constraint "(evidence_kind::text = ANY (ARRAY['electronic_confirmation'::character varying::text, 'reference_only'::character varying::text, 'independently_verified'::character varying::text])) AND (evidence_kind::text <> 'independently_verified'::text OR verified_by_id IS NOT NULL AND verified_on IS NOT NULL AND verification_source IS NOT NULL)", name: "remittance_evidence_kind"
    t.check_constraint "amount > 0::numeric AND jsonb_typeof(intended_allocation) = 'array'::text", name: "remittance_proof_shape"
    t.check_constraint "method::text = ANY (ARRAY['check'::character varying::text, 'client_paper_check'::character varying::text, 'ach'::character varying::text, 'eftps'::character varying::text, 'wire'::character varying::text, 'card'::character varying::text, 'cash'::character varying::text, 'other'::character varying::text])", name: "remittance_method"
    t.check_constraint "module_switch_id IS NOT NULL OR returned_at IS NOT NULL", name: "remittance_activation_required"
    t.check_constraint "payer::text = ANY (ARRAY['cornerstone'::character varying::text, 'client'::character varying::text, 'other'::character varying::text])", name: "remittance_payer"
  end

  create_table "solid_queue_blocked_executions", force: :cascade do |t|
    t.string "concurrency_key", null: false
    t.datetime "created_at", null: false
    t.datetime "expires_at", null: false
    t.bigint "job_id", null: false
    t.integer "priority", default: 0, null: false
    t.string "queue_name", null: false
    t.index ["concurrency_key", "priority", "job_id"], name: "index_solid_queue_blocked_executions_for_release"
    t.index ["expires_at", "concurrency_key"], name: "index_solid_queue_blocked_executions_for_maintenance"
    t.index ["job_id"], name: "index_solid_queue_blocked_executions_on_job_id", unique: true
  end

  create_table "solid_queue_claimed_executions", force: :cascade do |t|
    t.datetime "created_at", null: false
    t.bigint "job_id", null: false
    t.bigint "process_id"
    t.index ["job_id"], name: "index_solid_queue_claimed_executions_on_job_id", unique: true
    t.index ["process_id", "job_id"], name: "index_solid_queue_claimed_executions_on_process_id_and_job_id"
  end

  create_table "solid_queue_failed_executions", force: :cascade do |t|
    t.datetime "created_at", null: false
    t.text "error"
    t.bigint "job_id", null: false
    t.index ["job_id"], name: "index_solid_queue_failed_executions_on_job_id", unique: true
  end

  create_table "solid_queue_jobs", force: :cascade do |t|
    t.string "active_job_id"
    t.text "arguments"
    t.string "class_name", null: false
    t.string "concurrency_key"
    t.datetime "created_at", null: false
    t.datetime "finished_at"
    t.integer "priority", default: 0, null: false
    t.string "queue_name", null: false
    t.datetime "scheduled_at"
    t.datetime "updated_at", null: false
    t.index ["active_job_id"], name: "index_solid_queue_jobs_on_active_job_id"
    t.index ["class_name"], name: "index_solid_queue_jobs_on_class_name"
    t.index ["finished_at"], name: "index_solid_queue_jobs_on_finished_at"
    t.index ["queue_name", "finished_at"], name: "index_solid_queue_jobs_for_filtering"
    t.index ["scheduled_at", "finished_at"], name: "index_solid_queue_jobs_for_alerting"
  end

  create_table "solid_queue_pauses", force: :cascade do |t|
    t.datetime "created_at", null: false
    t.string "queue_name", null: false
    t.index ["queue_name"], name: "index_solid_queue_pauses_on_queue_name", unique: true
  end

  create_table "solid_queue_processes", force: :cascade do |t|
    t.datetime "created_at", null: false
    t.string "hostname"
    t.string "kind", null: false
    t.datetime "last_heartbeat_at", null: false
    t.text "metadata"
    t.string "name", null: false
    t.integer "pid", null: false
    t.bigint "supervisor_id"
    t.index ["last_heartbeat_at"], name: "index_solid_queue_processes_on_last_heartbeat_at"
    t.index ["name", "supervisor_id"], name: "index_solid_queue_processes_on_name_and_supervisor_id", unique: true
    t.index ["supervisor_id"], name: "index_solid_queue_processes_on_supervisor_id"
  end

  create_table "solid_queue_ready_executions", force: :cascade do |t|
    t.datetime "created_at", null: false
    t.bigint "job_id", null: false
    t.integer "priority", default: 0, null: false
    t.string "queue_name", null: false
    t.index ["job_id"], name: "index_solid_queue_ready_executions_on_job_id", unique: true
    t.index ["priority", "job_id"], name: "index_solid_queue_poll_all"
    t.index ["queue_name", "priority", "job_id"], name: "index_solid_queue_poll_by_queue"
  end

  create_table "solid_queue_recurring_executions", force: :cascade do |t|
    t.datetime "created_at", null: false
    t.bigint "job_id", null: false
    t.datetime "run_at", null: false
    t.string "task_key", null: false
    t.index ["job_id"], name: "index_solid_queue_recurring_executions_on_job_id", unique: true
    t.index ["task_key", "run_at"], name: "index_solid_queue_recurring_executions_on_task_key_and_run_at", unique: true
  end

  create_table "solid_queue_recurring_tasks", force: :cascade do |t|
    t.text "arguments"
    t.string "class_name"
    t.string "command", limit: 2048
    t.datetime "created_at", null: false
    t.text "description"
    t.string "key", null: false
    t.integer "priority", default: 0
    t.string "queue_name"
    t.string "schedule", null: false
    t.boolean "static", default: true, null: false
    t.datetime "updated_at", null: false
    t.index ["key"], name: "index_solid_queue_recurring_tasks_on_key", unique: true
    t.index ["static"], name: "index_solid_queue_recurring_tasks_on_static"
  end

  create_table "solid_queue_scheduled_executions", force: :cascade do |t|
    t.datetime "created_at", null: false
    t.bigint "job_id", null: false
    t.integer "priority", default: 0, null: false
    t.string "queue_name", null: false
    t.datetime "scheduled_at", null: false
    t.index ["job_id"], name: "index_solid_queue_scheduled_executions_on_job_id", unique: true
    t.index ["scheduled_at", "priority", "job_id"], name: "index_solid_queue_dispatch_all"
  end

  create_table "solid_queue_semaphores", force: :cascade do |t|
    t.datetime "created_at", null: false
    t.datetime "expires_at", null: false
    t.string "key", null: false
    t.datetime "updated_at", null: false
    t.integer "value", default: 1, null: false
    t.index ["expires_at"], name: "index_solid_queue_semaphores_on_expires_at"
    t.index ["key", "value"], name: "index_solid_queue_semaphores_on_key_and_value"
    t.index ["key"], name: "index_solid_queue_semaphores_on_key", unique: true
  end

  create_table "storage_backup_runs", force: :cascade do |t|
    t.string "backup_bucket"
    t.bigint "bytes_copied", default: 0, null: false
    t.integer "copied_count", default: 0, null: false
    t.datetime "created_at", null: false
    t.integer "duration_ms", default: 0, null: false
    t.text "error_summary"
    t.integer "failed_count", default: 0, null: false
    t.datetime "finished_at", null: false
    t.string "reason"
    t.integer "scanned_count", default: 0, null: false
    t.integer "skipped_count", default: 0, null: false
    t.string "source_bucket"
    t.datetime "started_at", null: false
    t.string "status", null: false
    t.boolean "truncated", default: false, null: false
    t.datetime "updated_at", null: false
    t.index ["started_at"], name: "index_storage_backup_runs_on_started_at"
    t.index ["status", "finished_at"], name: "index_storage_backup_runs_on_status_and_finished_at"
    t.check_constraint "scanned_count >= 0 AND copied_count >= 0 AND skipped_count >= 0 AND failed_count >= 0 AND bytes_copied >= 0 AND duration_ms >= 0", name: "storage_backup_runs_counts_nonnegative"
    t.check_constraint "status::text = ANY (ARRAY['succeeded'::character varying::text, 'partial'::character varying::text, 'failed'::character varying::text, 'skipped'::character varying::text])", name: "storage_backup_runs_status_allowed"
  end

  create_table "tax_audit_logs", force: :cascade do |t|
    t.bigint "organization_id"
    t.bigint "actor_user_id"
    t.string "actor_type", null: false
    t.string "actor_label"
    t.string "event_category", null: false
    t.string "action", null: false
    t.string "outcome", null: false
    t.integer "http_status"
    t.string "resource_type"
    t.string "resource_id"
    t.bigint "tax_client_id"
    t.text "reason"
    t.string "ip_address"
    t.string "user_agent"
    t.string "request_id"
    t.jsonb "metadata", default: {}, null: false
    t.timestamptz "occurred_at", default: -> { "CURRENT_TIMESTAMP" }, null: false
    t.timestamptz "created_at", default: -> { "CURRENT_TIMESTAMP" }, null: false
    t.string "legacy_source_id"
    t.string "legacy_actor_name"
    t.string "legacy_actor_email"
    t.index ["actor_user_id", "occurred_at"], name: "idx_tax_audit_logs_actor_occurred_at", order: { occurred_at: :desc }
    t.index ["organization_id", "event_category", "occurred_at"], name: "idx_tax_audit_logs_org_category_occurred_at", order: { occurred_at: :desc }
    t.index ["organization_id", "legacy_source_id"], name: "idx_tax_audit_logs_legacy_source", unique: true, where: "(legacy_source_id IS NOT NULL)"
    t.index ["organization_id", "occurred_at"], name: "idx_tax_audit_logs_org_occurred_at", order: { occurred_at: :desc }
    t.index ["organization_id", "tax_client_id", "occurred_at"], name: "idx_tax_audit_logs_org_client_occurred_at", order: { occurred_at: :desc }
    t.check_constraint "actor_type::text = ANY (ARRAY['staff'::character varying::text, 'tax_client'::character varying::text, 'public_intake'::character varying::text, 'system'::character varying::text, 'anonymous'::character varying::text])", name: "tax_audit_logs_actor_type_check"
    t.check_constraint "char_length(btrim(action::text)) >= 1 AND char_length(btrim(action::text)) <= 200", name: "tax_audit_logs_action_check"
    t.check_constraint "event_category::text = ANY (ARRAY['read'::character varying::text, 'download'::character varying::text, 'upload'::character varying::text, 'export'::character varying::text, 'mutation'::character varying::text, 'security'::character varying::text, 'system_scope'::character varying::text])", name: "tax_audit_logs_event_category_check"
    t.check_constraint "http_status IS NULL OR http_status >= 100 AND http_status <= 599", name: "tax_audit_logs_http_status_check"
    t.check_constraint "jsonb_typeof(metadata) = 'object'::text", name: "tax_audit_logs_metadata_object"
    t.check_constraint "legacy_source_id IS NULL OR organization_id IS NOT NULL", name: "tax_audit_logs_legacy_source_organization_check"
    t.check_constraint "outcome::text = ANY (ARRAY['success'::character varying::text, 'denied'::character varying::text, 'error'::character varying::text])", name: "tax_audit_logs_outcome_check"
  end

  create_table "tax_brackets", force: :cascade do |t|
    t.decimal "base_tax", precision: 12, scale: 2
    t.integer "bracket_order", null: false
    t.datetime "created_at", null: false
    t.decimal "excess_threshold", precision: 12, scale: 2
    t.bigint "filing_status_config_id", null: false
    t.decimal "max_income", precision: 12, scale: 2
    t.decimal "min_income", precision: 12, scale: 2, null: false
    t.decimal "rate", precision: 6, scale: 5, null: false
    t.string "schedule_type", default: "standard", null: false
    t.datetime "updated_at", null: false
    t.index ["filing_status_config_id", "bracket_order"], name: "idx_tax_brackets_order_unique", unique: true
    t.index ["filing_status_config_id", "schedule_type", "bracket_order"], name: "idx_tax_brackets_schedule_order_unique", unique: true
    t.index ["filing_status_config_id"], name: "index_tax_brackets_on_filing_status_config_id"
    t.check_constraint "schedule_type::text = 'standard'::text AND bracket_order >= 1 AND bracket_order <= 1000 OR schedule_type::text = 'step2'::text AND bracket_order >= 1001 AND bracket_order <= 2000", name: "tax_brackets_schedule_order_range"
  end

  create_table "tax_client_account_links", force: :cascade do |t|
    t.bigint "organization_id", null: false
    t.bigint "tax_client_id", null: false
    t.bigint "user_id"
    t.string "relationship", null: false
    t.string "status", default: "invited", null: false
    t.string "authorization_basis"
    t.bigint "tax_return_consent_id"
    t.bigint "authority_document_id"
    t.text "authorization_notes"
    t.string "invite_token_digest"
    t.timestamptz "invite_expires_at"
    t.bigint "invited_by_id"
    t.string "invited_email"
    t.timestamptz "accepted_at"
    t.timestamptz "revoked_at"
    t.bigint "revoked_by_id"
    t.string "revocation_reason"
    t.string "notification_preference", default: "email", null: false
    t.datetime "created_at", null: false
    t.datetime "updated_at", null: false
    t.index ["authority_document_id", "organization_id"], name: "idx_tax_client_account_links_authority_document", where: "(authority_document_id IS NOT NULL)"
    t.index ["id", "organization_id"], name: "idx_tax_client_account_links_tenant_key", unique: true
    t.index ["invite_token_digest"], name: "idx_tax_client_account_links_invite_token_digest", unique: true, where: "(invite_token_digest IS NOT NULL)"
    t.index ["invited_by_id"], name: "idx_tax_client_account_links_invited_by", where: "(invited_by_id IS NOT NULL)"
    t.index ["organization_id", "tax_client_id", "status"], name: "idx_tax_client_account_links_org_client_status"
    t.index ["organization_id", "tax_client_id", "user_id"], name: "idx_tax_client_account_links_active_user_client", unique: true, where: "(((status)::text = 'active'::text) AND (user_id IS NOT NULL))"
    t.index ["revoked_by_id"], name: "idx_tax_client_account_links_revoked_by", where: "(revoked_by_id IS NOT NULL)"
    t.index ["tax_return_consent_id", "organization_id"], name: "idx_tax_client_account_links_consent", where: "(tax_return_consent_id IS NOT NULL)"
    t.index ["user_id", "status", "organization_id"], name: "idx_tax_client_account_links_user_status", where: "(user_id IS NOT NULL)"
    t.check_constraint "(invite_token_digest IS NULL) = (invite_expires_at IS NULL)", name: "tax_client_account_links_invite_token_pair_check"
    t.check_constraint "authorization_basis IS NULL OR (authorization_basis::text = ANY (ARRAY['self'::character varying::text, 'joint_return_spouse'::character varying::text, 'form_2848_poa'::character varying::text, 'form_8821'::character varying::text, 'entity_officer'::character varying::text, 'sec_7216_disclosure_consent'::character varying::text]))", name: "tax_client_account_links_authorization_basis_check"
    t.check_constraint "authorization_notes IS NULL OR char_length(authorization_notes) <= 2000", name: "tax_client_account_links_authorization_notes_check"
    t.check_constraint "invite_token_digest IS NULL OR invite_token_digest::text ~ '^[0-9a-f]{64}$'::text", name: "tax_client_account_links_invite_token_digest_check"
    t.check_constraint "invited_email IS NULL OR char_length(btrim(invited_email::text)) >= 1 AND char_length(btrim(invited_email::text)) <= 320", name: "tax_client_account_links_invited_email_check"
    t.check_constraint "notification_preference::text = ANY (ARRAY['email'::character varying::text, 'none'::character varying::text])", name: "tax_client_account_links_notification_preference_check"
    t.check_constraint "relationship::text = 'self'::text AND (authorization_basis IS NULL OR authorization_basis::text = 'self'::text) OR relationship::text <> 'self'::text AND (authorization_basis IS NULL OR authorization_basis::text <> 'self'::text)", name: "tax_client_account_links_relationship_basis_alignment_check"
    t.check_constraint "relationship::text = ANY (ARRAY['self'::character varying::text, 'spouse'::character varying::text, 'parent'::character varying::text, 'authorized_representative'::character varying::text, 'business_owner'::character varying::text])", name: "tax_client_account_links_relationship_check"
    t.check_constraint "revocation_reason IS NULL OR char_length(revocation_reason::text) <= 500", name: "tax_client_account_links_revocation_reason_check"
    t.check_constraint "status::text <> 'active'::text OR authorization_basis::text IS DISTINCT FROM 'sec_7216_disclosure_consent'::text OR tax_return_consent_id IS NOT NULL", name: "tax_client_account_links_sec_7216_consent_active_check"
    t.check_constraint "status::text <> 'active'::text OR relationship::text = 'self'::text OR authorization_basis IS NOT NULL AND (authorization_basis::text = ANY (ARRAY['joint_return_spouse'::character varying::text, 'form_2848_poa'::character varying::text, 'form_8821'::character varying::text, 'entity_officer'::character varying::text, 'sec_7216_disclosure_consent'::character varying::text]))", name: "tax_client_account_links_non_self_active_basis_check"
    t.check_constraint "status::text = 'invited'::text AND user_id IS NULL AND accepted_at IS NULL AND revoked_at IS NULL AND revoked_by_id IS NULL AND revocation_reason IS NULL OR status::text = 'active'::text AND user_id IS NOT NULL AND accepted_at IS NOT NULL AND revoked_at IS NULL AND revoked_by_id IS NULL AND revocation_reason IS NULL AND invite_token_digest IS NULL AND invite_expires_at IS NULL OR status::text = 'revoked'::text AND revoked_at IS NOT NULL AND invite_token_digest IS NULL AND invite_expires_at IS NULL", name: "tax_client_account_links_lifecycle_check"
    t.check_constraint "status::text = ANY (ARRAY['invited'::character varying::text, 'active'::character varying::text, 'revoked'::character varying::text])", name: "tax_client_account_links_status_check"
  end

  create_table "tax_client_contacts", force: :cascade do |t|
    t.bigint "organization_id", null: false
    t.bigint "tax_client_id", null: false
    t.string "first_name", null: false
    t.string "last_name", null: false
    t.string "email"
    t.string "phone"
    t.string "role"
    t.boolean "is_primary", default: false, null: false
    t.datetime "created_at", null: false
    t.datetime "updated_at", null: false
    t.string "legacy_source_id"
    t.index ["organization_id", "legacy_source_id"], name: "idx_tax_client_contacts_legacy_source", unique: true, where: "(legacy_source_id IS NOT NULL)"
    t.index ["organization_id", "tax_client_id"], name: "idx_tax_client_contacts_org_client"
    t.index ["tax_client_id"], name: "idx_tax_client_contacts_one_primary", unique: true, where: "is_primary"
    t.check_constraint "char_length(btrim(first_name::text)) >= 1 AND char_length(btrim(first_name::text)) <= 100", name: "tax_client_contacts_first_name_check"
    t.check_constraint "char_length(btrim(last_name::text)) >= 1 AND char_length(btrim(last_name::text)) <= 100", name: "tax_client_contacts_last_name_check"
    t.check_constraint "legacy_source_id IS NULL OR char_length(btrim(legacy_source_id::text)) >= 1 AND char_length(btrim(legacy_source_id::text)) <= 200", name: "tax_client_contacts_legacy_source_id_check"
    t.check_constraint "role IS NULL OR char_length(role::text) <= 100", name: "tax_client_contacts_role_check"
  end

  create_table "tax_client_service_types", force: :cascade do |t|
    t.bigint "organization_id", null: false
    t.bigint "tax_client_id", null: false
    t.bigint "practice_service_type_id", null: false
    t.datetime "created_at", null: false
    t.datetime "updated_at", null: false
    t.index ["organization_id", "practice_service_type_id"], name: "idx_tax_client_service_types_org_type"
    t.index ["tax_client_id", "practice_service_type_id"], name: "idx_tax_client_service_types_unique", unique: true
  end

  create_table "tax_clients", force: :cascade do |t|
    t.bigint "organization_id", null: false
    t.string "client_type", default: "individual", null: false
    t.string "first_name"
    t.string "last_name"
    t.string "business_name"
    t.text "date_of_birth"
    t.string "spouse_name"
    t.text "spouse_dob"
    t.string "filing_status"
    t.text "mailing_address"
    t.string "email"
    t.string "phone"
    t.string "notification_preference", default: "email", null: false
    t.boolean "has_tax_returns", default: true, null: false
    t.boolean "is_new_client", default: true, null: false
    t.boolean "has_prior_year_return", default: false, null: false
    t.text "changes_from_prior_year"
    t.boolean "denied_eic_actc", default: false, null: false
    t.integer "denied_eic_actc_year"
    t.boolean "has_crypto_transactions", default: false, null: false
    t.text "other_income"
    t.text "comments"
    t.text "bank_routing_number"
    t.text "bank_account_number"
    t.string "bank_account_type"
    t.boolean "wants_direct_deposit", default: false, null: false
    t.string "system_kind"
    t.bigint "linked_company_id"
    t.timestamptz "archived_at"
    t.bigint "archived_by_id"
    t.string "legacy_source_id"
    t.datetime "created_at", null: false
    t.datetime "updated_at", null: false
    t.index "organization_id, lower((business_name)::text)", name: "idx_tax_clients_org_business_name", where: "(business_name IS NOT NULL)"
    t.index "organization_id, lower((last_name)::text), lower((first_name)::text)", name: "idx_tax_clients_org_name"
    t.index "organization_id, lower(btrim((email)::text))", name: "idx_tax_clients_org_email", where: "(email IS NOT NULL)"
    t.index ["archived_by_id"], name: "idx_tax_clients_archived_by", where: "(archived_by_id IS NOT NULL)"
    t.index ["id", "organization_id"], name: "idx_tax_clients_tenant_key", unique: true
    t.index ["linked_company_id"], name: "idx_tax_clients_linked_company", where: "(linked_company_id IS NOT NULL)"
    t.index ["organization_id", "archived_at"], name: "idx_tax_clients_org_archived"
    t.index ["organization_id", "legacy_source_id"], name: "idx_tax_clients_legacy_source", unique: true, where: "(legacy_source_id IS NOT NULL)"
    t.index ["organization_id"], name: "idx_tax_clients_one_internal_per_organization", unique: true, where: "(system_kind IS NOT NULL)"
    t.check_constraint "(archived_at IS NULL) = (archived_by_id IS NULL)", name: "tax_clients_archive_fields"
    t.check_constraint "bank_account_type IS NULL OR (bank_account_type::text = ANY (ARRAY['checking'::character varying::text, 'savings'::character varying::text]))", name: "tax_clients_bank_account_type_check"
    t.check_constraint "business_name IS NULL OR char_length(business_name::text) <= 200", name: "tax_clients_business_name_length"
    t.check_constraint "client_type::text = 'individual'::text AND char_length(btrim(first_name::text)) >= 1 AND char_length(btrim(first_name::text)) <= 100 AND char_length(btrim(last_name::text)) >= 1 AND char_length(btrim(last_name::text)) <= 100 OR client_type::text = 'business'::text AND char_length(btrim(business_name::text)) >= 1 AND char_length(btrim(business_name::text)) <= 200", name: "tax_clients_name_check"
    t.check_constraint "client_type::text = ANY (ARRAY['individual'::character varying::text, 'business'::character varying::text])", name: "tax_clients_client_type_check"
    t.check_constraint "denied_eic_actc_year IS NULL OR denied_eic_actc_year >= 1990 AND denied_eic_actc_year <= 2100", name: "tax_clients_denied_eic_actc_year_check"
    t.check_constraint "filing_status IS NULL OR (filing_status::text = ANY (ARRAY['single'::character varying::text, 'married_filing_jointly'::character varying::text, 'married_filing_separately'::character varying::text, 'head_of_household'::character varying::text, 'qualifying_surviving_spouse'::character varying::text]))", name: "tax_clients_filing_status_check"
    t.check_constraint "first_name IS NULL OR char_length(first_name::text) <= 100", name: "tax_clients_first_name_length"
    t.check_constraint "last_name IS NULL OR char_length(last_name::text) <= 100", name: "tax_clients_last_name_length"
    t.check_constraint "legacy_source_id IS NULL OR char_length(btrim(legacy_source_id::text)) >= 1 AND char_length(btrim(legacy_source_id::text)) <= 200", name: "tax_clients_legacy_source_id_check"
    t.check_constraint "notification_preference::text = ANY (ARRAY['email'::character varying::text, 'none'::character varying::text])", name: "tax_clients_notification_preference_check"
    t.check_constraint "system_kind IS NULL OR archived_at IS NULL", name: "tax_clients_internal_not_archived"
    t.check_constraint "system_kind IS NULL OR system_kind::text = 'internal'::text", name: "tax_clients_system_kind_check"
  end

  create_table "tax_compliance_templates", force: :cascade do |t|
    t.bigint "organization_id", null: false
    t.string "template_key", null: false
    t.string "consent_kind"
    t.string "version", limit: 50, null: false
    t.string "status", default: "draft", null: false
    t.string "title", limit: 200, null: false
    t.text "body_text", null: false
    t.string "body_sha256", limit: 64, null: false
    t.integer "default_expiry_days"
    t.string "change_note", limit: 500
    t.bigint "supersedes_id"
    t.timestamptz "effective_at"
    t.timestamptz "superseded_at"
    t.bigint "created_by_id"
    t.bigint "published_by_id"
    t.datetime "created_at", null: false
    t.datetime "updated_at", null: false
    t.index ["created_by_id"], name: "idx_tax_compliance_templates_created_by", where: "(created_by_id IS NOT NULL)"
    t.index ["id", "organization_id"], name: "idx_tax_compliance_templates_tenant_key", unique: true
    t.index ["organization_id", "template_key", "status"], name: "idx_tax_compliance_templates_org_key_status"
    t.index ["organization_id", "template_key", "version"], name: "idx_tax_compliance_templates_org_key_version", unique: true
    t.index ["organization_id", "template_key"], name: "idx_tax_compliance_templates_active_key", unique: true, where: "((status)::text = 'active'::text)"
    t.index ["published_by_id"], name: "idx_tax_compliance_templates_published_by", where: "(published_by_id IS NOT NULL)"
    t.index ["supersedes_id", "organization_id"], name: "idx_tax_compliance_templates_supersedes", where: "(supersedes_id IS NOT NULL)"
    t.check_constraint "(template_key::text = ANY (ARRAY['payroll_entity_link'::character varying::text, 'advisory_cross_service'::character varying::text])) AND consent_kind IS NOT NULL AND consent_kind::text = 'use'::text OR (template_key::text = ANY (ARRAY['third_party_disclosure'::character varying::text, 'portal_third_party_access'::character varying::text])) AND consent_kind IS NOT NULL AND consent_kind::text = 'disclosure'::text OR (template_key::text = ANY (ARRAY['public_intake_notice'::character varying::text, 'auxiliary_contractor_notice'::character varying::text])) AND consent_kind IS NULL", name: "tax_compliance_templates_consent_kind_check"
    t.check_constraint "body_sha256::text ~ '^[0-9a-f]{64}$'::text", name: "tax_compliance_templates_body_sha256_check"
    t.check_constraint "change_note IS NULL OR char_length(change_note::text) <= 500", name: "tax_compliance_templates_change_note_length"
    t.check_constraint "char_length(btrim(body_text)) >= 1 AND char_length(btrim(body_text)) <= 50000", name: "tax_compliance_templates_body_text_check"
    t.check_constraint "char_length(btrim(title::text)) >= 1 AND char_length(btrim(title::text)) <= 200", name: "tax_compliance_templates_title_check"
    t.check_constraint "char_length(btrim(version::text)) >= 1 AND char_length(btrim(version::text)) <= 50", name: "tax_compliance_templates_version_check"
    t.check_constraint "consent_kind IS NOT NULL AND default_expiry_days IS NOT NULL AND default_expiry_days >= 1 AND default_expiry_days <= 1095 OR consent_kind IS NULL AND default_expiry_days IS NULL", name: "tax_compliance_templates_default_expiry_days_check"
    t.check_constraint "status::text = 'draft'::text AND effective_at IS NULL AND superseded_at IS NULL AND published_by_id IS NULL OR status::text = 'active'::text AND effective_at IS NOT NULL AND superseded_at IS NULL AND change_note IS NOT NULL AND char_length(btrim(change_note::text)) >= 1 AND char_length(btrim(change_note::text)) <= 500 OR status::text = 'superseded'::text AND effective_at IS NOT NULL AND superseded_at IS NOT NULL AND superseded_at >= effective_at AND change_note IS NOT NULL AND char_length(btrim(change_note::text)) >= 1 AND char_length(btrim(change_note::text)) <= 500", name: "tax_compliance_templates_status_coherence_check"
    t.check_constraint "status::text = ANY (ARRAY['draft'::character varying::text, 'active'::character varying::text, 'superseded'::character varying::text])", name: "tax_compliance_templates_status_check"
    t.check_constraint "supersedes_id IS NULL OR supersedes_id <> id", name: "tax_compliance_templates_supersedes_not_self"
    t.check_constraint "template_key::text = ANY (ARRAY['payroll_entity_link'::character varying::text, 'advisory_cross_service'::character varying::text, 'third_party_disclosure'::character varying::text, 'portal_third_party_access'::character varying::text, 'public_intake_notice'::character varying::text, 'auxiliary_contractor_notice'::character varying::text])", name: "tax_compliance_templates_template_key_check"
  end

  create_table "tax_config_audit_logs", force: :cascade do |t|
    t.string "action", null: false
    t.bigint "annual_tax_config_id", null: false
    t.datetime "created_at", precision: nil, null: false
    t.string "field_name"
    t.string "ip_address"
    t.text "new_value"
    t.text "old_value"
    t.bigint "user_id"
    t.index ["annual_tax_config_id", "created_at"], name: "idx_audit_logs_config_time"
    t.index ["annual_tax_config_id"], name: "index_tax_config_audit_logs_on_annual_tax_config_id"
    t.index ["created_at"], name: "index_tax_config_audit_logs_on_created_at"
  end

  create_table "tax_dependents", force: :cascade do |t|
    t.bigint "organization_id", null: false
    t.bigint "tax_client_id", null: false
    t.string "name", null: false
    t.text "date_of_birth"
    t.string "relationship"
    t.integer "months_lived_with_client"
    t.boolean "is_student", default: false, null: false
    t.boolean "is_disabled", default: false, null: false
    t.boolean "can_be_claimed_by_other", default: false, null: false
    t.datetime "created_at", null: false
    t.datetime "updated_at", null: false
    t.string "legacy_source_id"
    t.index ["organization_id", "legacy_source_id"], name: "idx_tax_dependents_legacy_source", unique: true, where: "(legacy_source_id IS NOT NULL)"
    t.index ["organization_id", "tax_client_id"], name: "idx_tax_dependents_org_client"
    t.check_constraint "char_length(btrim(name::text)) >= 1 AND char_length(btrim(name::text)) <= 200", name: "tax_dependents_name_check"
    t.check_constraint "legacy_source_id IS NULL OR char_length(btrim(legacy_source_id::text)) >= 1 AND char_length(btrim(legacy_source_id::text)) <= 200", name: "tax_dependents_legacy_source_id_check"
    t.check_constraint "months_lived_with_client IS NULL OR months_lived_with_client >= 0 AND months_lived_with_client <= 12", name: "tax_dependents_months_check"
    t.check_constraint "relationship IS NULL OR char_length(relationship::text) <= 100", name: "tax_dependents_relationship_check"
  end

  create_table "tax_intake_submissions", id: :uuid, default: -> { "gen_random_uuid()" }, force: :cascade do |t|
    t.bigint "organization_id", null: false
    t.bigint "tax_client_id"
    t.bigint "tax_return_id"
    t.bigint "matched_tax_client_id"
    t.string "source", default: "public_intake", null: false
    t.string "status", default: "pending_review", null: false
    t.text "payload", null: false
    t.string "upload_token_digest", null: false
    t.timestamptz "upload_token_expires_at", null: false
    t.timestamptz "upload_token_revoked_at"
    t.integer "upload_files_count", default: 0, null: false
    t.bigint "upload_bytes_total", default: 0, null: false
    t.timestamptz "submitted_at", null: false
    t.bigint "reviewed_by_id"
    t.timestamptz "reviewed_at"
    t.datetime "created_at", null: false
    t.datetime "updated_at", null: false
    t.string "legacy_source_id"
    t.index ["id", "organization_id"], name: "idx_tax_intake_submissions_tenant_key", unique: true
    t.index ["matched_tax_client_id", "organization_id"], name: "idx_tax_intake_submissions_matched_client", where: "(matched_tax_client_id IS NOT NULL)"
    t.index ["organization_id", "legacy_source_id"], name: "idx_tax_intake_submissions_legacy_source", unique: true, where: "(legacy_source_id IS NOT NULL)"
    t.index ["organization_id", "status", "submitted_at"], name: "idx_tax_intake_submissions_org_status_submitted"
    t.index ["reviewed_by_id"], name: "idx_tax_intake_submissions_reviewed_by", where: "(reviewed_by_id IS NOT NULL)"
    t.index ["tax_client_id", "organization_id"], name: "idx_tax_intake_submissions_client", where: "(tax_client_id IS NOT NULL)"
    t.index ["tax_return_id", "tax_client_id", "organization_id"], name: "idx_tax_intake_submissions_return_client", where: "(tax_return_id IS NOT NULL)"
    t.index ["upload_token_digest"], name: "idx_tax_intake_submissions_upload_token_digest", unique: true
    t.check_constraint "legacy_source_id IS NULL OR char_length(btrim(legacy_source_id::text)) >= 1 AND char_length(btrim(legacy_source_id::text)) <= 200", name: "tax_intake_submissions_legacy_source_id_check"
    t.check_constraint "source::text = ANY (ARRAY['public_intake'::character varying::text, 'kiosk'::character varying::text])", name: "tax_intake_submissions_source_check"
    t.check_constraint "status::text = 'pending_review'::text AND tax_client_id IS NULL AND tax_return_id IS NULL AND reviewed_at IS NULL AND reviewed_by_id IS NULL OR (status::text = ANY (ARRAY['approved_new'::character varying::text, 'merged'::character varying::text, 'kept_separate'::character varying::text])) AND tax_client_id IS NOT NULL AND reviewed_at IS NOT NULL AND upload_token_revoked_at IS NOT NULL OR status::text = 'rejected'::text AND tax_client_id IS NULL AND tax_return_id IS NULL AND reviewed_at IS NOT NULL AND upload_token_revoked_at IS NOT NULL", name: "tax_intake_submissions_review_lifecycle_check"
    t.check_constraint "status::text = ANY (ARRAY['pending_review'::character varying::text, 'approved_new'::character varying::text, 'merged'::character varying::text, 'kept_separate'::character varying::text, 'rejected'::character varying::text])", name: "tax_intake_submissions_status_check"
    t.check_constraint "tax_return_id IS NULL OR tax_client_id IS NOT NULL", name: "tax_intake_submissions_return_needs_client"
    t.check_constraint "upload_bytes_total >= 0 AND upload_bytes_total <= 104857600", name: "tax_intake_submissions_upload_bytes_total_check"
    t.check_constraint "upload_files_count >= 0 AND upload_files_count <= 15", name: "tax_intake_submissions_upload_files_count_check"
    t.check_constraint "upload_token_digest::text ~ '^[0-9a-f]{64}$'::text", name: "tax_intake_submissions_upload_token_digest_check"
    t.check_constraint "upload_token_expires_at > submitted_at", name: "tax_intake_submissions_upload_token_expiry_check"
  end

  create_table "tax_practice_notifications", force: :cascade do |t|
    t.bigint "organization_id", null: false
    t.bigint "tax_client_id"
    t.bigint "tax_return_id"
    t.bigint "tax_transmittal_id"
    t.string "kind", null: false
    t.string "channel", default: "in_app", null: false
    t.string "status", default: "pending", null: false
    t.string "recipient_email"
    t.string "subject", null: false
    t.text "body_preview"
    t.jsonb "metadata", default: {}, null: false
    t.string "failure_reason"
    t.timestamptz "sent_at"
    t.timestamptz "read_at"
    t.timestamptz "dismissed_at"
    t.bigint "created_by_id"
    t.string "legacy_source_id"
    t.datetime "created_at", null: false
    t.datetime "updated_at", null: false
    t.index ["created_by_id", "organization_id"], name: "idx_tax_practice_notifications_created_by", where: "(created_by_id IS NOT NULL)"
    t.index ["organization_id", "legacy_source_id"], name: "idx_tax_practice_notifications_legacy_source", unique: true, where: "(legacy_source_id IS NOT NULL)"
    t.index ["organization_id", "status", "created_at"], name: "idx_tax_practice_notifications_org_status"
    t.index ["tax_client_id", "organization_id"], name: "idx_tax_practice_notifications_client", where: "(tax_client_id IS NOT NULL)"
    t.index ["tax_return_id", "tax_client_id", "organization_id"], name: "idx_tax_practice_notifications_return", where: "(tax_return_id IS NOT NULL)"
    t.index ["tax_transmittal_id", "tax_client_id", "organization_id"], name: "idx_tax_practice_notifications_transmittal", where: "(tax_transmittal_id IS NOT NULL)"
    t.check_constraint "body_preview IS NULL OR char_length(body_preview) <= 2000", name: "tax_practice_notifications_body_preview_length"
    t.check_constraint "channel::text <> 'email'::text OR recipient_email IS NOT NULL", name: "tax_practice_notifications_email_recipient"
    t.check_constraint "channel::text = ANY (ARRAY['email'::character varying::text, 'in_app'::character varying::text, 'manual'::character varying::text])", name: "tax_practice_notifications_channel_check"
    t.check_constraint "char_length(btrim(subject::text)) >= 1 AND char_length(btrim(subject::text)) <= 200", name: "tax_practice_notifications_subject_check"
    t.check_constraint "failure_reason IS NULL OR char_length(failure_reason::text) <= 200", name: "tax_practice_notifications_failure_reason_length"
    t.check_constraint "jsonb_typeof(metadata) = 'object'::text AND octet_length(metadata::text) <= 8000", name: "tax_practice_notifications_metadata_check"
    t.check_constraint "kind::text ~ '^[a-z][a-z0-9_]{0,59}$'::text", name: "tax_practice_notifications_kind_check"
    t.check_constraint "legacy_source_id IS NULL OR char_length(btrim(legacy_source_id::text)) >= 1 AND char_length(btrim(legacy_source_id::text)) <= 200", name: "tax_practice_notifications_legacy_source_id_check"
    t.check_constraint "recipient_email IS NULL OR char_length(recipient_email::text) <= 320", name: "tax_practice_notifications_recipient_email_length"
    t.check_constraint "status::text <> 'dismissed'::text OR dismissed_at IS NOT NULL", name: "tax_practice_notifications_dismissed_at"
    t.check_constraint "status::text <> 'read'::text OR read_at IS NOT NULL", name: "tax_practice_notifications_read_at"
    t.check_constraint "status::text <> 'sent'::text OR sent_at IS NOT NULL", name: "tax_practice_notifications_sent_at"
    t.check_constraint "status::text = ANY (ARRAY['pending'::character varying::text, 'sent'::character varying::text, 'failed'::character varying::text, 'read'::character varying::text, 'dismissed'::character varying::text])", name: "tax_practice_notifications_status_check"
    t.check_constraint "tax_return_id IS NULL AND tax_transmittal_id IS NULL OR tax_client_id IS NOT NULL", name: "tax_practice_notifications_client_required"
  end

  create_table "tax_practice_settings", force: :cascade do |t|
    t.bigint "organization_id", null: false
    t.string "transmittal_prefix", default: "TR", null: false
    t.integer "transmittal_sequence_year"
    t.integer "transmittal_sequence_last", default: 0, null: false
    t.string "firm_name"
    t.text "firm_address"
    t.string "firm_phone"
    t.string "firm_email"
    t.string "pdf_footer_text"
    t.text "transmittal_instructions"
    t.integer "default_tax_year"
    t.boolean "notify_on_transmittal_sent", default: false, null: false
    t.boolean "notify_on_transmittal_acknowledged", default: false, null: false
    t.datetime "created_at", null: false
    t.datetime "updated_at", null: false
    t.string "hosting_region_policy", default: "us_only", null: false
    t.string "expected_storage_region", limit: 64, default: "us-west-2", null: false
    t.string "expected_backup_region", limit: 64, default: "us-west-2", null: false
    t.string "expected_scan_region", limit: 64, default: "us-west-2", null: false
    t.string "expected_database_region", limit: 64, default: "aws-us-west-2", null: false
    t.integer "default_consent_expiry_days", default: 365, null: false
    t.integer "return_retention_years", default: 7, null: false
    t.integer "archive_retention_years", default: 7, null: false
    t.integer "consent_retention_years", default: 7, null: false
    t.integer "audit_log_retention_years", default: 7, null: false
    t.integer "intake_unconverted_retention_days", default: 90, null: false
    t.integer "intake_rejected_retention_days", default: 30, null: false
    t.integer "public_intake_abandon_hours", default: 48, null: false
    t.integer "backup_object_lock_days", default: 30, null: false
    t.string "infected_file_policy", default: "delete_immediately", null: false
    t.string "contractor_notice_version", limit: 50
    t.timestamptz "contractor_notice_acknowledged_at"
    t.index ["organization_id"], name: "index_tax_practice_settings_on_organization_id", unique: true
    t.check_constraint "archive_retention_years >= 3 AND archive_retention_years <= 15", name: "tax_practice_settings_archive_retention_years_check"
    t.check_constraint "audit_log_retention_years >= 6 AND audit_log_retention_years <= 15", name: "tax_practice_settings_audit_log_retention_years_check"
    t.check_constraint "backup_object_lock_days >= 7 AND backup_object_lock_days <= 365", name: "tax_practice_settings_backup_object_lock_days_check"
    t.check_constraint "char_length(btrim(expected_backup_region::text)) >= 1 AND char_length(btrim(expected_backup_region::text)) <= 64", name: "tax_practice_settings_expected_backup_region_check"
    t.check_constraint "char_length(btrim(expected_database_region::text)) >= 1 AND char_length(btrim(expected_database_region::text)) <= 64", name: "tax_practice_settings_expected_database_region_check"
    t.check_constraint "char_length(btrim(expected_scan_region::text)) >= 1 AND char_length(btrim(expected_scan_region::text)) <= 64", name: "tax_practice_settings_expected_scan_region_check"
    t.check_constraint "char_length(btrim(expected_storage_region::text)) >= 1 AND char_length(btrim(expected_storage_region::text)) <= 64", name: "tax_practice_settings_expected_storage_region_check"
    t.check_constraint "consent_retention_years >= 3 AND consent_retention_years <= 15", name: "tax_practice_settings_consent_retention_years_check"
    t.check_constraint "contractor_notice_version IS NULL OR char_length(btrim(contractor_notice_version::text)) >= 1 AND char_length(btrim(contractor_notice_version::text)) <= 50", name: "tax_practice_settings_contractor_notice_version_check"
    t.check_constraint "default_consent_expiry_days >= 1 AND default_consent_expiry_days <= 1095", name: "tax_practice_settings_default_consent_expiry_days_check"
    t.check_constraint "default_tax_year IS NULL OR default_tax_year >= 1990 AND default_tax_year <= 2100", name: "tax_practice_settings_default_tax_year_check"
    t.check_constraint "firm_address IS NULL OR char_length(firm_address) <= 500", name: "tax_practice_settings_firm_address_length"
    t.check_constraint "firm_email IS NULL OR char_length(firm_email::text) <= 320", name: "tax_practice_settings_firm_email_length"
    t.check_constraint "firm_name IS NULL OR char_length(firm_name::text) <= 200", name: "tax_practice_settings_firm_name_length"
    t.check_constraint "firm_phone IS NULL OR char_length(firm_phone::text) <= 40", name: "tax_practice_settings_firm_phone_length"
    t.check_constraint "hosting_region_policy::text = ANY (ARRAY['us_only'::character varying::text, 'us_preferred_interim_apac'::character varying::text, 'custom'::character varying::text])", name: "tax_practice_settings_hosting_region_policy_check"
    t.check_constraint "infected_file_policy::text = ANY (ARRAY['delete_immediately'::character varying::text, 'quarantine_incident_hold'::character varying::text])", name: "tax_practice_settings_infected_file_policy_check"
    t.check_constraint "intake_rejected_retention_days >= 7 AND intake_rejected_retention_days <= 365", name: "tax_practice_settings_intake_rejected_retention_days_check"
    t.check_constraint "intake_unconverted_retention_days >= 7 AND intake_unconverted_retention_days <= 365", name: "tax_practice_settings_intake_unconverted_retention_days_check"
    t.check_constraint "pdf_footer_text IS NULL OR char_length(pdf_footer_text::text) <= 300", name: "tax_practice_settings_pdf_footer_text_length"
    t.check_constraint "public_intake_abandon_hours >= 1 AND public_intake_abandon_hours <= 168", name: "tax_practice_settings_public_intake_abandon_hours_check"
    t.check_constraint "return_retention_years >= 3 AND return_retention_years <= 15", name: "tax_practice_settings_return_retention_years_check"
    t.check_constraint "transmittal_instructions IS NULL OR char_length(transmittal_instructions) <= 2000", name: "tax_practice_settings_transmittal_instructions_length"
    t.check_constraint "transmittal_prefix::text ~ '^[A-Z][A-Z0-9]{0,9}$'::text", name: "tax_practice_settings_prefix_check"
    t.check_constraint "transmittal_sequence_last >= 0 AND transmittal_sequence_last <= 999999", name: "tax_practice_settings_sequence_last_check"
    t.check_constraint "transmittal_sequence_year IS NULL OR transmittal_sequence_year >= 1990 AND transmittal_sequence_year <= 2100", name: "tax_practice_settings_sequence_year_check"
  end

  create_table "tax_return_consents", force: :cascade do |t|
    t.bigint "organization_id", null: false
    t.bigint "tax_client_id", null: false
    t.bigint "tax_return_id"
    t.integer "tax_year"
    t.string "consent_kind", null: false
    t.string "purpose_key", null: false
    t.string "recipient_name"
    t.string "disclosure_version", null: false
    t.string "disclosure_text_sha256", null: false
    t.string "signature_method", null: false
    t.string "signer_name", null: false
    t.bigint "signer_user_id"
    t.string "signer_ip_hash"
    t.string "signer_user_agent"
    t.bigint "signature_evidence_document_id"
    t.timestamptz "granted_at", null: false
    t.timestamptz "expires_at", null: false
    t.timestamptz "copy_delivered_at", null: false
    t.string "copy_delivery_channel", null: false
    t.bigint "created_by_id"
    t.timestamptz "revoked_at"
    t.bigint "revoked_by_id"
    t.string "revocation_reason"
    t.datetime "created_at", null: false
    t.datetime "updated_at", null: false
    t.text "rendered_disclosure_text"
    t.index ["created_by_id"], name: "idx_tax_return_consents_created_by", where: "(created_by_id IS NOT NULL)"
    t.index ["id", "organization_id"], name: "idx_tax_return_consents_tenant_key", unique: true
    t.index ["id", "tax_client_id", "organization_id"], name: "idx_tax_return_consents_client_tenant_key", unique: true
    t.index ["organization_id", "tax_client_id", "purpose_key", "consent_kind", "expires_at"], name: "idx_tax_return_consents_active_lookup", where: "(revoked_at IS NULL)"
    t.index ["revoked_by_id"], name: "idx_tax_return_consents_revoked_by", where: "(revoked_by_id IS NOT NULL)"
    t.index ["signature_evidence_document_id", "organization_id"], name: "idx_tax_return_consents_evidence_document", where: "(signature_evidence_document_id IS NOT NULL)"
    t.index ["signer_user_id"], name: "idx_tax_return_consents_signer_user", where: "(signer_user_id IS NOT NULL)"
    t.index ["tax_client_id", "organization_id", "id"], name: "idx_tax_return_consents_client"
    t.index ["tax_return_id", "tax_client_id", "organization_id"], name: "idx_tax_return_consents_return", where: "(tax_return_id IS NOT NULL)"
    t.check_constraint "char_length(btrim(disclosure_version::text)) >= 1 AND char_length(btrim(disclosure_version::text)) <= 50", name: "tax_return_consents_disclosure_version_check"
    t.check_constraint "char_length(btrim(signer_name::text)) >= 1 AND char_length(btrim(signer_name::text)) <= 200", name: "tax_return_consents_signer_name_check"
    t.check_constraint "consent_kind::text = 'disclosure'::text AND recipient_name IS NOT NULL AND char_length(btrim(recipient_name::text)) >= 1 AND char_length(btrim(recipient_name::text)) <= 200 OR consent_kind::text = 'use'::text AND recipient_name IS NULL", name: "tax_return_consents_recipient_check"
    t.check_constraint "consent_kind::text = 'use'::text AND (purpose_key::text = ANY (ARRAY['payroll_entity_link'::character varying::text, 'advisory_cross_service'::character varying::text])) OR consent_kind::text = 'disclosure'::text AND (purpose_key::text = ANY (ARRAY['third_party_disclosure'::character varying::text, 'portal_third_party_access'::character varying::text]))", name: "tax_return_consents_purpose_kind_check"
    t.check_constraint "consent_kind::text = ANY (ARRAY['use'::character varying::text, 'disclosure'::character varying::text])", name: "tax_return_consents_consent_kind_check"
    t.check_constraint "copy_delivery_channel::text = ANY (ARRAY['email'::character varying::text, 'portal'::character varying::text, 'in_person'::character varying::text, 'mail'::character varying::text])", name: "tax_return_consents_copy_delivery_channel_check"
    t.check_constraint "disclosure_text_sha256::text ~ '^[0-9a-f]{64}$'::text", name: "tax_return_consents_disclosure_text_sha256_check"
    t.check_constraint "expires_at > granted_at", name: "tax_return_consents_expiry_check"
    t.check_constraint "purpose_key::text <> 'payroll_entity_link'::text OR tax_return_id IS NULL AND tax_year IS NULL", name: "tax_return_consents_payroll_link_client_wide"
    t.check_constraint "purpose_key::text = ANY (ARRAY['payroll_entity_link'::character varying::text, 'advisory_cross_service'::character varying::text, 'third_party_disclosure'::character varying::text, 'portal_third_party_access'::character varying::text])", name: "tax_return_consents_purpose_key_check"
    t.check_constraint "rendered_disclosure_text IS NULL OR signature_method::text = 'portal_esign'::text AND char_length(rendered_disclosure_text) >= 1 AND char_length(rendered_disclosure_text) <= 100000", name: "tax_return_consents_rendered_disclosure_text_check"
    t.check_constraint "revocation_reason IS NULL OR char_length(revocation_reason::text) <= 500", name: "tax_return_consents_revocation_reason_check"
    t.check_constraint "revoked_at IS NOT NULL OR revoked_by_id IS NULL AND revocation_reason IS NULL", name: "tax_return_consents_revocation_check"
    t.check_constraint "signature_method::text <> 'portal_esign'::text OR signer_user_id IS NOT NULL AND signer_ip_hash IS NOT NULL AND signer_user_agent IS NOT NULL", name: "tax_return_consents_esign_evidence_check"
    t.check_constraint "signature_method::text <> 'staff_offline'::text OR signature_evidence_document_id IS NOT NULL", name: "tax_return_consents_offline_evidence_check"
    t.check_constraint "signature_method::text = ANY (ARRAY['staff_offline'::character varying::text, 'portal_esign'::character varying::text])", name: "tax_return_consents_signature_method_check"
    t.check_constraint "signer_ip_hash IS NULL OR signer_ip_hash::text ~ '^[0-9a-f]{64}$'::text", name: "tax_return_consents_signer_ip_hash_check"
    t.check_constraint "signer_user_agent IS NULL OR char_length(signer_user_agent::text) >= 1 AND char_length(signer_user_agent::text) <= 500", name: "tax_return_consents_signer_user_agent_check"
    t.check_constraint "tax_return_id IS NULL OR tax_year IS NULL", name: "tax_return_consents_scope_check"
    t.check_constraint "tax_year IS NULL OR tax_year >= 1990 AND tax_year <= 2100", name: "tax_return_consents_tax_year_check"
  end

  create_table "tax_return_documents", force: :cascade do |t|
    t.bigint "organization_id", null: false
    t.bigint "tax_client_id"
    t.bigint "tax_return_id"
    t.string "category", default: "other", null: false
    t.string "filename", null: false
    t.string "content_type", null: false
    t.bigint "byte_size", null: false
    t.string "checksum_sha256", null: false
    t.string "description"
    t.boolean "client_visible", default: false, null: false
    t.string "scan_status", default: "pending", null: false
    t.timestamptz "scanned_at"
    t.string "quarantine_key"
    t.string "storage_key"
    t.string "upload_source", default: "staff", null: false
    t.bigint "uploaded_by_id"
    t.string "legacy_uploaded_by_name"
    t.timestamptz "deleted_at"
    t.bigint "deleted_by_id"
    t.datetime "created_at", null: false
    t.datetime "updated_at", null: false
    t.uuid "tax_intake_submission_id"
    t.string "legacy_source_id"
    t.index ["deleted_by_id", "organization_id"], name: "idx_tax_return_documents_deleted_by", where: "(deleted_by_id IS NOT NULL)"
    t.index ["id", "organization_id"], name: "idx_tax_return_documents_tenant_key", unique: true
    t.index ["id", "tax_client_id", "organization_id"], name: "idx_tax_return_documents_client_tenant_key", unique: true
    t.index ["id"], name: "idx_tax_return_documents_clean_cursor", where: "(((scan_status)::text = 'clean'::text) AND (deleted_at IS NULL))"
    t.index ["organization_id", "id"], name: "idx_tax_return_documents_pending_scan", where: "(((scan_status)::text = 'pending'::text) AND (deleted_at IS NULL))"
    t.index ["organization_id", "legacy_source_id"], name: "idx_tax_return_documents_legacy_source", unique: true, where: "(legacy_source_id IS NOT NULL)"
    t.index ["organization_id", "tax_return_id", "id"], name: "idx_tax_return_documents_org_return"
    t.index ["quarantine_key"], name: "idx_tax_return_documents_quarantine_key", unique: true, where: "(quarantine_key IS NOT NULL)"
    t.index ["storage_key"], name: "idx_tax_return_documents_storage_key", unique: true, where: "(storage_key IS NOT NULL)"
    t.index ["tax_client_id", "organization_id"], name: "idx_tax_return_documents_client"
    t.index ["tax_intake_submission_id", "organization_id"], name: "idx_tax_return_documents_intake_submission", where: "(tax_intake_submission_id IS NOT NULL)"
    t.index ["tax_return_id", "tax_client_id", "organization_id"], name: "idx_tax_return_documents_return_client"
    t.index ["uploaded_by_id", "organization_id"], name: "idx_tax_return_documents_uploaded_by", where: "(uploaded_by_id IS NOT NULL)"
    t.check_constraint "byte_size >= 1 AND byte_size <= 52428800", name: "tax_return_documents_byte_size_check"
    t.check_constraint "category::text = ANY (ARRAY['w2'::character varying::text, '1099'::character varying::text, 'id'::character varying::text, 'prior_return'::character varying::text, 'draft_return'::character varying::text, 'final_return'::character varying::text, 'tax_notice'::character varying::text, 'organizer'::character varying::text, 'supporting_statement'::character varying::text, 'other'::character varying::text])", name: "tax_return_documents_category_check"
    t.check_constraint "char_length(btrim(filename::text)) >= 1 AND char_length(btrim(filename::text)) <= 255 AND filename::text !~ '[/\\\\[:cntrl:]]'::text", name: "tax_return_documents_filename_check"
    t.check_constraint "checksum_sha256::text ~ '^[0-9a-f]{64}$'::text", name: "tax_return_documents_checksum_check"
    t.check_constraint "content_type::text = ANY (ARRAY['application/pdf'::character varying::text, 'image/png'::character varying::text, 'image/jpeg'::character varying::text, 'image/webp'::character varying::text, 'text/plain'::character varying::text, 'text/csv'::character varying::text, 'application/msword'::character varying::text, 'application/vnd.ms-excel'::character varying::text, 'application/vnd.openxmlformats-officedocument.wordprocessingml.document'::character varying::text, 'application/vnd.openxmlformats-officedocument.spreadsheetml.sheet'::character varying::text])", name: "tax_return_documents_content_type_check"
    t.check_constraint "deleted_at IS NOT NULL OR deleted_by_id IS NULL", name: "tax_return_documents_deleted_by_with_deleted_at"
    t.check_constraint "deleted_at IS NOT NULL OR scan_status::text <> 'clean'::text OR storage_key IS NOT NULL AND quarantine_key IS NULL AND scanned_at IS NOT NULL", name: "tax_return_documents_clean_in_vault"
    t.check_constraint "deleted_at IS NOT NULL OR scan_status::text <> 'pending'::text OR quarantine_key IS NOT NULL", name: "tax_return_documents_pending_in_quarantine"
    t.check_constraint "deleted_at IS NULL OR client_visible = false", name: "tax_return_documents_deleted_hidden"
    t.check_constraint "description IS NULL OR char_length(description::text) <= 500", name: "tax_return_documents_description_check"
    t.check_constraint "legacy_source_id IS NULL OR char_length(btrim(legacy_source_id::text)) >= 1 AND char_length(btrim(legacy_source_id::text)) <= 200", name: "tax_return_documents_legacy_source_id_check"
    t.check_constraint "legacy_uploaded_by_name IS NULL OR char_length(legacy_uploaded_by_name::text) <= 200", name: "tax_return_documents_legacy_uploaded_by_name_check"
    t.check_constraint "quarantine_key IS NULL OR char_length(quarantine_key::text) <= 1024 AND quarantine_key::text !~ '(^|/)\\.\\.(/|$)'::text AND (COALESCE(starts_with(quarantine_key::text, ((('tax_quarantine/org/'::text || organization_id) || '/tax_returns/'::text) || tax_return_id) || '/'::text), false) OR COALESCE(starts_with(quarantine_key::text, ((('tax_quarantine/org/'::text || organization_id) || '/tax_intake/'::text) || tax_intake_submission_id) || '/'::text), false))", name: "tax_return_documents_quarantine_key_namespace"
    t.check_constraint "scan_status::text = ANY (ARRAY['not_scanned'::character varying::text, 'pending'::character varying::text, 'clean'::character varying::text, 'infected'::character varying::text, 'error'::character varying::text])", name: "tax_return_documents_scan_status_check"
    t.check_constraint "storage_key IS NULL OR char_length(storage_key::text) <= 1024 AND storage_key::text !~ '(^|/)\\.\\.(/|$)'::text AND (COALESCE(starts_with(storage_key::text, ((('tax_vault/org/'::text || organization_id) || '/tax_returns/'::text) || tax_return_id) || '/'::text), false) OR COALESCE(starts_with(storage_key::text, ((('tax_vault/org/'::text || organization_id) || '/tax_intake/'::text) || tax_intake_submission_id) || '/'::text), false))", name: "tax_return_documents_storage_key_namespace"
    t.check_constraint "storage_key IS NULL OR scan_status::text = 'clean'::text", name: "tax_return_documents_vault_only_clean"
    t.check_constraint "tax_intake_submission_id IS NULL OR byte_size <= 26214400", name: "tax_return_documents_intake_byte_size"
    t.check_constraint "tax_intake_submission_id IS NULL OR upload_source::text = 'public_intake'::text", name: "tax_return_documents_intake_source"
    t.check_constraint "tax_return_id IS NOT NULL AND tax_client_id IS NOT NULL OR tax_return_id IS NULL AND tax_client_id IS NULL AND tax_intake_submission_id IS NOT NULL", name: "tax_return_documents_attached_or_staged"
    t.check_constraint "upload_source::text = ANY (ARRAY['staff'::character varying::text, 'portal'::character varying::text, 'public_intake'::character varying::text, 'legacy_import'::character varying::text])", name: "tax_return_documents_upload_source_check"
  end

  create_table "tax_return_income_sources", force: :cascade do |t|
    t.bigint "organization_id", null: false
    t.bigint "tax_return_id", null: false
    t.string "source_type"
    t.string "payer_name", null: false
    t.text "notes"
    t.datetime "created_at", null: false
    t.datetime "updated_at", null: false
    t.string "legacy_source_id"
    t.index ["organization_id", "legacy_source_id"], name: "idx_tax_return_income_sources_legacy_source", unique: true, where: "(legacy_source_id IS NOT NULL)"
    t.index ["organization_id", "tax_return_id"], name: "idx_tax_return_income_sources_org_return"
    t.index ["tax_return_id", "organization_id"], name: "idx_tax_return_income_sources_return"
    t.check_constraint "char_length(btrim(payer_name::text)) >= 1 AND char_length(btrim(payer_name::text)) <= 200", name: "tax_return_income_sources_payer_name_check"
    t.check_constraint "legacy_source_id IS NULL OR char_length(btrim(legacy_source_id::text)) >= 1 AND char_length(btrim(legacy_source_id::text)) <= 200", name: "tax_return_income_sources_legacy_source_id_check"
    t.check_constraint "notes IS NULL OR char_length(notes) <= 2000", name: "tax_return_income_sources_notes_check"
    t.check_constraint "source_type IS NULL OR (source_type::text = ANY (ARRAY['w2'::character varying::text, '1099'::character varying::text, '1099_misc'::character varying::text, '1099_int'::character varying::text, '1099_div'::character varying::text, '1099_nec'::character varying::text, '1099_r'::character varying::text, '1099_ssa'::character varying::text, 'business'::character varying::text, 'rental'::character varying::text, 'investment'::character varying::text, 'retirement'::character varying::text, 'social_security'::character varying::text, 'other'::character varying::text]))", name: "tax_return_income_sources_source_type_check"
  end

  create_table "tax_return_workflow_events", force: :cascade do |t|
    t.bigint "organization_id", null: false
    t.bigint "tax_return_id", null: false
    t.string "event_type", null: false
    t.string "description", null: false
    t.string "old_value"
    t.string "new_value"
    t.jsonb "metadata", default: {}, null: false
    t.string "actor_type", null: false
    t.bigint "actor_user_id"
    t.string "actor_name"
    t.string "actor_email"
    t.string "legacy_actor_name"
    t.string "legacy_actor_email"
    t.timestamptz "occurred_at", default: -> { "CURRENT_TIMESTAMP" }, null: false
    t.timestamptz "created_at", default: -> { "CURRENT_TIMESTAMP" }, null: false
    t.string "legacy_source_id"
    t.index ["actor_user_id"], name: "idx_tax_return_workflow_events_actor", where: "(actor_user_id IS NOT NULL)"
    t.index ["organization_id", "legacy_source_id"], name: "idx_tax_return_workflow_events_legacy_source", unique: true, where: "(legacy_source_id IS NOT NULL)"
    t.index ["organization_id", "tax_return_id", "occurred_at"], name: "idx_tax_return_workflow_events_org_return_occurred"
    t.index ["tax_return_id", "organization_id"], name: "idx_tax_return_workflow_events_return"
    t.check_constraint "(actor_type::text = ANY (ARRAY['staff'::character varying::text, 'tax_client'::character varying::text])) AND actor_user_id IS NOT NULL OR actor_type::text = 'legacy'::text AND COALESCE(char_length(btrim(legacy_actor_name::text)), 0) >= 1 OR actor_type::text = 'system'::text", name: "tax_return_workflow_events_actor_attribution"
    t.check_constraint "actor_email IS NULL OR char_length(actor_email::text) <= 320", name: "tax_return_workflow_events_actor_email_length"
    t.check_constraint "actor_name IS NULL OR char_length(actor_name::text) <= 200", name: "tax_return_workflow_events_actor_name_length"
    t.check_constraint "actor_type::text = ANY (ARRAY['staff'::character varying::text, 'tax_client'::character varying::text, 'system'::character varying::text, 'legacy'::character varying::text])", name: "tax_return_workflow_events_actor_type_check"
    t.check_constraint "char_length(btrim(description::text)) >= 1 AND char_length(btrim(description::text)) <= 500", name: "tax_return_workflow_events_description_check"
    t.check_constraint "event_type::text ~ '^[a-z][a-z0-9_]{0,59}$'::text", name: "tax_return_workflow_events_event_type_check"
    t.check_constraint "jsonb_typeof(metadata) = 'object'::text", name: "tax_return_workflow_events_metadata_object"
    t.check_constraint "legacy_actor_email IS NULL OR char_length(legacy_actor_email::text) <= 320", name: "tax_return_workflow_events_legacy_actor_email_length"
    t.check_constraint "legacy_actor_name IS NULL OR char_length(legacy_actor_name::text) <= 200", name: "tax_return_workflow_events_legacy_actor_name_length"
    t.check_constraint "legacy_source_id IS NULL OR char_length(btrim(legacy_source_id::text)) >= 1 AND char_length(btrim(legacy_source_id::text)) <= 200", name: "tax_return_workflow_events_legacy_source_id_check"
    t.check_constraint "new_value IS NULL OR char_length(new_value::text) <= 500", name: "tax_return_workflow_events_new_value_check"
    t.check_constraint "old_value IS NULL OR char_length(old_value::text) <= 500", name: "tax_return_workflow_events_old_value_check"
  end

  create_table "tax_returns", force: :cascade do |t|
    t.bigint "organization_id", null: false
    t.bigint "tax_client_id", null: false
    t.integer "tax_year", null: false
    t.string "return_type", default: "individual", null: false
    t.string "form_type", default: "general", null: false
    t.string "jurisdiction", default: "both", null: false
    t.string "source", default: "admin_created", null: false
    t.string "priority", default: "normal", null: false
    t.date "due_on"
    t.bigint "tax_workflow_stage_id"
    t.bigint "assigned_to_id"
    t.bigint "reviewed_by_id"
    t.string "legacy_assigned_actor_name"
    t.string "legacy_reviewed_actor_name"
    t.string "filing_status", default: "not_filed", null: false
    t.timestamptz "filed_at"
    t.string "drt_confirmation"
    t.string "irs_confirmation"
    t.string "signature_status", default: "not_needed", null: false
    t.timestamptz "signature_requested_at"
    t.timestamptz "signed_at"
    t.string "tax_outcome_status", default: "unknown", null: false
    t.bigint "tax_outcome_amount_cents", default: 0, null: false
    t.text "tax_outcome_notes"
    t.bigint "base_fee_cents", default: 0, null: false
    t.jsonb "fee_line_items", default: [], null: false
    t.bigint "discount_amount_cents", default: 0, null: false
    t.text "discount_reason"
    t.bigint "amount_paid_cents", default: 0, null: false
    t.string "payment_status", default: "unpaid", null: false
    t.timestamptz "paid_at"
    t.text "payment_notes"
    t.boolean "portal_visible", default: false, null: false
    t.boolean "documents_enabled", default: true, null: false
    t.text "notes"
    t.timestamptz "received_at"
    t.timestamptz "completed_at"
    t.string "notice_category"
    t.string "notice_number"
    t.date "notice_received_on"
    t.string "payroll_notice_reference"
    t.bigint "related_tax_return_id"
    t.string "legacy_source_id"
    t.datetime "created_at", null: false
    t.datetime "updated_at", null: false
    t.bigint "linked_invoice_id"
    t.index ["id", "organization_id"], name: "idx_tax_returns_tenant_key", unique: true
    t.index ["id", "tax_client_id", "organization_id"], name: "idx_tax_returns_client_tenant_key", unique: true
    t.index ["linked_invoice_id"], name: "idx_tax_returns_linked_invoice", unique: true, where: "(linked_invoice_id IS NOT NULL)"
    t.index ["organization_id", "assigned_to_id"], name: "idx_tax_returns_org_assignee"
    t.index ["organization_id", "due_on"], name: "idx_tax_returns_org_due_on"
    t.index ["organization_id", "legacy_source_id"], name: "idx_tax_returns_legacy_source", unique: true, where: "(legacy_source_id IS NOT NULL)"
    t.index ["organization_id", "tax_client_id", "tax_year", "return_type", "form_type"], name: "idx_tax_returns_unique_work_item", unique: true
    t.index ["organization_id", "tax_workflow_stage_id"], name: "idx_tax_returns_org_stage"
    t.index ["organization_id", "tax_year", "return_type"], name: "idx_tax_returns_org_year_type"
    t.index ["related_tax_return_id", "organization_id"], name: "idx_tax_returns_related", where: "(related_tax_return_id IS NOT NULL)"
    t.index ["reviewed_by_id", "organization_id"], name: "idx_tax_returns_reviewer", where: "(reviewed_by_id IS NOT NULL)"
    t.index ["tax_client_id", "organization_id"], name: "idx_tax_returns_client"
    t.check_constraint "(signature_status::text = ANY (ARRAY['signed'::character varying::text, 'waived'::character varying::text])) OR (filing_status::text <> ALL (ARRAY['filed_drt'::character varying::text, 'filed_irs'::character varying::text, 'paper_filed'::character varying::text, 'accepted'::character varying::text, 'rejected'::character varying::text])) AND filed_at IS NULL", name: "tax_returns_signature_before_filing"
    t.check_constraint "(tax_outcome_status::text = ANY (ARRAY['refund'::character varying::text, 'tax_due'::character varying::text])) OR tax_outcome_amount_cents = 0", name: "tax_returns_tax_outcome_amount_status"
    t.check_constraint "\nCASE\n    WHEN jsonb_typeof(fee_line_items) = 'array'::text THEN jsonb_array_length(fee_line_items) <= 50 AND NOT jsonb_path_exists(fee_line_items, '$[*]?(((((((@.type() != \"object\" || !(exists (@.\"amount_cents\"))) || @.\"amount_cents\".type() != \"number\") || @.\"amount_cents\" < 0) || @.\"amount_cents\" > 99999999999) || @.\"amount_cents\" != @.\"amount_cents\".floor()) || !(exists (@.\"label\"))) || @.\"label\".type() != \"string\")'::jsonpath)\n    ELSE false\nEND", name: "tax_returns_fee_line_items_check"
    t.check_constraint "amount_paid_cents >= 0 AND amount_paid_cents <= '99999999999'::bigint", name: "tax_returns_amount_paid_cents_check"
    t.check_constraint "base_fee_cents >= 0 AND base_fee_cents <= '99999999999'::bigint", name: "tax_returns_base_fee_cents_check"
    t.check_constraint "char_length(btrim(form_type::text)) >= 1 AND char_length(btrim(form_type::text)) <= 60", name: "tax_returns_form_type_check"
    t.check_constraint "discount_amount_cents = 0 OR COALESCE(char_length(btrim(discount_reason)), 0) >= 1", name: "tax_returns_discount_reason_required"
    t.check_constraint "discount_amount_cents >= 0 AND discount_amount_cents <= '99999999999'::bigint", name: "tax_returns_discount_amount_cents_check"
    t.check_constraint "discount_reason IS NULL OR char_length(discount_reason) <= 500", name: "tax_returns_discount_reason_length"
    t.check_constraint "drt_confirmation IS NULL OR char_length(drt_confirmation::text) <= 100", name: "tax_returns_drt_confirmation_length"
    t.check_constraint "filing_status::text = ANY (ARRAY['not_filed'::character varying::text, 'ready_to_file'::character varying::text, 'filed_drt'::character varying::text, 'filed_irs'::character varying::text, 'paper_filed'::character varying::text, 'accepted'::character varying::text, 'rejected'::character varying::text])", name: "tax_returns_filing_status_check"
    t.check_constraint "irs_confirmation IS NULL OR char_length(irs_confirmation::text) <= 100", name: "tax_returns_irs_confirmation_length"
    t.check_constraint "jurisdiction::text = ANY (ARRAY['guam'::character varying::text, 'federal'::character varying::text, 'both'::character varying::text, 'other'::character varying::text])", name: "tax_returns_jurisdiction_check"
    t.check_constraint "legacy_assigned_actor_name IS NULL OR char_length(legacy_assigned_actor_name::text) <= 200", name: "tax_returns_legacy_assigned_actor_name_length"
    t.check_constraint "legacy_reviewed_actor_name IS NULL OR char_length(legacy_reviewed_actor_name::text) <= 200", name: "tax_returns_legacy_reviewed_actor_name_length"
    t.check_constraint "legacy_source_id IS NULL OR char_length(btrim(legacy_source_id::text)) >= 1 AND char_length(btrim(legacy_source_id::text)) <= 200", name: "tax_returns_legacy_source_id_check"
    t.check_constraint "notes IS NULL OR char_length(notes) <= 10000", name: "tax_returns_notes_length"
    t.check_constraint "notice_category IS NULL OR (notice_category::text = ANY (ARRAY['income_tax'::character varying::text, 'guam_grt'::character varying::text, 'other'::character varying::text]))", name: "tax_returns_notice_category_check"
    t.check_constraint "notice_number IS NULL OR char_length(notice_number::text) <= 100", name: "tax_returns_notice_number_length"
    t.check_constraint "payment_notes IS NULL OR char_length(payment_notes) <= 2000", name: "tax_returns_payment_notes_length"
    t.check_constraint "payment_status::text = ANY (ARRAY['unpaid'::character varying::text, 'partially_paid'::character varying::text, 'paid'::character varying::text, 'waived'::character varying::text])", name: "tax_returns_payment_status_check"
    t.check_constraint "payroll_notice_reference IS NULL OR char_length(payroll_notice_reference::text) <= 200", name: "tax_returns_payroll_notice_reference_length"
    t.check_constraint "priority::text = ANY (ARRAY['normal'::character varying::text, 'high'::character varying::text, 'urgent'::character varying::text])", name: "tax_returns_priority_check"
    t.check_constraint "related_tax_return_id IS NULL OR related_tax_return_id <> id", name: "tax_returns_related_not_self"
    t.check_constraint "return_type::text = 'notice'::text OR notice_category IS NULL AND notice_number IS NULL AND notice_received_on IS NULL AND payroll_notice_reference IS NULL", name: "tax_returns_notice_fields_only_on_notices"
    t.check_constraint "return_type::text = ANY (ARRAY['individual'::character varying::text, 'business'::character varying::text, 'amended'::character varying::text, 'prior_year'::character varying::text, 'extension'::character varying::text, 'notice'::character varying::text, 'other'::character varying::text])", name: "tax_returns_return_type_check"
    t.check_constraint "signature_status::text = ANY (ARRAY['not_needed'::character varying::text, 'requested'::character varying::text, 'signed'::character varying::text, 'waived'::character varying::text])", name: "tax_returns_signature_status_check"
    t.check_constraint "source::text = ANY (ARRAY['admin_created'::character varying::text, 'public_intake'::character varying::text, 'spreadsheet_import'::character varying::text, 'portal'::character varying::text, 'legacy_import'::character varying::text])", name: "tax_returns_source_check"
    t.check_constraint "tax_outcome_amount_cents >= 0 AND tax_outcome_amount_cents <= '99999999999'::bigint", name: "tax_returns_tax_outcome_amount_cents_check"
    t.check_constraint "tax_outcome_notes IS NULL OR char_length(tax_outcome_notes) <= 2000", name: "tax_returns_tax_outcome_notes_length"
    t.check_constraint "tax_outcome_status::text = ANY (ARRAY['unknown'::character varying::text, 'refund'::character varying::text, 'tax_due'::character varying::text, 'no_balance'::character varying::text])", name: "tax_returns_tax_outcome_status_check"
    t.check_constraint "tax_year >= 1990 AND tax_year <= 2100", name: "tax_returns_tax_year_check"
  end

  create_table "tax_staff_access_grants", force: :cascade do |t|
    t.bigint "organization_id", null: false
    t.bigint "user_id", null: false
    t.string "tax_role", null: false
    t.bigint "tax_user_id"
    t.string "status", default: "active", null: false
    t.bigint "granted_by_id"
    t.datetime "granted_at", null: false
    t.bigint "revoked_by_id"
    t.datetime "revoked_at"
    t.string "revocation_reason", limit: 500
    t.jsonb "metadata", default: {}, null: false
    t.datetime "created_at", null: false
    t.datetime "updated_at", null: false
    t.index ["granted_by_id"], name: "index_tax_staff_access_grants_on_granted_by_id"
    t.index ["organization_id", "status"], name: "idx_tax_staff_access_grants_org_status"
    t.index ["organization_id", "user_id"], name: "idx_tax_staff_access_grants_one_active_per_user", unique: true, where: "((status)::text = 'active'::text)"
    t.index ["organization_id"], name: "index_tax_staff_access_grants_on_organization_id"
    t.index ["revoked_by_id"], name: "index_tax_staff_access_grants_on_revoked_by_id"
    t.index ["tax_user_id"], name: "idx_tax_staff_access_grants_one_active_per_tax_user", unique: true, where: "(((status)::text = 'active'::text) AND (tax_user_id IS NOT NULL))"
    t.index ["tax_user_id"], name: "idx_tax_staff_access_grants_tax_user_id", where: "(tax_user_id IS NOT NULL)"
    t.index ["user_id", "status"], name: "idx_tax_staff_access_grants_user_status"
    t.index ["user_id"], name: "index_tax_staff_access_grants_on_user_id"
    t.check_constraint "status::text = 'active'::text AND revoked_at IS NULL AND revoked_by_id IS NULL OR status::text = 'revoked'::text AND revoked_at IS NOT NULL", name: "tax_staff_access_grants_revoked_at_consistency"
    t.check_constraint "status::text = ANY (ARRAY['active'::character varying::text, 'revoked'::character varying::text])", name: "tax_staff_access_grants_status_check"
    t.check_constraint "tax_role::text = ANY (ARRAY['admin'::character varying::text, 'employee'::character varying::text])", name: "tax_staff_access_grants_tax_role_check"
  end

  create_table "tax_tables", force: :cascade do |t|
    t.decimal "additional_medicare_rate", precision: 6, scale: 5, default: "0.009"
    t.decimal "additional_medicare_threshold", precision: 12, scale: 2, default: "200000.0"
    t.decimal "allowance_amount", precision: 10, scale: 2
    t.jsonb "bracket_data", default: [], null: false
    t.datetime "created_at", null: false
    t.string "filing_status", null: false
    t.decimal "medicare_rate", precision: 6, scale: 5, default: "0.0145", null: false
    t.string "pay_frequency", null: false
    t.decimal "ss_rate", precision: 6, scale: 5, default: "0.062", null: false
    t.decimal "ss_wage_base", precision: 12, scale: 2, null: false
    t.decimal "standard_deduction", precision: 10, scale: 2, default: "0.0"
    t.integer "tax_year", null: false
    t.datetime "updated_at", null: false
    t.string "verification_status", default: "draft", null: false
    t.index ["tax_year", "filing_status", "pay_frequency"], name: "idx_tax_tables_year_status_frequency", unique: true
    t.check_constraint "verification_status::text = ANY (ARRAY['draft'::character varying::text, 'verified'::character varying::text])", name: "legacy_tax_verification_status"
  end

  create_table "tax_transmittals", force: :cascade do |t|
    t.bigint "organization_id", null: false
    t.bigint "tax_client_id", null: false
    t.bigint "tax_return_id"
    t.string "transmittal_number", null: false
    t.integer "sequence_year"
    t.integer "sequence_number"
    t.string "status", default: "draft", null: false
    t.date "transmittal_date", null: false
    t.jsonb "items", default: [], null: false
    t.text "notes"
    t.string "recipient_name"
    t.string "recipient_email"
    t.timestamptz "sent_at"
    t.timestamptz "acknowledged_at"
    t.bigint "created_by_id"
    t.string "legacy_created_by_name"
    t.string "legacy_source_id"
    t.datetime "created_at", null: false
    t.datetime "updated_at", null: false
    t.index ["created_by_id", "organization_id"], name: "idx_tax_transmittals_created_by", where: "(created_by_id IS NOT NULL)"
    t.index ["id", "organization_id"], name: "idx_tax_transmittals_tenant_key", unique: true
    t.index ["id", "tax_client_id", "organization_id"], name: "idx_tax_transmittals_client_tenant_key", unique: true
    t.index ["organization_id", "legacy_source_id"], name: "idx_tax_transmittals_legacy_source", unique: true, where: "(legacy_source_id IS NOT NULL)"
    t.index ["organization_id", "sequence_year", "sequence_number"], name: "idx_tax_transmittals_org_sequence", unique: true, where: "(sequence_year IS NOT NULL)"
    t.index ["organization_id", "status", "created_at"], name: "idx_tax_transmittals_org_status"
    t.index ["organization_id", "transmittal_number"], name: "idx_tax_transmittals_org_number", unique: true
    t.index ["tax_client_id", "organization_id"], name: "idx_tax_transmittals_client"
    t.index ["tax_return_id", "tax_client_id", "organization_id"], name: "idx_tax_transmittals_return", where: "(tax_return_id IS NOT NULL)"
    t.check_constraint "\nCASE\n    WHEN jsonb_typeof(items) = 'array'::text THEN jsonb_array_length(items) <= 50 AND octet_length(items::text) <= 100000 AND NOT jsonb_path_exists(items, '$[*]?(((((((@.type() != \"object\" || !(exists (@.\"title\"))) || @.\"title\".type() != \"string\") || !(exists (@.\"kind\"))) || @.\"kind\".type() != \"string\") || exists (@.\"description\") && @.\"description\".type() != \"string\") || exists (@.\"quantity\") && (((@.\"quantity\".type() != \"number\" || @.\"quantity\" < 1) || @.\"quantity\" > 9999) || @.\"quantity\" != @.\"quantity\".floor())) || exists (@.\"amount_cents\") && (((@.\"amount_cents\".type() != \"number\" || @.\"amount_cents\" < 0) || @.\"amount_cents\" > 99999999999) || @.\"amount_cents\" != @.\"amount_cents\".floor()))'::jsonpath)\n    ELSE false\nEND", name: "tax_transmittals_items_check"
    t.check_constraint "legacy_created_by_name IS NULL OR char_length(legacy_created_by_name::text) <= 200", name: "tax_transmittals_legacy_created_by_name_length"
    t.check_constraint "legacy_source_id IS NULL OR char_length(btrim(legacy_source_id::text)) >= 1 AND char_length(btrim(legacy_source_id::text)) <= 200", name: "tax_transmittals_legacy_source_id_check"
    t.check_constraint "notes IS NULL OR char_length(notes) <= 5000", name: "tax_transmittals_notes_length"
    t.check_constraint "recipient_email IS NULL OR char_length(recipient_email::text) <= 320", name: "tax_transmittals_recipient_email_length"
    t.check_constraint "recipient_name IS NULL OR char_length(recipient_name::text) <= 200", name: "tax_transmittals_recipient_name_length"
    t.check_constraint "sequence_year IS NULL AND sequence_number IS NULL OR sequence_year >= 1990 AND sequence_year <= 2100 AND sequence_number >= 1 AND sequence_number <= 999999", name: "tax_transmittals_sequence_check"
    t.check_constraint "status::text = 'draft'::text AND sent_at IS NULL AND acknowledged_at IS NULL OR status::text = 'sent'::text AND sent_at IS NOT NULL AND acknowledged_at IS NULL OR status::text = 'acknowledged'::text AND sent_at IS NOT NULL AND acknowledged_at IS NOT NULL AND acknowledged_at >= sent_at", name: "tax_transmittals_status_timestamps"
    t.check_constraint "status::text = ANY (ARRAY['draft'::character varying::text, 'sent'::character varying::text, 'acknowledged'::character varying::text])", name: "tax_transmittals_status_check"
    t.check_constraint "transmittal_number::text ~ '^[A-Za-z0-9][A-Za-z0-9._-]{0,39}$'::text", name: "tax_transmittals_number_check"
  end

  create_table "tax_workflow_stages", force: :cascade do |t|
    t.bigint "organization_id", null: false
    t.string "name", null: false
    t.string "slug", null: false
    t.text "description"
    t.string "color"
    t.integer "position", default: 0, null: false
    t.boolean "notify_client", default: false, null: false
    t.boolean "is_active", default: true, null: false
    t.boolean "requires_signature_before_entry", default: false, null: false
    t.boolean "requests_signature_on_entry", default: false, null: false
    t.boolean "is_terminal", default: false, null: false
    t.string "portal_action_kind", default: "none", null: false
    t.string "platform_default_key"
    t.datetime "created_at", null: false
    t.datetime "updated_at", null: false
    t.index ["id", "organization_id"], name: "idx_tax_workflow_stages_tenant_key", unique: true
    t.index ["organization_id", "is_active", "position"], name: "idx_tax_workflow_stages_org_active"
    t.index ["organization_id", "platform_default_key"], name: "idx_tax_workflow_stages_org_default_key", unique: true, where: "(platform_default_key IS NOT NULL)"
    t.index ["organization_id", "slug"], name: "idx_tax_workflow_stages_org_slug", unique: true
    t.check_constraint "\"position\" >= 0 AND \"position\" <= 10000", name: "tax_workflow_stages_position_check"
    t.check_constraint "char_length(btrim(name::text)) >= 1 AND char_length(btrim(name::text)) <= 80", name: "tax_workflow_stages_name_check"
    t.check_constraint "color IS NULL OR color::text ~ '^#[0-9A-Fa-f]{6}$'::text", name: "tax_workflow_stages_color_check"
    t.check_constraint "description IS NULL OR char_length(description) <= 500", name: "tax_workflow_stages_description_check"
    t.check_constraint "platform_default_key IS NULL OR platform_default_key::text ~ '^[a-z][a-z0-9_]{0,59}$'::text", name: "tax_workflow_stages_platform_default_key_check"
    t.check_constraint "portal_action_kind::text = ANY (ARRAY['none'::character varying::text, 'documents_needed'::character varying::text, 'ready_to_sign'::character varying::text, 'ready_for_pickup'::character varying::text])", name: "tax_workflow_stages_portal_action_kind_check"
    t.check_constraint "slug::text ~ '^[a-z][a-z0-9_]{0,59}$'::text", name: "tax_workflow_stages_slug_check"
  end

  create_table "tenant_domains", force: :cascade do |t|
    t.bigint "tenant_site_id", null: false
    t.bigint "organization_id", null: false
    t.bigint "company_id"
    t.virtual "company_scope_id", type: :bigint, as: "COALESCE(company_id, (0)::bigint)", stored: true
    t.string "hostname", null: false
    t.string "dns_status", default: "pending", null: false
    t.string "ssl_status", default: "pending", null: false
    t.string "verification_token", null: false
    t.timestamptz "claim_expires_at"
    t.timestamptz "verified_at"
    t.timestamptz "dangling_dns_warning_at"
    t.boolean "is_primary", default: false, null: false
    t.datetime "created_at", null: false
    t.datetime "updated_at", null: false
    t.index "lower((hostname)::text)", name: "idx_tenant_domains_verified_hostname", unique: true, where: "((dns_status)::text = 'verified'::text)"
    t.index "tenant_site_id, lower((hostname)::text)", name: "idx_tenant_domains_site_active_hostname", unique: true, where: "((dns_status)::text <> ALL (ARRAY[('removed'::character varying)::text, ('expired'::character varying)::text]))"
    t.index ["dns_status", "claim_expires_at"], name: "idx_tenant_domains_pending_expiry", where: "((dns_status)::text = 'pending'::text)"
    t.index ["organization_id", "company_scope_id", "tenant_site_id"], name: "idx_tenant_domains_scope"
    t.check_constraint "char_length(verification_token::text) >= 16 AND char_length(verification_token::text) <= 128", name: "tenant_domains_verification_token_check"
    t.check_constraint "dns_status::text <> 'pending'::text OR claim_expires_at IS NOT NULL", name: "tenant_domains_pending_claim_expires_at_check"
    t.check_constraint "dns_status::text <> 'verified'::text OR verified_at IS NOT NULL", name: "tenant_domains_verified_at_check"
    t.check_constraint "dns_status::text = ANY (ARRAY['pending'::character varying::text, 'verified'::character varying::text, 'failed'::character varying::text, 'expired'::character varying::text, 'removed'::character varying::text])", name: "tenant_domains_dns_status_check"
    t.check_constraint "hostname::text = lower(hostname::text) AND hostname::text ~ '^[a-z0-9]([a-z0-9-]{0,61}[a-z0-9])?(\\.[a-z0-9]([a-z0-9-]{0,61}[a-z0-9])?)+$'::text AND char_length(hostname::text) <= 253", name: "tenant_domains_hostname_check"
    t.check_constraint "ssl_status::text = ANY (ARRAY['pending'::character varying::text, 'active'::character varying::text, 'failed'::character varying::text, 'removed'::character varying::text])", name: "tenant_domains_ssl_status_check"
  end

  create_table "tenant_site_pages", force: :cascade do |t|
    t.bigint "tenant_site_id", null: false
    t.bigint "organization_id", null: false
    t.bigint "company_id"
    t.virtual "company_scope_id", type: :bigint, as: "COALESCE(company_id, (0)::bigint)", stored: true
    t.string "page_key", null: false
    t.string "title", null: false
    t.string "slug", null: false
    t.string "seo_title"
    t.string "seo_description"
    t.jsonb "sections", default: [], null: false
    t.integer "position", default: 0, null: false
    t.boolean "visible", default: true, null: false
    t.datetime "created_at", null: false
    t.datetime "updated_at", null: false
    t.index ["organization_id", "company_scope_id", "tenant_site_id"], name: "idx_tenant_site_pages_scope"
    t.index ["tenant_site_id", "page_key"], name: "idx_tenant_site_pages_site_page_key", unique: true
    t.index ["tenant_site_id", "slug"], name: "idx_tenant_site_pages_site_slug", unique: true
    t.check_constraint "\"position\" >= 0", name: "tenant_site_pages_position_check"
    t.check_constraint "char_length(btrim(title::text)) >= 1 AND char_length(btrim(title::text)) <= 200", name: "tenant_site_pages_title_check"
    t.check_constraint "jsonb_typeof(sections) = 'array'::text AND jsonb_array_length(sections) <= 30 AND octet_length(sections::text) <= 200000", name: "tenant_site_pages_sections_array"
    t.check_constraint "page_key::text = ANY (ARRAY['home'::character varying::text, 'about'::character varying::text, 'services'::character varying::text, 'resource'::character varying::text, 'contact'::character varying::text])", name: "tenant_site_pages_page_key_check"
    t.check_constraint "seo_description IS NULL OR char_length(seo_description::text) <= 500", name: "tenant_site_pages_seo_description_length"
    t.check_constraint "seo_title IS NULL OR char_length(seo_title::text) <= 200", name: "tenant_site_pages_seo_title_length"
    t.check_constraint "slug::text ~ '^(/|[a-z0-9]+(?:-[a-z0-9]+)*)$'::text AND char_length(slug::text) <= 100", name: "tenant_site_pages_slug_check"
  end

  create_table "tenant_site_releases", force: :cascade do |t|
    t.bigint "tenant_site_id", null: false
    t.bigint "organization_id", null: false
    t.bigint "company_id"
    t.virtual "company_scope_id", type: :bigint, as: "COALESCE(company_id, (0)::bigint)", stored: true
    t.integer "version_number", null: false
    t.string "status", default: "building", null: false
    t.jsonb "snapshot", default: {}, null: false
    t.bigint "published_by_id"
    t.timestamptz "published_at"
    t.string "deploy_id"
    t.string "deploy_url"
    t.text "notes"
    t.datetime "created_at", null: false
    t.datetime "updated_at", null: false
    t.index ["id", "tenant_site_id", "organization_id", "company_scope_id"], name: "idx_tenant_site_releases_scope_key", unique: true
    t.index ["organization_id", "company_scope_id", "tenant_site_id"], name: "idx_tenant_site_releases_scope"
    t.index ["tenant_site_id", "version_number"], name: "idx_tenant_site_releases_site_version", unique: true
    t.check_constraint "deploy_id IS NULL OR char_length(deploy_id::text) <= 200", name: "tenant_site_releases_deploy_id_length"
    t.check_constraint "deploy_url IS NULL OR char_length(deploy_url::text) <= 500", name: "tenant_site_releases_deploy_url_length"
    t.check_constraint "jsonb_typeof(snapshot) = 'object'::text AND octet_length(snapshot::text) <= 500000", name: "tenant_site_releases_snapshot_object"
    t.check_constraint "notes IS NULL OR char_length(notes) <= 2000", name: "tenant_site_releases_notes_length"
    t.check_constraint "status::text = ANY (ARRAY['building'::character varying::text, 'live'::character varying::text, 'failed'::character varying::text, 'rolled_back'::character varying::text, 'unpublished'::character varying::text])", name: "tenant_site_releases_status_check"
    t.check_constraint "version_number > 0", name: "tenant_site_releases_version_number_check"
  end

  create_table "tenant_sites", force: :cascade do |t|
    t.bigint "organization_id", null: false
    t.bigint "company_id"
    t.virtual "company_scope_id", type: :bigint, as: "COALESCE(company_id, (0)::bigint)", stored: true
    t.string "site_host_label", null: false
    t.string "template_key", null: false
    t.string "status", default: "draft", null: false
    t.jsonb "branding", default: {}, null: false
    t.jsonb "seo_metadata", default: {}, null: false
    t.bigint "published_release_id"
    t.timestamptz "first_published_at"
    t.datetime "created_at", null: false
    t.datetime "updated_at", null: false
    t.index "lower((site_host_label)::text)", name: "idx_tenant_sites_lower_site_host_label", unique: true
    t.index ["company_id"], name: "idx_tenant_sites_one_company_site", unique: true, where: "(company_id IS NOT NULL)"
    t.index ["id", "organization_id", "company_scope_id"], name: "idx_tenant_sites_scope_key", unique: true
    t.index ["organization_id", "company_id"], name: "idx_tenant_sites_org_company"
    t.index ["organization_id"], name: "idx_tenant_sites_one_org_site", unique: true, where: "(company_id IS NULL)"
    t.check_constraint "jsonb_typeof(branding) = 'object'::text AND octet_length(branding::text) <= 32768", name: "tenant_sites_branding_object"
    t.check_constraint "jsonb_typeof(seo_metadata) = 'object'::text AND octet_length(seo_metadata::text) <= 16384", name: "tenant_sites_seo_metadata_object"
    t.check_constraint "site_host_label::text ~ '^[a-z0-9]([a-z0-9-]{0,61}[a-z0-9])?$'::text AND \"left\"(site_host_label::text, 4) <> 'xn--'::text", name: "tenant_sites_site_host_label_check"
    t.check_constraint "status::text <> 'published'::text OR first_published_at IS NOT NULL", name: "tenant_sites_published_requires_first_published_at"
    t.check_constraint "status::text = ANY (ARRAY['draft'::character varying::text, 'published'::character varying::text, 'unpublished'::character varying::text])", name: "tenant_sites_status_check"
    t.check_constraint "template_key::text = ANY (ARRAY['accounting_tax_firm'::character varying::text, 'employer_business'::character varying::text])", name: "tenant_sites_template_key_check"
  end

  create_table "time_tracking_category_mappings", force: :cascade do |t|
    t.bigint "company_id", null: false
    t.datetime "created_at", null: false
    t.string "earning_label"
    t.text "evidence", null: false
    t.string "fallback_earning_label"
    t.boolean "historical_attribution", default: false, null: false
    t.jsonb "historical_run_limits", default: {}, null: false
    t.jsonb "historical_employee_ids", default: [], null: false
    t.date "history_through_on"
    t.boolean "import_enabled", default: false, null: false
    t.text "reason", null: false
    t.bigint "reviewed_by_id", null: false
    t.string "source_category_key", null: false
    t.bigint "time_tracking_source_id", null: false
    t.datetime "updated_at", null: false
    t.index ["company_id"], name: "index_time_tracking_category_mappings_on_company_id"
    t.index ["reviewed_by_id"], name: "index_time_tracking_category_mappings_on_reviewed_by_id"
    t.index ["time_tracking_source_id", "source_category_key"], name: "idx_source_category_mapping", unique: true
    t.index ["time_tracking_source_id"], name: "idx_on_time_tracking_source_id_8ce84bd549"
  end

  create_table "time_tracking_classification_reconciliations", force: :cascade do |t|
    t.string "check_number", null: false
    t.bigint "company_id", null: false
    t.datetime "created_at", null: false
    t.bigint "created_by_id", null: false
    t.bigint "employee_id", null: false
    t.decimal "gross_wage_difference", precision: 12, scale: 2, null: false
    t.text "note", null: false
    t.bigint "pay_period_id", null: false
    t.date "payment_effective_on", null: false
    t.bigint "payroll_item_id", null: false
    t.decimal "payroll_overtime_hours", precision: 8, scale: 2, null: false
    t.decimal "payroll_regular_hours", precision: 8, scale: 2, null: false
    t.jsonb "source_entries", default: [], null: false
    t.decimal "source_overtime_hours", precision: 8, scale: 2, null: false
    t.decimal "source_regular_hours", precision: 8, scale: 2, null: false
    t.uuid "source_user_uuid", null: false
    t.string "status", default: "pending", null: false
    t.bigint "time_tracking_source_id", null: false
    t.datetime "updated_at", null: false
    t.index ["company_id"], name: "idx_on_company_id_879e10400d"
    t.index ["created_by_id"], name: "idx_on_created_by_id_b38983023e"
    t.index ["employee_id"], name: "idx_on_employee_id_37c38adfe5"
    t.index ["pay_period_id"], name: "idx_on_pay_period_id_bc8b0e1c9d"
    t.index ["payroll_item_id"], name: "idx_classification_reconciliations_item", unique: true
    t.index ["time_tracking_source_id"], name: "idx_classification_reconciliations_source"
    t.check_constraint "(source_regular_hours + source_overtime_hours) = (payroll_regular_hours + payroll_overtime_hours)", name: "classification_reconciliation_total_hours"
    t.check_constraint "status::text = ANY (ARRAY['pending'::character varying::text, 'complete'::character varying::text])", name: "classification_reconciliation_status"
  end

  create_table "time_tracking_correction_dispositions", force: :cascade do |t|
    t.string "batch_checksum", null: false
    t.string "batch_id", null: false
    t.bigint "company_id", null: false
    t.bigint "corrective_payroll_item_id", null: false
    t.datetime "created_at", null: false
    t.bigint "created_by_id", null: false
    t.string "line_key", null: false
    t.jsonb "line_snapshot", null: false
    t.bigint "original_allocation_id", null: false
    t.decimal "overtime_hours", precision: 12, scale: 2, null: false
    t.string "proof_digest", null: false
    t.string "reason", null: false
    t.decimal "regular_hours", precision: 12, scale: 2, null: false
    t.string "source_instance_id", null: false
    t.string "source_kind", null: false
    t.string "source_time_entry_id", null: false
    t.string "source_user_id", null: false
    t.string "source_user_uuid", null: false
    t.bigint "time_tracking_import_id", null: false
    t.bigint "time_tracking_source_id", null: false
    t.decimal "total_hours", precision: 12, scale: 2, null: false
    t.datetime "updated_at", null: false
    t.index ["company_id"], name: "index_time_tracking_correction_dispositions_on_company_id"
    t.index ["corrective_payroll_item_id"], name: "idx_correction_disposition_corrective_item", unique: true
    t.index ["corrective_payroll_item_id"], name: "idx_on_corrective_payroll_item_id_aed6f65222"
    t.index ["created_by_id"], name: "index_time_tracking_correction_dispositions_on_created_by_id"
    t.index ["original_allocation_id"], name: "idx_on_original_allocation_id_20151555dc"
    t.index ["time_tracking_import_id"], name: "idx_on_time_tracking_import_id_215cf8da20"
    t.index ["time_tracking_source_id", "source_instance_id", "batch_id", "source_time_entry_id", "line_key"], name: "idx_correction_disposition_exact_line", unique: true
    t.index ["time_tracking_source_id"], name: "idx_on_time_tracking_source_id_1f1c8f6a34"
    t.check_constraint "source_kind::text = 'correction'::text AND total_hours = (regular_hours + overtime_hours) AND total_hours < 0::numeric AND regular_hours <= 0::numeric AND overtime_hours <= 0::numeric", name: "correction_disposition_signed_hours"
  end

  create_table "time_tracking_correction_receipts", force: :cascade do |t|
    t.datetime "created_at", null: false
    t.datetime "delivered_at"
    t.datetime "enqueued_at"
    t.string "event_id", null: false
    t.text "last_error"
    t.jsonb "payload", null: false
    t.bigint "time_tracking_correction_disposition_id", null: false
    t.datetime "updated_at", null: false
    t.index ["event_id"], name: "index_time_tracking_correction_receipts_on_event_id", unique: true
    t.index ["time_tracking_correction_disposition_id"], name: "idx_correction_receipt_disposition", unique: true
  end

  create_table "time_tracking_delegations", force: :cascade do |t|
    t.bigint "company_id", null: false
    t.datetime "created_at", null: false
    t.bigint "time_tracking_source_id", null: false
    t.text "token", null: false
    t.datetime "updated_at", null: false
    t.bigint "user_id", null: false
    t.index ["company_id"], name: "index_time_tracking_delegations_on_company_id"
    t.index ["id", "company_id"], name: "idx_time_tracking_delegations_tenant_key", unique: true
    t.index ["time_tracking_source_id", "user_id"], name: "idx_time_tracking_delegations_source_user", unique: true
    t.index ["time_tracking_source_id"], name: "index_time_tracking_delegations_on_time_tracking_source_id"
    t.index ["user_id"], name: "index_time_tracking_delegations_on_user_id"
  end

  create_table "time_tracking_earning_choices", force: :cascade do |t|
    t.datetime "created_at", null: false
    t.bigint "employee_id", null: false
    t.bigint "employee_wage_rate_id", null: false
    t.jsonb "rate_snapshot", null: false
    t.bigint "reviewed_by_id", null: false
    t.string "source_category_key", null: false
    t.bigint "time_tracking_source_id", null: false
    t.datetime "updated_at", null: false
    t.bigint "company_id", null: false
    t.index ["company_id", "employee_id"], name: "idx_on_company_id_employee_id_28efca9222"
    t.index ["employee_id"], name: "index_time_tracking_earning_choices_on_employee_id"
    t.index ["employee_wage_rate_id"], name: "index_time_tracking_earning_choices_on_employee_wage_rate_id"
    t.index ["reviewed_by_id"], name: "index_time_tracking_earning_choices_on_reviewed_by_id"
    t.index ["time_tracking_source_id", "employee_id", "source_category_key"], name: "idx_time_earning_choice_dimension", unique: true
    t.index ["time_tracking_source_id"], name: "index_time_tracking_earning_choices_on_time_tracking_source_id"
  end

  create_table "time_tracking_employee_mappings", force: :cascade do |t|
    t.bigint "company_id", null: false
    t.datetime "created_at", null: false
    t.bigint "employee_id", null: false
    t.string "source_display_name"
    t.string "source_email"
    t.string "source_user_id", null: false
    t.uuid "source_user_uuid"
    t.bigint "time_tracking_source_id", null: false
    t.datetime "updated_at", null: false
    t.index ["company_id", "time_tracking_source_id", "employee_id"], name: "idx_time_tracking_mappings_unique_employee", unique: true, where: "(source_user_uuid IS NOT NULL)"
    t.index ["company_id", "time_tracking_source_id", "source_user_id"], name: "idx_time_tracking_mappings_unique_source_user", unique: true
    t.index ["company_id", "time_tracking_source_id", "source_user_uuid"], name: "idx_time_tracking_mappings_unique_source_uuid", unique: true, where: "(source_user_uuid IS NOT NULL)"
    t.index ["company_id"], name: "index_time_tracking_employee_mappings_on_company_id"
    t.index ["employee_id"], name: "index_time_tracking_employee_mappings_on_employee_id"
    t.index ["time_tracking_source_id"], name: "idx_on_time_tracking_source_id_27610db0b2"
  end

  create_table "time_tracking_entry_allocations", force: :cascade do |t|
    t.jsonb "category_snapshot", default: {}, null: false
    t.bigint "company_id", null: false
    t.datetime "created_at", null: false
    t.jsonb "earning_snapshot", default: {}, null: false
    t.bigint "employee_id", null: false
    t.string "line_key", null: false
    t.date "original_work_date", null: false
    t.decimal "overtime_hours", precision: 10, scale: 2, null: false
    t.bigint "pay_period_id", null: false
    t.bigint "payroll_item_id", null: false
    t.decimal "regular_hours", precision: 10, scale: 2, null: false
    t.string "source_kind", null: false
    t.string "source_time_entry_id", null: false
    t.string "source_user_id", null: false
    t.uuid "source_user_uuid"
    t.bigint "time_tracking_import_id", null: false
    t.bigint "time_tracking_source_id", null: false
    t.decimal "total_hours", precision: 10, scale: 2, null: false
    t.datetime "updated_at", null: false
    t.index ["company_id"], name: "index_time_tracking_entry_allocations_on_company_id"
    t.index ["employee_id"], name: "index_time_tracking_entry_allocations_on_employee_id"
    t.index ["pay_period_id", "employee_id"], name: "idx_time_tracking_allocations_period_employee"
    t.index ["pay_period_id"], name: "index_time_tracking_entry_allocations_on_pay_period_id"
    t.index ["payroll_item_id"], name: "index_time_tracking_entry_allocations_on_payroll_item_id"
    t.index ["time_tracking_import_id", "source_time_entry_id", "line_key"], name: "idx_time_tracking_allocations_unique_line", unique: true
    t.index ["time_tracking_import_id"], name: "idx_on_time_tracking_import_id_2296efcf6f"
    t.index ["time_tracking_source_id", "source_time_entry_id"], name: "idx_time_tracking_allocations_source_entry"
    t.index ["time_tracking_source_id"], name: "idx_on_time_tracking_source_id_73a6f85c95"
    t.check_constraint "source_kind::text = ANY (ARRAY['current'::character varying::text, 'carryover'::character varying::text, 'correction'::character varying::text])", name: "time_tracking_entry_allocations_source_kind_check"
    t.check_constraint "total_hours = (regular_hours + overtime_hours)", name: "time_tracking_entry_allocations_hours_reconcile"
  end

  create_table "time_tracking_financial_correction_links", force: :cascade do |t|
    t.datetime "accepted_at"
    t.jsonb "accepted_receipt", default: {}, null: false
    t.uuid "command_id", null: false
    t.datetime "created_at", null: false
    t.uuid "event_id", null: false
    t.bigint "original_allocation_id", null: false
    t.jsonb "payload", null: false
    t.bigint "payroll_item_id", null: false
    t.bigint "predecessor_payroll_item_id", null: false
    t.string "request_digest", null: false
    t.datetime "updated_at", null: false
    t.bigint "company_id", null: false
    t.index ["command_id"], name: "index_time_tracking_financial_correction_links_on_command_id", unique: true
    t.index ["company_id", "payroll_item_id"], name: "idx_on_company_id_payroll_item_id_b591709100"
    t.index ["event_id"], name: "index_time_tracking_financial_correction_links_on_event_id", unique: true
    t.index ["original_allocation_id", "payroll_item_id"], name: "idx_financial_source_successor_item", unique: true
    t.index ["original_allocation_id", "predecessor_payroll_item_id"], name: "idx_financial_source_successor_generation", unique: true
    t.index ["original_allocation_id"], name: "idx_on_original_allocation_id_1f837b81e5"
    t.index ["payroll_item_id"], name: "idx_on_payroll_item_id_ee01f8f68a"
    t.index ["predecessor_payroll_item_id"], name: "idx_on_predecessor_payroll_item_id_704d8c377d"
    t.check_constraint "accepted_receipt = '{}'::jsonb AND accepted_at IS NULL OR jsonb_typeof(accepted_receipt) = 'object'::text AND accepted_receipt <> '{}'::jsonb AND accepted_at IS NOT NULL", name: "financial_source_acceptance_pair"
  end

  create_table "time_tracking_imports", force: :cascade do |t|
    t.datetime "applied_at"
    t.bigint "applied_by_id"
    t.string "contract_version"
    t.datetime "created_at", null: false
    t.date "end_date", null: false
    t.string "external_batch_checksum"
    t.string "external_batch_id"
    t.date "fetch_end_date", null: false
    t.date "fetch_start_date", null: false
    t.text "negative_adjustment_acknowledgement"
    t.bigint "pay_period_id", null: false
    t.jsonb "processed_payload", default: {}, null: false
    t.jsonb "raw_payload", default: {}, null: false
    t.datetime "reconciled_at"
    t.bigint "reconciled_by_id"
    t.jsonb "reconciliation_exceptions", default: [], null: false
    t.text "reconciliation_note"
    t.datetime "source_cutoff_at"
    t.string "source_payload_hash", null: false
    t.datetime "source_processing_event_occurred_at"
    t.string "source_processing_status"
    t.text "source_processing_sync_error"
    t.datetime "source_processing_synced_at"
    t.date "start_date", null: false
    t.string "status", default: "previewed", null: false
    t.bigint "time_tracking_source_id", null: false
    t.datetime "updated_at", null: false
    t.jsonb "warnings", default: [], null: false
    t.bigint "company_id", null: false
    t.index ["applied_by_id"], name: "index_time_tracking_imports_on_applied_by_id"
    t.index ["company_id", "pay_period_id"], name: "index_time_tracking_imports_on_company_id_and_pay_period_id"
    t.index ["pay_period_id", "time_tracking_source_id", "start_date", "end_date", "source_payload_hash"], name: "idx_time_tracking_imports_idempotency", unique: true
    t.index ["pay_period_id"], name: "index_time_tracking_imports_on_pay_period_id"
    t.index ["reconciled_by_id"], name: "index_time_tracking_imports_on_reconciled_by_id"
    t.index ["source_processing_status"], name: "index_time_tracking_imports_on_source_processing_status"
    t.index ["time_tracking_source_id", "external_batch_id"], name: "idx_time_tracking_imports_unique_external_batch", unique: true, where: "(external_batch_id IS NOT NULL)"
    t.index ["time_tracking_source_id"], name: "index_time_tracking_imports_on_time_tracking_source_id"
    t.check_constraint "external_batch_id IS NULL AND external_batch_checksum IS NULL AND contract_version IS NULL AND source_cutoff_at IS NULL OR external_batch_id IS NOT NULL AND external_batch_checksum IS NOT NULL AND contract_version IS NOT NULL AND source_cutoff_at IS NOT NULL", name: "time_tracking_imports_batch_provenance_complete"
  end

  create_table "time_tracking_late_hours_runs", force: :cascade do |t|
    t.bigint "adjustment_pay_period_id", null: false
    t.datetime "applied_at"
    t.jsonb "batch_payload", default: {}, null: false
    t.uuid "command_id", null: false
    t.bigint "company_id", null: false
    t.datetime "created_at", null: false
    t.bigint "created_by_id", null: false
    t.text "last_error"
    t.bigint "origin_pay_period_id", null: false
    t.jsonb "rate_snapshot", default: [], null: false
    t.jsonb "request_payload", default: {}, null: false
    t.jsonb "resolution", default: {}, null: false
    t.datetime "resolved_at"
    t.bigint "resolved_by_id"
    t.jsonb "selection_snapshot", default: [], null: false
    t.string "state", default: "pending", null: false
    t.bigint "time_tracking_source_id", null: false
    t.datetime "updated_at", null: false
    t.index ["adjustment_pay_period_id"], name: "idx_on_adjustment_pay_period_id_961c392589", unique: true
    t.index ["company_id"], name: "index_time_tracking_late_hours_runs_on_company_id"
    t.index ["created_by_id"], name: "index_time_tracking_late_hours_runs_on_created_by_id"
    t.index ["origin_pay_period_id"], name: "index_time_tracking_late_hours_runs_on_origin_pay_period_id"
    t.index ["resolved_by_id"], name: "index_time_tracking_late_hours_runs_on_resolved_by_id"
    t.index ["time_tracking_source_id", "command_id"], name: "idx_late_hours_source_command", unique: true
    t.index ["time_tracking_source_id"], name: "index_time_tracking_late_hours_runs_on_time_tracking_source_id"
    t.check_constraint "state::text = ANY (ARRAY['pending'::character varying::text, 'ambiguous'::character varying::text, 'reconciliation_required'::character varying::text, 'applied'::character varying::text, 'rejected'::character varying::text, 'cancelled'::character varying::text])", name: "late_hours_recovery_state"
  end

  create_table "time_tracking_legacy_identity_bindings", force: :cascade do |t|
    t.string "accepted_manifest_sha256", limit: 64, null: false
    t.bigint "approved_by_id", null: false
    t.string "batch_checksum", limit: 64, null: false
    t.bigint "company_id", null: false
    t.datetime "created_at", null: false
    t.bigint "employee_id", null: false
    t.string "external_batch_id", null: false
    t.date "original_work_date", null: false
    t.string "release_owner", null: false
    t.uuid "source_instance_id", null: false
    t.string "source_line_key", null: false
    t.string "source_time_entry_id", null: false
    t.integer "source_time_entry_version", null: false
    t.decimal "source_total_hours", precision: 8, scale: 2, null: false
    t.string "source_user_id", null: false
    t.uuid "source_user_uuid", null: false
    t.bigint "time_tracking_employee_mapping_id", null: false
    t.bigint "time_tracking_entry_allocation_id", null: false
    t.bigint "time_tracking_source_id", null: false
    t.index ["approved_by_id"], name: "index_time_tracking_legacy_identity_bindings_on_approved_by_id"
    t.index ["company_id"], name: "index_time_tracking_legacy_identity_bindings_on_company_id"
    t.index ["employee_id"], name: "index_time_tracking_legacy_identity_bindings_on_employee_id"
    t.index ["time_tracking_employee_mapping_id"], name: "idx_legacy_binding_mapping"
    t.index ["time_tracking_entry_allocation_id"], name: "idx_legacy_binding_allocation", unique: true
    t.index ["time_tracking_source_id"], name: "idx_legacy_binding_source"
    t.check_constraint "source_time_entry_version >= 0 AND batch_checksum::text ~ '^[0-9a-f]{64}$'::text AND accepted_manifest_sha256::text ~ '^[0-9a-f]{64}$'::text AND length(btrim(release_owner::text)) > 0", name: "legacy_identity_binding_evidence_shape"
  end

  create_table "time_tracking_lock_rollout_selections", force: :cascade do |t|
    t.jsonb "historical_import_review", default: {}, null: false
    t.string "actor", null: false
    t.datetime "created_at", null: false
    t.text "reason", null: false
    t.date "starts_on", null: false
    t.bigint "time_tracking_source_id", null: false
    t.index ["time_tracking_source_id"], name: "idx_on_time_tracking_source_id_398dd57ac0", unique: true
    t.check_constraint "(EXTRACT(day FROM starts_on) = ANY (ARRAY[1::numeric, 16::numeric])) AND length(TRIM(BOTH FROM actor)) > 0 AND length(TRIM(BOTH FROM reason)) >= 10", name: "initial_time_tracking_lock_rollout_valid"
  end

  create_table "time_tracking_manual_allocations", force: :cascade do |t|
    t.bigint "classification_reconciliation_id"
    t.uuid "commit_command_id", null: false
    t.bigint "company_id", null: false
    t.datetime "created_at", null: false
    t.bigint "created_by_id", null: false
    t.bigint "employee_id", null: false
    t.uuid "issue_command_id", null: false
    t.text "last_sync_error"
    t.datetime "last_synced_at"
    t.date "original_work_date", null: false
    t.decimal "overtime_hours", precision: 8, scale: 2, null: false
    t.bigint "pay_period_id", null: false
    t.jsonb "payment_cancellation_intent", default: {}, null: false
    t.jsonb "payment_cancellation_receipts", default: [], null: false
    t.jsonb "payment_issue_intent", default: {}, null: false
    t.bigint "payroll_item_id", null: false
    t.text "reconciliation_note", null: false
    t.decimal "regular_hours", precision: 8, scale: 2, null: false
    t.string "remote_allocation_id"
    t.integer "remote_version"
    t.string "source_time_entry_id", null: false
    t.integer "source_time_entry_version", null: false
    t.uuid "source_user_uuid", null: false
    t.string "status", default: "pending_commit", null: false
    t.bigint "time_tracking_source_id", null: false
    t.datetime "updated_at", null: false
    t.uuid "void_command_id", null: false
    t.string "source_payment_attestation_id"
    t.jsonb "payment_resolution_intent", default: {}, null: false
    t.jsonb "payment_resolution_receipt", default: {}, null: false
    t.index ["classification_reconciliation_id"], name: "idx_manual_allocations_classification_reconciliation"
    t.index ["commit_command_id"], name: "index_time_tracking_manual_allocations_on_commit_command_id", unique: true
    t.index ["company_id"], name: "index_time_tracking_manual_allocations_on_company_id"
    t.index ["created_by_id"], name: "index_time_tracking_manual_allocations_on_created_by_id"
    t.index ["employee_id"], name: "index_time_tracking_manual_allocations_on_employee_id"
    t.index ["issue_command_id"], name: "index_time_tracking_manual_allocations_on_issue_command_id", unique: true
    t.index ["pay_period_id"], name: "index_time_tracking_manual_allocations_on_pay_period_id"
    t.index ["payroll_item_id"], name: "index_time_tracking_manual_allocations_on_payroll_item_id"
    t.index ["time_tracking_source_id", "source_payment_attestation_id"], name: "index_manual_allocations_on_source_payment_attestation", unique: true
    t.index ["time_tracking_source_id", "source_time_entry_id", "payroll_item_id"], name: "index_manual_time_allocations_on_source_entry_and_item", unique: true
    t.index ["time_tracking_source_id"], name: "idx_on_time_tracking_source_id_e71b0095b1"
    t.index ["void_command_id"], name: "index_time_tracking_manual_allocations_on_void_command_id", unique: true
    t.check_constraint "regular_hours >= 0::numeric AND overtime_hours >= 0::numeric AND (regular_hours + overtime_hours) > 0::numeric", name: "manual_time_allocation_positive_hours"
    t.check_constraint "status::text = ANY (ARRAY['pending_commit'::character varying::text, 'committed'::character varying::text, 'issued'::character varying::text, 'voided'::character varying::text])", name: "manual_time_allocation_status"
  end

  create_table "time_tracking_sources", force: :cascade do |t|
    t.boolean "active", default: true, null: false
    t.string "authorization_origin"
    t.string "base_url", null: false
    t.bigint "company_id", null: false
    t.uuid "connection_uuid", default: -> { "gen_random_uuid()" }, null: false
    t.datetime "created_at", null: false
    t.date "cutoff_enforcement_starts_on", default: "2026-10-16"
    t.jsonb "payroll_calendar_source_state", default: {}, null: false
    t.string "expected_source_instance_id"
    t.boolean "historical_reconciliation_required", default: false, null: false
    t.datetime "identity_verified_at"
    t.datetime "last_synced_at"
    t.string "name", null: false
    t.string "remote_source_identifier"
    t.text "shared_secret"
    t.jsonb "source_capabilities", default: [], null: false
    t.jsonb "source_policy_constraints", default: {}, null: false
    t.string "source_protocol"
    t.string "source_protocol_version"
    t.string "source_type", null: false
    t.datetime "updated_at", null: false
    t.index ["company_id", "name"], name: "index_time_tracking_sources_on_company_id_and_name", unique: true
    t.index ["company_id", "source_type"], name: "index_time_tracking_sources_on_company_id_and_source_type"
    t.index ["company_id"], name: "index_time_tracking_sources_on_company_id"
    t.index ["company_id"], name: "index_time_tracking_sources_one_active_per_company", unique: true, where: "(active = true)"
    t.index ["connection_uuid"], name: "index_time_tracking_sources_on_connection_uuid", unique: true
    t.index ["id", "company_id"], name: "idx_time_tracking_sources_tenant_key", unique: true
    t.check_constraint "(source_type::text <> 'aire_services'::text OR cutoff_enforcement_starts_on IS NOT NULL) AND (cutoff_enforcement_starts_on IS NULL OR (EXTRACT(day FROM cutoff_enforcement_starts_on) = ANY (ARRAY[1::numeric, 16::numeric])))", name: "time_tracking_lock_rollout_period_start"
    t.check_constraint "expected_source_instance_id IS NULL AND source_protocol IS NULL AND source_protocol_version IS NULL AND identity_verified_at IS NULL OR expected_source_instance_id IS NOT NULL AND source_protocol IS NOT NULL AND source_protocol_version IS NOT NULL AND identity_verified_at IS NOT NULL", name: "time_tracking_sources_identity_complete"
    t.check_constraint "jsonb_typeof(source_capabilities) = 'array'::text", name: "time_tracking_sources_capabilities_array"
  end

  create_table "timecards", force: :cascade do |t|
    t.bigint "applied_employee_id"
    t.bigint "applied_payroll_item_id"
    t.datetime "applied_to_payroll_at"
    t.bigint "company_id", null: false
    t.datetime "created_at", null: false
    t.string "employee_name"
    t.string "image_hash"
    t.text "image_url"
    t.integer "ocr_status", default: 0, null: false
    t.float "overall_confidence"
    t.bigint "pay_period_id"
    t.date "period_end"
    t.date "period_start"
    t.text "preprocessed_image_url"
    t.jsonb "raw_ocr_response"
    t.datetime "reviewed_at"
    t.string "reviewed_by_name"
    t.datetime "updated_at", null: false
    t.string "scan_status", default: "not_scanned", null: false
    t.index ["applied_employee_id"], name: "index_timecards_on_applied_employee_id"
    t.index ["applied_payroll_item_id"], name: "index_timecards_on_applied_payroll_item_id"
    t.index ["company_id", "image_hash"], name: "index_timecards_on_company_id_and_image_hash", unique: true, where: "(image_hash IS NOT NULL)"
    t.index ["company_id"], name: "index_timecards_on_company_id"
    t.index ["id", "company_id"], name: "index_timecards_on_id_and_company_id", unique: true
    t.index ["pay_period_id"], name: "index_timecards_on_pay_period_id"
    t.index ["scan_status", "updated_at"], name: "idx_timecards_pending_scans", where: "((scan_status)::text = 'pending'::text)"
    t.check_constraint "scan_status::text = ANY (ARRAY['not_scanned'::character varying::text, 'pending'::character varying::text, 'clean'::character varying::text, 'infected'::character varying::text, 'error'::character varying::text])", name: "timecards_scan_status_check"
  end

  create_table "timekeeping_breaks", force: :cascade do |t|
    t.bigint "company_id", null: false
    t.bigint "clock_subject_id", null: false
    t.bigint "employee_id"
    t.bigint "shift_id", null: false
    t.bigint "module_switch_id", null: false
    t.bigint "actor_user_id"
    t.bigint "employee_account_link_id"
    t.string "break_type", null: false
    t.string "capture_channel", default: "phone", null: false
    t.string "status", default: "active", null: false
    t.datetime "started_at", null: false
    t.datetime "ended_at"
    t.date "start_work_date", null: false
    t.date "end_work_date"
    t.date "workweek_started_on", null: false
    t.string "timezone", default: "Pacific/Guam", null: false
    t.integer "duration_seconds"
    t.boolean "fully_relieved"
    t.boolean "paid", default: true, null: false
    t.boolean "qualifying_unpaid_meal", default: false, null: false
    t.text "notes"
    t.string "start_action_key", null: false
    t.string "end_action_key"
    t.jsonb "metadata", default: {}, null: false
    t.datetime "created_at", null: false
    t.datetime "updated_at", null: false
    t.bigint "kiosk_device_id"
    t.bigint "kiosk_session_id"
    t.string "end_capture_channel"
    t.datetime "undone_at"
    t.string "undone_action_key", limit: 128
    t.datetime "undo_reopened_at"
    t.string "undo_reopened_action_key", limit: 128
    t.integer "minimum_unpaid_meal_seconds", default: 1800, null: false
    t.index ["actor_user_id"], name: "index_timekeeping_breaks_on_actor_user_id"
    t.index ["company_id", "clock_subject_id", "end_action_key"], name: "idx_timekeeping_breaks_scoped_end_key", unique: true, where: "(end_action_key IS NOT NULL)"
    t.index ["company_id", "clock_subject_id", "start_action_key"], name: "idx_timekeeping_breaks_scoped_start_key", unique: true
    t.index ["company_id", "clock_subject_id", "undone_action_key"], name: "idx_timekeeping_breaks_scoped_undone_key", unique: true, where: "(undone_action_key IS NOT NULL)"
    t.index ["company_id", "kiosk_device_id"], name: "idx_timekeeping_breaks_kiosk_device", where: "(kiosk_device_id IS NOT NULL)"
    t.index ["company_id", "shift_id", "started_at", "id"], name: "idx_timekeeping_breaks_shift_history"
    t.index ["company_id", "shift_id"], name: "idx_timekeeping_breaks_one_active_per_shift", unique: true, where: "((status)::text = 'active'::text)"
    t.index ["employee_account_link_id"], name: "index_timekeeping_breaks_on_employee_account_link_id"
    t.index ["id", "company_id"], name: "idx_timekeeping_breaks_tenant_key", unique: true
    t.index ["module_switch_id", "company_id"], name: "idx_timekeeping_breaks_module_switch"
    t.check_constraint "break_type::text = ANY (ARRAY['paid_rest'::character varying::text, 'unpaid_meal'::character varying::text, 'on_duty_meal'::character varying::text])", name: "timekeeping_breaks_type_check"
    t.check_constraint "capture_channel::text <> 'kiosk'::text OR kiosk_device_id IS NOT NULL AND kiosk_session_id IS NOT NULL AND employee_id IS NOT NULL AND actor_user_id IS NULL AND employee_account_link_id IS NULL", name: "timekeeping_breaks_kiosk_check"
    t.check_constraint "capture_channel::text <> 'manual_recovery'::text OR kiosk_device_id IS NULL AND kiosk_session_id IS NULL", name: "timekeeping_breaks_manual_no_kiosk_check"
    t.check_constraint "capture_channel::text <> 'phone'::text OR employee_account_link_id IS NOT NULL AND employee_id IS NOT NULL AND kiosk_device_id IS NULL AND kiosk_session_id IS NULL", name: "timekeeping_breaks_phone_link_check"
    t.check_constraint "capture_channel::text = 'kiosk'::text OR actor_user_id IS NOT NULL", name: "timekeeping_breaks_actor_check"
    t.check_constraint "capture_channel::text = ANY (ARRAY['phone'::character varying::text, 'manual_recovery'::character varying::text, 'kiosk'::character varying::text])", name: "timekeeping_breaks_channel_check"
    t.check_constraint "char_length(btrim(start_action_key::text)) >= 1 AND char_length(btrim(start_action_key::text)) <= 128", name: "timekeeping_breaks_start_key_check"
    t.check_constraint "char_length(btrim(timezone::text)) >= 1 AND char_length(btrim(timezone::text)) <= 64", name: "timekeeping_breaks_timezone_check"
    t.check_constraint "employee_account_link_id IS NULL OR employee_id IS NOT NULL", name: "timekeeping_breaks_link_employee_check"
    t.check_constraint "end_action_key IS NULL OR char_length(btrim(end_action_key::text)) >= 1 AND char_length(btrim(end_action_key::text)) <= 128", name: "timekeeping_breaks_end_key_check"
    t.check_constraint "end_capture_channel IS NULL OR (end_capture_channel::text = ANY (ARRAY['phone'::character varying::text, 'manual_recovery'::character varying::text, 'kiosk'::character varying::text]))", name: "timekeeping_breaks_end_channel_check"
    t.check_constraint "jsonb_typeof(metadata) = 'object'::text", name: "timekeeping_breaks_metadata_check"
    t.check_constraint "minimum_unpaid_meal_seconds >= 1800", name: "tk_break_meal_floor_check"
    t.check_constraint "notes IS NULL OR char_length(notes) <= 500", name: "timekeeping_breaks_notes_check"
    t.check_constraint "status::text = 'active'::text AND ended_at IS NULL AND end_work_date IS NULL AND duration_seconds IS NULL AND end_action_key IS NULL AND end_capture_channel IS NULL AND qualifying_unpaid_meal = false AND fully_relieved IS DISTINCT FROM true AND undone_at IS NULL AND undone_action_key IS NULL OR status::text = 'completed'::text AND ended_at IS NOT NULL AND end_work_date IS NOT NULL AND ended_at >= started_at AND end_work_date >= start_work_date AND duration_seconds IS NOT NULL AND duration_seconds >= 0 AND duration_seconds::numeric = floor(EXTRACT(epoch FROM ended_at - started_at)) AND end_action_key IS NOT NULL AND undone_at IS NULL AND undone_action_key IS NULL OR status::text = 'undone'::text AND ended_at IS NOT NULL AND ended_at = started_at AND end_work_date IS NOT NULL AND end_work_date = start_work_date AND duration_seconds IS NOT NULL AND duration_seconds = 0 AND end_action_key IS NULL AND end_capture_channel IS NULL AND paid = false AND qualifying_unpaid_meal = false AND fully_relieved IS NULL AND undone_at IS NOT NULL AND undone_at >= started_at AND undone_action_key IS NOT NULL AND char_length(btrim(undone_action_key::text)) >= 1 AND char_length(btrim(undone_action_key::text)) <= 128", name: "timekeeping_breaks_lifecycle_check"
    t.check_constraint "status::text = 'undone'::text OR ((break_type::text <> ALL (ARRAY['paid_rest'::character varying, 'on_duty_meal'::character varying]::text[])) OR paid = true AND qualifying_unpaid_meal = false) AND (status::text <> 'active'::text OR paid = true) AND (break_type::text <> 'on_duty_meal'::text OR fully_relieved IS DISTINCT FROM true) AND (qualifying_unpaid_meal = false OR break_type::text = 'unpaid_meal'::text AND status::text = 'completed'::text AND fully_relieved IS TRUE AND duration_seconds >= minimum_unpaid_meal_seconds AND duration_seconds >= 1800 AND paid = false) AND (break_type::text <> 'unpaid_meal'::text OR status::text <> 'completed'::text OR qualifying_unpaid_meal = (fully_relieved IS TRUE AND duration_seconds >= minimum_unpaid_meal_seconds) AND paid = (NOT (fully_relieved IS TRUE AND duration_seconds >= minimum_unpaid_meal_seconds)))", name: "timekeeping_breaks_compensation_check"
    t.check_constraint "status::text = ANY (ARRAY['active'::character varying::text, 'completed'::character varying::text, 'undone'::character varying::text])", name: "timekeeping_breaks_status_check"
    t.check_constraint "undo_reopened_at IS NULL AND undo_reopened_action_key IS NULL OR undo_reopened_at IS NOT NULL AND undo_reopened_at >= started_at AND undo_reopened_action_key IS NOT NULL AND char_length(btrim(undo_reopened_action_key::text)) >= 1 AND char_length(btrim(undo_reopened_action_key::text)) <= 128", name: "timekeeping_breaks_undo_reopened_check"
    t.check_constraint "workweek_started_on <= start_work_date", name: "timekeeping_breaks_workweek_check"
    t.exclusion_constraint "company_id WITH =, shift_id WITH =, tsrange(started_at, ended_at, '[)'::text) WITH &&", using: :gist, name: "timekeeping_breaks_no_overlapping_intervals"
  end

  create_table "timekeeping_clock_actions", force: :cascade do |t|
    t.bigint "company_id", null: false
    t.bigint "clock_subject_id", null: false
    t.bigint "employee_id"
    t.bigint "shift_id"
    t.bigint "punch_id"
    t.bigint "actor_user_id"
    t.bigint "employee_account_link_id"
    t.string "capture_channel", default: "phone", null: false
    t.string "action_type", null: false
    t.string "action_key", null: false
    t.string "request_fingerprint", null: false
    t.string "outcome_kind", default: "succeeded", null: false
    t.integer "response_status", null: false
    t.jsonb "outcome_payload", default: {}, null: false
    t.datetime "created_at", null: false
    t.bigint "kiosk_device_id"
    t.bigint "kiosk_session_id"
    t.index ["actor_user_id"], name: "index_timekeeping_clock_actions_on_actor_user_id"
    t.index ["company_id", "clock_subject_id", "action_key"], name: "idx_timekeeping_clock_actions_scoped_key", unique: true
    t.index ["company_id", "kiosk_device_id"], name: "idx_tk_clock_actions_company_kiosk_device", where: "(kiosk_device_id IS NOT NULL)"
    t.index ["company_id", "shift_id"], name: "idx_timekeeping_clock_actions_shift", where: "(shift_id IS NOT NULL)"
    t.index ["employee_account_link_id"], name: "index_timekeeping_clock_actions_on_employee_account_link_id"
    t.index ["id", "company_id"], name: "idx_timekeeping_clock_actions_tenant_key", unique: true
    t.index ["punch_id", "company_id"], name: "idx_timekeeping_clock_actions_punch", where: "(punch_id IS NOT NULL)"
    t.index ["punch_id"], name: "idx_timekeeping_clock_actions_unique_punch", unique: true, where: "(punch_id IS NOT NULL)"
    t.check_constraint "(action_type::text = 'attest_exception'::text) = (capture_channel::text = 'employer_review'::text) AND (capture_channel::text <> 'employer_review'::text OR employee_account_link_id IS NULL AND punch_id IS NULL)", name: "timekeeping_clock_actions_attestation_check"
    t.check_constraint "(capture_channel::text <> ALL (ARRAY['manual_recovery'::character varying::text, 'employer_review'::character varying::text])) OR actor_user_id IS NOT NULL AND kiosk_device_id IS NULL AND kiosk_session_id IS NULL", name: "timekeeping_clock_actions_non_kiosk_actor_check"
    t.check_constraint "action_type::text = ANY (ARRAY['clock_in'::character varying::text, 'clock_out'::character varying::text, 'break_start'::character varying::text, 'break_end'::character varying::text, 'record_exception'::character varying::text, 'manual_recovery'::character varying::text, 'attest_exception'::character varying::text])", name: "timekeeping_clock_actions_type_check"
    t.check_constraint "capture_channel::text <> 'kiosk'::text OR kiosk_device_id IS NOT NULL AND kiosk_session_id IS NOT NULL AND employee_id IS NOT NULL AND actor_user_id IS NULL AND employee_account_link_id IS NULL", name: "timekeeping_clock_actions_kiosk_check"
    t.check_constraint "capture_channel::text <> 'phone'::text OR employee_account_link_id IS NOT NULL AND employee_id IS NOT NULL AND actor_user_id IS NOT NULL AND kiosk_device_id IS NULL AND kiosk_session_id IS NULL", name: "timekeeping_clock_actions_phone_link_check"
    t.check_constraint "capture_channel::text = ANY (ARRAY['phone'::character varying::text, 'manual_recovery'::character varying::text, 'employer_review'::character varying::text, 'kiosk'::character varying::text])", name: "timekeeping_clock_actions_channel_check"
    t.check_constraint "char_length(btrim(action_key::text)) >= 1 AND char_length(btrim(action_key::text)) <= 128", name: "timekeeping_clock_actions_key_check"
    t.check_constraint "employee_account_link_id IS NULL OR employee_id IS NOT NULL", name: "timekeeping_clock_actions_link_employee_check"
    t.check_constraint "jsonb_typeof(outcome_payload) = 'object'::text", name: "timekeeping_clock_actions_payload_check"
    t.check_constraint "outcome_kind::text = 'succeeded'::text AND response_status >= 200 AND response_status <= 299 AND shift_id IS NOT NULL AND ((action_type::text <> ALL (ARRAY['clock_in'::character varying::text, 'clock_out'::character varying::text])) OR punch_id IS NOT NULL) OR outcome_kind::text = 'rejected'::text AND response_status = 409 AND shift_id IS NULL AND punch_id IS NULL", name: "timekeeping_clock_actions_outcome_check"
    t.check_constraint "outcome_kind::text = ANY (ARRAY['succeeded'::character varying::text, 'rejected'::character varying::text])", name: "timekeeping_clock_actions_outcome_kind_check"
    t.check_constraint "request_fingerprint::text ~ '^[0-9a-f]{64}$'::text", name: "timekeeping_clock_actions_fingerprint_check"
  end

  create_table "timekeeping_clock_subjects", force: :cascade do |t|
    t.bigint "company_id", null: false
    t.string "subject_kind", default: "employee", null: false
    t.bigint "employee_id"
    t.datetime "created_at", null: false
    t.datetime "updated_at", null: false
    t.index ["company_id", "employee_id"], name: "idx_timekeeping_clock_subjects_company_employee", unique: true, where: "(employee_id IS NOT NULL)"
    t.index ["company_id"], name: "index_timekeeping_clock_subjects_on_company_id"
    t.index ["id", "company_id", "employee_id"], name: "idx_timekeeping_clock_subjects_employee_key", unique: true
    t.index ["id", "company_id"], name: "idx_timekeeping_clock_subjects_tenant_key", unique: true
    t.check_constraint "subject_kind::text = 'employee'::text AND employee_id IS NOT NULL", name: "timekeeping_clock_subjects_kind_check"
  end

  create_table "timekeeping_history_entry_revisions", force: :cascade do |t|
    t.bigint "company_id", null: false
    t.bigint "import_id", null: false
    t.integer "chunk_index", null: false
    t.string "source_instance", default: "cornerstone_tax", null: false
    t.bigint "source_entry_id", null: false
    t.integer "source_revision", null: false
    t.string "payload_checksum", null: false
    t.string "acceptance", default: "accepted", null: false
    t.bigint "tax_user_id"
    t.string "staff_role"
    t.date "work_date", null: false
    t.datetime "clock_in_at"
    t.datetime "clock_out_at"
    t.integer "recorded_minutes", null: false
    t.integer "break_minutes"
    t.string "entry_method"
    t.string "entry_status"
    t.string "approval_status"
    t.string "overtime_status"
    t.bigint "client_source_id"
    t.bigint "category_source_id"
    t.bigint "task_source_id"
    t.bigint "tax_return_id"
    t.string "period_type"
    t.date "period_start"
    t.datetime "locked_at"
    t.datetime "source_updated_at"
    t.jsonb "allocations", default: [], null: false
    t.jsonb "correction"
    t.jsonb "source_record", null: false
    t.datetime "created_at", null: false
    t.index ["company_id", "source_instance", "source_entry_id", "source_revision"], name: "idx_tk_history_revisions_source", unique: true
    t.index ["company_id", "tax_user_id"], name: "idx_tk_history_revisions_user"
    t.index ["company_id", "work_date"], name: "idx_tk_history_revisions_company_date"
    t.index ["import_id", "company_id"], name: "idx_tk_history_revisions_import"
    t.check_constraint "(period_type IS NULL) = (period_start IS NULL)", name: "tk_history_revisions_period_check"
    t.check_constraint "acceptance::text = ANY (ARRAY['accepted'::character varying::text, 'held'::character varying::text])", name: "tk_history_revisions_acceptance_check"
    t.check_constraint "break_minutes IS NULL OR break_minutes >= 0", name: "tk_history_revisions_break_check"
    t.check_constraint "jsonb_typeof(allocations) = 'array'::text", name: "tk_history_revisions_allocations_check"
    t.check_constraint "payload_checksum::text ~ '^[0-9a-f]{64}$'::text", name: "tk_history_revisions_checksum_check"
    t.check_constraint "recorded_minutes >= 0 AND recorded_minutes <= 6000", name: "tk_history_revisions_minutes_check"
    t.check_constraint "source_entry_id > 0 AND (tax_user_id IS NULL OR tax_user_id > 0) AND (client_source_id IS NULL OR client_source_id > 0) AND (category_source_id IS NULL OR category_source_id > 0) AND (task_source_id IS NULL OR task_source_id > 0) AND (tax_return_id IS NULL OR tax_return_id > 0)", name: "tk_history_revisions_ids_check"
    t.check_constraint "source_revision >= 0", name: "tk_history_revisions_revision_check"
  end

  create_table "timekeeping_history_exports", force: :cascade do |t|
    t.bigint "company_id", null: false
    t.bigint "import_id", null: false
    t.string "source_instance", default: "cornerstone_tax", null: false
    t.string "public_id", null: false
    t.string "export_type", null: false
    t.string "tax_checksum", null: false
    t.string "snapshot_checksum", null: false
    t.string "state", null: false
    t.string "readiness_status"
    t.boolean "protects_entries", default: false, null: false
    t.date "start_date", null: false
    t.date "end_date", null: false
    t.datetime "generated_at", null: false
    t.datetime "stale_at"
    t.text "stale_reason"
    t.bigint "entry_ids", default: [], null: false, array: true
    t.jsonb "summary", default: {}, null: false
    t.jsonb "source_record", null: false
    t.datetime "created_at", null: false
    t.index ["company_id", "public_id"], name: "idx_tk_history_exports_public_id"
    t.index ["company_id", "source_instance", "public_id", "snapshot_checksum"], name: "idx_tk_history_exports_snapshot", unique: true
    t.index ["import_id", "company_id"], name: "idx_tk_history_exports_import"
    t.check_constraint "0 < ALL (entry_ids)", name: "tk_history_exports_entry_ids_check"
    t.check_constraint "char_length(public_id::text) >= 1 AND char_length(public_id::text) <= 193", name: "tk_history_exports_public_id_check"
    t.check_constraint "end_date >= start_date", name: "tk_history_exports_range_check"
    t.check_constraint "snapshot_checksum::text ~ '^[0-9a-f]{64}$'::text", name: "tk_history_exports_checksum_check"
  end

  create_table "timekeeping_history_imports", force: :cascade do |t|
    t.bigint "company_id", null: false
    t.string "source_instance", default: "cornerstone_tax", null: false
    t.string "export_id", null: false
    t.string "manifest_checksum", null: false
    t.jsonb "manifest", null: false
    t.date "range_start", null: false
    t.date "range_end", null: false
    t.integer "chunk_count", null: false
    t.integer "next_chunk", default: 0, null: false
    t.jsonb "applied_chunks", default: {}, null: false
    t.string "status", default: "in_progress", null: false
    t.jsonb "counts", default: {}, null: false
    t.jsonb "reconciliation", default: {}, null: false
    t.integer "failed_attempts", default: 0, null: false
    t.string "last_error_code"
    t.string "last_error_message", limit: 500
    t.datetime "last_failed_at"
    t.bigint "started_by_user_id", null: false
    t.datetime "completed_at"
    t.bigint "stopped_by_user_id"
    t.datetime "stopped_at"
    t.text "stop_reason"
    t.datetime "created_at", null: false
    t.datetime "updated_at", null: false
    t.index ["company_id", "source_instance", "export_id"], name: "idx_tk_history_imports_export", unique: true
    t.index ["company_id"], name: "idx_tk_history_imports_one_in_progress", unique: true, where: "((status)::text = 'in_progress'::text)"
    t.index ["id", "company_id"], name: "idx_tk_history_imports_tenant_key", unique: true
    t.index ["started_by_user_id"], name: "index_timekeeping_history_imports_on_started_by_user_id"
    t.index ["stopped_by_user_id"], name: "index_timekeeping_history_imports_on_stopped_by_user_id"
    t.check_constraint "(status::text = 'completed'::text) = (completed_at IS NOT NULL) AND (status::text <> 'completed'::text OR next_chunk = chunk_count)", name: "tk_history_imports_completion_check"
    t.check_constraint "(status::text = 'stopped'::text) = (stopped_at IS NOT NULL) AND (stopped_at IS NULL) = (stopped_by_user_id IS NULL) AND (stopped_at IS NULL OR char_length(btrim(stop_reason)) >= 1 AND char_length(btrim(stop_reason)) <= 500)", name: "tk_history_imports_stop_check"
    t.check_constraint "chunk_count >= 1 AND chunk_count <= 10000", name: "tk_history_imports_chunk_count_check"
    t.check_constraint "export_id::text ~ '^[A-Za-z0-9._:-]{1,128}$'::text", name: "tk_history_imports_export_id_check"
    t.check_constraint "manifest_checksum::text ~ '^[0-9a-f]{64}$'::text", name: "tk_history_imports_checksum_check"
    t.check_constraint "next_chunk >= 0 AND next_chunk <= chunk_count", name: "tk_history_imports_cursor_check"
    t.check_constraint "range_end >= range_start", name: "tk_history_imports_range_check"
    t.check_constraint "status::text = ANY (ARRAY['in_progress'::character varying::text, 'completed'::character varying::text, 'stopped'::character varying::text])", name: "tk_history_imports_status_check"
  end

  create_table "timekeeping_history_practice_references", force: :cascade do |t|
    t.bigint "company_id", null: false
    t.bigint "import_id", null: false
    t.string "source_instance", default: "cornerstone_tax", null: false
    t.string "kind", null: false
    t.bigint "source_ref_id", null: false
    t.bigint "source_entry_id", null: false
    t.bigint "client_source_id"
    t.string "label"
    t.string "ref_status"
    t.datetime "created_at", null: false
    t.index ["company_id", "source_instance", "kind", "source_ref_id", "source_entry_id"], name: "idx_tk_history_references_source", unique: true
    t.index ["company_id", "source_instance", "source_entry_id"], name: "idx_tk_history_references_entry"
    t.index ["import_id", "company_id"], name: "idx_tk_history_references_import"
    t.check_constraint "kind::text <> 'operation_task'::text OR client_source_id IS NOT NULL", name: "tk_history_references_task_client_check"
    t.check_constraint "kind::text = ANY (ARRAY['tax_return'::character varying::text, 'operation_task'::character varying::text])", name: "tk_history_references_kind_check"
    t.check_constraint "source_ref_id > 0 AND source_entry_id > 0 AND (client_source_id IS NULL OR client_source_id > 0)", name: "tk_history_references_ids_check"
  end

  create_table "timekeeping_history_reconciliation_items", force: :cascade do |t|
    t.bigint "company_id", null: false
    t.string "source_instance", default: "cornerstone_tax", null: false
    t.string "kind", null: false
    t.string "subject_key", null: false
    t.bigint "source_entry_id"
    t.bigint "first_import_id", null: false
    t.bigint "last_import_id", null: false
    t.jsonb "detail", default: {}, null: false
    t.string "status", default: "open", null: false
    t.string "disposition"
    t.text "disposition_reason"
    t.bigint "disposed_by_user_id"
    t.datetime "disposed_at"
    t.datetime "created_at", null: false
    t.datetime "updated_at", null: false
    t.index ["company_id", "source_entry_id"], name: "idx_tk_history_items_entry"
    t.index ["company_id", "source_instance", "kind", "subject_key"], name: "idx_tk_history_items_subject", unique: true
    t.index ["company_id", "status"], name: "idx_tk_history_items_status"
    t.index ["disposed_by_user_id"], name: "idx_on_disposed_by_user_id_8dfc1b309e"
    t.check_constraint "(status::text = 'resolved'::text) = (disposition IS NOT NULL) AND (disposition IS NULL) = (disposed_by_user_id IS NULL) AND (disposition IS NULL) = (disposed_at IS NULL) AND (disposition IS NULL OR char_length(btrim(disposition_reason)) >= 1 AND char_length(btrim(disposition_reason)) <= 500)", name: "tk_history_items_disposition_check"
    t.check_constraint "char_length(subject_key::text) >= 1 AND char_length(subject_key::text) <= 200", name: "tk_history_items_subject_check"
    t.check_constraint "source_entry_id IS NULL OR source_entry_id > 0", name: "tk_history_items_entry_check"
    t.check_constraint "status::text = ANY (ARRAY['open'::character varying::text, 'cleared'::character varying::text, 'resolved'::character varying::text])", name: "tk_history_items_status_check"
  end

  create_table "timekeeping_hours_report_exports", force: :cascade do |t|
    t.bigint "company_id", null: false
    t.string "reference", null: false
    t.string "export_kind", null: false
    t.date "period_start", null: false
    t.date "period_end", null: false
    t.string "period_source", null: false
    t.string "person_key"
    t.jsonb "scope", default: {}, null: false
    t.jsonb "summary", default: {}, null: false
    t.string "readiness", null: false
    t.string "content_sha256", null: false
    t.string "source_fingerprint", null: false
    t.string "file_name", null: false
    t.string "content_type", null: false
    t.integer "byte_size", null: false
    t.binary "content", null: false
    t.bigint "created_by_user_id", null: false
    t.datetime "created_at", null: false
    t.index ["company_id", "created_at"], name: "idx_tk_hours_exports_created"
    t.index ["company_id", "period_start", "period_end"], name: "idx_tk_hours_exports_period"
    t.index ["reference"], name: "idx_tk_hours_exports_reference", unique: true
    t.check_constraint "(export_kind::text = 'timesheet_pdf'::text) = (person_key IS NOT NULL)", name: "tk_hours_exports_person_check"
    t.check_constraint "byte_size = octet_length(content) AND byte_size >= 1 AND byte_size <= 10485760", name: "tk_hours_exports_size_check"
    t.check_constraint "char_length(btrim(file_name::text)) >= 1 AND char_length(btrim(file_name::text)) <= 200", name: "tk_hours_exports_file_name_check"
    t.check_constraint "content_sha256::text = encode(sha256(content), 'hex'::text)", name: "tk_hours_exports_checksum_check"
    t.check_constraint "export_kind::text = ANY (ARRAY['payroll_hours_pdf'::character varying::text, 'timesheet_pdf'::character varying::text, 'detail_csv'::character varying::text, 'summary_csv'::character varying::text])", name: "tk_hours_exports_kind_check"
    t.check_constraint "period_end >= period_start AND (period_end - period_start) <= 92", name: "tk_hours_exports_period_check"
    t.check_constraint "readiness::text = ANY (ARRAY['complete'::character varying::text, 'draft'::character varying::text])", name: "tk_hours_exports_readiness_check"
    t.check_constraint "source_fingerprint::text ~ '^[0-9a-f]{64}$'::text", name: "tk_hours_exports_fingerprint_check"
  end

  create_table "timekeeping_kiosk_action_intent_reviews", force: :cascade do |t|
    t.bigint "company_id", null: false
    t.bigint "intent_id", null: false
    t.bigint "actor_user_id", null: false
    t.string "note"
    t.datetime "created_at", null: false
    t.index ["actor_user_id"], name: "idx_tk_kiosk_intent_reviews_actor"
    t.index ["company_id", "intent_id"], name: "idx_tk_kiosk_intent_reviews_intent", unique: true
    t.check_constraint "note IS NULL OR char_length(note::text) <= 500", name: "tk_kiosk_intent_reviews_note_check"
  end

  create_table "timekeeping_kiosk_action_intents", force: :cascade do |t|
    t.bigint "company_id", null: false
    t.bigint "kiosk_device_id", null: false
    t.bigint "kiosk_session_id", null: false
    t.bigint "clock_subject_id", null: false
    t.bigint "employee_id", null: false
    t.string "action_key", null: false
    t.string "action_kind", null: false
    t.string "created_by", null: false
    t.integer "elapsed_ms"
    t.datetime "received_at", null: false
    t.datetime "commit_due_at", null: false
    t.boolean "timing_trusted", null: false
    t.datetime "grant_expires_at", null: false
    t.string "outcome"
    t.string "outcome_reason"
    t.boolean "outcome_attended"
    t.datetime "outcome_at"
    t.bigint "clock_action_id"
    t.datetime "created_at", null: false
    t.index ["clock_action_id", "company_id"], name: "idx_tk_kiosk_intents_clock_action", where: "(clock_action_id IS NOT NULL)"
    t.index ["company_id", "clock_subject_id", "received_at"], name: "idx_tk_kiosk_intents_subject"
    t.index ["company_id", "grant_expires_at"], name: "idx_tk_kiosk_intents_sweep", where: "(outcome IS NULL)"
    t.index ["company_id", "kiosk_device_id", "action_key"], name: "idx_tk_kiosk_intents_device_key", unique: true
    t.index ["company_id", "kiosk_session_id"], name: "idx_tk_kiosk_intents_session"
    t.index ["company_id", "outcome_at"], name: "idx_tk_kiosk_intents_problems", where: "((outcome)::text = ANY (ARRAY[('unresolved'::character varying)::text, ('dropped'::character varying)::text, ('refused'::character varying)::text]))"
    t.index ["id", "company_id"], name: "idx_tk_kiosk_intents_tenant_key", unique: true
    t.check_constraint "(COALESCE(outcome, ''::character varying)::text = 'committed'::text) = (clock_action_id IS NOT NULL)", name: "tk_kiosk_intents_committed_check"
    t.check_constraint "(COALESCE(outcome, ''::character varying)::text = ANY (ARRAY['committed'::character varying::text, 'refused'::character varying::text])) = (outcome_attended IS NOT NULL)", name: "tk_kiosk_intents_outcome_attended_check"
    t.check_constraint "(created_by::text = 'notice'::text) = (elapsed_ms IS NOT NULL) AND (elapsed_ms IS NULL OR elapsed_ms >= 0)", name: "tk_kiosk_intents_elapsed_check"
    t.check_constraint "(outcome IS NULL) = (outcome_at IS NULL)", name: "tk_kiosk_intents_outcome_at_check"
    t.check_constraint "NOT timing_trusted OR created_by::text = 'notice'::text AND elapsed_ms <= 10000", name: "tk_kiosk_intents_trusted_check"
    t.check_constraint "action_kind::text = ANY (ARRAY['clock_in'::character varying::text, 'clock_out'::character varying::text, 'break_start'::character varying::text, 'break_end'::character varying::text, 'break_end_clock_out'::character varying::text])", name: "tk_kiosk_intents_kind_check"
    t.check_constraint "commit_due_at <= (received_at + 'PT5S'::interval)", name: "tk_kiosk_intents_due_check"
    t.check_constraint "created_by::text = ANY (ARRAY['notice'::character varying::text, 'commit'::character varying::text, 'failure_report'::character varying::text])", name: "tk_kiosk_intents_created_by_check"
    t.check_constraint "outcome IS NULL AND outcome_reason IS NULL OR outcome::text = 'committed'::text AND outcome_reason IS NULL OR outcome::text = 'canceled'::text AND outcome_reason::text = 'canceled'::text OR outcome::text = 'dropped'::text AND (outcome_reason::text = ANY (ARRAY['slept'::character varying::text, 'closed_mid_count'::character varying::text])) OR outcome::text = 'unresolved'::text AND (outcome_reason::text = ANY (ARRAY['tablet_gave_up'::character varying::text, 'sweep'::character varying::text])) OR outcome::text = 'refused'::text AND outcome_reason::text ~ '^[a-z][a-z_]{1,63}$'::text", name: "tk_kiosk_intents_outcome_reason_check"
    t.check_constraint "outcome IS NULL OR (outcome::text = ANY (ARRAY['committed'::character varying::text, 'canceled'::character varying::text, 'dropped'::character varying::text, 'refused'::character varying::text, 'unresolved'::character varying::text]))", name: "tk_kiosk_intents_outcome_check"
  end

  create_table "timekeeping_kiosk_devices", force: :cascade do |t|
    t.bigint "company_id", null: false
    t.bigint "site_id", null: false
    t.bigint "module_switch_id", null: false
    t.string "name", null: false
    t.string "status", default: "pending_pairing", null: false
    t.string "pairing_code_digest"
    t.datetime "pairing_expires_at"
    t.string "device_token_digest"
    t.datetime "paired_at"
    t.datetime "expires_at"
    t.datetime "last_seen_at"
    t.integer "failed_pin_attempts", default: 0, null: false
    t.datetime "failed_pin_window_started_at"
    t.datetime "pin_locked_until"
    t.bigint "created_by_user_id", null: false
    t.datetime "revoked_at"
    t.bigint "revoked_by_user_id"
    t.string "revocation_reason"
    t.datetime "created_at", null: false
    t.datetime "updated_at", null: false
    t.integer "consecutive_pin_failures", default: 0, null: false
    t.datetime "pin_retry_not_before"
    t.boolean "pause_requires_manager", default: false, null: false
    t.datetime "renewal_7d_reminded_at"
    t.datetime "renewal_1d_reminded_at"
    t.index ["company_id", "site_id", "status"], name: "idx_tk_kiosk_devices_company_site_status"
    t.index ["created_by_user_id"], name: "index_timekeeping_kiosk_devices_on_created_by_user_id"
    t.index ["device_token_digest"], name: "idx_tk_kiosk_devices_token_digest", unique: true, where: "(device_token_digest IS NOT NULL)"
    t.index ["id", "company_id", "site_id"], name: "idx_tk_kiosk_devices_site_key", unique: true
    t.index ["id", "company_id"], name: "idx_tk_kiosk_devices_tenant_key", unique: true
    t.index ["module_switch_id", "company_id"], name: "idx_tk_kiosk_devices_module_switch"
    t.index ["pairing_code_digest"], name: "idx_tk_kiosk_devices_pairing_digest", unique: true, where: "(pairing_code_digest IS NOT NULL)"
    t.index ["revoked_by_user_id"], name: "index_timekeeping_kiosk_devices_on_revoked_by_user_id"
    t.check_constraint "char_length(btrim(name::text)) >= 1 AND char_length(btrim(name::text)) <= 120", name: "tk_kiosk_devices_name_check"
    t.check_constraint "consecutive_pin_failures >= 0", name: "tk_kiosk_devices_consecutive_check"
    t.check_constraint "device_token_digest IS NULL OR device_token_digest::text ~ '^[0-9a-f]{64}$'::text", name: "tk_kiosk_devices_token_digest_check"
    t.check_constraint "failed_pin_attempts >= 0", name: "tk_kiosk_devices_failed_pin_check"
    t.check_constraint "pairing_code_digest IS NULL OR pairing_code_digest::text ~ '^[0-9a-f]{64}$'::text", name: "tk_kiosk_devices_pairing_digest_check"
    t.check_constraint "revocation_reason IS NULL OR char_length(btrim(revocation_reason::text)) <= 240", name: "tk_kiosk_devices_revocation_reason_check"
    t.check_constraint "status::text = 'pending_pairing'::text AND pairing_code_digest IS NOT NULL AND pairing_expires_at IS NOT NULL AND device_token_digest IS NULL AND paired_at IS NULL AND expires_at IS NULL AND revoked_at IS NULL AND revoked_by_user_id IS NULL OR status::text = 'paired'::text AND pairing_code_digest IS NULL AND device_token_digest IS NOT NULL AND paired_at IS NOT NULL AND expires_at IS NOT NULL AND expires_at > paired_at AND revoked_at IS NULL AND revoked_by_user_id IS NULL OR status::text = 'revoked'::text AND pairing_code_digest IS NULL AND device_token_digest IS NULL AND revoked_at IS NOT NULL AND revoked_by_user_id IS NOT NULL", name: "tk_kiosk_devices_lifecycle_check"
    t.check_constraint "status::text = ANY (ARRAY['pending_pairing'::character varying::text, 'paired'::character varying::text, 'revoked'::character varying::text])", name: "tk_kiosk_devices_status_check"
  end

  create_table "timekeeping_kiosk_leaving_reports", force: :cascade do |t|
    t.bigint "company_id", null: false
    t.bigint "kiosk_device_id", null: false
    t.bigint "kiosk_session_id", null: false
    t.bigint "clock_subject_id", null: false
    t.bigint "employee_id", null: false
    t.bigint "intent_id", null: false
    t.string "action_key", null: false
    t.datetime "reported_at", null: false
    t.datetime "created_at", null: false
    t.index ["company_id", "intent_id"], name: "idx_tk_kiosk_leaving_intent", unique: true
    t.index ["company_id", "kiosk_device_id", "action_key"], name: "idx_tk_kiosk_leaving_key", unique: true
    t.index ["company_id", "kiosk_session_id"], name: "idx_tk_kiosk_leaving_session"
    t.index ["id", "company_id"], name: "idx_tk_kiosk_leaving_tenant_key", unique: true
  end

  create_table "timekeeping_kiosk_lock_events", force: :cascade do |t|
    t.bigint "company_id", null: false
    t.bigint "kiosk_device_id"
    t.string "kind", null: false
    t.string "scope", null: false
    t.string "code_digest"
    t.integer "code_digest_key_version", limit: 2
    t.string "trigger"
    t.boolean "requires_manager", default: false, null: false
    t.datetime "paused_until"
    t.bigint "actor_user_id"
    t.datetime "occurred_at", null: false
    t.datetime "created_at", null: false
    t.index ["actor_user_id"], name: "idx_tk_kiosk_lock_events_actor", where: "(actor_user_id IS NOT NULL)"
    t.index ["company_id", "code_digest", "occurred_at"], name: "idx_tk_kiosk_lock_events_code_time", where: "(code_digest IS NOT NULL)"
    t.index ["company_id", "kind", "scope", "occurred_at"], name: "idx_tk_kiosk_lock_events_kind_scope_time"
    t.index ["company_id", "occurred_at"], name: "idx_tk_kiosk_lock_events_company_time"
    t.index ["kiosk_device_id", "occurred_at"], name: "idx_tk_kiosk_lock_events_device_time", where: "(kiosk_device_id IS NOT NULL)"
    t.check_constraint "(kind::text <> ALL (ARRAY['device_pause'::character varying::text, 'company_pause'::character varying::text])) OR requires_manager = (paused_until IS NULL)", name: "tk_kiosk_lock_events_pause_end_check"
    t.check_constraint "code_digest IS NULL AND code_digest_key_version IS NULL OR code_digest IS NOT NULL AND code_digest_key_version IS NOT NULL AND code_digest::text ~ '^[0-9a-f]{64}$'::text AND code_digest_key_version >= 1", name: "tk_kiosk_lock_events_code_digest_check"
    t.check_constraint "kind::text <> 'company_pause'::text OR scope::text = 'company'::text AND trigger IS NOT NULL", name: "tk_kiosk_lock_events_company_pause_check"
    t.check_constraint "kind::text <> 'device_pause'::text OR kiosk_device_id IS NOT NULL AND scope::text = 'device'::text AND trigger IS NOT NULL", name: "tk_kiosk_lock_events_device_pause_check"
    t.check_constraint "kind::text <> 'failure'::text OR kiosk_device_id IS NOT NULL AND scope::text = 'device'::text", name: "tk_kiosk_lock_events_failure_check"
    t.check_constraint "kind::text <> 'unlock'::text OR actor_user_id IS NOT NULL AND (scope::text = 'device'::text AND kiosk_device_id IS NOT NULL OR scope::text = 'company'::text OR scope::text = 'worker_code'::text AND code_digest IS NOT NULL)", name: "tk_kiosk_lock_events_unlock_check"
    t.check_constraint "kind::text = 'unlock'::text OR actor_user_id IS NULL", name: "tk_kiosk_lock_events_actor_only_unlock_check"
    t.check_constraint "kind::text = ANY (ARRAY['failure'::character varying::text, 'device_pause'::character varying::text, 'company_pause'::character varying::text, 'unlock'::character varying::text])", name: "tk_kiosk_lock_events_kind_check"
    t.check_constraint "paused_until IS NULL OR (kind::text = ANY (ARRAY['device_pause'::character varying::text, 'company_pause'::character varying::text]))", name: "tk_kiosk_lock_events_paused_until_check"
    t.check_constraint "scope::text = 'device'::text OR kiosk_device_id IS NULL", name: "tk_kiosk_lock_events_scope_device_check"
    t.check_constraint "scope::text = ANY (ARRAY['device'::character varying::text, 'company'::character varying::text, 'worker_code'::character varying::text])", name: "tk_kiosk_lock_events_scope_check"
    t.check_constraint "trigger IS NULL OR (trigger::text = ANY (ARRAY['hourly_device'::character varying::text, 'daily_device'::character varying::text, 'hourly_company'::character varying::text, 'daily_company'::character varying::text, 'repeat_pause'::character varying::text]))", name: "tk_kiosk_lock_events_trigger_check"
  end

  create_table "timekeeping_kiosk_sessions", force: :cascade do |t|
    t.bigint "company_id", null: false
    t.bigint "kiosk_device_id", null: false
    t.bigint "site_id", null: false
    t.bigint "clock_subject_id", null: false
    t.bigint "employee_id", null: false
    t.bigint "module_switch_id", null: false
    t.string "session_token_digest"
    t.string "status", default: "active", null: false
    t.datetime "started_at", null: false
    t.datetime "expires_at", null: false
    t.datetime "ended_at"
    t.string "ended_reason"
    t.datetime "created_at", null: false
    t.datetime "updated_at", null: false
    t.string "commit_grant_digest"
    t.datetime "commit_grant_expires_at"
    t.datetime "commit_grant_revoked_at"
    t.string "commit_grant_revoked_reason"
    t.index ["commit_grant_digest"], name: "idx_tk_kiosk_sessions_commit_grant_digest", unique: true, where: "(commit_grant_digest IS NOT NULL)"
    t.index ["company_id", "clock_subject_id", "started_at"], name: "idx_tk_kiosk_sessions_subject_history", order: { started_at: :desc }
    t.index ["company_id", "kiosk_device_id"], name: "idx_tk_kiosk_sessions_one_active_per_device", unique: true, where: "((status)::text = 'active'::text)"
    t.index ["id", "company_id", "kiosk_device_id", "clock_subject_id", "site_id"], name: "idx_tk_kiosk_sessions_site_identity_key", unique: true
    t.index ["id", "company_id", "kiosk_device_id", "clock_subject_id"], name: "idx_tk_kiosk_sessions_punch_key", unique: true
    t.index ["id", "company_id"], name: "idx_tk_kiosk_sessions_tenant_key", unique: true
    t.index ["module_switch_id", "company_id"], name: "idx_tk_kiosk_sessions_module_switch"
    t.index ["session_token_digest"], name: "idx_tk_kiosk_sessions_token_digest", unique: true, where: "(session_token_digest IS NOT NULL)"
    t.check_constraint "(commit_grant_digest IS NULL) = (commit_grant_expires_at IS NULL) AND (commit_grant_digest IS NULL OR commit_grant_digest::text ~ '^[0-9a-f]{64}$'::text AND commit_grant_expires_at > started_at AND commit_grant_expires_at <= (started_at + 'PT20M'::interval)) AND (commit_grant_revoked_at IS NULL) = (commit_grant_revoked_reason IS NULL) AND (commit_grant_revoked_at IS NULL OR commit_grant_digest IS NOT NULL) AND (commit_grant_revoked_reason IS NULL OR (commit_grant_revoked_reason::text = ANY (ARRAY['credential_updated'::character varying::text, 'credential_disabled'::character varying::text, 'pin_reset'::character varying::text, 'device_revoked'::character varying::text])))", name: "tk_kiosk_sessions_commit_grant_check"
    t.check_constraint "ended_reason IS NULL OR char_length(btrim(ended_reason::text)) <= 64", name: "tk_kiosk_sessions_ended_reason_check"
    t.check_constraint "expires_at > started_at AND expires_at <= (started_at + 'PT15M'::interval)", name: "tk_kiosk_sessions_expiry_window_check"
    t.check_constraint "session_token_digest IS NULL OR session_token_digest::text ~ '^[0-9a-f]{64}$'::text", name: "tk_kiosk_sessions_token_digest_check"
    t.check_constraint "status::text = 'active'::text AND session_token_digest IS NOT NULL AND ended_at IS NULL OR (status::text = ANY (ARRAY['ended'::character varying::text, 'expired'::character varying::text, 'revoked'::character varying::text])) AND session_token_digest IS NULL AND ended_at IS NOT NULL", name: "tk_kiosk_sessions_lifecycle_check"
    t.check_constraint "status::text = ANY (ARRAY['active'::character varying::text, 'ended'::character varying::text, 'expired'::character varying::text, 'revoked'::character varying::text])", name: "tk_kiosk_sessions_status_check"
  end

  create_table "timekeeping_kiosk_settings", force: :cascade do |t|
    t.bigint "company_id", null: false
    t.string "identification_mode", default: "pin_only", null: false
    t.integer "pin_length", default: 6, null: false
    t.string "break_types", default: ["paid_rest", "unpaid_meal"], null: false, array: true
    t.bigint "updated_by_user_id"
    t.datetime "created_at", null: false
    t.datetime "updated_at", null: false
    t.integer "pairing_duration_days", default: 90, null: false
    t.index ["company_id"], name: "idx_tk_kiosk_settings_company", unique: true
    t.index ["updated_by_user_id"], name: "idx_tk_kiosk_settings_updated_by", where: "(updated_by_user_id IS NOT NULL)"
    t.check_constraint "break_types <@ ARRAY['paid_rest'::character varying, 'unpaid_meal'::character varying, 'on_duty_meal'::character varying]", name: "tk_kiosk_settings_break_types_check"
    t.check_constraint "identification_mode::text = ANY (ARRAY['pin_only'::character varying::text, 'worker_code_and_pin'::character varying::text])", name: "tk_kiosk_settings_mode_check"
    t.check_constraint "pairing_duration_days = ANY (ARRAY[30, 90, 180, 365])", name: "tk_kiosk_settings_pairing_duration_days_check"
    t.check_constraint "pin_length = 6", name: "tk_kiosk_settings_pin_length_check"
  end

  create_table "timekeeping_kiosk_worker_credentials", force: :cascade do |t|
    t.bigint "company_id", null: false
    t.bigint "clock_subject_id", null: false
    t.bigint "employee_id", null: false
    t.string "worker_code", null: false
    t.string "pin_verifier", null: false
    t.string "status", default: "active", null: false
    t.integer "failed_attempts", default: 0, null: false
    t.datetime "failed_window_started_at"
    t.datetime "locked_until"
    t.bigint "configured_by_user_id", null: false
    t.datetime "configured_at", null: false
    t.datetime "disabled_at"
    t.bigint "disabled_by_user_id"
    t.datetime "created_at", null: false
    t.datetime "updated_at", null: false
    t.string "pin_lookup_digest"
    t.integer "pin_lookup_key_version", limit: 2
    t.boolean "pin_self_set_pending", default: false, null: false
    t.index "company_id, lower(btrim((worker_code)::text))", name: "idx_tk_kiosk_creds_company_code", unique: true
    t.index ["company_id", "clock_subject_id"], name: "idx_tk_kiosk_creds_company_subject", unique: true
    t.index ["company_id", "employee_id"], name: "idx_tk_kiosk_creds_company_employee", unique: true
    t.index ["company_id", "pin_lookup_key_version", "pin_lookup_digest"], name: "idx_tk_kiosk_creds_pin_lookup", unique: true, where: "(((status)::text = 'active'::text) AND (pin_lookup_digest IS NOT NULL))"
    t.index ["configured_by_user_id"], name: "idx_on_configured_by_user_id_6c186d6996"
    t.index ["disabled_by_user_id"], name: "idx_on_disabled_by_user_id_38286c2834"
    t.index ["id", "company_id"], name: "idx_tk_kiosk_creds_tenant_key", unique: true
    t.check_constraint "char_length(pin_verifier::text) >= 32 AND char_length(pin_verifier::text) <= 255", name: "tk_kiosk_creds_verifier_check"
    t.check_constraint "failed_attempts >= 0", name: "tk_kiosk_creds_failed_attempts_check"
    t.check_constraint "pin_lookup_digest IS NULL AND pin_lookup_key_version IS NULL OR pin_lookup_digest IS NOT NULL AND pin_lookup_key_version IS NOT NULL", name: "tk_kiosk_creds_lookup_version_check"
    t.check_constraint "pin_lookup_digest IS NULL OR pin_lookup_digest IS NOT NULL AND pin_lookup_digest::text ~ '^[0-9a-f]{64}$'::text", name: "tk_kiosk_creds_lookup_digest_check"
    t.check_constraint "pin_lookup_key_version IS NULL OR pin_lookup_key_version IS NOT NULL AND pin_lookup_key_version >= 1", name: "tk_kiosk_creds_lookup_version_min_check"
    t.check_constraint "status::text = 'active'::text AND disabled_at IS NULL AND disabled_by_user_id IS NULL OR status::text = 'disabled'::text AND disabled_at IS NOT NULL AND disabled_by_user_id IS NOT NULL", name: "tk_kiosk_creds_lifecycle_check"
    t.check_constraint "status::text = ANY (ARRAY['active'::character varying::text, 'disabled'::character varying::text])", name: "tk_kiosk_creds_status_check"
    t.check_constraint "worker_code::text ~ '^[A-Z0-9][A-Z0-9-]{1,23}$'::text", name: "tk_kiosk_creds_worker_code_check"
  end

  create_table "timekeeping_location_policies", force: :cascade do |t|
    t.bigint "company_id", null: false
    t.string "enforcement", default: "off", null: false
    t.string "unavailable_action", default: "block", null: false
    t.bigint "updated_by_user_id", null: false
    t.datetime "created_at", null: false
    t.datetime "updated_at", null: false
    t.index ["company_id"], name: "idx_timekeeping_location_policies_company", unique: true
    t.index ["updated_by_user_id"], name: "idx_timekeeping_location_policies_updated_by"
    t.check_constraint "enforcement::text = ANY (ARRAY['off'::character varying::text, 'flag'::character varying::text, 'require'::character varying::text])", name: "timekeeping_location_policies_enforcement_check"
    t.check_constraint "unavailable_action::text = ANY (ARRAY['block'::character varying::text, 'flag'::character varying::text])", name: "timekeeping_location_policies_unavailable_check"
  end

  create_table "timekeeping_period_locks", force: :cascade do |t|
    t.bigint "company_id", null: false
    t.date "starts_on", null: false
    t.date "ends_on", null: false
    t.string "status", default: "locked", null: false
    t.text "lock_reason", null: false
    t.bigint "locked_by_user_id", null: false
    t.datetime "locked_at", null: false
    t.string "action_key", null: false
    t.string "request_fingerprint", null: false
    t.text "unlock_reason"
    t.bigint "unlocked_by_user_id"
    t.datetime "unlocked_at"
    t.string "unlock_action_key"
    t.datetime "created_at", null: false
    t.datetime "updated_at", null: false
    t.index ["company_id", "action_key"], name: "idx_tk_period_locks_scoped_key", unique: true
    t.index ["company_id", "status", "starts_on", "ends_on"], name: "idx_tk_period_locks_company_range"
    t.index ["company_id", "unlock_action_key"], name: "idx_tk_period_locks_scoped_unlock_key", unique: true, where: "(unlock_action_key IS NOT NULL)"
    t.index ["id", "company_id"], name: "idx_tk_period_locks_tenant_key", unique: true
    t.index ["locked_by_user_id"], name: "index_timekeeping_period_locks_on_locked_by_user_id"
    t.index ["unlocked_by_user_id"], name: "index_timekeeping_period_locks_on_unlocked_by_user_id"
    t.check_constraint "char_length(btrim(action_key::text)) >= 1 AND char_length(btrim(action_key::text)) <= 128", name: "tk_period_locks_action_key_check"
    t.check_constraint "char_length(btrim(lock_reason)) >= 1 AND char_length(btrim(lock_reason)) <= 1000", name: "tk_period_locks_reason_check"
    t.check_constraint "ends_on >= starts_on AND (ends_on - starts_on) <= 366", name: "tk_period_locks_range_check"
    t.check_constraint "request_fingerprint::text ~ '^[0-9a-f]{64}$'::text", name: "tk_period_locks_fingerprint_check"
    t.check_constraint "status::text = 'locked'::text AND unlock_reason IS NULL AND unlocked_by_user_id IS NULL AND unlocked_at IS NULL AND unlock_action_key IS NULL OR status::text = 'unlocked'::text AND unlocked_by_user_id IS NOT NULL AND unlocked_at IS NOT NULL AND unlock_reason IS NOT NULL AND char_length(btrim(unlock_reason)) >= 1 AND char_length(btrim(unlock_reason)) <= 1000 AND unlock_action_key IS NOT NULL AND char_length(btrim(unlock_action_key::text)) >= 1 AND char_length(btrim(unlock_action_key::text)) <= 128", name: "tk_period_locks_lifecycle_check"
    t.check_constraint "status::text = ANY (ARRAY['locked'::character varying, 'unlocked'::character varying]::text[])", name: "tk_period_locks_status_check"
    t.exclusion_constraint "company_id WITH =, daterange(starts_on, ends_on, '[]'::text) WITH &&", where: "(status)::text = 'locked'::text", using: :gist, name: "tk_period_locks_no_overlap"
  end

  create_table "timekeeping_policy_settings", force: :cascade do |t|
    t.bigint "company_id", null: false
    t.string "long_break_pay_policy", default: "paid_until_reviewed", null: false
    t.integer "long_meal_threshold_minutes", default: 90, null: false
    t.integer "long_rest_threshold_minutes", default: 30, null: false
    t.integer "stale_shift_hours", default: 14, null: false
    t.integer "stale_shift_post_schedule_hours", default: 3, null: false
    t.integer "unscheduled_long_shift_hours", default: 12, null: false
    t.integer "late_delivery_review_seconds", default: 120, null: false
    t.string "meal_pay_reporting_mode", default: "separate", null: false
    t.datetime "kiosk_wording_approved_at"
    t.bigint "kiosk_wording_approved_by_user_id"
    t.string "kiosk_wording_approved_revision"
    t.text "kiosk_wording_approval_note"
    t.bigint "updated_by_user_id"
    t.integer "version", default: 1, null: false
    t.datetime "created_at", null: false
    t.datetime "updated_at", null: false
    t.integer "rest_break_minutes", default: 15, null: false
    t.integer "minimum_unpaid_meal_minutes", default: 30, null: false
    t.index ["company_id"], name: "idx_tk_policy_settings_company", unique: true
    t.index ["kiosk_wording_approved_by_user_id"], name: "idx_tk_policy_settings_wording_approver", where: "(kiosk_wording_approved_by_user_id IS NOT NULL)"
    t.index ["updated_by_user_id"], name: "idx_tk_policy_settings_updated_by", where: "(updated_by_user_id IS NOT NULL)"
    t.check_constraint "kiosk_wording_approval_note IS NULL OR char_length(kiosk_wording_approval_note) <= 500", name: "tk_policy_settings_wording_note_check"
    t.check_constraint "kiosk_wording_approved_at IS NULL AND kiosk_wording_approved_by_user_id IS NULL AND kiosk_wording_approved_revision IS NULL OR kiosk_wording_approved_at IS NOT NULL AND kiosk_wording_approved_by_user_id IS NOT NULL AND kiosk_wording_approved_revision IS NOT NULL AND length(btrim(kiosk_wording_approved_revision::text)) > 0", name: "tk_policy_settings_wording_approval_pair_check"
    t.check_constraint "late_delivery_review_seconds >= 60 AND late_delivery_review_seconds <= 600", name: "tk_policy_settings_late_delivery_check"
    t.check_constraint "long_break_pay_policy::text = ANY (ARRAY['paid_until_reviewed'::character varying::text, 'unpaid_until_reviewed'::character varying::text])", name: "tk_policy_settings_long_break_pay_policy_check"
    t.check_constraint "long_meal_threshold_minutes >= 60 AND long_meal_threshold_minutes <= 180", name: "tk_policy_settings_long_meal_check"
    t.check_constraint "long_rest_threshold_minutes >= 20 AND long_rest_threshold_minutes <= 60", name: "tk_policy_settings_long_rest_check"
    t.check_constraint "meal_pay_reporting_mode::text = ANY (ARRAY['separate'::character varying::text, 'combined'::character varying::text])", name: "tk_policy_settings_meal_reporting_check"
    t.check_constraint "minimum_unpaid_meal_minutes >= 30 AND minimum_unpaid_meal_minutes <= 180 AND minimum_unpaid_meal_minutes <= long_meal_threshold_minutes", name: "tk_policy_meal_minimum_check"
    t.check_constraint "rest_break_minutes >= 1 AND rest_break_minutes <= 60 AND rest_break_minutes <= long_rest_threshold_minutes", name: "tk_policy_rest_length_check"
    t.check_constraint "stale_shift_hours >= 13 AND stale_shift_hours <= 24", name: "tk_policy_settings_stale_shift_check"
    t.check_constraint "stale_shift_post_schedule_hours >= 1 AND stale_shift_post_schedule_hours <= 8", name: "tk_policy_settings_post_schedule_check"
    t.check_constraint "unscheduled_long_shift_hours >= 8 AND unscheduled_long_shift_hours <= 23 AND unscheduled_long_shift_hours < stale_shift_hours", name: "tk_policy_settings_unscheduled_long_shift_check"
    t.check_constraint "version >= 1", name: "tk_policy_settings_version_check"
  end

  create_table "timekeeping_practice_choice_syncs", force: :cascade do |t|
    t.bigint "company_id", null: false
    t.string "source_instance", default: "cornerstone_tax", null: false
    t.string "status", null: false
    t.string "catalog_revision"
    t.datetime "last_attempted_at", null: false
    t.datetime "last_succeeded_at"
    t.string "last_error_code"
    t.string "last_error_message", limit: 500
    t.jsonb "counts", default: {}, null: false
    t.bigint "requested_by_user_id"
    t.datetime "created_at", null: false
    t.datetime "updated_at", null: false
    t.index ["company_id", "source_instance"], name: "idx_tk_practice_choice_syncs_company", unique: true
    t.index ["requested_by_user_id"], name: "idx_on_requested_by_user_id_314f843cf8"
    t.check_constraint "status::text <> 'succeeded'::text OR catalog_revision IS NOT NULL AND last_succeeded_at IS NOT NULL", name: "tk_practice_choice_syncs_success_check"
    t.check_constraint "status::text = ANY (ARRAY['succeeded'::character varying::text, 'failed'::character varying::text])", name: "tk_practice_choice_syncs_status_check"
  end

  create_table "timekeeping_practice_choices", force: :cascade do |t|
    t.bigint "company_id", null: false
    t.string "source_instance", default: "cornerstone_tax", null: false
    t.string "kind", null: false
    t.bigint "source_id", null: false
    t.bigint "parent_source_id"
    t.string "name", null: false
    t.string "status", default: "active", null: false
    t.boolean "internal", default: false, null: false
    t.string "system_kind"
    t.bigint "merged_into_source_id"
    t.bigint "current_source_id"
    t.datetime "status_effective_at"
    t.integer "position"
    t.string "first_seen_revision", null: false
    t.string "last_seen_revision", null: false
    t.datetime "last_synced_at", null: false
    t.datetime "created_at", null: false
    t.datetime "updated_at", null: false
    t.index ["company_id", "kind", "status"], name: "idx_tk_practice_choices_company_kind_status"
    t.index ["company_id", "source_instance", "kind", "source_id"], name: "idx_tk_practice_choices_source", unique: true
    t.index ["id", "company_id"], name: "idx_tk_practice_choices_tenant_key", unique: true
    t.check_constraint "(kind::text = 'task'::text) = (parent_source_id IS NOT NULL)", name: "tk_practice_choices_parent_check"
    t.check_constraint "char_length(btrim(name::text)) >= 1 AND char_length(btrim(name::text)) <= 240", name: "tk_practice_choices_name_check"
    t.check_constraint "kind::text = ANY (ARRAY['client'::character varying::text, 'category'::character varying::text, 'task'::character varying::text])", name: "tk_practice_choices_kind_check"
    t.check_constraint "status::text <> 'merged'::text OR kind::text = 'client'::text", name: "tk_practice_choices_merged_client_check"
    t.check_constraint "status::text = 'merged'::text OR merged_into_source_id IS NULL", name: "tk_practice_choices_merge_target_check"
    t.check_constraint "status::text = ANY (ARRAY['active'::character varying::text, 'archived'::character varying::text, 'merged'::character varying::text])", name: "tk_practice_choices_status_check"
  end

  create_table "timekeeping_punches", force: :cascade do |t|
    t.bigint "company_id", null: false
    t.bigint "clock_subject_id", null: false
    t.bigint "employee_id"
    t.bigint "shift_id", null: false
    t.bigint "module_switch_id", null: false
    t.bigint "actor_user_id"
    t.bigint "employee_account_link_id"
    t.string "punch_type", null: false
    t.string "capture_channel", default: "phone", null: false
    t.datetime "occurred_at", null: false
    t.date "work_date", null: false
    t.date "workweek_started_on", null: false
    t.string "timezone", default: "Pacific/Guam", null: false
    t.string "client_action_key", null: false
    t.jsonb "metadata", default: {}, null: false
    t.datetime "created_at", null: false
    t.bigint "kiosk_device_id"
    t.bigint "kiosk_session_id"
    t.datetime "undone_at"
    t.string "undone_action_key", limit: 128
    t.index ["actor_user_id"], name: "index_timekeeping_punches_on_actor_user_id"
    t.index ["company_id", "clock_subject_id", "client_action_key"], name: "idx_timekeeping_punches_scoped_action_key", unique: true
    t.index ["company_id", "clock_subject_id", "occurred_at", "id"], name: "idx_timekeeping_punches_subject_history", order: { occurred_at: :desc, id: :desc }
    t.index ["company_id", "clock_subject_id", "undone_action_key"], name: "idx_timekeeping_punches_scoped_undone_key", unique: true, where: "(undone_action_key IS NOT NULL)"
    t.index ["company_id", "kiosk_device_id"], name: "idx_tk_punches_company_kiosk_device", where: "(kiosk_device_id IS NOT NULL)"
    t.index ["company_id", "shift_id", "punch_type"], name: "idx_timekeeping_punches_shift_type", unique: true, where: "(undone_at IS NULL)"
    t.index ["employee_account_link_id"], name: "index_timekeeping_punches_on_employee_account_link_id"
    t.index ["id", "company_id", "clock_subject_id", "shift_id", "punch_type", "capture_channel", "client_action_key", "actor_user_id"], name: "idx_timekeeping_punches_action_target_key", unique: true
    t.index ["id", "company_id", "clock_subject_id", "shift_id", "punch_type", "capture_channel", "client_action_key"], name: "idx_tk_punches_action_identity_key", unique: true
    t.index ["id", "company_id", "employee_account_link_id"], name: "idx_timekeeping_punches_action_link_key", unique: true
    t.index ["id", "company_id", "kiosk_device_id", "kiosk_session_id"], name: "idx_tk_punches_kiosk_key", unique: true
    t.index ["id", "company_id"], name: "idx_timekeeping_punches_tenant_key", unique: true
    t.index ["module_switch_id", "company_id"], name: "idx_timekeeping_punches_module_switch"
    t.check_constraint "capture_channel::text <> 'kiosk'::text OR kiosk_device_id IS NOT NULL AND kiosk_session_id IS NOT NULL AND employee_id IS NOT NULL AND actor_user_id IS NULL AND employee_account_link_id IS NULL", name: "timekeeping_punches_kiosk_check"
    t.check_constraint "capture_channel::text <> 'manual_recovery'::text OR actor_user_id IS NOT NULL AND kiosk_device_id IS NULL AND kiosk_session_id IS NULL", name: "timekeeping_punches_manual_recovery_check"
    t.check_constraint "capture_channel::text <> 'phone'::text OR employee_account_link_id IS NOT NULL AND employee_id IS NOT NULL AND actor_user_id IS NOT NULL AND kiosk_device_id IS NULL AND kiosk_session_id IS NULL", name: "timekeeping_punches_phone_link_check"
    t.check_constraint "capture_channel::text = ANY (ARRAY['phone'::character varying::text, 'manual_recovery'::character varying::text, 'kiosk'::character varying::text])", name: "timekeeping_punches_channel_check"
    t.check_constraint "char_length(btrim(client_action_key::text)) >= 1 AND char_length(btrim(client_action_key::text)) <= 128", name: "timekeeping_punches_action_key_check"
    t.check_constraint "char_length(btrim(timezone::text)) >= 1 AND char_length(btrim(timezone::text)) <= 64", name: "timekeeping_punches_timezone_check"
    t.check_constraint "employee_account_link_id IS NULL OR employee_id IS NOT NULL", name: "timekeeping_punches_link_employee_check"
    t.check_constraint "jsonb_typeof(metadata) = 'object'::text", name: "timekeeping_punches_metadata_check"
    t.check_constraint "punch_type::text = ANY (ARRAY['clock_in'::character varying::text, 'clock_out'::character varying::text])", name: "timekeeping_punches_type_check"
    t.check_constraint "undone_at IS NULL AND undone_action_key IS NULL OR undone_at IS NOT NULL AND undone_at >= occurred_at AND undone_action_key IS NOT NULL AND char_length(btrim(undone_action_key::text)) >= 1 AND char_length(btrim(undone_action_key::text)) <= 128", name: "timekeeping_punches_undone_check"
    t.check_constraint "workweek_started_on <= work_date", name: "timekeeping_punches_workweek_check"
  end

  create_table "timekeeping_recovery_events", force: :cascade do |t|
    t.bigint "company_id", null: false
    t.bigint "clock_subject_id", null: false
    t.bigint "employee_id"
    t.bigint "shift_id", null: false
    t.bigint "module_switch_id", null: false
    t.bigint "actor_user_id", null: false
    t.bigint "employee_account_link_id"
    t.string "recovery_kind", null: false
    t.string "recovery_source", null: false
    t.text "reason", null: false
    t.datetime "occurred_at", null: false
    t.date "work_date", null: false
    t.date "workweek_started_on", null: false
    t.string "timezone", default: "Pacific/Guam", null: false
    t.string "client_action_key", null: false
    t.jsonb "changes_summary", default: {}, null: false
    t.datetime "created_at", null: false
    t.index ["actor_user_id"], name: "index_timekeeping_recovery_events_on_actor_user_id"
    t.index ["company_id", "clock_subject_id", "client_action_key"], name: "idx_timekeeping_recovery_events_scoped_key", unique: true
    t.index ["company_id", "shift_id", "occurred_at", "id"], name: "idx_timekeeping_recovery_events_shift_history"
    t.index ["employee_account_link_id"], name: "index_timekeeping_recovery_events_on_employee_account_link_id"
    t.index ["id", "company_id"], name: "idx_timekeeping_recovery_events_tenant_key", unique: true
    t.index ["module_switch_id", "company_id"], name: "idx_timekeeping_recovery_events_module_switch"
    t.check_constraint "char_length(btrim(client_action_key::text)) >= 1 AND char_length(btrim(client_action_key::text)) <= 128", name: "timekeeping_recovery_events_action_key_check"
    t.check_constraint "char_length(btrim(reason)) >= 1 AND char_length(btrim(reason)) <= 1000", name: "timekeeping_recovery_events_reason_check"
    t.check_constraint "char_length(btrim(timezone::text)) >= 1 AND char_length(btrim(timezone::text)) <= 64", name: "timekeeping_recovery_events_timezone_check"
    t.check_constraint "employee_account_link_id IS NULL OR employee_id IS NOT NULL", name: "timekeeping_recovery_events_link_employee_check"
    t.check_constraint "jsonb_typeof(changes_summary) = 'object'::text", name: "timekeeping_recovery_events_changes_check"
    t.check_constraint "recovery_kind::text = ANY (ARRAY['outage_shift'::character varying::text, 'missed_clock_out'::character varying::text])", name: "timekeeping_recovery_events_kind_check"
    t.check_constraint "recovery_source::text = ANY (ARRAY['outage'::character varying::text, 'missed_punch'::character varying::text, 'device_offline'::character varying::text, 'location_blocked'::character varying::text])", name: "timekeeping_recovery_events_source_check"
    t.check_constraint "workweek_started_on <= work_date", name: "timekeeping_recovery_events_workweek_check"
  end

  create_table "timekeeping_review_group_reviewers", force: :cascade do |t|
    t.bigint "company_id", null: false
    t.bigint "review_group_id", null: false
    t.bigint "user_id", null: false
    t.string "status", default: "active", null: false
    t.bigint "assigned_by_user_id", null: false
    t.datetime "assigned_at", null: false
    t.bigint "revoked_by_user_id"
    t.datetime "revoked_at"
    t.datetime "created_at", null: false
    t.datetime "updated_at", null: false
    t.index ["assigned_by_user_id"], name: "idx_on_assigned_by_user_id_43922b3273"
    t.index ["company_id", "review_group_id", "status"], name: "idx_tk_review_group_reviewers_company_group_status"
    t.index ["company_id", "review_group_id", "user_id"], name: "idx_tk_review_group_reviewers_active_unique", unique: true, where: "((status)::text = 'active'::text)"
    t.index ["company_id", "user_id", "status"], name: "idx_tk_review_group_reviewers_company_user_status"
    t.index ["revoked_by_user_id"], name: "index_timekeeping_review_group_reviewers_on_revoked_by_user_id"
    t.index ["user_id"], name: "index_timekeeping_review_group_reviewers_on_user_id"
    t.check_constraint "status::text = 'active'::text AND revoked_at IS NULL AND revoked_by_user_id IS NULL OR status::text = 'revoked'::text AND revoked_at IS NOT NULL AND revoked_by_user_id IS NOT NULL", name: "tk_review_group_reviewers_lifecycle_check"
    t.check_constraint "status::text = ANY (ARRAY['active'::character varying::text, 'revoked'::character varying::text])", name: "tk_review_group_reviewers_status_check"
  end

  create_table "timekeeping_review_groups", force: :cascade do |t|
    t.bigint "company_id", null: false
    t.string "name", null: false
    t.string "code"
    t.string "status", default: "active", null: false
    t.datetime "archived_at"
    t.bigint "archived_by_user_id"
    t.bigint "created_by_user_id", null: false
    t.datetime "created_at", null: false
    t.datetime "updated_at", null: false
    t.index "company_id, lower(btrim((code)::text))", name: "idx_timekeeping_review_groups_active_code", unique: true, where: "((code IS NOT NULL) AND ((status)::text = 'active'::text))"
    t.index "company_id, lower(btrim((name)::text))", name: "idx_timekeeping_review_groups_active_name", unique: true, where: "((status)::text = 'active'::text)"
    t.index ["archived_by_user_id"], name: "index_timekeeping_review_groups_on_archived_by_user_id"
    t.index ["company_id", "status"], name: "idx_timekeeping_review_groups_company_status"
    t.index ["created_by_user_id"], name: "index_timekeeping_review_groups_on_created_by_user_id"
    t.index ["id", "company_id"], name: "idx_timekeeping_review_groups_tenant_key", unique: true
    t.check_constraint "char_length(btrim(name::text)) >= 1 AND char_length(btrim(name::text)) <= 120", name: "timekeeping_review_groups_name_check"
    t.check_constraint "code IS NULL OR char_length(btrim(code::text)) >= 1 AND char_length(btrim(code::text)) <= 40", name: "timekeeping_review_groups_code_check"
    t.check_constraint "status::text = 'active'::text AND archived_at IS NULL AND archived_by_user_id IS NULL OR status::text = 'archived'::text AND archived_at IS NOT NULL AND archived_by_user_id IS NOT NULL", name: "timekeeping_review_groups_archival_check"
    t.check_constraint "status::text = ANY (ARRAY['active'::character varying::text, 'archived'::character varying::text])", name: "timekeeping_review_groups_status_check"
  end

  create_table "timekeeping_schedule_presets", force: :cascade do |t|
    t.bigint "company_id", null: false
    t.string "name", null: false
    t.integer "start_time_minutes", null: false
    t.integer "end_time_minutes", null: false
    t.boolean "crosses_midnight", default: false, null: false
    t.integer "early_clock_in_minutes", default: 5, null: false
    t.string "status", default: "active", null: false
    t.datetime "archived_at"
    t.bigint "archived_by_user_id"
    t.bigint "created_by_user_id", null: false
    t.datetime "created_at", null: false
    t.datetime "updated_at", null: false
    t.index "company_id, lower(btrim((name)::text))", name: "idx_tk_schedule_presets_active_name", unique: true, where: "((status)::text = 'active'::text)"
    t.index ["archived_by_user_id"], name: "index_timekeeping_schedule_presets_on_archived_by_user_id"
    t.index ["company_id", "status"], name: "idx_tk_schedule_presets_company_status"
    t.index ["created_by_user_id"], name: "index_timekeeping_schedule_presets_on_created_by_user_id"
    t.index ["id", "company_id"], name: "idx_tk_schedule_presets_tenant_key", unique: true
    t.check_constraint "char_length(btrim(name::text)) >= 1 AND char_length(btrim(name::text)) <= 120", name: "tk_schedule_presets_name_check"
    t.check_constraint "crosses_midnight = false AND end_time_minutes > start_time_minutes OR crosses_midnight = true AND end_time_minutes < start_time_minutes", name: "tk_schedule_presets_window_check"
    t.check_constraint "early_clock_in_minutes >= 0 AND early_clock_in_minutes <= 120", name: "tk_schedule_presets_early_window_check"
    t.check_constraint "end_time_minutes >= 0 AND end_time_minutes <= 1439", name: "tk_schedule_presets_end_minutes_check"
    t.check_constraint "start_time_minutes >= 0 AND start_time_minutes <= 1439", name: "tk_schedule_presets_start_minutes_check"
    t.check_constraint "status::text = 'active'::text AND archived_at IS NULL AND archived_by_user_id IS NULL OR status::text = 'archived'::text AND archived_at IS NOT NULL AND archived_by_user_id IS NOT NULL", name: "tk_schedule_presets_archival_check"
    t.check_constraint "status::text = ANY (ARRAY['active'::character varying::text, 'archived'::character varying::text])", name: "tk_schedule_presets_status_check"
  end

  create_table "timekeeping_scheduled_shifts", force: :cascade do |t|
    t.bigint "company_id", null: false
    t.bigint "clock_subject_id", null: false
    t.bigint "employee_id", null: false
    t.bigint "preset_id"
    t.date "work_date", null: false
    t.string "timezone", default: "Pacific/Guam", null: false
    t.datetime "starts_at", null: false
    t.datetime "ends_at", null: false
    t.integer "early_clock_in_minutes", default: 5, null: false
    t.string "status", default: "scheduled", null: false
    t.datetime "cleared_at"
    t.bigint "cleared_by_user_id"
    t.text "clear_reason"
    t.bigint "created_by_user_id", null: false
    t.datetime "created_at", null: false
    t.datetime "updated_at", null: false
    t.index ["cleared_by_user_id"], name: "index_timekeeping_scheduled_shifts_on_cleared_by_user_id"
    t.index ["company_id", "clock_subject_id", "starts_at"], name: "idx_tk_scheduled_shifts_subject_start"
    t.index ["company_id", "work_date", "status"], name: "idx_tk_scheduled_shifts_company_date"
    t.index ["created_by_user_id"], name: "index_timekeeping_scheduled_shifts_on_created_by_user_id"
    t.index ["id", "company_id", "clock_subject_id"], name: "idx_tk_scheduled_shifts_subject_key", unique: true
    t.index ["id", "company_id"], name: "idx_tk_scheduled_shifts_tenant_key", unique: true
    t.index ["preset_id"], name: "idx_tk_scheduled_shifts_preset", where: "(preset_id IS NOT NULL)"
    t.check_constraint "char_length(btrim(timezone::text)) >= 1 AND char_length(btrim(timezone::text)) <= 64", name: "tk_scheduled_shifts_timezone_check"
    t.check_constraint "early_clock_in_minutes >= 0 AND early_clock_in_minutes <= 120", name: "tk_scheduled_shifts_early_window_check"
    t.check_constraint "ends_at > starts_at AND ends_at <= (starts_at + 'PT24H'::interval)", name: "tk_scheduled_shifts_window_check"
    t.check_constraint "status::text = 'scheduled'::text AND cleared_at IS NULL AND cleared_by_user_id IS NULL AND clear_reason IS NULL OR status::text = 'cleared'::text AND cleared_at IS NOT NULL AND cleared_by_user_id IS NOT NULL AND clear_reason IS NOT NULL AND char_length(btrim(clear_reason)) >= 1 AND char_length(btrim(clear_reason)) <= 500", name: "tk_scheduled_shifts_lifecycle_check"
    t.check_constraint "status::text = ANY (ARRAY['scheduled'::character varying::text, 'cleared'::character varying::text])", name: "tk_scheduled_shifts_status_check"
    t.exclusion_constraint "company_id WITH =, clock_subject_id WITH =, tsrange(starts_at, ends_at, '[)'::text) WITH &&", where: "(status)::text = 'scheduled'::text", using: :gist, name: "tk_scheduled_shifts_no_overlap"
  end

  create_table "timekeeping_schedules", force: :cascade do |t|
    t.bigint "company_id", null: false
    t.string "name", null: false
    t.string "timezone", default: "Pacific/Guam", null: false
    t.jsonb "workdays", default: [], null: false
    t.integer "start_time_minutes", null: false
    t.integer "end_time_minutes", null: false
    t.boolean "crosses_midnight", default: false, null: false
    t.integer "early_clock_in_minutes", default: 5, null: false
    t.string "status", default: "active", null: false
    t.datetime "archived_at"
    t.bigint "archived_by_user_id"
    t.bigint "created_by_user_id", null: false
    t.datetime "created_at", null: false
    t.datetime "updated_at", null: false
    t.index "company_id, lower(btrim((name)::text))", name: "idx_timekeeping_schedules_active_name", unique: true, where: "((status)::text = 'active'::text)"
    t.index ["archived_by_user_id"], name: "index_timekeeping_schedules_on_archived_by_user_id"
    t.index ["company_id", "status"], name: "idx_timekeeping_schedules_company_status"
    t.index ["created_by_user_id"], name: "index_timekeeping_schedules_on_created_by_user_id"
    t.index ["id", "company_id"], name: "idx_timekeeping_schedules_tenant_key", unique: true
    t.check_constraint "char_length(btrim(name::text)) >= 1 AND char_length(btrim(name::text)) <= 120", name: "timekeeping_schedules_name_check"
    t.check_constraint "char_length(btrim(timezone::text)) >= 1 AND char_length(btrim(timezone::text)) <= 64", name: "timekeeping_schedules_timezone_check"
    t.check_constraint "crosses_midnight = false AND end_time_minutes > start_time_minutes OR crosses_midnight = true AND end_time_minutes <> start_time_minutes", name: "timekeeping_schedules_window_check"
    t.check_constraint "early_clock_in_minutes >= 0 AND early_clock_in_minutes <= 120", name: "timekeeping_schedules_early_window_check"
    t.check_constraint "end_time_minutes >= 0 AND end_time_minutes <= 1439", name: "timekeeping_schedules_end_minutes_check"
    t.check_constraint "jsonb_typeof(workdays) = 'array'::text", name: "timekeeping_schedules_workdays_check"
    t.check_constraint "start_time_minutes >= 0 AND start_time_minutes <= 1439", name: "timekeeping_schedules_start_minutes_check"
    t.check_constraint "status::text = 'active'::text AND archived_at IS NULL AND archived_by_user_id IS NULL OR status::text = 'archived'::text AND archived_at IS NOT NULL AND archived_by_user_id IS NOT NULL", name: "timekeeping_schedules_archival_check"
    t.check_constraint "status::text = ANY (ARRAY['active'::character varying::text, 'archived'::character varying::text])", name: "timekeeping_schedules_status_check"
  end

  create_table "timekeeping_shift_attendances", force: :cascade do |t|
    t.bigint "company_id", null: false
    t.bigint "clock_subject_id", null: false
    t.bigint "shift_id", null: false
    t.bigint "scheduled_shift_id"
    t.string "attendance_status", null: false
    t.string "capture_channel", null: false
    t.boolean "flexible_hours", default: false, null: false
    t.boolean "unscheduled_review_required", default: false, null: false
    t.datetime "clocked_in_at", null: false
    t.datetime "scheduled_starts_at"
    t.datetime "scheduled_ends_at"
    t.integer "early_clock_in_minutes"
    t.integer "minutes_from_scheduled_start"
    t.datetime "created_at", null: false
    t.index ["company_id", "clock_subject_id", "clocked_in_at"], name: "idx_tk_shift_attendances_subject_history"
    t.index ["company_id", "scheduled_shift_id"], name: "idx_tk_shift_attendances_scheduled_shift", where: "(scheduled_shift_id IS NOT NULL)"
    t.index ["company_id", "shift_id"], name: "idx_tk_shift_attendances_shift", unique: true
    t.check_constraint "attendance_status::text = 'unscheduled'::text AND scheduled_shift_id IS NULL AND scheduled_starts_at IS NULL AND scheduled_ends_at IS NULL AND early_clock_in_minutes IS NULL AND minutes_from_scheduled_start IS NULL OR attendance_status::text <> 'unscheduled'::text AND scheduled_shift_id IS NOT NULL AND scheduled_starts_at IS NOT NULL AND scheduled_ends_at IS NOT NULL AND early_clock_in_minutes IS NOT NULL AND minutes_from_scheduled_start IS NOT NULL", name: "tk_shift_attendances_schedule_check"
    t.check_constraint "attendance_status::text = ANY (ARRAY['early'::character varying::text, 'on_time'::character varying::text, 'late'::character varying::text, 'unscheduled'::character varying::text])", name: "tk_shift_attendances_status_check"
    t.check_constraint "capture_channel::text = ANY (ARRAY['phone'::character varying::text, 'staff_assisted'::character varying::text, 'worker_recovery'::character varying::text])", name: "tk_shift_attendances_channel_check"
    t.check_constraint "unscheduled_review_required = (attendance_status::text = 'unscheduled'::text AND NOT flexible_hours)", name: "tk_shift_attendances_review_check"
  end

  create_table "timekeeping_shift_auto_closures", force: :cascade do |t|
    t.bigint "company_id", null: false
    t.bigint "clock_subject_id", null: false
    t.bigint "shift_id", null: false
    t.bigint "closed_break_id"
    t.string "prior_status", null: false
    t.integer "threshold_seconds", null: false
    t.datetime "original_clocked_in_at", null: false
    t.datetime "closed_at", null: false
    t.datetime "detected_at", null: false
    t.integer "worked_seconds", null: false
    t.boolean "required_details_missing", default: false, null: false
    t.boolean "period_locked", default: false, null: false
    t.text "reason", null: false
    t.jsonb "metadata", default: {}, null: false
    t.datetime "created_at", null: false
    t.index ["company_id", "detected_at"], name: "idx_tk_shift_auto_closures_company_detected"
    t.index ["company_id", "shift_id"], name: "idx_tk_shift_auto_closures_shift", unique: true
    t.index ["id", "company_id"], name: "idx_tk_shift_auto_closures_tenant_key", unique: true
    t.check_constraint "(prior_status::text = 'on_break'::text) = (closed_break_id IS NOT NULL)", name: "tk_shift_auto_closures_break_check"
    t.check_constraint "char_length(btrim(reason)) >= 1 AND char_length(btrim(reason)) <= 1000", name: "tk_shift_auto_closures_reason_check"
    t.check_constraint "closed_at >= original_clocked_in_at AND closed_at <= detected_at", name: "tk_shift_auto_closures_interval_check"
    t.check_constraint "jsonb_typeof(metadata) = 'object'::text", name: "tk_shift_auto_closures_metadata_check"
    t.check_constraint "prior_status::text = ANY (ARRAY['working'::character varying, 'on_break'::character varying]::text[])", name: "tk_shift_auto_closures_prior_status_check"
    t.check_constraint "threshold_seconds >= 3600 AND threshold_seconds <= 86400", name: "tk_shift_auto_closures_threshold_check"
    t.check_constraint "worked_seconds >= 0", name: "tk_shift_auto_closures_worked_check"
  end

  create_table "timekeeping_shift_corrections", force: :cascade do |t|
    t.bigint "company_id", null: false
    t.bigint "clock_subject_id", null: false
    t.bigint "employee_id"
    t.bigint "shift_id", null: false
    t.bigint "module_switch_id", null: false
    t.bigint "review_group_id", null: false
    t.bigint "actor_user_id", null: false
    t.integer "revision_number", null: false
    t.bigint "supersedes_correction_id"
    t.datetime "corrected_clocked_in_at", null: false
    t.datetime "corrected_clocked_out_at", null: false
    t.date "corrected_clock_in_work_date", null: false
    t.date "corrected_clock_out_work_date", null: false
    t.date "corrected_workweek_started_on", null: false
    t.string "timezone", default: "Pacific/Guam", null: false
    t.integer "corrected_paid_break_seconds", default: 0, null: false
    t.integer "corrected_unpaid_break_seconds", default: 0, null: false
    t.integer "corrected_worked_seconds", null: false
    t.string "reason", null: false
    t.string "action_key", null: false
    t.string "request_fingerprint", null: false
    t.datetime "recorded_at", null: false
    t.jsonb "metadata", default: {}, null: false
    t.datetime "created_at", null: false
    t.jsonb "corrected_unpaid_meal_intervals", default: [], null: false
    t.index ["actor_user_id"], name: "index_timekeeping_shift_corrections_on_actor_user_id"
    t.index ["company_id", "clock_subject_id", "action_key"], name: "idx_tk_shift_corrections_action_key", unique: true
    t.index ["company_id", "clock_subject_id", "corrected_workweek_started_on"], name: "idx_tk_shift_corrections_subject_workweek"
    t.index ["company_id", "review_group_id", "recorded_at"], name: "idx_tk_shift_corrections_group_recorded", order: { recorded_at: :desc }
    t.index ["company_id", "shift_id", "revision_number"], name: "idx_tk_shift_corrections_shift_revision", unique: true
    t.index ["company_id", "shift_id", "supersedes_correction_id"], name: "idx_tk_shift_corrections_supersedes_unique", unique: true, where: "(supersedes_correction_id IS NOT NULL)"
    t.index ["employee_id"], name: "index_timekeeping_shift_corrections_on_employee_id"
    t.index ["id", "company_id", "shift_id", "revision_number"], name: "idx_tk_shift_corrections_tenant_shift_rev_key", unique: true
    t.index ["id", "company_id", "shift_id"], name: "idx_tk_shift_corrections_tenant_shift_key", unique: true
    t.check_constraint "char_length(btrim(action_key::text)) >= 1 AND char_length(btrim(action_key::text)) <= 128", name: "tk_shift_corrections_action_key_check"
    t.check_constraint "char_length(btrim(reason::text)) >= 1 AND char_length(btrim(reason::text)) <= 1000", name: "tk_shift_corrections_reason_check"
    t.check_constraint "char_length(btrim(timezone::text)) >= 1 AND char_length(btrim(timezone::text)) <= 64", name: "tk_shift_corrections_timezone_check"
    t.check_constraint "corrected_clock_out_work_date >= corrected_clock_in_work_date", name: "tk_shift_corrections_work_date_check"
    t.check_constraint "corrected_clocked_out_at >= corrected_clocked_in_at", name: "tk_shift_corrections_interval_check"
    t.check_constraint "corrected_paid_break_seconds >= 0 AND corrected_unpaid_break_seconds >= 0 AND corrected_worked_seconds >= 0", name: "tk_shift_corrections_non_negative_seconds_check"
    t.check_constraint "corrected_worked_seconds::numeric <= round(EXTRACT(epoch FROM corrected_clocked_out_at - corrected_clocked_in_at))", name: "tk_shift_corrections_worked_bound_check"
    t.check_constraint "corrected_workweek_started_on <= corrected_clock_in_work_date", name: "tk_shift_corrections_workweek_check"
    t.check_constraint "jsonb_typeof(corrected_unpaid_meal_intervals) = 'array'::text", name: "tk_shift_corrections_meal_intervals_check"
    t.check_constraint "request_fingerprint::text ~ '^[0-9a-f]{64}$'::text", name: "tk_shift_corrections_fingerprint_check"
    t.check_constraint "revision_number = 1 AND supersedes_correction_id IS NULL OR revision_number > 1 AND supersedes_correction_id IS NOT NULL", name: "tk_shift_corrections_supersedes_check"
    t.check_constraint "revision_number >= 1", name: "tk_shift_corrections_revision_check"
  end

  create_table "timekeeping_shift_exceptions", force: :cascade do |t|
    t.bigint "company_id", null: false
    t.bigint "clock_subject_id", null: false
    t.bigint "employee_id"
    t.bigint "shift_id", null: false
    t.bigint "related_shift_id"
    t.bigint "module_switch_id", null: false
    t.bigint "actor_user_id"
    t.bigint "employee_account_link_id"
    t.string "exception_type", null: false
    t.string "authority_kind", default: "worker_report", null: false
    t.string "capture_channel", default: "phone", null: false
    t.datetime "recorded_at", null: false
    t.date "work_date", null: false
    t.date "workweek_started_on", null: false
    t.string "timezone", default: "Pacific/Guam", null: false
    t.boolean "worker_consented", default: false, null: false
    t.boolean "employer_consented", default: false, null: false
    t.boolean "extraordinary_emergency", default: false, null: false
    t.text "reason", null: false
    t.text "evidence_summary", null: false
    t.string "client_action_key", null: false
    t.jsonb "metadata", default: {}, null: false
    t.datetime "created_at", null: false
    t.bigint "kiosk_device_id"
    t.bigint "kiosk_session_id"
    t.index "company_id, shift_id, ((metadata ->> 'action_kind'::text)), COALESCE((metadata ->> 'break_id'::text), ''::text)", name: "idx_timekeeping_shift_exceptions_stale_review_unique", unique: true, where: "((exception_type)::text = 'stale_shift_review'::text)"
    t.index "company_id, shift_id, ((metadata ->> 'break_id'::text))", name: "idx_timekeeping_shift_exceptions_long_break_unique", unique: true, where: "((exception_type)::text = 'long_break_review'::text)"
    t.index "company_id, shift_id, related_shift_id, exception_type, COALESCE((metadata ->> 'originating_shift_id'::text), ''::text), COALESCE((metadata ->> 'originating_shift_clocked_in_at'::text), ''::text), COALESCE((metadata ->> 'originating_shift_clocked_out_at'::text), ''::text), COALESCE((metadata ->> 'paired_shift_id'::text), ''::text), COALESCE((metadata ->> 'paired_shift_clocked_in_at'::text), ''::text), COALESCE((metadata ->> 'paired_shift_clocked_out_at'::text), ''::text)", name: "idx_timekeeping_shift_exceptions_split_attestation_v2_unique", unique: true, where: "((related_shift_id IS NOT NULL) AND ((authority_kind)::text = 'employer_attestation'::text))"
    t.index ["actor_user_id"], name: "index_timekeeping_shift_exceptions_on_actor_user_id"
    t.index ["company_id", "clock_subject_id", "client_action_key"], name: "idx_timekeeping_shift_exceptions_scoped_key", unique: true
    t.index ["company_id", "kiosk_device_id"], name: "idx_timekeeping_shift_exceptions_kiosk_device", where: "(kiosk_device_id IS NOT NULL)"
    t.index ["company_id", "shift_id", "exception_type", "related_shift_id"], name: "idx_timekeeping_shift_exceptions_split_worker_unique", unique: true, where: "((related_shift_id IS NOT NULL) AND ((authority_kind)::text = 'worker_report'::text))"
    t.index ["company_id", "shift_id", "exception_type", "work_date", "authority_kind"], name: "idx_timekeeping_shift_exceptions_meal_waiver_v2_unique", unique: true, where: "((related_shift_id IS NULL) AND ((exception_type)::text = 'meal_waiver'::text))"
    t.index ["employee_account_link_id"], name: "index_timekeeping_shift_exceptions_on_employee_account_link_id"
    t.index ["id", "company_id"], name: "idx_timekeeping_shift_exceptions_tenant_key", unique: true
    t.index ["module_switch_id", "company_id"], name: "idx_timekeeping_shift_exceptions_module_switch"
    t.check_constraint "(exception_type::text <> ALL (ARRAY['long_break_review'::character varying::text, 'stale_shift_review'::character varying::text, 'late_delivery_review'::character varying::text])) OR authority_kind::text = 'worker_report'::text AND employee_id IS NOT NULL AND related_shift_id IS NULL AND worker_consented = false AND employer_consented = false AND extraordinary_emergency = false", name: "timekeeping_shift_exceptions_review_check"
    t.check_constraint "(exception_type::text <> ALL (ARRAY['stale_shift_review'::character varying::text, 'late_delivery_review'::character varying::text])) OR (COALESCE(metadata ->> 'action_kind'::text, ''::text) = ANY (ARRAY['clock_in'::text, 'clock_out'::text, 'break_start'::text, 'break_end'::text, 'break_end_clock_out'::text])) AND ((COALESCE(metadata ->> 'action_kind'::text, ''::text) = ANY (ARRAY['clock_in'::text, 'clock_out'::text])) OR COALESCE(metadata ->> 'break_id'::text, ''::text) ~ '^[1-9][0-9]*$'::text)", name: "timekeeping_shift_exceptions_review_action_check"
    t.check_constraint "(exception_type::text <> ALL (ARRAY['stale_shift_review'::character varying::text, 'late_delivery_review'::character varying::text])) OR capture_channel::text = 'kiosk'::text", name: "timekeeping_shift_exceptions_kiosk_types_check"
    t.check_constraint "authority_kind::text <> 'employer_attestation'::text OR capture_channel::text = 'employer_review'::text AND employee_account_link_id IS NULL", name: "timekeeping_shift_exceptions_employer_attestation_check"
    t.check_constraint "authority_kind::text <> 'worker_report'::text OR (capture_channel::text = ANY (ARRAY['phone'::character varying::text, 'manual_recovery'::character varying::text, 'kiosk'::character varying::text])) AND employer_consented = false", name: "timekeeping_shift_exceptions_worker_report_check"
    t.check_constraint "authority_kind::text = ANY (ARRAY['worker_report'::character varying::text, 'employer_attestation'::character varying::text])", name: "timekeeping_shift_exceptions_authority_check"
    t.check_constraint "capture_channel::text <> 'kiosk'::text OR (exception_type::text = ANY (ARRAY['long_break_review'::character varying::text, 'stale_shift_review'::character varying::text, 'late_delivery_review'::character varying::text])) AND kiosk_device_id IS NOT NULL AND kiosk_session_id IS NOT NULL AND actor_user_id IS NULL AND employee_account_link_id IS NULL", name: "timekeeping_shift_exceptions_kiosk_check"
    t.check_constraint "capture_channel::text <> 'phone'::text OR employee_account_link_id IS NOT NULL AND employee_id IS NOT NULL", name: "timekeeping_shift_exceptions_phone_link_check"
    t.check_constraint "capture_channel::text = 'kiosk'::text OR actor_user_id IS NOT NULL", name: "timekeeping_shift_exceptions_actor_check"
    t.check_constraint "capture_channel::text = 'kiosk'::text OR kiosk_device_id IS NULL AND kiosk_session_id IS NULL", name: "timekeeping_shift_exceptions_non_kiosk_ids_check"
    t.check_constraint "capture_channel::text = ANY (ARRAY['phone'::character varying::text, 'manual_recovery'::character varying::text, 'employer_review'::character varying::text, 'kiosk'::character varying::text])", name: "timekeeping_shift_exceptions_channel_check"
    t.check_constraint "char_length(btrim(client_action_key::text)) >= 1 AND char_length(btrim(client_action_key::text)) <= 128", name: "timekeeping_shift_exceptions_action_key_check"
    t.check_constraint "char_length(btrim(evidence_summary)) >= 1 AND char_length(btrim(evidence_summary)) <= 1000", name: "timekeeping_shift_exceptions_evidence_check"
    t.check_constraint "char_length(btrim(reason)) >= 1 AND char_length(btrim(reason)) <= 1000", name: "timekeeping_shift_exceptions_reason_check"
    t.check_constraint "char_length(btrim(timezone::text)) >= 1 AND char_length(btrim(timezone::text)) <= 64", name: "timekeeping_shift_exceptions_timezone_check"
    t.check_constraint "employee_account_link_id IS NULL OR employee_id IS NOT NULL", name: "timekeeping_shift_exceptions_link_employee_check"
    t.check_constraint "exception_type::text <> 'long_break_review'::text OR (capture_channel::text = ANY (ARRAY['kiosk'::character varying::text, 'phone'::character varying::text, 'manual_recovery'::character varying::text])) AND COALESCE(metadata ->> 'break_id'::text, ''::text) ~ '^[1-9][0-9]*$'::text", name: "timekeeping_shift_exceptions_long_break_check"
    t.check_constraint "exception_type::text <> 'meal_waiver'::text OR related_shift_id IS NULL AND (authority_kind::text = 'worker_report'::text AND worker_consented = true AND employer_consented = false OR authority_kind::text = 'employer_attestation'::text AND employer_consented = true)", name: "timekeeping_shift_exceptions_meal_waiver_consent_check"
    t.check_constraint "exception_type::text <> 'split_shift_emergency'::text OR extraordinary_emergency = true AND related_shift_id IS NOT NULL AND related_shift_id <> shift_id", name: "timekeeping_shift_exceptions_split_emergency_check"
    t.check_constraint "exception_type::text = ANY (ARRAY['meal_waiver'::character varying::text, 'split_shift_emergency'::character varying::text, 'long_break_review'::character varying::text, 'stale_shift_review'::character varying::text, 'late_delivery_review'::character varying::text])", name: "timekeeping_shift_exceptions_type_check"
    t.check_constraint "jsonb_typeof(metadata) = 'object'::text", name: "timekeeping_shift_exceptions_metadata_check"
    t.check_constraint "workweek_started_on <= work_date", name: "timekeeping_shift_exceptions_workweek_check"
  end

  create_table "timekeeping_shift_review_decisions", force: :cascade do |t|
    t.bigint "company_id", null: false
    t.bigint "clock_subject_id", null: false
    t.bigint "employee_id"
    t.bigint "shift_id", null: false
    t.bigint "module_switch_id", null: false
    t.bigint "review_group_id", null: false
    t.bigint "actor_user_id", null: false
    t.integer "decision_number", null: false
    t.bigint "supersedes_decision_id"
    t.bigint "shift_correction_id"
    t.integer "target_source_revision", default: 0, null: false
    t.string "review_status", null: false
    t.string "overtime_authorization_status", default: "not_applicable", null: false
    t.integer "compensable_worked_seconds", null: false
    t.string "reason"
    t.string "action_key", null: false
    t.string "request_fingerprint", null: false
    t.datetime "decided_at", null: false
    t.jsonb "metadata", default: {}, null: false
    t.datetime "created_at", null: false
    t.index ["actor_user_id"], name: "index_timekeeping_shift_review_decisions_on_actor_user_id"
    t.index ["company_id", "clock_subject_id", "action_key"], name: "idx_tk_shift_review_decisions_action_key", unique: true
    t.index ["company_id", "review_group_id", "decided_at"], name: "idx_tk_shift_review_decisions_group_decided", order: { decided_at: :desc }
    t.index ["company_id", "shift_id", "decision_number"], name: "idx_tk_shift_review_decisions_shift_number", unique: true
    t.index ["company_id", "shift_id", "supersedes_decision_id"], name: "idx_tk_shift_review_decisions_supersedes_unique", unique: true, where: "(supersedes_decision_id IS NOT NULL)"
    t.index ["employee_id"], name: "index_timekeeping_shift_review_decisions_on_employee_id"
    t.index ["id", "company_id", "shift_id"], name: "idx_tk_shift_review_decisions_tenant_shift_key", unique: true
    t.check_constraint "char_length(btrim(action_key::text)) >= 1 AND char_length(btrim(action_key::text)) <= 128", name: "tk_shift_review_decisions_action_key_check"
    t.check_constraint "compensable_worked_seconds >= 0", name: "tk_shift_review_decisions_compensable_seconds_check"
    t.check_constraint "decision_number = 1 AND supersedes_decision_id IS NULL OR decision_number > 1 AND supersedes_decision_id IS NOT NULL", name: "tk_shift_review_decisions_supersedes_check"
    t.check_constraint "decision_number >= 1", name: "tk_shift_review_decisions_number_check"
    t.check_constraint "overtime_authorization_status::text = ANY (ARRAY['not_applicable'::character varying::text, 'pending'::character varying::text, 'approved'::character varying::text, 'denied_unauthorized'::character varying::text])", name: "tk_shift_review_decisions_ot_status_check"
    t.check_constraint "request_fingerprint::text ~ '^[0-9a-f]{64}$'::text", name: "tk_shift_review_decisions_fingerprint_check"
    t.check_constraint "review_status::text = 'approved'::text AND overtime_authorization_status::text <> 'denied_unauthorized'::text AND (reason IS NULL OR char_length(btrim(reason::text)) >= 1 AND char_length(btrim(reason::text)) <= 1000) OR ((review_status::text = ANY (ARRAY['denied'::character varying::text, 'needs_correction'::character varying::text])) OR overtime_authorization_status::text = 'denied_unauthorized'::text) AND reason IS NOT NULL AND char_length(btrim(reason::text)) >= 1 AND char_length(btrim(reason::text)) <= 1000", name: "tk_shift_review_decisions_reason_check"
    t.check_constraint "review_status::text = ANY (ARRAY['approved'::character varying::text, 'denied'::character varying::text, 'needs_correction'::character varying::text])", name: "tk_shift_review_decisions_review_status_check"
    t.check_constraint "target_source_revision = 0 AND shift_correction_id IS NULL OR target_source_revision > 0 AND shift_correction_id IS NOT NULL", name: "tk_shift_review_decisions_source_revision_check"
  end

  create_table "timekeeping_shifts", force: :cascade do |t|
    t.bigint "company_id", null: false
    t.bigint "clock_subject_id", null: false
    t.bigint "module_switch_id", null: false
    t.string "status", default: "working", null: false
    t.string "timezone", default: "Pacific/Guam", null: false
    t.datetime "clocked_in_at", null: false
    t.datetime "clocked_out_at"
    t.date "clock_in_work_date", null: false
    t.date "clock_out_work_date"
    t.date "workweek_started_on", null: false
    t.integer "worked_seconds"
    t.datetime "created_at", null: false
    t.datetime "updated_at", null: false
    t.string "entry_source", default: "phone", null: false
    t.integer "paid_break_seconds", default: 0, null: false
    t.integer "unpaid_break_seconds", default: 0, null: false
    t.datetime "undone_at"
    t.string "undone_action_key", limit: 128
    t.datetime "undo_reopened_at"
    t.string "undo_reopened_action_key", limit: 128
    t.index ["company_id", "clock_in_work_date"], name: "idx_timekeeping_shifts_company_work_date"
    t.index ["company_id", "clock_subject_id", "clocked_in_at", "id"], name: "idx_timekeeping_shifts_subject_history", order: { clocked_in_at: :desc, id: :desc }
    t.index ["company_id", "clock_subject_id", "undone_action_key"], name: "idx_timekeeping_shifts_scoped_undone_key", unique: true, where: "(undone_action_key IS NOT NULL)"
    t.index ["company_id", "clock_subject_id"], name: "idx_timekeeping_shifts_one_active_per_subject", unique: true, where: "((status)::text = ANY (ARRAY[('working'::character varying)::text, ('on_break'::character varying)::text]))"
    t.index ["id", "company_id", "clock_subject_id"], name: "idx_timekeeping_shifts_subject_key", unique: true
    t.index ["id", "company_id"], name: "idx_timekeeping_shifts_tenant_key", unique: true
    t.index ["module_switch_id", "company_id"], name: "idx_timekeeping_shifts_module_switch"
    t.check_constraint "(status::text = ANY (ARRAY['working'::character varying::text, 'on_break'::character varying::text])) AND clocked_out_at IS NULL AND clock_out_work_date IS NULL AND worked_seconds IS NULL AND undone_at IS NULL AND undone_action_key IS NULL OR status::text = 'completed'::text AND clocked_out_at IS NOT NULL AND clock_out_work_date IS NOT NULL AND clocked_out_at >= clocked_in_at AND clock_out_work_date >= clock_in_work_date AND worked_seconds IS NOT NULL AND worked_seconds >= 0 AND undone_at IS NULL AND undone_action_key IS NULL OR status::text = 'undone'::text AND clocked_out_at IS NOT NULL AND clocked_out_at = clocked_in_at AND clock_out_work_date IS NOT NULL AND clock_out_work_date = clock_in_work_date AND worked_seconds IS NOT NULL AND worked_seconds = 0 AND paid_break_seconds = 0 AND unpaid_break_seconds = 0 AND undone_at IS NOT NULL AND undone_at >= clocked_in_at AND undone_action_key IS NOT NULL AND char_length(btrim(undone_action_key::text)) >= 1 AND char_length(btrim(undone_action_key::text)) <= 128", name: "timekeeping_shifts_lifecycle_check"
    t.check_constraint "char_length(btrim(timezone::text)) >= 1 AND char_length(btrim(timezone::text)) <= 64", name: "timekeeping_shifts_timezone_check"
    t.check_constraint "entry_source::text = ANY (ARRAY['phone'::character varying::text, 'manual_recovery'::character varying::text])", name: "timekeeping_shifts_entry_source_check"
    t.check_constraint "paid_break_seconds >= 0", name: "timekeeping_shifts_paid_break_seconds_check"
    t.check_constraint "status::text = ANY (ARRAY['working'::character varying::text, 'on_break'::character varying::text, 'completed'::character varying::text, 'undone'::character varying::text])", name: "timekeeping_shifts_status_check"
    t.check_constraint "undo_reopened_at IS NULL AND undo_reopened_action_key IS NULL OR undo_reopened_at IS NOT NULL AND undo_reopened_at >= clocked_in_at AND undo_reopened_action_key IS NOT NULL AND char_length(btrim(undo_reopened_action_key::text)) >= 1 AND char_length(btrim(undo_reopened_action_key::text)) <= 128", name: "timekeeping_shifts_undo_reopened_check"
    t.check_constraint "unpaid_break_seconds >= 0", name: "timekeeping_shifts_unpaid_break_seconds_check"
    t.check_constraint "worked_seconds::numeric <= round(EXTRACT(epoch FROM clocked_out_at - clocked_in_at))", name: "timekeeping_shifts_worked_seconds_within_interval"
    t.check_constraint "workweek_started_on <= clock_in_work_date", name: "timekeeping_shifts_workweek_check"
    t.exclusion_constraint "company_id WITH =, clock_subject_id WITH =, tsrange(clocked_in_at, clocked_out_at, '[)'::text) WITH &&", using: :gist, name: "timekeeping_shifts_no_overlapping_intervals"
  end

  create_table "timekeeping_sites", force: :cascade do |t|
    t.bigint "company_id", null: false
    t.string "name", null: false
    t.string "code"
    t.string "timezone", default: "Pacific/Guam", null: false
    t.string "status", default: "active", null: false
    t.datetime "archived_at"
    t.bigint "archived_by_user_id"
    t.bigint "created_by_user_id", null: false
    t.datetime "created_at", null: false
    t.datetime "updated_at", null: false
    t.decimal "latitude", precision: 9, scale: 6
    t.decimal "longitude", precision: 9, scale: 6
    t.integer "geofence_radius_meters"
    t.string "location_label"
    t.datetime "location_set_at"
    t.bigint "location_set_by_user_id"
    t.index "company_id, lower(btrim((code)::text))", name: "idx_timekeeping_sites_active_code", unique: true, where: "((code IS NOT NULL) AND ((status)::text = 'active'::text))"
    t.index "company_id, lower(btrim((name)::text))", name: "idx_timekeeping_sites_active_name", unique: true, where: "((status)::text = 'active'::text)"
    t.index ["archived_by_user_id"], name: "index_timekeeping_sites_on_archived_by_user_id"
    t.index ["company_id", "status"], name: "idx_timekeeping_sites_company_status"
    t.index ["created_by_user_id"], name: "index_timekeeping_sites_on_created_by_user_id"
    t.index ["id", "company_id"], name: "idx_timekeeping_sites_tenant_key", unique: true
    t.index ["location_set_by_user_id"], name: "idx_timekeeping_sites_location_set_by", where: "(location_set_by_user_id IS NOT NULL)"
    t.check_constraint "char_length(btrim(name::text)) >= 1 AND char_length(btrim(name::text)) <= 120", name: "timekeeping_sites_name_check"
    t.check_constraint "char_length(btrim(timezone::text)) >= 1 AND char_length(btrim(timezone::text)) <= 64", name: "timekeeping_sites_timezone_check"
    t.check_constraint "code IS NULL OR char_length(btrim(code::text)) >= 1 AND char_length(btrim(code::text)) <= 40", name: "timekeeping_sites_code_check"
    t.check_constraint "latitude IS NULL AND longitude IS NULL AND geofence_radius_meters IS NULL AND location_label IS NULL AND location_set_at IS NULL AND location_set_by_user_id IS NULL OR latitude IS NOT NULL AND longitude IS NOT NULL AND geofence_radius_meters IS NOT NULL AND location_set_at IS NOT NULL AND location_set_by_user_id IS NOT NULL AND latitude >= '-90'::integer::numeric AND latitude <= 90::numeric AND longitude >= '-180'::integer::numeric AND longitude <= 180::numeric AND geofence_radius_meters >= 25 AND geofence_radius_meters <= 3000 AND (location_label IS NULL OR char_length(btrim(location_label::text)) >= 1 AND char_length(btrim(location_label::text)) <= 255)", name: "timekeeping_sites_location_check"
    t.check_constraint "status::text = 'active'::text AND archived_at IS NULL AND archived_by_user_id IS NULL OR status::text = 'archived'::text AND archived_at IS NOT NULL AND archived_by_user_id IS NOT NULL", name: "timekeeping_sites_archival_check"
    t.check_constraint "status::text = ANY (ARRAY['active'::character varying::text, 'archived'::character varying::text])", name: "timekeeping_sites_status_check"
  end

  create_table "timekeeping_time_authority_boundaries", force: :cascade do |t|
    t.bigint "company_id", null: false
    t.string "subject_kind", null: false
    t.bigint "tax_user_id"
    t.bigint "user_id"
    t.date "effective_on", null: false
    t.string "status", default: "active", null: false
    t.text "reason", null: false
    t.bigint "set_by_user_id", null: false
    t.bigint "retired_by_user_id"
    t.datetime "retired_at"
    t.text "retire_reason"
    t.datetime "created_at", null: false
    t.datetime "updated_at", null: false
    t.index "company_id, subject_kind, COALESCE(tax_user_id, (0)::bigint), COALESCE(user_id, (0)::bigint)", name: "idx_tk_time_authority_one_active", unique: true, where: "((status)::text = 'active'::text)"
    t.index ["company_id", "status"], name: "idx_tk_time_authority_company_status"
    t.index ["retired_by_user_id"], name: "idx_tk_time_authority_retired_by"
    t.index ["set_by_user_id"], name: "index_timekeeping_time_authority_boundaries_on_set_by_user_id"
    t.index ["user_id"], name: "index_timekeeping_time_authority_boundaries_on_user_id"
    t.check_constraint "char_length(btrim(reason)) >= 1 AND char_length(btrim(reason)) <= 500", name: "tk_time_authority_reason_check"
    t.check_constraint "status::text = 'active'::text AND retired_at IS NULL AND retired_by_user_id IS NULL AND retire_reason IS NULL OR status::text = 'retired'::text AND retired_at IS NOT NULL AND retired_by_user_id IS NOT NULL AND char_length(btrim(retire_reason)) >= 1 AND char_length(btrim(retire_reason)) <= 500", name: "tk_time_authority_lifecycle_check"
    t.check_constraint "subject_kind::text = 'company'::text AND tax_user_id IS NULL AND user_id IS NULL OR subject_kind::text = 'tax_user'::text AND tax_user_id > 0 AND user_id IS NULL OR subject_kind::text = 'time_only_user'::text AND tax_user_id IS NULL AND user_id IS NOT NULL", name: "tk_time_authority_subject_check"
  end

  create_table "timekeeping_time_only_entries", force: :cascade do |t|
    t.bigint "company_id", null: false
    t.bigint "grant_id", null: false
    t.bigint "user_id", null: false
    t.date "work_date", null: false
    t.integer "minutes", null: false
    t.text "description", null: false
    t.string "action_key", null: false
    t.string "request_fingerprint", null: false
    t.datetime "submitted_at", null: false
    t.datetime "created_at", null: false
    t.datetime "updated_at", null: false
    t.index ["company_id", "grant_id", "work_date"], name: "idx_tk_time_only_entries_grant_date"
    t.index ["company_id", "user_id", "action_key"], name: "idx_tk_time_only_entries_scoped_key", unique: true
    t.index ["grant_id", "company_id", "user_id"], name: "idx_tk_time_only_entries_grant"
    t.check_constraint "action_key::text ~ '^[A-Za-z0-9._:-]{1,128}$'::text", name: "tk_time_only_entries_action_key_check"
    t.check_constraint "char_length(btrim(description)) >= 1 AND char_length(btrim(description)) <= 500", name: "tk_time_only_entries_description_check"
    t.check_constraint "minutes >= 1 AND minutes <= 1440", name: "tk_time_only_entries_minutes_check"
    t.check_constraint "request_fingerprint::text ~ '^[0-9a-f]{64}$'::text", name: "tk_time_only_entries_fingerprint_check"
  end

  create_table "timekeeping_time_only_grants", force: :cascade do |t|
    t.bigint "company_id", null: false
    t.bigint "user_id", null: false
    t.string "status", default: "active", null: false
    t.text "grant_reason", null: false
    t.bigint "granted_by_user_id", null: false
    t.datetime "granted_at", null: false
    t.bigint "revoked_by_user_id"
    t.datetime "revoked_at"
    t.text "revocation_reason"
    t.datetime "created_at", null: false
    t.datetime "updated_at", null: false
    t.index ["company_id", "user_id"], name: "idx_tk_time_only_grants_one_active_per_user", unique: true, where: "((status)::text = 'active'::text)"
    t.index ["granted_by_user_id"], name: "index_timekeeping_time_only_grants_on_granted_by_user_id"
    t.index ["id", "company_id", "user_id"], name: "idx_tk_time_only_grants_tenant_key", unique: true
    t.index ["revoked_by_user_id"], name: "index_timekeeping_time_only_grants_on_revoked_by_user_id"
    t.index ["user_id", "status"], name: "idx_tk_time_only_grants_user_status"
    t.check_constraint "char_length(btrim(grant_reason)) >= 1 AND char_length(btrim(grant_reason)) <= 500", name: "tk_time_only_grants_reason_check"
    t.check_constraint "status::text = 'active'::text AND revoked_at IS NULL AND revoked_by_user_id IS NULL AND revocation_reason IS NULL OR status::text = 'revoked'::text AND revoked_at IS NOT NULL AND revoked_by_user_id IS NOT NULL AND revocation_reason IS NOT NULL AND char_length(btrim(revocation_reason)) >= 1 AND char_length(btrim(revocation_reason)) <= 500", name: "tk_time_only_grants_lifecycle_check"
    t.check_constraint "status::text = ANY (ARRAY['active'::character varying::text, 'revoked'::character varying::text])", name: "tk_time_only_grants_status_check"
  end

  create_table "timekeeping_work_attributions", force: :cascade do |t|
    t.bigint "company_id", null: false
    t.bigint "clock_subject_id", null: false
    t.bigint "employee_id", null: false
    t.bigint "shift_id", null: false
    t.bigint "punch_id", null: false
    t.bigint "client_choice_id", null: false
    t.bigint "category_choice_id"
    t.bigint "task_choice_id"
    t.string "client_name_snapshot", null: false
    t.string "category_name_snapshot"
    t.string "task_name_snapshot"
    t.boolean "internal_client", default: false, null: false
    t.bigint "client_source_id", null: false
    t.bigint "category_source_id"
    t.bigint "task_source_id"
    t.string "catalog_revision", null: false
    t.datetime "recorded_at", null: false
    t.date "work_date", null: false
    t.datetime "created_at", null: false
    t.index ["company_id", "client_choice_id"], name: "idx_tk_work_attributions_client"
    t.index ["company_id", "shift_id"], name: "idx_tk_work_attributions_shift"
    t.index ["company_id", "work_date"], name: "idx_tk_work_attributions_company_date"
    t.index ["punch_id"], name: "idx_tk_work_attributions_unique_punch", unique: true
    t.check_constraint "(category_choice_id IS NULL) = (category_name_snapshot IS NULL) AND (category_choice_id IS NULL) = (category_source_id IS NULL)", name: "tk_work_attributions_category_check"
    t.check_constraint "(task_choice_id IS NULL) = (task_name_snapshot IS NULL) AND (task_choice_id IS NULL) = (task_source_id IS NULL)", name: "tk_work_attributions_task_check"
    t.check_constraint "char_length(btrim(client_name_snapshot::text)) >= 1 AND char_length(btrim(client_name_snapshot::text)) <= 240", name: "tk_work_attributions_client_name_check"
    t.check_constraint "task_choice_id IS NULL OR category_choice_id IS NOT NULL", name: "tk_work_attributions_task_category_check"
  end

  create_table "timekeeping_work_categories", force: :cascade do |t|
    t.bigint "company_id", null: false
    t.string "name", null: false
    t.string "code"
    t.string "status", default: "active", null: false
    t.datetime "archived_at"
    t.bigint "archived_by_user_id"
    t.bigint "created_by_user_id", null: false
    t.datetime "created_at", null: false
    t.datetime "updated_at", null: false
    t.index "company_id, lower(btrim((code)::text))", name: "idx_timekeeping_work_categories_active_code", unique: true, where: "((code IS NOT NULL) AND ((status)::text = 'active'::text))"
    t.index "company_id, lower(btrim((name)::text))", name: "idx_timekeeping_work_categories_active_name", unique: true, where: "((status)::text = 'active'::text)"
    t.index ["archived_by_user_id"], name: "index_timekeeping_work_categories_on_archived_by_user_id"
    t.index ["company_id", "status"], name: "idx_timekeeping_work_categories_company_status"
    t.index ["created_by_user_id"], name: "index_timekeeping_work_categories_on_created_by_user_id"
    t.index ["id", "company_id"], name: "idx_timekeeping_work_categories_tenant_key", unique: true
    t.check_constraint "char_length(btrim(name::text)) >= 1 AND char_length(btrim(name::text)) <= 120", name: "timekeeping_work_categories_name_check"
    t.check_constraint "code IS NULL OR char_length(btrim(code::text)) >= 1 AND char_length(btrim(code::text)) <= 40", name: "timekeeping_work_categories_code_check"
    t.check_constraint "status::text = 'active'::text AND archived_at IS NULL AND archived_by_user_id IS NULL OR status::text = 'archived'::text AND archived_at IS NOT NULL AND archived_by_user_id IS NOT NULL", name: "timekeeping_work_categories_archival_check"
    t.check_constraint "status::text = ANY (ARRAY['active'::character varying::text, 'archived'::character varying::text])", name: "timekeeping_work_categories_status_check"
  end

  create_table "timekeeping_work_choice_records", force: :cascade do |t|
    t.bigint "company_id", null: false
    t.bigint "clock_subject_id", null: false
    t.bigint "employee_id", null: false
    t.bigint "shift_id", null: false
    t.bigint "punch_id", null: false
    t.string "punch_type", default: "clock_in", null: false
    t.string "capture_channel", default: "phone", null: false
    t.string "client_action_key", null: false
    t.bigint "worker_assignment_id", null: false
    t.integer "assignment_version", null: false
    t.bigint "module_switch_id", null: false
    t.bigint "site_id", null: false
    t.bigint "work_category_id", null: false
    t.bigint "schedule_id"
    t.bigint "review_group_id"
    t.bigint "actor_user_id"
    t.bigint "employee_account_link_id"
    t.string "site_name_snapshot", null: false
    t.string "work_category_name_snapshot", null: false
    t.string "schedule_name_snapshot"
    t.string "review_group_name_snapshot"
    t.string "note"
    t.datetime "recorded_at", null: false
    t.date "work_date", null: false
    t.string "timezone", default: "Pacific/Guam", null: false
    t.datetime "created_at", null: false
    t.bigint "kiosk_device_id"
    t.bigint "kiosk_session_id"
    t.index ["actor_user_id"], name: "index_timekeeping_work_choice_records_on_actor_user_id"
    t.index ["company_id", "clock_subject_id", "recorded_at", "id"], name: "idx_tk_work_choice_records_subject_history", order: { recorded_at: :desc, id: :desc }
    t.index ["company_id", "employee_id", "recorded_at", "id"], name: "idx_tk_work_choice_records_employee_history", order: { recorded_at: :desc, id: :desc }
    t.index ["company_id", "work_date"], name: "idx_tk_work_choice_records_company_date"
    t.index ["company_id", "worker_assignment_id"], name: "idx_tk_work_choice_records_assignment"
    t.index ["punch_id"], name: "idx_tk_work_choice_records_unique_punch", unique: true
    t.index ["shift_id"], name: "idx_tk_work_choice_records_unique_shift", unique: true
    t.check_constraint "assignment_version >= 1", name: "tk_work_choice_records_assignment_version_check"
    t.check_constraint "capture_channel::text <> 'kiosk'::text OR kiosk_device_id IS NOT NULL AND kiosk_session_id IS NOT NULL AND actor_user_id IS NULL AND employee_account_link_id IS NULL", name: "tk_work_choice_records_kiosk_check"
    t.check_constraint "capture_channel::text <> 'phone'::text OR actor_user_id IS NOT NULL AND employee_account_link_id IS NOT NULL AND kiosk_device_id IS NULL AND kiosk_session_id IS NULL", name: "tk_work_choice_records_phone_check"
    t.check_constraint "capture_channel::text = ANY (ARRAY['phone'::character varying::text, 'kiosk'::character varying::text])", name: "tk_work_choice_records_channel_check"
    t.check_constraint "char_length(btrim(client_action_key::text)) >= 1 AND char_length(btrim(client_action_key::text)) <= 128", name: "tk_work_choice_records_action_key_check"
    t.check_constraint "char_length(btrim(site_name_snapshot::text)) >= 1 AND char_length(btrim(site_name_snapshot::text)) <= 120", name: "tk_work_choice_records_site_name_check"
    t.check_constraint "char_length(btrim(timezone::text)) >= 1 AND char_length(btrim(timezone::text)) <= 64", name: "tk_work_choice_records_timezone_check"
    t.check_constraint "char_length(btrim(work_category_name_snapshot::text)) >= 1 AND char_length(btrim(work_category_name_snapshot::text)) <= 120", name: "tk_work_choice_records_category_name_check"
    t.check_constraint "note IS NULL OR char_length(btrim(note::text)) <= 240", name: "tk_work_choice_records_note_check"
    t.check_constraint "punch_type::text = 'clock_in'::text", name: "tk_work_choice_records_punch_type_check"
    t.check_constraint "review_group_name_snapshot IS NULL OR char_length(btrim(review_group_name_snapshot::text)) >= 1 AND char_length(btrim(review_group_name_snapshot::text)) <= 120", name: "tk_work_choice_records_review_group_name_check"
    t.check_constraint "schedule_name_snapshot IS NULL OR char_length(btrim(schedule_name_snapshot::text)) >= 1 AND char_length(btrim(schedule_name_snapshot::text)) <= 120", name: "tk_work_choice_records_schedule_name_check"
  end

  create_table "timekeeping_work_detail_settings", force: :cascade do |t|
    t.bigint "company_id", null: false
    t.date "required_from"
    t.boolean "task_required", default: false, null: false
    t.integer "version", default: 1, null: false
    t.bigint "updated_by_user_id"
    t.datetime "created_at", null: false
    t.datetime "updated_at", null: false
    t.index ["company_id"], name: "idx_tk_work_detail_settings_company", unique: true
    t.index ["updated_by_user_id"], name: "index_timekeeping_work_detail_settings_on_updated_by_user_id"
    t.check_constraint "version >= 1", name: "tk_work_detail_settings_version_check"
  end

  create_table "timekeeping_work_lines", force: :cascade do |t|
    t.bigint "company_id", null: false
    t.bigint "work_log_id", null: false
    t.bigint "revision_id", null: false
    t.integer "position", null: false
    t.integer "minutes", null: false
    t.date "work_date", null: false
    t.bigint "client_choice_id"
    t.bigint "category_choice_id"
    t.bigint "task_choice_id"
    t.string "client_name_snapshot"
    t.string "category_name_snapshot"
    t.string "task_name_snapshot"
    t.bigint "client_source_id"
    t.bigint "category_source_id"
    t.bigint "task_source_id"
    t.boolean "internal_client", default: false, null: false
    t.string "catalog_revision"
    t.string "period_type"
    t.date "period_start"
    t.text "description"
    t.datetime "created_at", null: false
    t.bigint "native_tax_client_id"
    t.bigint "native_category_id"
    t.bigint "native_task_id"
    t.index ["company_id", "client_choice_id"], name: "idx_tk_work_lines_client"
    t.index ["company_id", "native_tax_client_id"], name: "idx_tk_work_lines_native_client", where: "(native_tax_client_id IS NOT NULL)"
    t.index ["company_id", "work_date"], name: "idx_tk_work_lines_company_date"
    t.index ["revision_id", "position"], name: "idx_tk_work_lines_revision_position", unique: true
    t.index ["work_log_id", "company_id"], name: "idx_tk_work_lines_log"
    t.check_constraint "(category_choice_id IS NULL OR client_choice_id IS NOT NULL) AND (task_choice_id IS NULL OR category_choice_id IS NOT NULL)", name: "tk_work_lines_hierarchy_check"
    t.check_constraint "(category_choice_id IS NULL) = (category_name_snapshot IS NULL) AND (category_choice_id IS NULL) = (category_source_id IS NULL)", name: "tk_work_lines_category_check"
    t.check_constraint "(client_choice_id IS NULL) = (catalog_revision IS NULL)", name: "tk_work_lines_catalog_check"
    t.check_constraint "(client_choice_id IS NULL) = (client_name_snapshot IS NULL) AND (client_choice_id IS NULL) = (client_source_id IS NULL) AND (client_choice_id IS NOT NULL OR internal_client = false)", name: "tk_work_lines_client_check"
    t.check_constraint "(native_tax_client_id IS NULL OR native_tax_client_id > 0 AND client_source_id IS NOT NULL) AND (native_category_id IS NULL OR native_category_id > 0 AND category_source_id IS NOT NULL) AND (native_task_id IS NULL OR native_task_id > 0 AND task_source_id IS NOT NULL)", name: "tk_work_lines_native_ids_check"
    t.check_constraint "(task_choice_id IS NULL) = (task_name_snapshot IS NULL) AND (task_choice_id IS NULL) = (task_source_id IS NULL)", name: "tk_work_lines_task_check"
    t.check_constraint "\"position\" >= 1 AND \"position\" <= 30", name: "tk_work_lines_position_check"
    t.check_constraint "description IS NULL OR char_length(btrim(description)) >= 1 AND char_length(btrim(description)) <= 500", name: "tk_work_lines_description_check"
    t.check_constraint "minutes >= 1 AND minutes <= 1440", name: "tk_work_lines_minutes_check"
    t.check_constraint "period_type IS NULL AND period_start IS NULL OR period_type::text = 'month'::text AND EXTRACT(day FROM period_start) = 1::numeric OR period_type::text = 'quarter'::text AND EXTRACT(day FROM period_start) = 1::numeric AND (EXTRACT(month FROM period_start) = ANY (ARRAY[1::numeric, 4::numeric, 7::numeric, 10::numeric])) OR period_type::text = 'year'::text AND EXTRACT(day FROM period_start) = 1::numeric AND EXTRACT(month FROM period_start) = 1::numeric", name: "tk_work_lines_period_check"
  end

  create_table "timekeeping_work_log_revisions", force: :cascade do |t|
    t.bigint "company_id", null: false
    t.bigint "work_log_id", null: false
    t.integer "revision_number", null: false
    t.bigint "author_user_id", null: false
    t.string "author_kind", null: false
    t.text "reason"
    t.integer "total_minutes", null: false
    t.string "action_key", null: false
    t.string "request_fingerprint", null: false
    t.datetime "created_at", null: false
    t.index ["author_user_id"], name: "index_timekeeping_work_log_revisions_on_author_user_id"
    t.index ["company_id", "author_user_id", "action_key"], name: "idx_tk_work_log_revisions_scoped_key", unique: true
    t.index ["id", "work_log_id", "company_id"], name: "idx_tk_work_log_revisions_tenant_key", unique: true
    t.index ["work_log_id", "revision_number"], name: "idx_tk_work_log_revisions_number", unique: true
    t.check_constraint "action_key::text ~ '^[A-Za-z0-9._:-]{1,128}$'::text", name: "tk_work_log_revisions_action_key_check"
    t.check_constraint "author_kind::text = 'worker'::text OR char_length(btrim(reason)) >= 1 AND char_length(btrim(reason)) <= 500", name: "tk_work_log_revisions_reason_check"
    t.check_constraint "author_kind::text = ANY (ARRAY['worker'::character varying::text, 'reviewer'::character varying::text])", name: "tk_work_log_revisions_author_kind_check"
    t.check_constraint "request_fingerprint::text ~ '^[0-9a-f]{64}$'::text", name: "tk_work_log_revisions_fingerprint_check"
    t.check_constraint "revision_number >= 1", name: "tk_work_log_revisions_number_check"
    t.check_constraint "total_minutes >= 1 AND total_minutes <= 1440", name: "tk_work_log_revisions_total_minutes_check"
  end

  create_table "timekeeping_work_logs", force: :cascade do |t|
    t.bigint "company_id", null: false
    t.bigint "clock_subject_id", null: false
    t.bigint "employee_id", null: false
    t.string "kind", null: false
    t.bigint "shift_id"
    t.date "work_date", null: false
    t.bigint "created_by_user_id", null: false
    t.integer "current_revision_number", default: 1, null: false
    t.integer "total_minutes", null: false
    t.string "review_status", null: false
    t.bigint "reviewed_by_user_id"
    t.datetime "reviewed_at"
    t.integer "version", default: 1, null: false
    t.datetime "created_at", null: false
    t.datetime "updated_at", null: false
    t.index ["company_id", "employee_id", "work_date"], name: "idx_tk_work_logs_employee_date"
    t.index ["company_id", "shift_id"], name: "idx_tk_work_logs_one_per_shift", unique: true, where: "(shift_id IS NOT NULL)"
    t.index ["company_id", "work_date"], name: "idx_tk_work_logs_company_date"
    t.index ["created_by_user_id"], name: "index_timekeeping_work_logs_on_created_by_user_id"
    t.index ["id", "company_id"], name: "idx_tk_work_logs_tenant_key", unique: true
    t.index ["reviewed_by_user_id"], name: "index_timekeeping_work_logs_on_reviewed_by_user_id"
    t.check_constraint "(kind::text = 'shift_split'::text) = (shift_id IS NOT NULL)", name: "tk_work_logs_shift_check"
    t.check_constraint "current_revision_number >= 1 AND version >= 1", name: "tk_work_logs_counter_check"
    t.check_constraint "kind::text = 'shift_split'::text AND review_status::text = 'not_required'::text AND reviewed_by_user_id IS NULL AND reviewed_at IS NULL OR kind::text = 'day_log'::text AND review_status::text = 'pending'::text AND reviewed_by_user_id IS NULL AND reviewed_at IS NULL OR kind::text = 'day_log'::text AND review_status::text = 'approved'::text AND reviewed_by_user_id IS NOT NULL AND reviewed_at IS NOT NULL", name: "tk_work_logs_review_check"
    t.check_constraint "kind::text = ANY (ARRAY['shift_split'::character varying::text, 'day_log'::character varying::text])", name: "tk_work_logs_kind_check"
    t.check_constraint "total_minutes >= 1 AND total_minutes <= 1440", name: "tk_work_logs_total_minutes_check"
  end

  create_table "timekeeping_worker_assignment_categories", force: :cascade do |t|
    t.bigint "company_id", null: false
    t.bigint "worker_assignment_id", null: false
    t.bigint "work_category_id", null: false
    t.datetime "created_at", null: false
    t.index ["company_id", "work_category_id"], name: "idx_tk_assignment_categories_company_category"
    t.index ["worker_assignment_id", "work_category_id"], name: "idx_tk_assignment_categories_unique", unique: true
  end

  create_table "timekeeping_worker_assignment_sites", force: :cascade do |t|
    t.bigint "company_id", null: false
    t.bigint "worker_assignment_id", null: false
    t.bigint "site_id", null: false
    t.boolean "is_primary", default: false, null: false
    t.datetime "created_at", null: false
    t.index ["company_id", "site_id"], name: "idx_tk_assignment_sites_company_site"
    t.index ["worker_assignment_id", "site_id"], name: "idx_tk_assignment_sites_unique", unique: true
    t.index ["worker_assignment_id"], name: "idx_tk_assignment_sites_one_primary", unique: true, where: "(is_primary = true)"
  end

  create_table "timekeeping_worker_assignments", force: :cascade do |t|
    t.bigint "company_id", null: false
    t.bigint "clock_subject_id", null: false
    t.bigint "employee_id", null: false
    t.bigint "schedule_id"
    t.bigint "review_group_id"
    t.string "status", default: "active", null: false
    t.integer "version", default: 1, null: false
    t.bigint "assigned_by_user_id", null: false
    t.datetime "assigned_at", null: false
    t.datetime "superseded_at"
    t.bigint "superseded_by_user_id"
    t.datetime "created_at", null: false
    t.datetime "updated_at", null: false
    t.boolean "flexible_hours", default: false, null: false
    t.index ["assigned_by_user_id"], name: "index_timekeeping_worker_assignments_on_assigned_by_user_id"
    t.index ["company_id", "clock_subject_id", "version"], name: "idx_timekeeping_worker_assignments_version", unique: true
    t.index ["company_id", "clock_subject_id"], name: "idx_timekeeping_worker_assignments_one_active", unique: true, where: "((status)::text = 'active'::text)"
    t.index ["company_id", "employee_id", "status"], name: "idx_timekeeping_worker_assignments_employee_status"
    t.index ["id", "company_id", "clock_subject_id", "version"], name: "idx_tk_worker_assignments_subject_version_key", unique: true
    t.index ["id", "company_id", "clock_subject_id"], name: "idx_timekeeping_worker_assignments_subject_key", unique: true
    t.index ["id", "company_id"], name: "idx_timekeeping_worker_assignments_tenant_key", unique: true
    t.index ["superseded_by_user_id"], name: "index_timekeeping_worker_assignments_on_superseded_by_user_id"
    t.check_constraint "status::text = 'active'::text AND superseded_at IS NULL AND superseded_by_user_id IS NULL OR status::text = 'superseded'::text AND superseded_at IS NOT NULL AND superseded_by_user_id IS NOT NULL", name: "timekeeping_worker_assignments_lifecycle_check"
    t.check_constraint "status::text = ANY (ARRAY['active'::character varying::text, 'superseded'::character varying::text])", name: "timekeeping_worker_assignments_status_check"
    t.check_constraint "version >= 1", name: "timekeeping_worker_assignments_version_check"
  end

  create_table "training_replay_benchmarks", force: :cascade do |t|
    t.datetime "captured_at", null: false
    t.bigint "captured_by_id"
    t.bigint "company_id", null: false
    t.datetime "created_at", null: false
    t.bigint "pay_period_id", null: false
    t.string "sha256", null: false
    t.jsonb "snapshot", default: {}, null: false
    t.bigint "source_company_id", null: false
    t.bigint "source_pay_period_id", null: false
    t.string "source_status", null: false
    t.datetime "updated_at", null: false
    t.index ["captured_by_id"], name: "index_training_replay_benchmarks_on_captured_by_id"
    t.index ["company_id", "source_pay_period_id"], name: "idx_training_benchmarks_company_source", unique: true
    t.index ["company_id"], name: "index_training_replay_benchmarks_on_company_id"
    t.index ["pay_period_id"], name: "index_training_replay_benchmarks_on_pay_period_id", unique: true
    t.index ["source_company_id"], name: "index_training_replay_benchmarks_on_source_company_id"
    t.index ["source_pay_period_id"], name: "index_training_replay_benchmarks_on_source_pay_period_id"
    t.check_constraint "source_status::text = ANY (ARRAY['calculated'::character varying::text, 'approved'::character varying::text, 'committed'::character varying::text])", name: "training_replay_benchmarks_source_status_check"
  end

  create_table "transmittals", force: :cascade do |t|
    t.string "check_number_first"
    t.string "check_number_last"
    t.bigint "company_id", null: false
    t.datetime "created_at", null: false
    t.bigint "created_by_id"
    t.jsonb "custom_entries", default: []
    t.datetime "generated_at"
    t.jsonb "non_employee_check_numbers", default: {}
    t.jsonb "notes", default: []
    t.bigint "pay_period_id", null: false
    t.jsonb "payroll_check_numbers"
    t.string "preparer_name"
    t.jsonb "report_list", default: []
    t.date "transmittal_date"
    t.datetime "updated_at", null: false
    t.bigint "updated_by_id"
    t.index ["company_id"], name: "index_transmittals_on_company_id"
    t.index ["created_by_id"], name: "index_transmittals_on_created_by_id"
    t.index ["pay_period_id"], name: "index_transmittals_on_pay_period_id", unique: true
    t.index ["updated_by_id"], name: "index_transmittals_on_updated_by_id"
  end

  create_table "user_daily_activities", force: :cascade do |t|
    t.bigint "user_id", null: false
    t.bigint "organization_id", null: false
    t.date "activity_date", null: false
    t.string "role_group", limit: 20, null: false
    t.string "area", limit: 120, null: false
    t.integer "hit_count", default: 1, null: false
    t.datetime "last_seen_at", null: false
    t.datetime "created_at", null: false
    t.datetime "updated_at", null: false
    t.index ["activity_date"], name: "idx_user_daily_activities_date"
    t.index ["organization_id", "activity_date"], name: "idx_user_daily_activities_org_date"
    t.index ["user_id", "activity_date", "area"], name: "idx_user_daily_activities_unique", unique: true
    t.check_constraint "hit_count > 0", name: "user_daily_activities_hit_count_positive"
    t.check_constraint "role_group::text = ANY (ARRAY['staff'::character varying::text, 'client'::character varying::text, 'employee'::character varying::text])", name: "user_daily_activities_role_group_check"
  end

  create_table "user_printer_profile_selections", force: :cascade do |t|
    t.string "check_stock_type", null: false
    t.datetime "created_at", null: false
    t.bigint "organization_id", null: false
    t.bigint "printer_profile_id", null: false
    t.datetime "updated_at", null: false
    t.bigint "user_id", null: false
    t.index ["organization_id", "user_id", "check_stock_type"], name: "idx_user_printer_selections_on_org_user_stock", unique: true
    t.index ["organization_id"], name: "index_user_printer_profile_selections_on_organization_id"
    t.index ["printer_profile_id"], name: "index_user_printer_profile_selections_on_printer_profile_id"
    t.index ["user_id"], name: "index_user_printer_profile_selections_on_user_id"
    t.check_constraint "check_stock_type::text = ANY (ARRAY['bottom_check'::character varying::text, 'top_check'::character varying::text, 'first_hawaiian_4up'::character varying::text])", name: "user_printer_selections_stock_type_check"
  end

  create_table "user_sessions", force: :cascade do |t|
    t.datetime "created_at", null: false
    t.datetime "expires_at", null: false
    t.string "ip_address"
    t.string "jti", null: false
    t.datetime "revoked_at"
    t.datetime "updated_at", null: false
    t.string "user_agent"
    t.bigint "user_id", null: false
    t.text "workos_access_token"
    t.index ["expires_at"], name: "index_user_sessions_on_expires_at"
    t.index ["jti"], name: "index_user_sessions_on_jti", unique: true
    t.index ["user_id"], name: "index_user_sessions_on_user_id"
  end

  create_table "users", force: :cascade do |t|
    t.boolean "active", default: true, null: false
    t.string "clerk_id"
    t.string "clerk_invitation_id"
    t.string "client_access_level", default: "manager", null: false
    t.bigint "company_id"
    t.datetime "created_at", null: false
    t.string "email", null: false
    t.string "invitation_status", default: "accepted", null: false
    t.datetime "invited_at"
    t.bigint "invited_by_id"
    t.datetime "last_active_at"
    t.datetime "last_login_at"
    t.string "last_session_id_digest"
    t.bigint "practice_company_id"
    t.string "name", null: false
    t.bigint "organization_id", null: false
    t.boolean "platform_owner", default: false, null: false
    t.integer "role", default: 0, null: false
    t.datetime "updated_at", null: false
    t.string "workos_id"
    t.string "invite_nonce_digest"
    t.datetime "invite_nonce_expires_at"
    t.datetime "deactivated_at"
    t.string "deactivation_reason"
    t.boolean "view_as_allowed", default: false, null: false
    t.string "invite_email_status"
    t.datetime "invite_email_status_at"
    t.bigint "last_active_company_id"
    t.string "last_active_area", limit: 120
    t.bigint "last_active_pay_period_id"
    t.boolean "explicit_company_assignments", default: false, null: false
    t.bigint "assisted_session_fence_generation", default: 0, null: false
    t.index ["clerk_id"], name: "index_users_on_clerk_id", unique: true
    t.index ["company_id"], name: "index_users_on_company_id"
    t.index ["email"], name: "index_users_on_email", unique: true
    t.index ["id", "organization_id"], name: "idx_users_id_organization_id", unique: true
    t.index ["last_active_at"], name: "index_users_on_last_active_at"
    t.index ["last_active_company_id"], name: "index_users_on_last_active_company_id"
    t.index ["last_active_pay_period_id"], name: "index_users_on_last_active_pay_period_id"
    t.index ["organization_id"], name: "index_users_on_organization_id"
    t.index ["platform_owner"], name: "index_users_on_single_platform_owner", unique: true, where: "(platform_owner = true)"
    t.index ["practice_company_id"], name: "index_users_on_practice_company_id"
    t.index ["workos_id"], name: "index_users_on_workos_id", unique: true
    t.check_constraint "NOT platform_owner OR role = 5 AND active = true AND lower(email::text) = 'shimizutechnology@gmail.com'::text", name: "users_platform_owner_identity"
    t.check_constraint "client_access_level::text = ANY (ARRAY['manager'::character varying::text, 'viewer'::character varying::text])", name: "users_client_access_level_check"
    t.check_constraint "company_id IS NOT NULL OR (role = ANY (ARRAY[8, 10]))", name: "users_company_required_unless_tax_only"
    t.check_constraint "deactivation_reason IS NULL OR (deactivation_reason::text = ANY (ARRAY['last_employee_link_closed'::character varying::text, 'pending_sign_up_closed'::character varying::text, 'deactivated'::character varying::text]))", name: "users_deactivation_reason_check"
    t.check_constraint "invite_email_status IS NULL OR (invite_email_status::text = ANY (ARRAY['queued'::character varying::text, 'sent'::character varying::text, 'captured'::character varying::text, 'refused'::character varying::text, 'skipped'::character varying::text, 'failed'::character varying::text]))", name: "users_invite_email_status_check"
    t.check_constraint "practice_company_id IS NULL OR company_id = practice_company_id AND role = 4", name: "users_practice_scope"
  end

  create_table "view_as_grants", force: :cascade do |t|
    t.bigint "company_id", null: false
    t.bigint "staff_user_id", null: false
    t.bigint "target_user_id"
    t.bigint "target_employee_id"
    t.string "mode", default: "view_only", null: false
    t.string "reason", limit: 500, null: false
    t.string "token_digest", null: false
    t.datetime "expires_at", null: false
    t.datetime "ended_at"
    t.datetime "created_at", null: false
    t.datetime "updated_at", null: false
    t.index ["company_id"], name: "index_view_as_grants_on_company_id"
    t.index ["token_digest"], name: "index_view_as_grants_on_token_digest", unique: true
    t.check_constraint "expires_at > created_at AND expires_at <= (created_at + 'PT30M'::interval)", name: "view_as_grants_max_lifetime"
    t.check_constraint "mode::text = 'view_only'::text", name: "view_as_grants_view_only"
    t.check_constraint "num_nonnulls(target_user_id, target_employee_id) = 1", name: "view_as_grants_one_target"
  end

  create_table "w2_filing_readinesses", force: :cascade do |t|
    t.integer "blocking_count", default: 0, null: false
    t.bigint "company_id", null: false
    t.datetime "created_at", null: false
    t.jsonb "findings", default: [], null: false
    t.datetime "marked_ready_at"
    t.bigint "marked_ready_by_id"
    t.text "notes"
    t.datetime "preflight_run_at"
    t.string "status", default: "draft", null: false
    t.datetime "updated_at", null: false
    t.integer "warning_count", default: 0, null: false
    t.integer "year", null: false
    t.string "preflight_fingerprint"
    t.string "ready_fingerprint"
    t.jsonb "attestation_history", default: [], null: false
    t.index ["company_id", "year"], name: "index_w2_filing_readinesses_on_company_id_and_year", unique: true
    t.index ["company_id"], name: "index_w2_filing_readinesses_on_company_id"
    t.index ["marked_ready_by_id"], name: "index_w2_filing_readinesses_on_marked_ready_by_id"
  end

  create_table "w2c_correction_batches", force: :cascade do |t|
    t.bigint "company_id", null: false
    t.integer "tax_year", null: false
    t.integer "sequence_number", null: false
    t.jsonb "target_agencies", default: ["ssa", "drt"], null: false
    t.string "status", default: "draft", null: false
    t.bigint "ssa_original_filing_record_id"
    t.bigint "drt_original_filing_record_id"
    t.jsonb "ssa_external_original_reference"
    t.bigint "ssa_external_original_document_id"
    t.jsonb "drt_external_original_reference"
    t.bigint "drt_external_original_document_id"
    t.boolean "ssa_original_complete_verified", default: false, null: false
    t.jsonb "ssa_original_complete_metadata", default: {}, null: false
    t.string "ssa_submission_channel"
    t.boolean "manual_ssa_review_required", default: false, null: false
    t.bigint "ssa_filing_record_id"
    t.bigint "drt_filing_record_id"
    t.jsonb "drt_sibling_tracking", default: {}, null: false
    t.datetime "baseline_verified_at"
    t.bigint "baseline_verified_by_id"
    t.jsonb "baseline_adjustments", default: [], null: false
    t.jsonb "shared_baseline_attestation", default: {}, null: false
    t.text "reason_summary"
    t.string "inputs_fingerprint"
    t.bigint "prepared_by_id"
    t.bigint "reviewed_by_id"
    t.datetime "reviewed_at"
    t.integer "lock_version", default: 0, null: false
    t.datetime "created_at", null: false
    t.datetime "updated_at", null: false
    t.index ["company_id", "drt_external_original_document_id"], name: "idx_w2c_batches_drt_external_document", where: "(drt_external_original_document_id IS NOT NULL)"
    t.index ["company_id", "drt_filing_record_id"], name: "idx_w2c_batches_drt_filing", where: "(drt_filing_record_id IS NOT NULL)"
    t.index ["company_id", "drt_original_filing_record_id"], name: "idx_w2c_batches_drt_original", where: "(drt_original_filing_record_id IS NOT NULL)"
    t.index ["company_id", "ssa_external_original_document_id"], name: "idx_w2c_batches_ssa_external_document", where: "(ssa_external_original_document_id IS NOT NULL)"
    t.index ["company_id", "ssa_filing_record_id"], name: "idx_w2c_batches_ssa_filing", where: "(ssa_filing_record_id IS NOT NULL)"
    t.index ["company_id", "ssa_original_filing_record_id"], name: "idx_w2c_batches_ssa_original", where: "(ssa_original_filing_record_id IS NOT NULL)"
    t.index ["company_id", "status", "tax_year"], name: "idx_w2c_correction_batches_company_status"
    t.index ["company_id", "tax_year", "sequence_number"], name: "idx_w2c_correction_batches_sequence", unique: true
    t.index ["id", "company_id"], name: "idx_w2c_correction_batches_tenant_key", unique: true
    t.check_constraint "(baseline_verified_at IS NULL) = (baseline_verified_by_id IS NULL)", name: "w2c_batches_baseline_verifier_check"
    t.check_constraint "(reason_summary IS NULL OR reason_summary !~ '(^|[^0-9])[0-9]{3}[-[:space:]][0-9]{2}[-[:space:]][0-9]{4}([^0-9]|$)|(^|[^0-9])[0-9]{9}([^0-9]|$)'::text) AND NOT jsonb_path_exists(baseline_adjustments, 'strict $?(@.type() != \"array\").**?(@.type() == \"string\" && @ like_regex \"(^|[^0-9])[0-9]{3}[-[:space:]][0-9]{2}[-[:space:]][0-9]{4}([^0-9]|$)|(^|[^0-9])[0-9]{9}([^0-9]|$)\" || (@.type() == \"number\" && @.abs() >= 100000000) && @.abs() < 1000000000)'::jsonpath) AND NOT jsonb_path_exists(baseline_adjustments, 'strict $?(@.type() == \"array\")[*]?(@.type() != \"object\").**?(@.type() == \"string\" && @ like_regex \"(^|[^0-9])[0-9]{3}[-[:space:]][0-9]{2}[-[:space:]][0-9]{4}([^0-9]|$)|(^|[^0-9])[0-9]{9}([^0-9]|$)\" || (@.type() == \"number\" && @.abs() >= 100000000) && @.abs() < 1000000000)'::jsonpath) AND NOT jsonb_path_exists(baseline_adjustments, 'strict $?(@.type() == \"array\")[*]?(@.type() == \"object\").keyvalue()?(@.\"key\" != \"values\").\"value\".**?(@.type() == \"string\" && @ like_regex \"(^|[^0-9])[0-9]{3}[-[:space:]][0-9]{2}[-[:space:]][0-9]{4}([^0-9]|$)|(^|[^0-9])[0-9]{9}([^0-9]|$)\" || (@.type() == \"number\" && @.abs() >= 100000000) && @.abs() < 1000000000)'::jsonpath) AND NOT jsonb_path_exists(baseline_adjustments, 'strict $?(@.type() == \"array\")[*]?(@.type() == \"object\").keyvalue()?(@.\"key\" == \"values\").\"value\"?(@.type() != \"object\").**?(@.type() == \"string\" && @ like_regex \"(^|[^0-9])[0-9]{3}[-[:space:]][0-9]{2}[-[:space:]][0-9]{4}([^0-9]|$)|(^|[^0-9])[0-9]{9}([^0-9]|$)\" || (@.type() == \"number\" && @.abs() >= 100000000) && @.abs() < 1000000000)'::jsonpath) AND NOT jsonb_path_exists(baseline_adjustments, 'strict $?(@.type() == \"array\")[*]?(@.type() == \"object\").keyvalue()?(@.\"key\" == \"values\").\"value\"?(@.type() == \"object\").keyvalue()?(!(@.\"key\" like_regex \"^(wages_tips_other_comp|guam_income_tax_withheld|social_security_wages|social_security_tax_withheld|medicare_wages_tips|medicare_tax_withheld|social_security_tips|nonqualified_plans)$\" || @.\"key\" == \"box12\")).\"value\".**?(@.type() == \"string\" && @ like_regex \"(^|[^0-9])[0-9]{3}[-[:space:]][0-9]{2}[-[:space:]][0-9]{4}([^0-9]|$)|(^|[^0-9])[0-9]{9}([^0-9]|$)\" || (@.type() == \"number\" && @.abs() >= 100000000) && @.abs() < 1000000000)'::jsonpath) AND NOT jsonb_path_exists(baseline_adjustments, 'strict $?(@.type() == \"array\")[*]?(@.type() == \"object\").keyvalue()?(@.\"key\" == \"values\").\"value\"?(@.type() == \"object\").keyvalue()?(@.\"key\" like_regex \"^(wages_tips_other_comp|guam_income_tax_withheld|social_security_wages|social_security_tax_withheld|medicare_wages_tips|medicare_tax_withheld|social_security_tips|nonqualified_plans)$\").\"value\"?(!(@.type() == \"string\" && @ like_regex \"^-?[0-9]+[.][0-9]{2}$\")).**?(@.type() == \"string\" && @ like_regex \"(^|[^0-9])[0-9]{3}[-[:space:]][0-9]{2}[-[:space:]][0-9]{4}([^0-9]|$)|(^|[^0-9])[0-9]{9}([^0-9]|$)\" || (@.type() == \"number\" && @.abs() >= 100000000) && @.abs() < 1000000000)'::jsonpath) AND NOT jsonb_path_exists(baseline_adjustments, 'strict $?(@.type() == \"array\")[*]?(@.type() == \"object\").keyvalue()?(@.\"key\" == \"values\").\"value\"?(@.type() == \"object\").keyvalue()?(@.\"key\" == \"box12\").\"value\"?(@.type() != \"object\").**?(@.type() == \"string\" && @ like_regex \"(^|[^0-9])[0-9]{3}[-[:space:]][0-9]{2}[-[:space:]][0-9]{4}([^0-9]|$)|(^|[^0-9])[0-9]{9}([^0-9]|$)\" || (@.type() == \"number\" && @.abs() >= 100000000) && @.abs() < 1000000000)'::jsonpath) AND NOT jsonb_path_exists(baseline_adjustments, 'strict $?(@.type() == \"array\")[*]?(@.type() == \"object\").keyvalue()?(@.\"key\" == \"values\").\"value\"?(@.type() == \"object\").keyvalue()?(@.\"key\" == \"box12\").\"value\"?(@.type() == \"object\").keyvalue()?(!((@.\"key\" like_regex \"^[A-Z]{1,2}$\" && @.\"value\".type() == \"string\") && @.\"value\" like_regex \"^-?[0-9]+[.][0-9]{2}$\")).\"value\".**?(@.type() == \"string\" && @ like_regex \"(^|[^0-9])[0-9]{3}[-[:space:]][0-9]{2}[-[:space:]][0-9]{4}([^0-9]|$)|(^|[^0-9])[0-9]{9}([^0-9]|$)\" || (@.type() == \"number\" && @.abs() >= 100000000) && @.abs() < 1000000000)'::jsonpath) AND NOT jsonb_path_exists(drt_sibling_tracking, '$.**?(@.type() == \"string\" && @ like_regex \"(^|[^0-9])[0-9]{3}[-[:space:]][0-9]{2}[-[:space:]][0-9]{4}([^0-9]|$)|(^|[^0-9])[0-9]{9}([^0-9]|$)\" || (@.type() == \"number\" && @.abs() >= 100000000) && @.abs() < 1000000000)'::jsonpath) AND NOT jsonb_path_exists(ssa_original_complete_metadata, 'strict $?(@.type() != \"object\").**?(@.type() == \"string\" && @ like_regex \"(^|[^0-9])[0-9]{3}[-[:space:]][0-9]{2}[-[:space:]][0-9]{4}([^0-9]|$)|(^|[^0-9])[0-9]{9}([^0-9]|$)\" || (@.type() == \"number\" && @.abs() >= 100000000) && @.abs() < 1000000000)'::jsonpath) AND NOT jsonb_path_exists(ssa_original_complete_metadata, 'strict $?(@.type() == \"object\").keyvalue()?(!((@.\"key\" == \"external_reference_fingerprint\" && @.\"value\".type() == \"string\") && @.\"value\" like_regex \"^[0-9a-f]{64}$\")).\"value\".**?(@.type() == \"string\" && @ like_regex \"(^|[^0-9])[0-9]{3}[-[:space:]][0-9]{2}[-[:space:]][0-9]{4}([^0-9]|$)|(^|[^0-9])[0-9]{9}([^0-9]|$)\" || (@.type() == \"number\" && @.abs() >= 100000000) && @.abs() < 1000000000)'::jsonpath) AND NOT jsonb_path_exists(shared_baseline_attestation, '$.**?(@.type() == \"string\" && @ like_regex \"(^|[^0-9])[0-9]{3}[-[:space:]][0-9]{2}[-[:space:]][0-9]{4}([^0-9]|$)|(^|[^0-9])[0-9]{9}([^0-9]|$)\" || (@.type() == \"number\" && @.abs() >= 100000000) && @.abs() < 1000000000)'::jsonpath) AND (ssa_external_original_reference IS NULL OR NOT jsonb_path_exists(ssa_external_original_reference, '$.**?(@.type() == \"string\" && @ like_regex \"(^|[^0-9])[0-9]{3}[-[:space:]][0-9]{2}[-[:space:]][0-9]{4}([^0-9]|$)|(^|[^0-9])[0-9]{9}([^0-9]|$)\" || (@.type() == \"number\" && @.abs() >= 100000000) && @.abs() < 1000000000)'::jsonpath)) AND (drt_external_original_reference IS NULL OR NOT jsonb_path_exists(drt_external_original_reference, '$.**?(@.type() == \"string\" && @ like_regex \"(^|[^0-9])[0-9]{3}[-[:space:]][0-9]{2}[-[:space:]][0-9]{4}([^0-9]|$)|(^|[^0-9])[0-9]{9}([^0-9]|$)\" || (@.type() == \"number\" && @.abs() >= 100000000) && @.abs() < 1000000000)'::jsonpath))", name: "w2c_batches_no_ssn_text_check"
    t.check_constraint "(ssa_external_original_reference IS NULL OR jsonb_typeof(ssa_external_original_reference) = 'object'::text AND NOT ssa_external_original_reference ?| ARRAY['document_id'::text, 'client_document_id'::text, 'external_original_document_id'::text]) AND (drt_external_original_reference IS NULL OR jsonb_typeof(drt_external_original_reference) = 'object'::text AND NOT drt_external_original_reference ?| ARRAY['document_id'::text, 'client_document_id'::text, 'external_original_document_id'::text])", name: "w2c_batches_external_reference_shape_check"
    t.check_constraint "(ssa_original_filing_record_id IS NULL OR ssa_external_original_reference IS NULL AND ssa_external_original_document_id IS NULL) AND (drt_original_filing_record_id IS NULL OR drt_external_original_reference IS NULL AND drt_external_original_document_id IS NULL)", name: "w2c_batches_original_source_exclusive_check"
    t.check_constraint "(status::text <> ALL (ARRAY['ready_to_file'::character varying::text, 'filed'::character varying::text])) OR NOT target_agencies ? 'ssa'::text OR ssa_original_complete_verified = true", name: "w2c_batches_ready_requires_ssa_complete_check"
    t.check_constraint "(status::text <> ALL (ARRAY['ready_to_file'::character varying::text, 'filed'::character varying::text])) OR inputs_fingerprint IS NOT NULL", name: "w2c_batches_ready_requires_fingerprint_check"
    t.check_constraint "(status::text <> ALL (ARRAY['reviewed'::character varying::text, 'ready_to_file'::character varying::text, 'filed'::character varying::text])) OR baseline_verified_at IS NOT NULL AND reviewed_at IS NOT NULL AND reviewed_by_id IS NOT NULL", name: "w2c_batches_reviewed_requires_verification_check"
    t.check_constraint "NOT jsonb_path_exists(baseline_adjustments, '$.**?(@.type() == \"object\").keyvalue()?(@.\"key\" like_regex \"^(.*_)?(ssn|tin)(_.*)?$|social_security_number|taxpayer_identification_number\" flag \"i\" || @.\"key\" like_regex \"(^|[^0-9])[0-9]{3}[-[:space:]][0-9]{2}[-[:space:]][0-9]{4}([^0-9]|$)|(^|[^0-9])[0-9]{9}([^0-9]|$)\")'::jsonpath) AND NOT jsonb_path_exists(drt_sibling_tracking, '$.**?(@.type() == \"object\").keyvalue()?(@.\"key\" like_regex \"^(.*_)?(ssn|tin)(_.*)?$|social_security_number|taxpayer_identification_number\" flag \"i\" || @.\"key\" like_regex \"(^|[^0-9])[0-9]{3}[-[:space:]][0-9]{2}[-[:space:]][0-9]{4}([^0-9]|$)|(^|[^0-9])[0-9]{9}([^0-9]|$)\")'::jsonpath) AND NOT jsonb_path_exists(ssa_original_complete_metadata, '$.**?(@.type() == \"object\").keyvalue()?(@.\"key\" like_regex \"^(.*_)?(ssn|tin)(_.*)?$|social_security_number|taxpayer_identification_number\" flag \"i\" || @.\"key\" like_regex \"(^|[^0-9])[0-9]{3}[-[:space:]][0-9]{2}[-[:space:]][0-9]{4}([^0-9]|$)|(^|[^0-9])[0-9]{9}([^0-9]|$)\")'::jsonpath) AND NOT jsonb_path_exists(shared_baseline_attestation, '$.**?(@.type() == \"object\").keyvalue()?(@.\"key\" like_regex \"^(.*_)?(ssn|tin)(_.*)?$|social_security_number|taxpayer_identification_number\" flag \"i\" || @.\"key\" like_regex \"(^|[^0-9])[0-9]{3}[-[:space:]][0-9]{2}[-[:space:]][0-9]{4}([^0-9]|$)|(^|[^0-9])[0-9]{9}([^0-9]|$)\")'::jsonpath) AND (ssa_external_original_reference IS NULL OR NOT jsonb_path_exists(ssa_external_original_reference, '$.**?(@.type() == \"object\").keyvalue()?(@.\"key\" like_regex \"^(.*_)?(ssn|tin)(_.*)?$|social_security_number|taxpayer_identification_number\" flag \"i\" || @.\"key\" like_regex \"(^|[^0-9])[0-9]{3}[-[:space:]][0-9]{2}[-[:space:]][0-9]{4}([^0-9]|$)|(^|[^0-9])[0-9]{9}([^0-9]|$)\")'::jsonpath)) AND (drt_external_original_reference IS NULL OR NOT jsonb_path_exists(drt_external_original_reference, '$.**?(@.type() == \"object\").keyvalue()?(@.\"key\" like_regex \"^(.*_)?(ssn|tin)(_.*)?$|social_security_number|taxpayer_identification_number\" flag \"i\" || @.\"key\" like_regex \"(^|[^0-9])[0-9]{3}[-[:space:]][0-9]{2}[-[:space:]][0-9]{4}([^0-9]|$)|(^|[^0-9])[0-9]{9}([^0-9]|$)\")'::jsonpath))", name: "w2c_batches_no_ssn_keys_check"
    t.check_constraint "inputs_fingerprint IS NULL OR inputs_fingerprint::text ~ '^[0-9a-f]{64}$'::text", name: "w2c_batches_inputs_fingerprint_check"
    t.check_constraint "jsonb_typeof(ssa_original_complete_metadata) = 'object'::text AND jsonb_typeof(drt_sibling_tracking) = 'object'::text AND jsonb_typeof(baseline_adjustments) = 'array'::text AND jsonb_typeof(shared_baseline_attestation) = 'object'::text", name: "w2c_batches_jsonb_shape_check"
    t.check_constraint "sequence_number >= 1", name: "w2c_batches_sequence_number_check"
    t.check_constraint "ssa_submission_channel IS NULL OR (ssa_submission_channel::text = ANY (ARRAY['efw2c_upload'::character varying::text, 'bso_direct_entry'::character varying::text, 'paper_ssa'::character varying::text, 'not_applicable_guam_only'::character varying::text]))", name: "w2c_batches_ssa_submission_channel_check"
    t.check_constraint "status::text = ANY (ARRAY['draft'::character varying::text, 'reviewed'::character varying::text, 'ready_to_file'::character varying::text, 'filed'::character varying::text, 'voided'::character varying::text])", name: "w2c_batches_status_check"
    t.check_constraint "target_agencies = ANY (ARRAY['[\"ssa\", \"drt\"]'::jsonb, '[\"ssa\"]'::jsonb, '[\"drt\"]'::jsonb])", name: "w2c_batches_target_agencies_check"
    t.check_constraint "tax_year >= 2000 AND tax_year <= 2200", name: "w2c_batches_tax_year_check"
  end

  create_table "w2c_correction_items", force: :cascade do |t|
    t.bigint "company_id", null: false
    t.bigint "w2c_correction_batch_id", null: false
    t.bigint "employee_id", null: false
    t.text "before_ssn"
    t.text "after_ssn"
    t.jsonb "before_values", default: {}, null: false
    t.jsonb "after_values", default: {}, null: false
    t.jsonb "delta_values", default: {}, null: false
    t.text "correction_reason"
    t.boolean "touches_federal_fica", default: false, null: false
    t.boolean "touches_guam_withholding", default: false, null: false
    t.string "furnishing_method", default: "pending", null: false
    t.datetime "furnished_at"
    t.bigint "furnished_by_id"
    t.datetime "created_at", null: false
    t.datetime "updated_at", null: false
    t.index ["company_id", "employee_id"], name: "idx_w2c_correction_items_company_employee"
    t.index ["id", "company_id"], name: "idx_w2c_correction_items_tenant_key", unique: true
    t.index ["w2c_correction_batch_id", "employee_id"], name: "idx_w2c_correction_items_batch_employee", unique: true
    t.check_constraint "(before_ssn IS NULL OR before_ssn !~ '^[[:space:]]*[0-9]{3}-?[0-9]{2}-?[0-9]{4}[[:space:]]*$'::text) AND (after_ssn IS NULL OR after_ssn !~ '^[[:space:]]*[0-9]{3}-?[0-9]{2}-?[0-9]{4}[[:space:]]*$'::text)", name: "w2c_items_ssn_ciphertext_check"
    t.check_constraint "(correction_reason IS NULL OR correction_reason !~ '(^|[^0-9])[0-9]{3}[-[:space:]][0-9]{2}[-[:space:]][0-9]{4}([^0-9]|$)|(^|[^0-9])[0-9]{9}([^0-9]|$)'::text) AND NOT jsonb_path_exists(before_values, 'strict $?(@.type() != \"object\").**?(@.type() == \"string\" && @ like_regex \"(^|[^0-9])[0-9]{3}[-[:space:]][0-9]{2}[-[:space:]][0-9]{4}([^0-9]|$)|(^|[^0-9])[0-9]{9}([^0-9]|$)\" || (@.type() == \"number\" && @.abs() >= 100000000) && @.abs() < 1000000000)'::jsonpath) AND NOT jsonb_path_exists(before_values, 'strict $?(@.type() == \"object\").keyvalue()?(!(@.\"key\" like_regex \"^(wages_tips_other_comp|guam_income_tax_withheld|social_security_wages|social_security_tax_withheld|medicare_wages_tips|medicare_tax_withheld|social_security_tips|nonqualified_plans)$\" || @.\"key\" == \"box12\")).\"value\".**?(@.type() == \"string\" && @ like_regex \"(^|[^0-9])[0-9]{3}[-[:space:]][0-9]{2}[-[:space:]][0-9]{4}([^0-9]|$)|(^|[^0-9])[0-9]{9}([^0-9]|$)\" || (@.type() == \"number\" && @.abs() >= 100000000) && @.abs() < 1000000000)'::jsonpath) AND NOT jsonb_path_exists(before_values, 'strict $?(@.type() == \"object\").keyvalue()?(@.\"key\" like_regex \"^(wages_tips_other_comp|guam_income_tax_withheld|social_security_wages|social_security_tax_withheld|medicare_wages_tips|medicare_tax_withheld|social_security_tips|nonqualified_plans)$\").\"value\"?(!(@.type() == \"string\" && @ like_regex \"^-?[0-9]+[.][0-9]{2}$\")).**?(@.type() == \"string\" && @ like_regex \"(^|[^0-9])[0-9]{3}[-[:space:]][0-9]{2}[-[:space:]][0-9]{4}([^0-9]|$)|(^|[^0-9])[0-9]{9}([^0-9]|$)\" || (@.type() == \"number\" && @.abs() >= 100000000) && @.abs() < 1000000000)'::jsonpath) AND NOT jsonb_path_exists(before_values, 'strict $?(@.type() == \"object\").keyvalue()?(@.\"key\" == \"box12\").\"value\"?(@.type() != \"object\").**?(@.type() == \"string\" && @ like_regex \"(^|[^0-9])[0-9]{3}[-[:space:]][0-9]{2}[-[:space:]][0-9]{4}([^0-9]|$)|(^|[^0-9])[0-9]{9}([^0-9]|$)\" || (@.type() == \"number\" && @.abs() >= 100000000) && @.abs() < 1000000000)'::jsonpath) AND NOT jsonb_path_exists(before_values, 'strict $?(@.type() == \"object\").keyvalue()?(@.\"key\" == \"box12\").\"value\"?(@.type() == \"object\").keyvalue()?(!((@.\"key\" like_regex \"^[A-Z]{1,2}$\" && @.\"value\".type() == \"string\") && @.\"value\" like_regex \"^-?[0-9]+[.][0-9]{2}$\")).\"value\".**?(@.type() == \"string\" && @ like_regex \"(^|[^0-9])[0-9]{3}[-[:space:]][0-9]{2}[-[:space:]][0-9]{4}([^0-9]|$)|(^|[^0-9])[0-9]{9}([^0-9]|$)\" || (@.type() == \"number\" && @.abs() >= 100000000) && @.abs() < 1000000000)'::jsonpath) AND NOT jsonb_path_exists(after_values, 'strict $?(@.type() != \"object\").**?(@.type() == \"string\" && @ like_regex \"(^|[^0-9])[0-9]{3}[-[:space:]][0-9]{2}[-[:space:]][0-9]{4}([^0-9]|$)|(^|[^0-9])[0-9]{9}([^0-9]|$)\" || (@.type() == \"number\" && @.abs() >= 100000000) && @.abs() < 1000000000)'::jsonpath) AND NOT jsonb_path_exists(after_values, 'strict $?(@.type() == \"object\").keyvalue()?(!(@.\"key\" like_regex \"^(wages_tips_other_comp|guam_income_tax_withheld|social_security_wages|social_security_tax_withheld|medicare_wages_tips|medicare_tax_withheld|social_security_tips|nonqualified_plans)$\" || @.\"key\" == \"box12\")).\"value\".**?(@.type() == \"string\" && @ like_regex \"(^|[^0-9])[0-9]{3}[-[:space:]][0-9]{2}[-[:space:]][0-9]{4}([^0-9]|$)|(^|[^0-9])[0-9]{9}([^0-9]|$)\" || (@.type() == \"number\" && @.abs() >= 100000000) && @.abs() < 1000000000)'::jsonpath) AND NOT jsonb_path_exists(after_values, 'strict $?(@.type() == \"object\").keyvalue()?(@.\"key\" like_regex \"^(wages_tips_other_comp|guam_income_tax_withheld|social_security_wages|social_security_tax_withheld|medicare_wages_tips|medicare_tax_withheld|social_security_tips|nonqualified_plans)$\").\"value\"?(!(@.type() == \"string\" && @ like_regex \"^-?[0-9]+[.][0-9]{2}$\")).**?(@.type() == \"string\" && @ like_regex \"(^|[^0-9])[0-9]{3}[-[:space:]][0-9]{2}[-[:space:]][0-9]{4}([^0-9]|$)|(^|[^0-9])[0-9]{9}([^0-9]|$)\" || (@.type() == \"number\" && @.abs() >= 100000000) && @.abs() < 1000000000)'::jsonpath) AND NOT jsonb_path_exists(after_values, 'strict $?(@.type() == \"object\").keyvalue()?(@.\"key\" == \"box12\").\"value\"?(@.type() != \"object\").**?(@.type() == \"string\" && @ like_regex \"(^|[^0-9])[0-9]{3}[-[:space:]][0-9]{2}[-[:space:]][0-9]{4}([^0-9]|$)|(^|[^0-9])[0-9]{9}([^0-9]|$)\" || (@.type() == \"number\" && @.abs() >= 100000000) && @.abs() < 1000000000)'::jsonpath) AND NOT jsonb_path_exists(after_values, 'strict $?(@.type() == \"object\").keyvalue()?(@.\"key\" == \"box12\").\"value\"?(@.type() == \"object\").keyvalue()?(!((@.\"key\" like_regex \"^[A-Z]{1,2}$\" && @.\"value\".type() == \"string\") && @.\"value\" like_regex \"^-?[0-9]+[.][0-9]{2}$\")).\"value\".**?(@.type() == \"string\" && @ like_regex \"(^|[^0-9])[0-9]{3}[-[:space:]][0-9]{2}[-[:space:]][0-9]{4}([^0-9]|$)|(^|[^0-9])[0-9]{9}([^0-9]|$)\" || (@.type() == \"number\" && @.abs() >= 100000000) && @.abs() < 1000000000)'::jsonpath) AND NOT jsonb_path_exists(delta_values, 'strict $?(@.type() != \"object\").**?(@.type() == \"string\" && @ like_regex \"(^|[^0-9])[0-9]{3}[-[:space:]][0-9]{2}[-[:space:]][0-9]{4}([^0-9]|$)|(^|[^0-9])[0-9]{9}([^0-9]|$)\" || (@.type() == \"number\" && @.abs() >= 100000000) && @.abs() < 1000000000)'::jsonpath) AND NOT jsonb_path_exists(delta_values, 'strict $?(@.type() == \"object\").keyvalue()?(!(@.\"key\" like_regex \"^(wages_tips_other_comp|guam_income_tax_withheld|social_security_wages|social_security_tax_withheld|medicare_wages_tips|medicare_tax_withheld|social_security_tips|nonqualified_plans)$\" || @.\"key\" == \"box12\")).\"value\".**?(@.type() == \"string\" && @ like_regex \"(^|[^0-9])[0-9]{3}[-[:space:]][0-9]{2}[-[:space:]][0-9]{4}([^0-9]|$)|(^|[^0-9])[0-9]{9}([^0-9]|$)\" || (@.type() == \"number\" && @.abs() >= 100000000) && @.abs() < 1000000000)'::jsonpath) AND NOT jsonb_path_exists(delta_values, 'strict $?(@.type() == \"object\").keyvalue()?(@.\"key\" like_regex \"^(wages_tips_other_comp|guam_income_tax_withheld|social_security_wages|social_security_tax_withheld|medicare_wages_tips|medicare_tax_withheld|social_security_tips|nonqualified_plans)$\").\"value\"?(!(@.type() == \"string\" && @ like_regex \"^-?[0-9]+[.][0-9]{2}$\")).**?(@.type() == \"string\" && @ like_regex \"(^|[^0-9])[0-9]{3}[-[:space:]][0-9]{2}[-[:space:]][0-9]{4}([^0-9]|$)|(^|[^0-9])[0-9]{9}([^0-9]|$)\" || (@.type() == \"number\" && @.abs() >= 100000000) && @.abs() < 1000000000)'::jsonpath) AND NOT jsonb_path_exists(delta_values, 'strict $?(@.type() == \"object\").keyvalue()?(@.\"key\" == \"box12\").\"value\"?(@.type() != \"object\").**?(@.type() == \"string\" && @ like_regex \"(^|[^0-9])[0-9]{3}[-[:space:]][0-9]{2}[-[:space:]][0-9]{4}([^0-9]|$)|(^|[^0-9])[0-9]{9}([^0-9]|$)\" || (@.type() == \"number\" && @.abs() >= 100000000) && @.abs() < 1000000000)'::jsonpath) AND NOT jsonb_path_exists(delta_values, 'strict $?(@.type() == \"object\").keyvalue()?(@.\"key\" == \"box12\").\"value\"?(@.type() == \"object\").keyvalue()?(!((@.\"key\" like_regex \"^[A-Z]{1,2}$\" && @.\"value\".type() == \"string\") && @.\"value\" like_regex \"^-?[0-9]+[.][0-9]{2}$\")).\"value\".**?(@.type() == \"string\" && @ like_regex \"(^|[^0-9])[0-9]{3}[-[:space:]][0-9]{2}[-[:space:]][0-9]{4}([^0-9]|$)|(^|[^0-9])[0-9]{9}([^0-9]|$)\" || (@.type() == \"number\" && @.abs() >= 100000000) && @.abs() < 1000000000)'::jsonpath)", name: "w2c_items_values_no_ssn_text_check"
    t.check_constraint "NOT jsonb_path_exists(before_values, '$.**?(@.type() == \"object\").keyvalue()?(@.\"key\" like_regex \"^(.*_)?(ssn|tin)(_.*)?$|social_security_number|taxpayer_identification_number\" flag \"i\" || @.\"key\" like_regex \"(^|[^0-9])[0-9]{3}[-[:space:]][0-9]{2}[-[:space:]][0-9]{4}([^0-9]|$)|(^|[^0-9])[0-9]{9}([^0-9]|$)\")'::jsonpath) AND NOT jsonb_path_exists(after_values, '$.**?(@.type() == \"object\").keyvalue()?(@.\"key\" like_regex \"^(.*_)?(ssn|tin)(_.*)?$|social_security_number|taxpayer_identification_number\" flag \"i\" || @.\"key\" like_regex \"(^|[^0-9])[0-9]{3}[-[:space:]][0-9]{2}[-[:space:]][0-9]{4}([^0-9]|$)|(^|[^0-9])[0-9]{9}([^0-9]|$)\")'::jsonpath) AND NOT jsonb_path_exists(delta_values, '$.**?(@.type() == \"object\").keyvalue()?(@.\"key\" like_regex \"^(.*_)?(ssn|tin)(_.*)?$|social_security_number|taxpayer_identification_number\" flag \"i\" || @.\"key\" like_regex \"(^|[^0-9])[0-9]{3}[-[:space:]][0-9]{2}[-[:space:]][0-9]{4}([^0-9]|$)|(^|[^0-9])[0-9]{9}([^0-9]|$)\")'::jsonpath)", name: "w2c_items_values_no_ssn_keys_check"
    t.check_constraint "furnishing_method::text = 'pending'::text AND furnished_at IS NULL AND furnished_by_id IS NULL OR furnishing_method::text <> 'pending'::text AND furnished_at IS NOT NULL AND furnished_by_id IS NOT NULL", name: "w2c_items_furnishing_actor_check"
    t.check_constraint "furnishing_method::text = ANY (ARRAY['pending'::character varying::text, 'paper_handed'::character varying::text, 'paper_mailed'::character varying::text, 'portal'::character varying::text])", name: "w2c_items_furnishing_method_check"
    t.check_constraint "jsonb_typeof(before_values) = 'object'::text AND jsonb_typeof(after_values) = 'object'::text AND jsonb_typeof(delta_values) = 'object'::text", name: "w2c_items_values_shape_check"
  end

  create_table "w4_ceremony_versions", force: :cascade do |t|
    t.bigint "company_id", null: false
    t.string "version", null: false
    t.text "text", null: false
    t.string "digest", null: false
    t.string "status", default: "draft", null: false
    t.datetime "approved_at"
    t.string "approval_reference"
    t.datetime "created_at", null: false
    t.string "ceremony_kind", default: "self_service", null: false
    t.index ["company_id", "version"], name: "index_w4_ceremony_versions_on_company_id_and_version", unique: true
    t.index ["id", "company_id", "digest", "ceremony_kind"], name: "idx_w4_ceremony_versions_kind_key", unique: true
    t.index ["id", "company_id", "digest"], name: "index_w4_ceremony_versions_on_id_and_company_id_and_digest", unique: true
    t.check_constraint "ceremony_kind::text = ANY (ARRAY['self_service'::character varying::text, 'assisted_in_person'::character varying::text])", name: "w4_ceremony_kind_check"
    t.check_constraint "digest::text ~ '^[0-9a-f]{64}$'::text", name: "w4_ceremony_digest_check"
    t.check_constraint "status::text = 'draft'::text AND approved_at IS NULL AND approval_reference IS NULL OR status::text = 'approved'::text AND approved_at IS NOT NULL AND length(btrim(approval_reference::text)) > 0 AND approval_reference IS NOT NULL", name: "w4_ceremony_approval_check"
  end

  create_table "w9_ceremony_versions", force: :cascade do |t|
    t.string "version", null: false
    t.string "form_revision", default: "2024-03", null: false
    t.text "certification_text", null: false
    t.text "program_notice", null: false
    t.string "digest", null: false
    t.string "status", default: "draft", null: false
    t.datetime "approved_at"
    t.string "approval_reference"
    t.datetime "drt_confirmed_at"
    t.string "drt_confirmation_reference"
    t.datetime "created_at", null: false
    t.index ["id", "digest"], name: "index_w9_ceremony_versions_on_id_and_digest", unique: true
    t.index ["version"], name: "index_w9_ceremony_versions_on_version", unique: true
    t.check_constraint "digest::text ~ '^[0-9a-f]{64}$'::text", name: "w9_ceremony_digest_check"
    t.check_constraint "drt_confirmed_at IS NULL AND drt_confirmation_reference IS NULL OR drt_confirmed_at IS NOT NULL AND drt_confirmation_reference IS NOT NULL AND length(btrim(drt_confirmation_reference::text)) > 0", name: "w9_ceremony_drt_check"
    t.check_constraint "status::text = 'draft'::text AND approved_at IS NULL AND approval_reference IS NULL OR status::text = 'approved'::text AND approved_at IS NOT NULL AND approval_reference IS NOT NULL AND length(btrim(approval_reference::text)) > 0", name: "w9_ceremony_approval_check"
  end

  create_table "wage_delivery_attestations", force: :cascade do |t|
    t.bigint "company_id", null: false
    t.bigint "pay_period_id", null: false
    t.date "delivered_on", null: false
    t.string "basis", null: false
    t.text "note"
    t.bigint "attested_by_id", null: false
    t.bigint "module_switch_id", null: false
    t.bigint "superseded_by_id"
    t.datetime "created_at", null: false
    t.datetime "updated_at", null: false
    t.index ["attested_by_id"], name: "index_wage_delivery_attestations_on_attested_by_id"
    t.index ["company_id", "pay_period_id"], name: "idx_current_wage_delivery_attestations", unique: true, where: "(superseded_by_id IS NULL)"
    t.index ["company_id", "pay_period_id"], name: "idx_on_company_id_pay_period_id_ef026a35de"
    t.index ["id", "company_id"], name: "index_wage_delivery_attestations_on_id_and_company_id", unique: true
    t.check_constraint "basis::text = ANY (ARRAY['signed_receipts'::character varying::text, 'client_confirmation'::character varying::text, 'bank_statement'::character varying::text, 'other'::character varying::text])", name: "wage_delivery_basis"
  end

  create_table "website_audit_logs", force: :cascade do |t|
    t.bigint "organization_id", null: false
    t.bigint "company_id"
    t.virtual "company_scope_id", type: :bigint, as: "COALESCE(company_id, (0)::bigint)", stored: true
    t.string "actor_type", null: false
    t.bigint "actor_user_id"
    t.string "actor_label"
    t.string "event_category", null: false
    t.string "action", null: false
    t.string "outcome", null: false
    t.text "reason"
    t.string "record_type"
    t.string "record_id"
    t.string "request_id"
    t.jsonb "metadata", default: {}, null: false
    t.timestamptz "created_at", default: -> { "CURRENT_TIMESTAMP" }, null: false
    t.index ["actor_user_id", "created_at"], name: "idx_website_audit_logs_actor_created_at", order: { created_at: :desc }
    t.index ["organization_id", "company_scope_id", "created_at"], name: "idx_website_audit_logs_scope_created_at", order: { created_at: :desc }
    t.index ["organization_id", "event_category", "created_at"], name: "idx_website_audit_logs_org_category_created_at", order: { created_at: :desc }
    t.check_constraint "actor_type::text = ANY (ARRAY['staff'::character varying::text, 'client'::character varying::text, 'system'::character varying::text, 'public'::character varying::text, 'anonymous'::character varying::text])", name: "website_audit_logs_actor_type_check"
    t.check_constraint "char_length(btrim(action::text)) >= 1 AND char_length(btrim(action::text)) <= 200", name: "website_audit_logs_action_check"
    t.check_constraint "event_category::text = ANY (ARRAY['read'::character varying::text, 'mutation'::character varying::text, 'publish'::character varying::text, 'teardown'::character varying::text, 'domain'::character varying::text, 'submission'::character varying::text, 'security'::character varying::text, 'system_scope'::character varying::text])", name: "website_audit_logs_event_category_check"
    t.check_constraint "jsonb_typeof(metadata) = 'object'::text AND octet_length(metadata::text) <= 16384", name: "website_audit_logs_metadata_object"
    t.check_constraint "outcome::text = ANY (ARRAY['success'::character varying::text, 'denied'::character varying::text, 'error'::character varying::text])", name: "website_audit_logs_outcome_check"
  end

  create_table "website_form_submissions", force: :cascade do |t|
    t.bigint "tenant_site_id", null: false
    t.bigint "organization_id", null: false
    t.bigint "company_id"
    t.virtual "company_scope_id", type: :bigint, as: "COALESCE(company_id, (0)::bigint)", stored: true
    t.uuid "reference_uuid", null: false
    t.string "form_kind", null: false
    t.string "status", default: "new", null: false
    t.string "submitter_name"
    t.string "submitter_email"
    t.string "submitter_phone"
    t.jsonb "payload", default: {}, null: false
    t.boolean "redacted_sensitive_patterns", default: false, null: false
    t.string "source_hostname"
    t.timestamptz "submitted_at", default: -> { "CURRENT_TIMESTAMP" }, null: false
    t.timestamptz "purged_at"
    t.datetime "created_at", null: false
    t.datetime "updated_at", null: false
    t.index ["organization_id", "company_scope_id", "submitted_at"], name: "idx_website_form_submissions_scope_submitted", order: { submitted_at: :desc }
    t.index ["reference_uuid"], name: "idx_website_form_submissions_reference_uuid", unique: true
    t.index ["tenant_site_id", "status", "submitted_at"], name: "idx_website_form_submissions_site_status", order: { submitted_at: :desc }
    t.check_constraint "form_kind::text = ANY (ARRAY['contact'::character varying::text, 'interest'::character varying::text, 'business_tax_inquiry'::character varying::text])", name: "website_form_submissions_form_kind_check"
    t.check_constraint "jsonb_typeof(payload) = 'object'::text AND octet_length(payload::text) <= 65536", name: "website_form_submissions_payload_object"
    t.check_constraint "source_hostname IS NULL OR char_length(source_hostname::text) <= 255", name: "website_form_submissions_source_hostname_length"
    t.check_constraint "status::text = ANY (ARRAY['new'::character varying::text, 'in_progress'::character varying::text, 'resolved'::character varying::text, 'spam'::character varying::text])", name: "website_form_submissions_status_check"
    t.check_constraint "submitter_email IS NULL OR char_length(submitter_email::text) <= 320", name: "website_form_submissions_submitter_email_length"
    t.check_constraint "submitter_name IS NULL OR char_length(submitter_name::text) <= 200", name: "website_form_submissions_submitter_name_length"
    t.check_constraint "submitter_phone IS NULL OR char_length(submitter_phone::text) <= 40", name: "website_form_submissions_submitter_phone_length"
  end

  create_table "work_hour_client_links", force: :cascade do |t|
    t.boolean "active", default: true, null: false
    t.bigint "company_id"
    t.datetime "created_at", null: false
    t.string "disposition", null: false
    t.bigint "invoice_recipient_id"
    t.bigint "linked_by_id"
    t.bigint "organization_id", null: false
    t.bigint "tax_client_id", null: false
    t.string "tax_client_name"
    t.datetime "updated_at", null: false
    t.bigint "native_tax_client_id"
    t.index ["company_id"], name: "index_work_hour_client_links_on_company_id"
    t.index ["invoice_recipient_id"], name: "index_work_hour_client_links_on_invoice_recipient_id"
    t.index ["linked_by_id"], name: "index_work_hour_client_links_on_linked_by_id"
    t.index ["organization_id", "native_tax_client_id"], name: "idx_work_hour_client_links_native_client", where: "(native_tax_client_id IS NOT NULL)"
    t.index ["organization_id", "tax_client_id"], name: "idx_on_organization_id_tax_client_id_1180d70fd4", unique: true
    t.check_constraint "disposition::text = 'company'::text AND company_id IS NOT NULL AND invoice_recipient_id IS NULL OR disposition::text = 'recipient'::text AND invoice_recipient_id IS NOT NULL AND company_id IS NULL OR disposition::text = 'internal'::text AND company_id IS NULL AND invoice_recipient_id IS NULL", name: "work_hour_client_link_disposition_valid"
    t.check_constraint "native_tax_client_id IS NULL OR native_tax_client_id > 0 AND tax_client_id IS NOT NULL", name: "work_hour_client_links_native_ids_check"
  end

  create_table "work_hour_imports", force: :cascade do |t|
    t.string "claim_token"
    t.datetime "created_at", null: false
    t.integer "denied_entries", default: 0, null: false
    t.string "error_code"
    t.text "error_message"
    t.datetime "finished_at"
    t.datetime "lease_expires_at"
    t.integer "open_clock_entries", default: 0, null: false
    t.bigint "organization_id", null: false
    t.integer "pending_entries", default: 0, null: false
    t.date "range_end", null: false
    t.date "range_start", null: false
    t.bigint "requested_by_id"
    t.integer "row_count", default: 0, null: false
    t.string "schema_version"
    t.datetime "source_generated_at"
    t.datetime "started_at"
    t.string "status", default: "queued", null: false
    t.decimal "total_hours", precision: 12, scale: 2, default: "0.0", null: false
    t.string "trigger", default: "manual", null: false
    t.datetime "updated_at", null: false
    t.jsonb "reconciliation", default: {}, null: false
    t.index ["organization_id", "created_at"], name: "index_work_hour_imports_on_organization_id_and_created_at"
    t.index ["organization_id"], name: "index_work_hour_imports_on_organization_id"
    t.index ["organization_id"], name: "index_work_hour_imports_one_active_per_organization", unique: true, where: "((status)::text = ANY (ARRAY[('queued'::character varying)::text, ('running'::character varying)::text]))"
    t.index ["requested_by_id"], name: "index_work_hour_imports_on_requested_by_id"
    t.check_constraint "range_end >= range_start", name: "work_hour_import_range_order"
    t.check_constraint "status::text = ANY (ARRAY['queued'::character varying::text, 'running'::character varying::text, 'succeeded'::character varying::text, 'failed'::character varying::text])", name: "work_hour_import_status_valid"
    t.check_constraint "trigger::text = ANY (ARRAY['manual'::character varying::text, 'scheduled'::character varying::text])", name: "work_hour_import_trigger_valid"
  end

  create_table "work_hour_rows", force: :cascade do |t|
    t.string "approval_state", null: false
    t.string "category"
    t.bigint "category_id"
    t.string "client_name", null: false
    t.datetime "created_at", null: false
    t.string "email"
    t.jsonb "entry_ids", default: [], null: false
    t.decimal "hours", precision: 10, scale: 2, null: false
    t.integer "minutes", default: 0, null: false
    t.bigint "organization_id", null: false
    t.string "period_label"
    t.date "period_start"
    t.string "period_type"
    t.string "system_kind"
    t.string "task"
    t.bigint "task_id"
    t.bigint "tax_client_id"
    t.bigint "tax_user_id", null: false
    t.boolean "unassigned", default: false, null: false
    t.datetime "updated_at", null: false
    t.date "work_date", null: false
    t.bigint "work_hour_import_id", null: false
    t.bigint "native_tax_client_id"
    t.bigint "native_category_id"
    t.bigint "native_task_id"
    t.bigint "native_user_id"
    t.jsonb "native_entry_ids", default: [], null: false
    t.index ["organization_id", "native_tax_client_id"], name: "idx_work_hour_rows_native_client", where: "(native_tax_client_id IS NOT NULL)"
    t.index ["organization_id", "native_user_id"], name: "idx_work_hour_rows_native_user", where: "(native_user_id IS NOT NULL)"
    t.index ["organization_id", "tax_client_id"], name: "index_work_hour_rows_on_organization_id_and_tax_client_id"
    t.index ["organization_id", "tax_user_id"], name: "index_work_hour_rows_on_organization_id_and_tax_user_id"
    t.index ["organization_id", "work_date"], name: "index_work_hour_rows_on_organization_id_and_work_date"
    t.index ["work_hour_import_id"], name: "index_work_hour_rows_on_work_hour_import_id"
    t.check_constraint "(native_tax_client_id IS NULL OR native_tax_client_id > 0 AND tax_client_id IS NOT NULL) AND (native_category_id IS NULL OR native_category_id > 0 AND category_id IS NOT NULL) AND (native_task_id IS NULL OR native_task_id > 0 AND task_id IS NOT NULL) AND (native_user_id IS NULL OR native_user_id > 0 AND tax_user_id IS NOT NULL)", name: "work_hour_rows_native_ids_check"
    t.check_constraint "approval_state::text = ANY (ARRAY['approved'::character varying::text, 'clock'::character varying::text, 'pending'::character varying::text])", name: "work_hour_row_approval_state_valid"
    t.check_constraint "jsonb_typeof(native_entry_ids) = 'array'::text", name: "work_hour_rows_native_entry_ids_check"
  end

  create_table "work_hour_staff_links", force: :cascade do |t|
    t.boolean "active", default: true, null: false
    t.datetime "created_at", null: false
    t.string "disposition", null: false
    t.string "email"
    t.bigint "employee_id"
    t.bigint "linked_by_id"
    t.bigint "organization_id", null: false
    t.bigint "tax_user_id", null: false
    t.datetime "updated_at", null: false
    t.bigint "native_user_id"
    t.index ["employee_id"], name: "index_work_hour_staff_links_on_employee_id"
    t.index ["linked_by_id"], name: "index_work_hour_staff_links_on_linked_by_id"
    t.index ["organization_id", "native_user_id"], name: "idx_work_hour_staff_links_native_user", where: "(native_user_id IS NOT NULL)"
    t.index ["organization_id", "tax_user_id"], name: "index_work_hour_staff_links_on_organization_id_and_tax_user_id", unique: true
    t.check_constraint "disposition::text = 'employee'::text AND employee_id IS NOT NULL OR disposition::text = 'no_payroll'::text AND employee_id IS NULL", name: "work_hour_staff_link_disposition_valid"
    t.check_constraint "native_user_id IS NULL OR native_user_id > 0 AND tax_user_id IS NOT NULL", name: "work_hour_staff_links_native_ids_check"
  end

  create_table "year_end_acknowledgements", force: :cascade do |t|
    t.datetime "acknowledged_at", null: false
    t.string "acknowledged_by_email", null: false
    t.bigint "acknowledged_by_id"
    t.string "acknowledged_by_name", null: false
    t.string "acknowledged_by_role", null: false
    t.bigint "company_id", null: false
    t.datetime "created_at", null: false
    t.text "note", null: false
    t.integer "tax_year", null: false
    t.datetime "updated_at", null: false
    t.string "warning_code", null: false
    t.string "warning_digest", null: false
    t.index ["acknowledged_by_id"], name: "index_year_end_acknowledgements_on_acknowledged_by_id"
    t.index ["company_id", "tax_year", "warning_code"], name: "idx_year_end_acknowledgements_unique_warning", unique: true
    t.index ["company_id"], name: "index_year_end_acknowledgements_on_company_id"
    t.check_constraint "tax_year >= 2000 AND tax_year <= 2200", name: "year_end_acknowledgements_year_check"
  end

  create_table "year_end_box12_classifications", force: :cascade do |t|
    t.bigint "company_id", null: false
    t.bigint "employee_id", null: false
    t.integer "tax_year", null: false
    t.string "source_scope", null: false
    t.bigint "payroll_item_id"
    t.bigint "historical_paycheck_id"
    t.bigint "historical_employee_ytd_balance_id"
    t.decimal "cash_tips_reported", precision: 15, scale: 2
    t.decimal "qualified_overtime_compensation", precision: 15, scale: 2
    t.string "classification_method", null: false
    t.text "evidence_reference", null: false
    t.string "source_evidence_digest", null: false
    t.bigint "reviewed_by_id"
    t.string "reviewed_by_name", null: false
    t.string "reviewed_by_email", null: false
    t.string "reviewed_by_role", null: false
    t.datetime "reviewed_at", null: false
    t.datetime "created_at", null: false
    t.datetime "updated_at", null: false
    t.index ["company_id", "tax_year", "employee_id"], name: "idx_year_end_box12_company_year_employee"
    t.index ["company_id", "tax_year", "historical_employee_ytd_balance_id"], name: "idx_year_end_box12_unique_historical_balance", unique: true, where: "(historical_employee_ytd_balance_id IS NOT NULL)"
    t.index ["company_id", "tax_year", "historical_paycheck_id"], name: "idx_year_end_box12_unique_historical_paycheck", unique: true, where: "(historical_paycheck_id IS NOT NULL)"
    t.index ["company_id", "tax_year", "payroll_item_id"], name: "idx_year_end_box12_unique_payroll_item", unique: true, where: "(payroll_item_id IS NOT NULL)"
    t.index ["reviewed_by_id"], name: "index_year_end_box12_classifications_on_reviewed_by_id"
    t.check_constraint "\nCASE\n    WHEN source_scope::text = 'payroll_item'::text THEN payroll_item_id IS NOT NULL AND historical_paycheck_id IS NULL AND historical_employee_ytd_balance_id IS NULL\n    WHEN source_scope::text = 'historical_paycheck'::text THEN historical_paycheck_id IS NOT NULL AND payroll_item_id IS NULL AND historical_employee_ytd_balance_id IS NULL\n    WHEN source_scope::text = 'historical_balance'::text THEN historical_employee_ytd_balance_id IS NOT NULL AND payroll_item_id IS NULL AND historical_paycheck_id IS NULL\n    ELSE false\nEND", name: "year_end_box12_classifications_source_scope_shape"
    t.check_constraint "cash_tips_reported IS NOT NULL OR qualified_overtime_compensation IS NOT NULL", name: "year_end_box12_classifications_amount_present"
    t.check_constraint "char_length(btrim(evidence_reference)) >= 5 AND char_length(btrim(evidence_reference)) <= 2000", name: "year_end_box12_classifications_evidence_length"
    t.check_constraint "classification_method::text = ANY (ARRAY['pos_tender_reconciliation'::character varying::text, 'flsa_workweek_recalculation'::character varying::text, 'source_payroll_review'::character varying::text, 'verified_nonqualifying_zero'::character varying::text, 'service_charge_wage_reclassification'::character varying::text, 'employer_attestation'::character varying::text])", name: "year_end_box12_classifications_method_check"
    t.check_constraint "source_evidence_digest::text ~ '^[0-9a-f]{64}$'::text", name: "year_end_box12_classifications_digest_format"
    t.check_constraint "tax_year >= 2026 AND tax_year <= 2200", name: "year_end_box12_classifications_tax_year_check"
  end

  add_foreign_key "accounting_handoff_measurements", "companies", on_delete: :restrict
  add_foreign_key "accounting_handoff_measurements", "pay_periods", column: ["pay_period_id", "company_id"], primary_key: ["id", "company_id"], name: "fk_accounting_handoff_measurements_pay_period_tenant", on_delete: :restrict
  add_foreign_key "accounting_handoff_measurements", "users", column: "recorded_by_id", on_delete: :restrict
  add_foreign_key "admin_overrides", "companies"
  add_foreign_key "admin_overrides", "users", column: "actor_id"
  add_foreign_key "admin_overrides", "users", column: "real_user_id"
  add_foreign_key "agency_notice_documents", "agency_notice_events", column: ["attached_event_id", "company_id"], primary_key: ["id", "company_id"], name: "fk_agency_notice_documents_attached_event_tenant", on_delete: :restrict
  add_foreign_key "agency_notice_documents", "agency_notices", column: ["agency_notice_id", "company_id"], primary_key: ["id", "company_id"], name: "fk_agency_notice_documents_notice_tenant", on_delete: :restrict
  add_foreign_key "agency_notice_documents", "client_documents", column: ["client_document_id", "company_id"], primary_key: ["id", "company_id"], name: "fk_agency_notice_documents_document_tenant", on_delete: :restrict
  add_foreign_key "agency_notice_documents", "companies", on_delete: :restrict
  add_foreign_key "agency_notice_documents", "users", column: "attached_by_id", on_delete: :restrict
  add_foreign_key "agency_notice_events", "agency_notices", column: ["agency_notice_id", "company_id"], primary_key: ["id", "company_id"], name: "fk_agency_notice_events_notice_tenant", on_delete: :restrict
  add_foreign_key "agency_notice_events", "client_documents", column: ["client_document_id", "company_id"], primary_key: ["id", "company_id"], name: "fk_agency_notice_events_document_tenant", on_delete: :restrict
  add_foreign_key "agency_notice_events", "companies", on_delete: :restrict
  add_foreign_key "agency_notice_events", "users", column: "actor_id", on_delete: :restrict
  add_foreign_key "agency_notices", "companies", on_delete: :restrict
  add_foreign_key "agency_notices", "form_941x_corrections", column: ["linked_form_941x_id", "company_id"], primary_key: ["id", "company_id"], name: "fk_agency_notices_form_941x_tenant", on_delete: :restrict
  add_foreign_key "agency_notices", "payroll_filing_records", column: ["linked_filing_record_id", "company_id"], primary_key: ["id", "company_id"], name: "fk_agency_notices_linked_filing_record_tenant", on_delete: :restrict
  add_foreign_key "agency_notices", "users", column: "assigned_to_id", on_delete: :restrict
  add_foreign_key "agency_notices", "users", column: "created_by_id", on_delete: :restrict
  add_foreign_key "agency_notices", "users", column: "resolved_by_id", on_delete: :restrict
  add_foreign_key "agency_notices", "w2c_correction_batches", column: ["linked_w2c_batch_id", "company_id"], primary_key: ["id", "company_id"], name: "fk_agency_notices_w2c_batch_tenant", on_delete: :restrict
  add_foreign_key "aire_history_operations", "companies"
  add_foreign_key "aire_history_operations", "time_tracking_sources"
  add_foreign_key "aire_history_operations", "users", column: "actor_id"
  add_foreign_key "aire_history_reviews", "aire_verified_history_rollout_receipts", column: "receipt_id"
  add_foreign_key "aire_history_reviews", "companies"
  add_foreign_key "aire_history_reviews", "time_tracking_sources"
  add_foreign_key "aire_history_reviews", "users", column: "actor_id"
  add_foreign_key "aire_payroll_acknowledgements", "time_tracking_imports"
  add_foreign_key "aire_payroll_calendar_periods", "companies", on_delete: :restrict
  add_foreign_key "aire_payroll_calendar_periods", "pay_periods", column: ["pay_period_id", "company_id"], primary_key: ["id", "company_id"], name: "fk_aire_calendar_periods_pay_period_tenant"
  add_foreign_key "aire_payroll_calendar_periods", "pay_periods", on_delete: :restrict
  add_foreign_key "aire_payroll_calendar_periods", "time_tracking_sources", column: ["time_tracking_source_id", "company_id"], primary_key: ["id", "company_id"], name: "fk_aire_calendar_periods_source_tenant"
  add_foreign_key "aire_payroll_calendar_periods", "time_tracking_sources", on_delete: :restrict
  add_foreign_key "aire_payroll_calendar_publications", "aire_payroll_calendar_periods", on_delete: :restrict
  add_foreign_key "aire_payroll_calendar_publications", "users", column: "created_by_id", on_delete: :nullify
  add_foreign_key "aire_payroll_cutoff_overrides", "aire_payroll_calendar_periods", on_delete: :restrict
  add_foreign_key "aire_payroll_cutoff_overrides", "companies", on_delete: :restrict
  add_foreign_key "aire_payroll_cutoff_overrides", "pay_periods", on_delete: :restrict
  add_foreign_key "aire_payroll_cutoff_overrides", "users", column: "set_by_id", on_delete: :restrict
  add_foreign_key "aire_payroll_entry_acknowledgements", "check_events"
  add_foreign_key "aire_payroll_entry_acknowledgements", "payroll_items"
  add_foreign_key "aire_payroll_entry_acknowledgements", "payroll_items", column: ["payroll_item_id", "company_id"], primary_key: ["id", "company_id"], name: "fk_aire_payroll_entry_acknowledgements_company_parent"
  add_foreign_key "aire_payroll_entry_acknowledgements", "time_tracking_financial_correction_links", column: "financial_correction_link_id", on_delete: :restrict
  add_foreign_key "aire_payroll_entry_acknowledgements", "time_tracking_imports"
  add_foreign_key "aire_payroll_events", "aire_payroll_calendar_periods", column: ["aire_payroll_calendar_period_id", "time_tracking_source_id"], primary_key: ["id", "time_tracking_source_id"], name: "fk_aire_payroll_events_period_source"
  add_foreign_key "aire_payroll_events", "aire_payroll_calendar_periods", on_delete: :restrict
  add_foreign_key "aire_payroll_events", "aire_payroll_calendar_publications", column: ["aire_payroll_calendar_publication_id", "aire_payroll_calendar_period_id"], primary_key: ["id", "aire_payroll_calendar_period_id"], name: "fk_aire_payroll_events_publication_period"
  add_foreign_key "aire_payroll_events", "aire_payroll_calendar_publications", on_delete: :restrict
  add_foreign_key "aire_payroll_events", "time_tracking_sources", on_delete: :restrict
  add_foreign_key "aire_verified_history_rollout_receipts", "companies"
  add_foreign_key "aire_verified_history_rollout_receipts", "time_tracking_sources"
  add_foreign_key "aire_verified_history_rollout_receipts", "users", column: "approved_by_id"
  add_foreign_key "audit_logs", "companies"
  add_foreign_key "audit_logs", "organizations"
  add_foreign_key "audit_logs", "users"
  add_foreign_key "cable_connection_tickets", "companies"
  add_foreign_key "cable_connection_tickets", "users"
  add_foreign_key "certified_payroll_classifications", "companies", on_delete: :restrict
  add_foreign_key "certified_payroll_classifications", "timekeeping_work_categories", column: ["timekeeping_work_category_id", "company_id"], primary_key: ["id", "company_id"], name: "fk_certified_payroll_classifications_category", on_delete: :restrict
  add_foreign_key "certified_payroll_classifications", "users", column: "archived_by_user_id", name: "fk_certified_payroll_classifications_archived_by", on_delete: :restrict
  add_foreign_key "certified_payroll_classifications", "users", column: "created_by_user_id", name: "fk_certified_payroll_classifications_created_by", on_delete: :restrict
  add_foreign_key "certified_payroll_project_regimes", "certified_payroll_projects", column: ["project_id", "company_id"], primary_key: ["id", "company_id"], name: "fk_certified_payroll_project_regimes_project", on_delete: :restrict
  add_foreign_key "certified_payroll_project_regimes", "companies", on_delete: :restrict
  add_foreign_key "certified_payroll_project_regimes", "users", column: "created_by_user_id", name: "fk_certified_payroll_project_regimes_created_by", on_delete: :restrict
  add_foreign_key "certified_payroll_projects", "companies", on_delete: :restrict
  add_foreign_key "certified_payroll_projects", "timekeeping_sites", column: ["timekeeping_site_id", "company_id"], primary_key: ["id", "company_id"], name: "fk_certified_payroll_projects_site", on_delete: :restrict
  add_foreign_key "certified_payroll_projects", "users", column: "archived_by_user_id", name: "fk_certified_payroll_projects_archived_by", on_delete: :restrict
  add_foreign_key "certified_payroll_projects", "users", column: "created_by_user_id", name: "fk_certified_payroll_projects_created_by", on_delete: :restrict
  add_foreign_key "certified_payroll_rule_sets", "users", column: "approved_by_id", on_delete: :restrict
  add_foreign_key "certified_payroll_time_entries", "certified_payroll_classifications", column: ["classification_id", "company_id"], primary_key: ["id", "company_id"], name: "fk_certified_payroll_time_entries_classification", on_delete: :restrict
  add_foreign_key "certified_payroll_time_entries", "certified_payroll_projects", column: ["project_id", "company_id"], primary_key: ["id", "company_id"], name: "fk_certified_payroll_time_entries_project", on_delete: :restrict
  add_foreign_key "certified_payroll_time_entries", "companies", on_delete: :restrict
  add_foreign_key "certified_payroll_time_entries", "employees", column: ["employee_id", "company_id"], primary_key: ["id", "company_id"], name: "fk_certified_payroll_time_entries_employee", on_delete: :restrict
  add_foreign_key "certified_payroll_time_entries", "pay_periods", column: ["pay_period_id", "company_id"], primary_key: ["id", "company_id"], name: "fk_certified_payroll_time_entries_pay_period", on_delete: :restrict
  add_foreign_key "certified_payroll_time_entries", "users", column: "entered_by_user_id", name: "fk_certified_payroll_time_entries_entered_by", on_delete: :restrict
  add_foreign_key "certified_payroll_wage_determinations", "certified_payroll_project_regimes", column: ["project_regime_id", "company_id", "project_id"], primary_key: ["id", "company_id", "project_id"], name: "fk_certified_payroll_wds_regime", on_delete: :restrict
  add_foreign_key "certified_payroll_wage_determinations", "companies", on_delete: :restrict
  add_foreign_key "certified_payroll_wage_determinations", "users", column: "created_by_user_id", name: "fk_certified_payroll_wds_created_by", on_delete: :restrict
  add_foreign_key "certified_payroll_wage_determinations", "users", column: "source_document_uploaded_by_user_id", name: "fk_certified_payroll_wds_document_uploaded_by", on_delete: :restrict
  add_foreign_key "certified_payroll_wd_rates", "certified_payroll_classifications", column: ["classification_id", "company_id"], primary_key: ["id", "company_id"], name: "fk_certified_payroll_wd_rates_classification", on_delete: :restrict
  add_foreign_key "certified_payroll_wd_rates", "certified_payroll_wage_determinations", column: ["wage_determination_id", "company_id"], primary_key: ["id", "company_id"], name: "fk_certified_payroll_wd_rates_wd", on_delete: :restrict
  add_foreign_key "certified_payroll_wd_rates", "companies", on_delete: :restrict
  add_foreign_key "certified_payroll_wd_rates", "users", column: "created_by_user_id", name: "fk_certified_payroll_wd_rates_created_by", on_delete: :restrict
  add_foreign_key "check_events", "payroll_items"
  add_foreign_key "check_events", "payroll_items", column: ["payroll_item_id", "company_id"], primary_key: ["id", "company_id"], name: "fk_check_events_company_parent"
  add_foreign_key "check_events", "users", on_delete: :restrict
  add_foreign_key "check_print_generations", "check_print_runs"
  add_foreign_key "check_print_generations", "companies"
  add_foreign_key "check_print_generations", "pay_periods"
  add_foreign_key "check_print_generations", "printer_profiles"
  add_foreign_key "check_print_generations", "users", column: "requested_by_id"
  add_foreign_key "check_print_runs", "companies"
  add_foreign_key "check_print_runs", "pay_periods"
  add_foreign_key "check_print_runs", "printer_profiles", on_delete: :nullify
  add_foreign_key "check_print_runs", "users", column: "confirmed_by_id"
  add_foreign_key "check_print_runs", "users", column: "created_by_id"
  add_foreign_key "check_reconciliation_events", "companies", on_delete: :restrict
  add_foreign_key "check_reconciliation_events", "non_employee_checks", on_delete: :restrict
  add_foreign_key "check_reconciliation_events", "pay_periods", on_delete: :restrict
  add_foreign_key "check_reconciliation_events", "payroll_items", on_delete: :restrict
  add_foreign_key "check_reconciliation_events", "users", column: "recorded_by_id", on_delete: :restrict
  add_foreign_key "check_signoff_sheets", "companies"
  add_foreign_key "check_signoff_sheets", "pay_periods"
  add_foreign_key "check_signoff_sheets", "users", column: "updated_by_id"
  add_foreign_key "check_supersession_rollout_approvals", "companies"
  add_foreign_key "check_supersession_rollout_approvals", "users", column: "approved_by_id"
  add_foreign_key "client_documents", "companies"
  add_foreign_key "client_documents", "employees"
  add_foreign_key "client_documents", "users", column: "archived_by_id"
  add_foreign_key "client_documents", "users", column: "reviewed_by_id"
  add_foreign_key "client_documents", "users", column: "uploaded_by_id"
  add_foreign_key "client_operating_profiles", "companies"
  add_foreign_key "client_operating_profiles", "users", column: "changed_by_id"
  add_foreign_key "client_portal_messages", "client_documents", on_delete: :nullify
  add_foreign_key "client_portal_messages", "client_portal_threads"
  add_foreign_key "client_portal_messages", "companies"
  add_foreign_key "client_portal_messages", "portal_file_requests", column: ["portal_file_request_id", "company_id"], primary_key: ["id", "company_id"], name: "fk_client_portal_messages_file_request_tenant"
  add_foreign_key "client_portal_messages", "users", column: "author_id", on_delete: :nullify
  add_foreign_key "client_portal_threads", "companies"
  add_foreign_key "client_portal_threads", "users", column: "created_by_id", on_delete: :nullify
  add_foreign_key "client_portal_threads", "users", column: "resolved_by_id", on_delete: :nullify
  add_foreign_key "client_profitability_settings", "companies", column: "practice_company_id", on_delete: :nullify
  add_foreign_key "client_profitability_settings", "finance_books", on_delete: :nullify
  add_foreign_key "client_profitability_settings", "organizations"
  add_foreign_key "client_profitability_settings", "users", column: "updated_by_id"
  add_foreign_key "companies", "companies", column: "migration_source_company_id"
  add_foreign_key "companies", "historical_import_batches", column: "migration_source_batch_id"
  add_foreign_key "companies", "organizations"
  add_foreign_key "companies", "printer_profiles", column: "active_printer_profile_id"
  add_foreign_key "companies", "users", column: "employee_intake_enabled_by_id"
  add_foreign_key "companies", "users", column: "migration_rehearsal_created_by_id"
  add_foreign_key "company_assignments", "companies"
  add_foreign_key "company_assignments", "users"
  add_foreign_key "company_assignments", "users", column: "granted_by_id"
  add_foreign_key "company_checklist_item_overrides", "companies", on_delete: :restrict
  add_foreign_key "company_checklist_item_overrides", "organizations", on_delete: :restrict
  add_foreign_key "company_checklist_item_overrides", "users", column: "default_assignee_id", on_delete: :nullify
  add_foreign_key "company_checklist_item_overrides", "users", column: "updated_by_id", on_delete: :nullify
  add_foreign_key "company_credential_types", "companies", on_delete: :restrict
  add_foreign_key "company_credential_types", "users", column: "archived_by_id", on_delete: :restrict
  add_foreign_key "company_credential_types", "users", column: "created_by_id", on_delete: :restrict
  add_foreign_key "company_entitlements", "companies", on_delete: :restrict
  add_foreign_key "company_entitlements", "organizations", on_delete: :restrict
  add_foreign_key "company_entitlements", "users", column: "changed_by_id", on_delete: :nullify
  add_foreign_key "company_fulfillment_step_defaults", "companies", on_delete: :restrict
  add_foreign_key "company_fulfillment_step_defaults", "users", column: "default_assignee_id", on_delete: :nullify
  add_foreign_key "company_fulfillment_step_defaults", "users", column: "updated_by_id", on_delete: :nullify
  add_foreign_key "company_help_contacts", "companies", on_delete: :cascade
  add_foreign_key "company_hr_task_options", "companies", on_delete: :restrict
  add_foreign_key "company_job_roles", "companies", on_delete: :cascade
  add_foreign_key "company_module_switches", "companies", on_delete: :restrict
  add_foreign_key "company_module_switches", "users", column: "turned_off_by_id", on_delete: :restrict
  add_foreign_key "company_module_switches", "users", column: "turned_on_by_id", on_delete: :restrict
  add_foreign_key "company_pay_schedules", "companies"
  add_foreign_key "company_pay_schedules", "users", column: "confirmed_by_id"
  add_foreign_key "company_policies", "companies", on_delete: :restrict
  add_foreign_key "company_policies", "users", column: "archived_by_id", on_delete: :restrict
  add_foreign_key "company_policies", "users", column: "created_by_id", on_delete: :restrict
  add_foreign_key "company_policy_versions", "companies", on_delete: :restrict
  add_foreign_key "company_policy_versions", "company_module_switches", column: ["module_switch_id", "company_id"], primary_key: ["id", "company_id"], name: "fk_company_policy_versions_activation", on_delete: :restrict
  add_foreign_key "company_policy_versions", "company_policies", column: ["company_policy_id", "company_id"], primary_key: ["id", "company_id"], name: "fk_company_policy_versions_policy", on_delete: :restrict
  add_foreign_key "company_policy_versions", "users", column: "published_by_id", on_delete: :restrict
  add_foreign_key "company_workweeks", "companies"
  add_foreign_key "company_workweeks", "users", column: "confirmed_by_id"
  add_foreign_key "company_ytd_totals", "companies"
  add_foreign_key "daily_time_records", "companies"
  add_foreign_key "daily_time_records", "daily_time_records", column: "supersedes_id"
  add_foreign_key "daily_time_records", "employee_work_profiles"
  add_foreign_key "daily_time_records", "employees"
  add_foreign_key "deduction_types", "companies"
  add_foreign_key "delivery_consents", "companies"
  add_foreign_key "delivery_consents", "delivery_disclosures", on_delete: :restrict
  add_foreign_key "delivery_consents", "employee_account_links", column: ["employee_account_link_id", "employee_id", "company_id"], primary_key: ["id", "employee_id", "company_id"], name: "fk_delivery_consents_link", on_delete: :restrict
  add_foreign_key "delivery_consents", "employees", column: ["employee_id", "company_id"], primary_key: ["id", "company_id"], name: "fk_delivery_consents_employee", on_delete: :restrict
  add_foreign_key "delivery_consents", "users", column: "withdrawn_by_user_id", on_delete: :nullify
  add_foreign_key "delivery_consents", "users", on_delete: :restrict
  add_foreign_key "delivery_preferences", "companies", on_delete: :restrict
  add_foreign_key "delivery_preferences", "employee_account_links", column: ["employee_account_link_id", "employee_id", "company_id"], primary_key: ["id", "employee_id", "company_id"], name: "fk_delivery_preferences_link", on_delete: :restrict
  add_foreign_key "delivery_preferences", "employees", column: ["employee_id", "company_id"], primary_key: ["id", "company_id"], name: "fk_delivery_preferences_employee", on_delete: :restrict
  add_foreign_key "delivery_preferences", "users", on_delete: :restrict
  add_foreign_key "demo_access_settings", "companies", on_delete: :restrict
  add_foreign_key "demo_access_settings", "users", column: "updated_by_id", on_delete: :nullify
  add_foreign_key "demo_email_approvals", "companies", on_delete: :restrict
  add_foreign_key "demo_email_approvals", "users", column: "created_by_id", on_delete: :nullify
  add_foreign_key "demo_organization_email_approvals", "organizations", on_delete: :restrict
  add_foreign_key "demo_organization_email_approvals", "users", column: "created_by_id", on_delete: :nullify
  add_foreign_key "demo_shape_conversions", "companies"
  add_foreign_key "demo_shape_conversions", "organizations"
  add_foreign_key "demo_shape_conversions", "users", column: "actor_id"
  add_foreign_key "demo_shape_conversions", "users", column: "reverted_by_id"
  add_foreign_key "department_ytd_totals", "departments"
  add_foreign_key "department_ytd_totals", "departments", column: ["department_id", "company_id"], primary_key: ["id", "company_id"], name: "fk_department_ytd_totals_company_parent"
  add_foreign_key "departments", "companies"
  add_foreign_key "direct_deposit_payment_confirmations", "payroll_items"
  add_foreign_key "direct_deposit_payment_confirmations", "payroll_items", column: ["payroll_item_id", "company_id"], primary_key: ["id", "company_id"], name: "fk_direct_deposit_payment_confirmations_company_parent"
  add_foreign_key "direct_deposit_payment_confirmations", "users"
  add_foreign_key "employee_account_links", "companies", column: ["company_id", "payroll_environment"], primary_key: ["id", "payroll_environment"], name: "fk_employee_account_links_live_company", deferrable: :immediate
  add_foreign_key "employee_account_links", "employees", column: ["employee_id", "company_id"], primary_key: ["id", "company_id"], name: "fk_employee_account_links_employee"
  add_foreign_key "employee_account_links", "users"
  add_foreign_key "employee_account_links", "users", column: "claim_user_id"
  add_foreign_key "employee_account_links", "users", column: "invited_by_id"
  add_foreign_key "employee_account_links", "users", column: "revoked_by_id"
  add_foreign_key "employee_account_links", "users", column: "sign_up_reset_requested_by_id"
  add_foreign_key "employee_app_activations", "companies", on_delete: :restrict
  add_foreign_key "employee_app_activations", "employee_app_early_access_windows", column: "early_access_window_id", on_delete: :restrict
  add_foreign_key "employee_app_activations", "users", column: "activated_by_id", on_delete: :restrict
  add_foreign_key "employee_app_activations", "users", column: "revoked_by_id", on_delete: :restrict
  add_foreign_key "employee_app_clerk_revocations", "companies", on_delete: :restrict
  add_foreign_key "employee_app_clerk_revocations", "organizations", on_delete: :restrict
  add_foreign_key "employee_app_clerk_revocations", "users", column: "requested_by_id", on_delete: :restrict
  add_foreign_key "employee_app_clerk_revocations", "users", on_delete: :restrict
  add_foreign_key "employee_app_early_access_windows", "organizations", on_delete: :restrict
  add_foreign_key "employee_app_early_access_windows", "users", column: "ended_by_id", on_delete: :restrict
  add_foreign_key "employee_app_early_access_windows", "users", column: "set_by_id", on_delete: :restrict
  add_foreign_key "employee_change_requests", "companies"
  add_foreign_key "employee_change_requests", "employee_account_links", column: ["requested_by_link_id", "employee_id", "company_id"], primary_key: ["id", "employee_id", "company_id"], name: "fk_employee_change_requests_requester_link"
  add_foreign_key "employee_change_requests", "employee_change_requests", column: ["supersedes_w4_request_id", "company_id", "employee_id"], primary_key: ["id", "company_id", "employee_id"], name: "fk_change_requests_supersedes_w4", on_delete: :restrict
  add_foreign_key "employee_change_requests", "employee_w4_signatures", column: ["employee_w4_signature_id", "company_id", "employee_id"], primary_key: ["id", "company_id", "employee_id"], name: "fk_change_requests_w4_signature", on_delete: :restrict
  add_foreign_key "employee_change_requests", "employees"
  add_foreign_key "employee_change_requests", "users", column: "requested_by_id"
  add_foreign_key "employee_change_requests", "users", column: "reviewed_by_id"
  add_foreign_key "employee_compensation_changes", "companies", on_delete: :restrict
  add_foreign_key "employee_compensation_changes", "employees", column: ["employee_id", "company_id"], primary_key: ["id", "company_id"], name: "fk_compensation_employee_company", on_delete: :restrict
  add_foreign_key "employee_compensation_changes", "users", column: "created_by_id", on_delete: :nullify
  add_foreign_key "employee_configuration_review_resolutions", "companies", on_delete: :restrict
  add_foreign_key "employee_configuration_review_resolutions", "employees", on_delete: :restrict
  add_foreign_key "employee_configuration_review_resolutions", "users", column: "reviewed_by_id", on_delete: :nullify
  add_foreign_key "employee_contact_changes_to_confirm", "companies"
  add_foreign_key "employee_contact_changes_to_confirm", "employees", column: ["employee_id", "company_id"], primary_key: ["id", "company_id"], name: "fk_contact_changes_employee", on_delete: :cascade
  add_foreign_key "employee_contact_changes_to_confirm", "users", column: "changed_by_id", on_delete: :nullify
  add_foreign_key "employee_contact_changes_to_confirm", "users", column: "confirmed_by_id", on_delete: :nullify
  add_foreign_key "employee_credentials", "client_documents", column: ["client_document_id", "company_id"], primary_key: ["id", "company_id"], name: "fk_employee_credentials_document", on_delete: :restrict
  add_foreign_key "employee_credentials", "companies", on_delete: :restrict
  add_foreign_key "employee_credentials", "company_credential_types", column: ["company_credential_type_id", "company_id"], primary_key: ["id", "company_id"], name: "fk_employee_credentials_type", on_delete: :restrict
  add_foreign_key "employee_credentials", "company_module_switches", column: ["module_switch_id", "company_id"], primary_key: ["id", "company_id"], name: "fk_employee_credentials_activation", on_delete: :restrict
  add_foreign_key "employee_credentials", "employee_credentials", column: ["replaces_credential_id", "company_id"], primary_key: ["id", "company_id"], name: "fk_employee_credentials_replaces", on_delete: :restrict
  add_foreign_key "employee_credentials", "employee_status_events", column: ["prior_termination_event_id", "employee_id", "company_id"], primary_key: ["id", "employee_id", "company_id"], name: "fk_employee_credentials_prior_termination_event", on_delete: :restrict
  add_foreign_key "employee_credentials", "employees", column: ["employee_id", "company_id"], primary_key: ["id", "company_id"], name: "fk_employee_credentials_employee", on_delete: :restrict
  add_foreign_key "employee_credentials", "users", column: "recorded_by_id", on_delete: :restrict
  add_foreign_key "employee_credentials", "users", column: "state_changed_by_id", on_delete: :restrict
  add_foreign_key "employee_credentials", "users", column: "verified_by_id", on_delete: :restrict
  add_foreign_key "employee_deductions", "deduction_types"
  add_foreign_key "employee_deductions", "employees"
  add_foreign_key "employee_deductions", "employees", column: ["employee_id", "company_id"], primary_key: ["id", "company_id"], name: "fk_employee_deductions_company_parent"
  add_foreign_key "employee_document_notices", "companies"
  add_foreign_key "employee_document_notices", "employee_documents", column: ["employee_document_id", "company_id"], primary_key: ["id", "company_id"], name: "fk_employee_document_notices_document"
  add_foreign_key "employee_document_notices", "employees", column: ["employee_id", "company_id"], primary_key: ["id", "company_id"], name: "fk_employee_document_notices_employee"
  add_foreign_key "employee_document_notices", "users", column: "paper_mailed_by_id"
  add_foreign_key "employee_document_requirement_events", "client_documents", column: ["client_document_id", "company_id"], primary_key: ["id", "company_id"], name: "fk_employee_document_requirement_events_document_tenant"
  add_foreign_key "employee_document_requirement_events", "companies"
  add_foreign_key "employee_document_requirement_events", "employee_document_requirements", column: ["employee_document_requirement_id", "company_id"], primary_key: ["id", "company_id"], name: "fk_employee_document_requirement_events_requirement_tenant"
  add_foreign_key "employee_document_requirement_events", "employees", column: ["employee_id", "company_id"], primary_key: ["id", "company_id"], name: "fk_employee_document_requirement_events_employee_tenant"
  add_foreign_key "employee_document_requirement_events", "users", column: "actor_id", on_delete: :nullify
  add_foreign_key "employee_document_requirements", "client_documents", column: ["client_document_id", "company_id"], primary_key: ["id", "company_id"], name: "fk_employee_document_requirements_document_tenant"
  add_foreign_key "employee_document_requirements", "companies"
  add_foreign_key "employee_document_requirements", "employee_w9_submissions", column: ["employee_w9_submission_id", "company_id", "employee_id"], primary_key: ["id", "company_id", "employee_id"], name: "fk_document_requirements_w9_submission", on_delete: :restrict
  add_foreign_key "employee_document_requirements", "employees", column: ["employee_id", "company_id"], primary_key: ["id", "company_id"], name: "fk_employee_document_requirements_employee_tenant"
  add_foreign_key "employee_document_requirements", "users", column: "created_by_id", on_delete: :nullify
  add_foreign_key "employee_document_requirements", "users", column: "reviewed_by_id", on_delete: :nullify
  add_foreign_key "employee_documents", "companies"
  add_foreign_key "employee_documents", "employee_documents", column: ["replaces_document_id", "company_id"], primary_key: ["id", "company_id"], name: "fk_employee_documents_replaces_document_id"
  add_foreign_key "employee_documents", "employees", column: ["employee_id", "company_id"], primary_key: ["id", "company_id"], name: "fk_employee_documents_employee_id"
  add_foreign_key "employee_documents", "historical_paychecks", column: ["historical_paycheck_id", "company_id"], primary_key: ["id", "company_id"], name: "fk_employee_documents_historical_paycheck_id"
  add_foreign_key "employee_documents", "payroll_items", column: ["payroll_item_id", "company_id"], primary_key: ["id", "company_id"], name: "fk_employee_documents_payroll_item_id"
  add_foreign_key "employee_documents", "users", column: "withdrawn_by_id"
  add_foreign_key "employee_email_change_notices", "companies", on_delete: :restrict
  add_foreign_key "employee_email_change_notices", "employees", on_delete: :restrict
  add_foreign_key "employee_emergency_contacts", "companies"
  add_foreign_key "employee_emergency_contacts", "employees", column: ["employee_id", "company_id"], primary_key: ["id", "company_id"], name: "fk_emergency_contacts_employee", on_delete: :cascade
  add_foreign_key "employee_hr_task_events", "companies", on_delete: :restrict
  add_foreign_key "employee_hr_task_events", "employee_hr_tasks", column: ["employee_hr_task_id", "company_id"], primary_key: ["id", "company_id"], name: "fk_employee_hr_task_events_task", on_delete: :restrict
  add_foreign_key "employee_hr_task_events", "users", column: "actor_id", on_delete: :restrict
  add_foreign_key "employee_hr_tasks", "companies", on_delete: :restrict
  add_foreign_key "employee_hr_tasks", "company_module_switches", column: ["module_switch_id", "company_id"], primary_key: ["id", "company_id"], name: "fk_employee_hr_tasks_activation", on_delete: :restrict
  add_foreign_key "employee_hr_tasks", "employees", column: ["employee_id", "company_id"], primary_key: ["id", "company_id"], name: "fk_employee_hr_tasks_employee", on_delete: :restrict
  add_foreign_key "employee_hr_tasks", "users", column: "completed_by_id", on_delete: :restrict
  add_foreign_key "employee_i9_records", "companies", on_delete: :restrict
  add_foreign_key "employee_i9_records", "employee_i9_records", column: ["prior_i9_record_id", "company_id"], primary_key: ["id", "company_id"], name: "fk_i9_prior", on_delete: :restrict
  add_foreign_key "employee_i9_records", "employee_status_events", column: ["employment_event_id", "company_id"], primary_key: ["id", "company_id"], name: "fk_i9_employment_event", on_delete: :restrict
  add_foreign_key "employee_i9_records", "employees", column: ["employee_id", "company_id"], primary_key: ["id", "company_id"], name: "fk_i9_employee", on_delete: :restrict
  add_foreign_key "employee_legal_texts", "users", column: "created_by_id"
  add_foreign_key "employee_legal_texts", "users", column: "published_by_id"
  add_foreign_key "employee_legal_texts", "users", column: "updated_by_id"
  add_foreign_key "employee_loan_schedule_entries", "companies", on_delete: :restrict
  add_foreign_key "employee_loan_schedule_entries", "employee_loan_schedule_entries", column: ["reverses_entry_id", "employee_loan_id", "company_id"], primary_key: ["id", "employee_loan_id", "company_id"], name: "fk_loan_schedule_entries_reverses", on_delete: :restrict
  add_foreign_key "employee_loan_schedule_entries", "employee_loans", column: ["employee_loan_id", "company_id"], primary_key: ["id", "company_id"], name: "fk_loan_schedule_entries_loan", on_delete: :restrict
  add_foreign_key "employee_loan_schedule_entries", "loan_transactions", column: ["loan_transaction_id", "employee_loan_id", "company_id"], primary_key: ["id", "employee_loan_id", "company_id"], name: "fk_loan_schedule_entries_loan_transaction", on_delete: :restrict
  add_foreign_key "employee_loan_schedule_entries", "pay_periods", column: ["pay_period_id", "company_id"], primary_key: ["id", "company_id"], name: "fk_loan_schedule_entries_pay_period", on_delete: :restrict
  add_foreign_key "employee_loan_schedule_entries", "payroll_items", column: ["payroll_item_id", "company_id"], primary_key: ["id", "company_id"], name: "fk_loan_schedule_entries_payroll_item", on_delete: :restrict
  add_foreign_key "employee_loan_schedule_entries", "users", column: "recorded_by_id", name: "fk_loan_schedule_entries_recorded_by", on_delete: :restrict
  add_foreign_key "employee_loans", "companies"
  add_foreign_key "employee_loans", "deduction_types"
  add_foreign_key "employee_loans", "employees"
  add_foreign_key "employee_loans", "users", column: "created_by_id", on_delete: :nullify
  add_foreign_key "employee_loans", "users", column: "stopped_by_id", on_delete: :nullify
  add_foreign_key "employee_notes", "companies"
  add_foreign_key "employee_notes", "employees"
  add_foreign_key "employee_notes", "users", column: "created_by_id"
  add_foreign_key "employee_notes", "users", column: "hidden_by_id"
  add_foreign_key "employee_payroll_fields", "employee_loans"
  add_foreign_key "employee_payroll_fields", "employees"
  add_foreign_key "employee_payroll_fields", "employees", column: ["employee_id", "company_id"], primary_key: ["id", "company_id"], name: "fk_employee_payroll_fields_company_parent"
  add_foreign_key "employee_payroll_fields", "payroll_field_definitions"
  add_foreign_key "employee_placeholder_emails", "organizations"
  add_foreign_key "employee_placeholder_emails", "users", column: "marked_by_id", on_delete: :nullify
  add_foreign_key "employee_readiness_overrides", "admin_overrides", column: ["admin_override_id", "company_id"], primary_key: ["id", "company_id"], name: "fk_employee_readiness_overrides_admin_override", on_delete: :restrict
  add_foreign_key "employee_readiness_overrides", "companies", on_delete: :restrict
  add_foreign_key "employee_readiness_overrides", "employee_w4_elections", column: ["default_w4_election_id", "company_id"], primary_key: ["id", "company_id"], name: "fk_employee_readiness_overrides_w4_election", on_delete: :restrict
  add_foreign_key "employee_readiness_overrides", "employees", column: ["employee_id", "company_id"], primary_key: ["id", "company_id"], name: "fk_employee_readiness_overrides_employee", on_delete: :restrict
  add_foreign_key "employee_readiness_overrides", "pay_periods", column: ["pay_period_id", "company_id"], primary_key: ["id", "company_id"], name: "fk_employee_readiness_overrides_pay_period", on_delete: :restrict
  add_foreign_key "employee_readiness_overrides", "users", column: "granted_by_id", on_delete: :restrict
  add_foreign_key "employee_readiness_overrides", "users", column: "revoked_by_id", on_delete: :nullify
  add_foreign_key "employee_retirement_elections", "companies"
  add_foreign_key "employee_retirement_elections", "employees"
  add_foreign_key "employee_retirement_elections", "users", column: "created_by_id"
  add_foreign_key "employee_retirement_year_inputs", "companies"
  add_foreign_key "employee_retirement_year_inputs", "employees"
  add_foreign_key "employee_retirement_year_inputs", "users", column: "created_by_id"
  add_foreign_key "employee_signed_form_upload_scans", "companies", on_delete: :restrict
  add_foreign_key "employee_signed_form_upload_scans", "employee_signed_form_uploads", column: ["employee_signed_form_upload_id", "company_id"], primary_key: ["id", "company_id"], on_delete: :restrict
  add_foreign_key "employee_signed_form_uploads", "companies", on_delete: :restrict
  add_foreign_key "employee_signed_form_uploads", "employee_change_requests", column: ["employee_change_request_id", "company_id", "employee_id"], primary_key: ["id", "company_id", "employee_id"], name: "fk_signed_form_uploads_request", on_delete: :restrict
  add_foreign_key "employee_signed_form_uploads", "employee_i9_records", column: ["employee_i9_record_id", "company_id", "employee_id"], primary_key: ["id", "company_id", "employee_id"], on_delete: :restrict
  add_foreign_key "employee_signed_form_uploads", "employee_signed_form_uploads", column: ["replaces_upload_id", "company_id", "employee_id", "form_kind"], primary_key: ["id", "company_id", "employee_id", "form_kind"], on_delete: :restrict
  add_foreign_key "employee_signed_form_uploads", "employee_w4_elections", column: ["employee_w4_election_id", "company_id", "employee_id"], primary_key: ["id", "company_id", "employee_id"], on_delete: :restrict
  add_foreign_key "employee_signed_form_uploads", "employees", column: ["employee_id", "company_id"], primary_key: ["id", "company_id"], on_delete: :restrict
  add_foreign_key "employee_signed_form_uploads", "users", column: "uploaded_by_id", on_delete: :restrict
  add_foreign_key "employee_status_events", "companies"
  add_foreign_key "employee_status_events", "employees"
  add_foreign_key "employee_status_events", "users", column: "actor_id"
  add_foreign_key "employee_tax_id_history", "companies", on_delete: :restrict
  add_foreign_key "employee_tax_id_history", "employees", column: ["employee_id", "company_id"], primary_key: ["id", "company_id"], on_delete: :restrict
  add_foreign_key "employee_tipped_occupations", "employees", column: ["employee_id", "company_id"], primary_key: ["id", "company_id"], name: "fk_employee_tipped_occupations_company_parent", on_delete: :cascade
  add_foreign_key "employee_tipped_occupations", "employees", on_delete: :cascade
  add_foreign_key "employee_verification_items", "companies", on_delete: :restrict
  add_foreign_key "employee_verification_items", "employee_verification_items", column: ["superseded_by_id", "company_id"], primary_key: ["id", "company_id"], name: "fk_employee_verification_items_superseded_by", on_delete: :restrict
  add_foreign_key "employee_verification_items", "employees", column: ["employee_id", "company_id"], primary_key: ["id", "company_id"], name: "fk_employee_verification_items_employee", on_delete: :restrict
  add_foreign_key "employee_verification_items", "users", column: "returned_by_id", on_delete: :nullify
  add_foreign_key "employee_verification_items", "users", column: "source_actor_id", on_delete: :nullify
  add_foreign_key "employee_verification_items", "users", column: "verified_by_id", on_delete: :nullify
  add_foreign_key "employee_w4_assisted_sessions", "companies", on_delete: :restrict
  add_foreign_key "employee_w4_assisted_sessions", "employees", column: ["employee_id", "company_id"], primary_key: ["id", "company_id"], name: "fk_w4_assisted_sessions_employee", on_delete: :restrict
  add_foreign_key "employee_w4_assisted_sessions", "users", column: "assisted_by_user_id", on_delete: :restrict
  add_foreign_key "employee_w4_drafts", "employee_account_links", column: ["employee_account_link_id", "employee_id", "company_id"], primary_key: ["id", "employee_id", "company_id"], name: "fk_w4_drafts_employee_link", on_delete: :cascade
  add_foreign_key "employee_w4_drafts", "users", name: "fk_w4_drafts_user", on_delete: :cascade
  add_foreign_key "employee_w4_elections", "companies", on_delete: :restrict
  add_foreign_key "employee_w4_elections", "employee_change_requests", column: ["employee_change_request_id", "company_id", "employee_id"], primary_key: ["id", "company_id", "employee_id"], name: "fk_w4_elections_request", on_delete: :restrict
  add_foreign_key "employee_w4_elections", "employee_w4_elections", column: ["corrects_election_id", "company_id", "employee_id"], primary_key: ["id", "company_id", "employee_id"], name: "fk_employee_w4_elections_corrects_same_worker", on_delete: :restrict
  add_foreign_key "employee_w4_elections", "employee_w4_signatures", column: ["employee_w4_signature_id", "company_id", "employee_id"], primary_key: ["id", "company_id", "employee_id"], name: "fk_w4_elections_signature", on_delete: :restrict
  add_foreign_key "employee_w4_elections", "employee_withholding_letters", column: ["employee_withholding_letter_id", "company_id", "employee_id"], primary_key: ["id", "company_id", "employee_id"], name: "fk_w4_elections_withholding_letter", on_delete: :restrict
  add_foreign_key "employee_w4_elections", "employees", on_delete: :restrict
  add_foreign_key "employee_w4_elections", "users", column: "created_by_id", on_delete: :restrict
  add_foreign_key "employee_w4_signatures", "companies", on_delete: :restrict
  add_foreign_key "employee_w4_signatures", "employee_account_links", column: ["employee_account_link_id", "employee_id", "company_id"], primary_key: ["id", "employee_id", "company_id"], name: "fk_w4_signatures_employee_account_link", on_delete: :restrict
  add_foreign_key "employee_w4_signatures", "employee_w4_assisted_sessions", column: ["assisted_session_id", "company_id", "employee_id"], primary_key: ["id", "company_id", "employee_id"], name: "fk_w4_signatures_assisted_session", on_delete: :restrict
  add_foreign_key "employee_w4_signatures", "employees", column: ["employee_id", "company_id"], primary_key: ["id", "company_id"], on_delete: :restrict
  add_foreign_key "employee_w4_signatures", "users", column: "assisted_by_user_id", name: "fk_w4_signatures_assisted_by_user", on_delete: :restrict
  add_foreign_key "employee_w4_signatures", "users", on_delete: :restrict
  add_foreign_key "employee_w4_signatures", "w4_ceremony_versions", column: ["ceremony_version_id", "company_id", "ceremony_digest", "signing_mode"], primary_key: ["id", "company_id", "digest", "ceremony_kind"], name: "fk_w4_signatures_ceremony_kind", on_delete: :restrict
  add_foreign_key "employee_w4_signatures", "w4_ceremony_versions", column: ["ceremony_version_id", "company_id", "ceremony_digest"], primary_key: ["id", "company_id", "digest"], on_delete: :restrict
  add_foreign_key "employee_w9_invites", "companies", on_delete: :restrict
  add_foreign_key "employee_w9_invites", "employees", column: ["employee_id", "company_id"], primary_key: ["id", "company_id"], name: "fk_w9_invites_employee", on_delete: :restrict
  add_foreign_key "employee_w9_invites", "users", column: "email_binding_confirmed_by_id", on_delete: :restrict
  add_foreign_key "employee_w9_invites", "users", column: "invited_by_id", on_delete: :restrict
  add_foreign_key "employee_w9_review_requests", "companies", on_delete: :restrict
  add_foreign_key "employee_w9_review_requests", "employee_w9_submissions", column: ["employee_w9_submission_id", "company_id", "employee_id"], primary_key: ["id", "company_id", "employee_id"], name: "fk_w9_review_requests_submission", on_delete: :restrict
  add_foreign_key "employee_w9_review_requests", "employees", column: ["employee_id", "company_id"], primary_key: ["id", "company_id"], name: "fk_w9_review_requests_employee", on_delete: :restrict
  add_foreign_key "employee_w9_review_requests", "users", column: "reviewed_by_id", on_delete: :restrict
  add_foreign_key "employee_w9_submissions", "companies", on_delete: :restrict
  add_foreign_key "employee_w9_submissions", "employee_account_links", column: ["employee_account_link_id", "employee_id", "company_id"], primary_key: ["id", "employee_id", "company_id"], name: "fk_w9_submissions_employee_account_link", on_delete: :restrict
  add_foreign_key "employee_w9_submissions", "employee_signed_form_uploads", column: ["signed_form_upload_id", "company_id", "employee_id", "upload_form_kind"], primary_key: ["id", "company_id", "employee_id", "form_kind"], name: "fk_w9_submissions_signed_form_upload", on_delete: :restrict
  add_foreign_key "employee_w9_submissions", "employee_tax_id_history", column: ["employee_id", "company_id", "w9_tin_key"], primary_key: ["employee_id", "company_id", "w9_tin_key"], name: "fk_w9_submissions_tin_version", on_delete: :restrict
  add_foreign_key "employee_w9_submissions", "employee_w9_invites", column: ["invite_id", "company_id", "employee_id"], primary_key: ["id", "company_id", "employee_id"], name: "fk_w9_submissions_invite", on_delete: :restrict
  add_foreign_key "employee_w9_submissions", "employees", column: ["employee_id", "company_id"], primary_key: ["id", "company_id"], name: "fk_w9_submissions_employee", on_delete: :restrict
  add_foreign_key "employee_w9_submissions", "w9_ceremony_versions", column: ["ceremony_version_id", "ceremony_digest"], primary_key: ["id", "digest"], name: "fk_w9_submissions_ceremony_version", on_delete: :restrict
  add_foreign_key "employee_wage_rate_versions", "companies", on_delete: :restrict
  add_foreign_key "employee_wage_rate_versions", "employee_wage_rates", column: ["employee_wage_rate_id", "employee_id"], primary_key: ["id", "employee_id"], name: "fk_wage_rate_versions_rate_employee", on_delete: :restrict
  add_foreign_key "employee_wage_rate_versions", "employees", column: ["employee_id", "company_id"], primary_key: ["id", "company_id"], name: "fk_wage_rate_versions_employee_company", on_delete: :restrict
  add_foreign_key "employee_wage_rate_versions", "users", column: "created_by_id", on_delete: :nullify
  add_foreign_key "employee_wage_rates", "employees"
  add_foreign_key "employee_wage_rates", "employees", column: ["employee_id", "company_id"], primary_key: ["id", "company_id"], name: "fk_employee_wage_rates_company_parent"
  add_foreign_key "employee_withholding_letters", "companies", on_delete: :restrict
  add_foreign_key "employee_withholding_letters", "employee_withholding_letters", column: ["corrects_letter_id", "company_id", "employee_id", "letter_type"], primary_key: ["id", "company_id", "employee_id", "letter_type"], name: "fk_withholding_letters_correction", on_delete: :restrict
  add_foreign_key "employee_withholding_letters", "employees", column: ["employee_id", "company_id"], primary_key: ["id", "company_id"], name: "fk_withholding_letters_worker", on_delete: :restrict
  add_foreign_key "employee_withholding_letters", "users", column: "recorded_by_id", on_delete: :restrict
  add_foreign_key "employee_work_profiles", "companies"
  add_foreign_key "employee_work_profiles", "employees"
  add_foreign_key "employee_work_profiles", "users", column: "confirmed_by_id"
  add_foreign_key "employee_year_fica_source_reviews", "companies"
  add_foreign_key "employee_year_fica_source_reviews", "employees"
  add_foreign_key "employee_year_fica_source_reviews", "users", column: "created_by_id"
  add_foreign_key "employee_ytd_totals", "employees"
  add_foreign_key "employee_ytd_totals", "employees", column: ["employee_id", "company_id"], primary_key: ["id", "company_id"], name: "fk_employee_ytd_totals_company_parent"
  add_foreign_key "employees", "companies"
  add_foreign_key "employees", "company_job_roles", column: ["company_job_role_id", "company_id"], primary_key: ["id", "company_id"]
  add_foreign_key "employees", "departments"
  add_foreign_key "employees", "employees", column: "previous_employee_id"
  add_foreign_key "employees", "employees", column: "test_workspace_source_employee_id", on_delete: :restrict
  add_foreign_key "expense_artifacts", "expenses"
  add_foreign_key "expense_artifacts", "organizations"
  add_foreign_key "expense_artifacts", "users", column: "created_by_id"
  add_foreign_key "expense_payments", "expenses"
  add_foreign_key "expense_payments", "organizations"
  add_foreign_key "expense_payments", "users", column: "recorded_by_id"
  add_foreign_key "expense_payments", "users", column: "reversed_by_id"
  add_foreign_key "expense_vendors", "finance_books"
  add_foreign_key "expense_vendors", "finance_books", column: ["finance_book_id", "organization_id"], primary_key: ["id", "organization_id"], name: "fk_expense_vendors_book_organization"
  add_foreign_key "expense_vendors", "organizations"
  add_foreign_key "expenses", "expense_vendors"
  add_foreign_key "expenses", "expense_vendors", column: ["expense_vendor_id", "finance_book_id"], primary_key: ["id", "finance_book_id"], name: "fk_expenses_expense_vendor_id_book_scope", deferrable: :deferred
  add_foreign_key "expenses", "finance_books"
  add_foreign_key "expenses", "finance_books", column: ["finance_book_id", "organization_id"], primary_key: ["id", "organization_id"], name: "fk_expenses_book_organization"
  add_foreign_key "expenses", "organizations"
  add_foreign_key "expenses", "users", column: "created_by_id"
  add_foreign_key "expenses", "users", column: "updated_by_id"
  add_foreign_key "federal_deposit_schedule_determinations", "companies", on_delete: :restrict
  add_foreign_key "federal_deposit_schedule_determinations", "users", column: "last_edited_by_id", on_delete: :nullify
  add_foreign_key "federal_deposit_schedule_determinations", "users", column: "reviewed_by_id", on_delete: :nullify
  add_foreign_key "federal_deposit_schedule_second_reviews", "companies", on_delete: :restrict
  add_foreign_key "federal_deposit_schedule_second_reviews", "federal_deposit_schedule_determinations", column: ["company_id", "determination_id"], primary_key: ["company_id", "id"], on_delete: :restrict
  add_foreign_key "federal_deposit_schedule_second_reviews", "users", column: "reviewer_id", on_delete: :restrict
  add_foreign_key "filing_status_configs", "annual_tax_configs"
  add_foreign_key "filing_submitters", "organizations"
  add_foreign_key "finance_api_requests", "finance_api_tokens"
  add_foreign_key "finance_api_requests", "finance_api_tokens", column: ["finance_api_token_id", "finance_book_id"], primary_key: ["id", "finance_book_id"], name: "fk_finance_api_requests_token_book"
  add_foreign_key "finance_api_requests", "finance_books"
  add_foreign_key "finance_api_requests", "finance_books", column: ["finance_book_id", "organization_id"], primary_key: ["id", "organization_id"], name: "fk_finance_api_requests_book_organization"
  add_foreign_key "finance_api_requests", "invoices"
  add_foreign_key "finance_api_requests", "invoices", column: ["invoice_id", "finance_book_id"], primary_key: ["id", "finance_book_id"], name: "fk_finance_api_requests_invoice_book"
  add_foreign_key "finance_api_requests", "organizations"
  add_foreign_key "finance_api_tokens", "finance_books"
  add_foreign_key "finance_api_tokens", "finance_books", column: ["finance_book_id", "organization_id"], primary_key: ["id", "organization_id"], name: "fk_finance_api_tokens_book_organization"
  add_foreign_key "finance_api_tokens", "organizations"
  add_foreign_key "finance_api_tokens", "users", column: "created_by_id"
  add_foreign_key "finance_books", "companies"
  add_foreign_key "finance_books", "companies", column: ["company_id", "organization_id"], primary_key: ["id", "organization_id"], name: "fk_finance_books_company_id_book_scope", deferrable: :deferred
  add_foreign_key "finance_books", "organizations", on_delete: :cascade
  add_foreign_key "finance_books", "users", column: "owner_user_id"
  add_foreign_key "form500_filings", "companies"
  add_foreign_key "form500_filings", "pay_periods"
  add_foreign_key "form500_filings", "users", column: "created_by_id"
  add_foreign_key "form500_filings", "users", column: "updated_by_id"
  add_foreign_key "form_1099_filing_readinesses", "companies"
  add_foreign_key "form_1099_filing_readinesses", "users", column: "marked_ready_by_id", on_delete: :nullify
  add_foreign_key "form_941x_corrections", "client_documents", column: ["external_original_document_id", "company_id"], primary_key: ["id", "company_id"], name: "fk_form_941x_corrections_external_document_tenant", on_delete: :restrict
  add_foreign_key "form_941x_corrections", "client_documents", column: ["statute_extension_document_id", "company_id"], primary_key: ["id", "company_id"], name: "fk_form_941x_corrections_statute_document_tenant", on_delete: :restrict
  add_foreign_key "form_941x_corrections", "companies", on_delete: :restrict
  add_foreign_key "form_941x_corrections", "form_941x_corrections", column: ["paired_941x_correction_id", "company_id"], primary_key: ["id", "company_id"], name: "fk_form_941x_corrections_paired_tenant", on_delete: :restrict
  add_foreign_key "form_941x_corrections", "payroll_filing_records", column: ["amendment_filing_record_id", "company_id"], primary_key: ["id", "company_id"], name: "fk_form_941x_corrections_amendment_filing_tenant", on_delete: :restrict
  add_foreign_key "form_941x_corrections", "payroll_filing_records", column: ["original_filing_record_id", "company_id"], primary_key: ["id", "company_id"], name: "fk_form_941x_corrections_original_filing_tenant", on_delete: :restrict
  add_foreign_key "form_941x_corrections", "users", column: "baseline_verified_by_id", on_delete: :restrict
  add_foreign_key "form_941x_corrections", "users", column: "irs_disposition_recorded_by_id", on_delete: :restrict
  add_foreign_key "form_941x_corrections", "users", column: "prepared_by_id", on_delete: :restrict
  add_foreign_key "form_941x_corrections", "users", column: "reviewed_by_id", on_delete: :restrict
  add_foreign_key "form_941x_corrections", "w2c_correction_batches", column: ["linked_w2c_batch_id", "company_id"], primary_key: ["id", "company_id"], name: "fk_form_941x_corrections_linked_w2c_batch_tenant", on_delete: :restrict
  add_foreign_key "general_transmittal_artifacts", "companies"
  add_foreign_key "general_transmittal_artifacts", "general_transmittals"
  add_foreign_key "general_transmittal_artifacts", "users", column: "created_by_id"
  add_foreign_key "general_transmittal_items", "general_transmittals", column: ["general_transmittal_id", "company_id"], primary_key: ["id", "company_id"], name: "fk_general_transmittal_items_company_parent", on_delete: :cascade
  add_foreign_key "general_transmittal_items", "general_transmittals", on_delete: :cascade
  add_foreign_key "general_transmittals", "companies"
  add_foreign_key "general_transmittals", "pay_periods"
  add_foreign_key "general_transmittals", "users", column: "created_by_id"
  add_foreign_key "general_transmittals", "users", column: "updated_by_id"
  add_foreign_key "historical_client_bootstrap_dispatches", "historical_client_bootstraps"
  add_foreign_key "historical_client_bootstrap_dispatches", "users", column: "requested_by_id", on_delete: :nullify
  add_foreign_key "historical_client_bootstraps", "companies"
  add_foreign_key "historical_client_bootstraps", "historical_import_batches"
  add_foreign_key "historical_client_bootstraps", "historical_import_batches", column: ["historical_import_batch_id", "company_id"], primary_key: ["id", "company_id"], name: "fk_historical_client_bootstraps_batch_tenant"
  add_foreign_key "historical_client_bootstraps", "users", column: "applied_by_id", on_delete: :nullify
  add_foreign_key "historical_client_bootstraps", "users", column: "created_by_id", on_delete: :nullify
  add_foreign_key "historical_employee_ytd_balances", "companies"
  add_foreign_key "historical_employee_ytd_balances", "employees"
  add_foreign_key "historical_employee_ytd_balances", "historical_ytd_bridges"
  add_foreign_key "historical_employee_ytd_balances", "historical_ytd_bridges", column: ["historical_ytd_bridge_id", "company_id"], primary_key: ["id", "company_id"], name: "fk_historical_ytd_balances_bridge_tenant"
  add_foreign_key "historical_import_batches", "companies"
  add_foreign_key "historical_import_batches", "users", column: "applied_by_id", on_delete: :nullify
  add_foreign_key "historical_import_batches", "users", column: "created_by_id", on_delete: :nullify
  add_foreign_key "historical_import_batches", "users", column: "locked_by_id", on_delete: :nullify
  add_foreign_key "historical_import_cutover_reviews", "companies"
  add_foreign_key "historical_import_cutover_reviews", "historical_import_batches"
  add_foreign_key "historical_import_cutover_reviews", "historical_import_batches", column: ["historical_import_batch_id", "company_id"], primary_key: ["id", "company_id"], name: "fk_historical_cutover_reviews_batch_tenant"
  add_foreign_key "historical_import_cutover_reviews", "users", column: "approved_by_id", on_delete: :nullify
  add_foreign_key "historical_import_cutover_reviews", "users", column: "verified_by_id", on_delete: :nullify
  add_foreign_key "historical_import_source_files", "companies"
  add_foreign_key "historical_import_source_files", "historical_import_batches"
  add_foreign_key "historical_import_source_files", "users", column: "uploaded_by_id", on_delete: :nullify
  add_foreign_key "historical_pay_periods", "companies"
  add_foreign_key "historical_pay_periods", "historical_import_batches"
  add_foreign_key "historical_paycheck_adjustment_events", "companies"
  add_foreign_key "historical_paycheck_adjustment_events", "historical_paycheck_adjustments"
  add_foreign_key "historical_paycheck_adjustment_events", "historical_paycheck_adjustments", column: ["historical_paycheck_adjustment_id", "company_id"], primary_key: ["id", "company_id"], name: "fk_historical_adjustment_events_tenant"
  add_foreign_key "historical_paycheck_adjustment_events", "historical_ytd_bridges", column: ["historical_ytd_bridge_id", "company_id"], primary_key: ["id", "company_id"], name: "fk_historical_adjustment_events_bridge_tenant"
  add_foreign_key "historical_paycheck_adjustment_events", "users", column: "created_by_id", on_delete: :restrict
  add_foreign_key "historical_paycheck_adjustments", "companies"
  add_foreign_key "historical_paycheck_adjustments", "historical_paycheck_adjustments", column: ["reverses_adjustment_id", "company_id"], primary_key: ["id", "company_id"], name: "fk_historical_adjustments_reversal_tenant"
  add_foreign_key "historical_paycheck_adjustments", "historical_paychecks"
  add_foreign_key "historical_paycheck_adjustments", "historical_paychecks", column: ["historical_paycheck_id", "company_id"], primary_key: ["id", "company_id"], name: "fk_historical_adjustments_paycheck_tenant"
  add_foreign_key "historical_paycheck_adjustments", "users", column: "created_by_id", on_delete: :restrict
  add_foreign_key "historical_paycheck_fica_basis_proofs", "companies", on_delete: :restrict
  add_foreign_key "historical_paycheck_fica_basis_proofs", "historical_paychecks", on_delete: :restrict
  add_foreign_key "historical_paycheck_fica_basis_proofs", "users", column: "created_by_id", on_delete: :restrict
  add_foreign_key "historical_paychecks", "companies"
  add_foreign_key "historical_paychecks", "employees"
  add_foreign_key "historical_paychecks", "historical_import_batches"
  add_foreign_key "historical_paychecks", "historical_pay_periods"
  add_foreign_key "historical_paychecks", "historical_workers"
  add_foreign_key "historical_tax_wage_reports", "companies"
  add_foreign_key "historical_tax_wage_reports", "historical_import_batches"
  add_foreign_key "historical_tax_wage_reports", "historical_import_batches", column: ["historical_import_batch_id", "company_id"], primary_key: ["id", "company_id"], name: "fk_historical_tax_reports_batch_tenant"
  add_foreign_key "historical_tax_wage_reports", "historical_import_source_files"
  add_foreign_key "historical_workers", "companies"
  add_foreign_key "historical_workers", "employees"
  add_foreign_key "historical_workers", "historical_import_batches"
  add_foreign_key "historical_ytd_bridges", "companies"
  add_foreign_key "historical_ytd_bridges", "historical_client_bootstraps"
  add_foreign_key "historical_ytd_bridges", "historical_import_batches"
  add_foreign_key "historical_ytd_bridges", "historical_import_batches", column: ["historical_import_batch_id", "company_id"], primary_key: ["id", "company_id"], name: "fk_historical_ytd_bridges_batch_tenant"
  add_foreign_key "historical_ytd_bridges", "historical_ytd_bridges", column: ["supersedes_historical_ytd_bridge_id", "company_id"], primary_key: ["id", "company_id"], name: "fk_historical_ytd_bridges_supersedes_tenant"
  add_foreign_key "historical_ytd_bridges", "prior_provider_history_onboardings"
  add_foreign_key "historical_ytd_bridges", "prior_provider_history_onboardings", column: ["prior_provider_history_onboarding_id", "company_id"], primary_key: ["id", "company_id"], name: "fk_bridge_prior_provider_tenant"
  add_foreign_key "historical_ytd_bridges", "users", column: "applied_by_id", on_delete: :restrict
  add_foreign_key "historical_ytd_bridges", "users", column: "created_by_id", on_delete: :nullify
  add_foreign_key "invoice_artifacts", "invoices"
  add_foreign_key "invoice_artifacts", "organizations"
  add_foreign_key "invoice_artifacts", "users", column: "created_by_id"
  add_foreign_key "invoice_billing_profiles", "finance_books"
  add_foreign_key "invoice_billing_profiles", "finance_books", column: ["finance_book_id", "organization_id"], primary_key: ["id", "organization_id"], name: "fk_invoice_billing_profiles_book_organization"
  add_foreign_key "invoice_billing_profiles", "organizations"
  add_foreign_key "invoice_chat_messages", "invoice_chat_sessions", on_delete: :cascade
  add_foreign_key "invoice_chat_sessions", "companies"
  add_foreign_key "invoice_chat_sessions", "finance_books"
  add_foreign_key "invoice_chat_sessions", "finance_books", column: ["finance_book_id", "organization_id"], primary_key: ["id", "organization_id"], name: "fk_invoice_chat_sessions_book_organization"
  add_foreign_key "invoice_chat_sessions", "invoice_recipients"
  add_foreign_key "invoice_chat_sessions", "invoice_recipients", column: ["invoice_recipient_id", "finance_book_id"], primary_key: ["id", "finance_book_id"], name: "fk_invoice_chat_sessions_invoice_recipient_id_book_scope", deferrable: :deferred
  add_foreign_key "invoice_chat_sessions", "invoices"
  add_foreign_key "invoice_chat_sessions", "invoices", column: ["invoice_id", "finance_book_id"], primary_key: ["id", "finance_book_id"], name: "fk_invoice_chat_sessions_invoice_id_book_scope", deferrable: :deferred
  add_foreign_key "invoice_chat_sessions", "organizations"
  add_foreign_key "invoice_chat_sessions", "users", column: "created_by_id"
  add_foreign_key "invoice_chat_sessions", "users", column: "updated_by_id"
  add_foreign_key "invoice_credit_notes", "invoices"
  add_foreign_key "invoice_credit_notes", "organizations"
  add_foreign_key "invoice_credit_notes", "users", column: "issued_by_id"
  add_foreign_key "invoice_credit_notes", "users", column: "voided_by_id"
  add_foreign_key "invoice_deliveries", "invoice_artifacts"
  add_foreign_key "invoice_deliveries", "invoices"
  add_foreign_key "invoice_deliveries", "organizations"
  add_foreign_key "invoice_deliveries", "users", column: "recorded_by_id"
  add_foreign_key "invoice_events", "invoices"
  add_foreign_key "invoice_events", "organizations"
  add_foreign_key "invoice_events", "users", column: "actor_id"
  add_foreign_key "invoice_line_items", "invoices"
  add_foreign_key "invoice_number_sequences", "invoice_billing_profiles"
  add_foreign_key "invoice_payments", "invoices"
  add_foreign_key "invoice_payments", "organizations"
  add_foreign_key "invoice_payments", "users", column: "recorded_by_id"
  add_foreign_key "invoice_payments", "users", column: "reversed_by_id"
  add_foreign_key "invoice_recipients", "companies"
  add_foreign_key "invoice_recipients", "finance_books"
  add_foreign_key "invoice_recipients", "finance_books", column: ["finance_book_id", "organization_id"], primary_key: ["id", "organization_id"], name: "fk_invoice_recipients_book_organization"
  add_foreign_key "invoice_recipients", "organizations"
  add_foreign_key "invoice_recurrences", "finance_books"
  add_foreign_key "invoice_recurrences", "finance_books", column: ["finance_book_id", "organization_id"], primary_key: ["id", "organization_id"], name: "fk_invoice_recurrences_book_organization"
  add_foreign_key "invoice_recurrences", "invoices", column: "source_invoice_id"
  add_foreign_key "invoice_recurrences", "invoices", column: ["source_invoice_id", "finance_book_id"], primary_key: ["id", "finance_book_id"], name: "fk_invoice_recurrences_source_invoice_id_book_scope", deferrable: :deferred
  add_foreign_key "invoice_recurrences", "organizations"
  add_foreign_key "invoice_recurrences", "users", column: "created_by_id"
  add_foreign_key "invoice_send_schedules", "finance_books"
  add_foreign_key "invoice_send_schedules", "finance_books", column: ["finance_book_id", "organization_id"], primary_key: ["id", "organization_id"], name: "fk_invoice_send_schedules_book_organization"
  add_foreign_key "invoice_send_schedules", "invoices"
  add_foreign_key "invoice_send_schedules", "invoices", column: ["invoice_id", "finance_book_id"], primary_key: ["id", "finance_book_id"], name: "fk_invoice_send_schedules_invoice_id_book_scope", deferrable: :deferred
  add_foreign_key "invoice_send_schedules", "organizations"
  add_foreign_key "invoice_send_schedules", "users", column: "created_by_id"
  add_foreign_key "invoices", "companies"
  add_foreign_key "invoices", "finance_books"
  add_foreign_key "invoices", "finance_books", column: ["finance_book_id", "organization_id"], primary_key: ["id", "organization_id"], name: "fk_invoices_book_organization"
  add_foreign_key "invoices", "invoice_billing_profiles"
  add_foreign_key "invoices", "invoice_billing_profiles", column: ["invoice_billing_profile_id", "finance_book_id"], primary_key: ["id", "finance_book_id"], name: "fk_invoices_invoice_billing_profile_id_book_scope", deferrable: :deferred
  add_foreign_key "invoices", "invoice_recipients"
  add_foreign_key "invoices", "invoice_recipients", column: ["invoice_recipient_id", "finance_book_id"], primary_key: ["id", "finance_book_id"], name: "fk_invoices_invoice_recipient_id_book_scope", deferrable: :deferred
  add_foreign_key "invoices", "invoice_recurrences"
  add_foreign_key "invoices", "organizations"
  add_foreign_key "invoices", "users", column: "created_by_id"
  add_foreign_key "invoices", "users", column: "updated_by_id"
  add_foreign_key "legacy_tax_id_mappings", "organizations", on_delete: :restrict
  add_foreign_key "loan_transactions", "employee_loans"
  add_foreign_key "loan_transactions", "employee_loans", column: ["employee_loan_id", "company_id"], primary_key: ["id", "company_id"], name: "fk_loan_transactions_company_parent"
  add_foreign_key "loan_transactions", "loan_transactions", column: "reverses_transaction_id"
  add_foreign_key "loan_transactions", "pay_periods"
  add_foreign_key "loan_transactions", "payroll_items"
  add_foreign_key "loan_transactions", "users", column: "recorded_by_id", on_delete: :nullify
  add_foreign_key "new_hire_report_submission_items", "companies", on_delete: :restrict
  add_foreign_key "new_hire_report_submission_items", "employee_hr_tasks", column: ["employee_hr_task_id", "company_id"], primary_key: ["id", "company_id"], name: "fk_csed_item_task", on_delete: :restrict
  add_foreign_key "new_hire_report_submission_items", "employee_status_events", column: ["employment_event_id", "company_id"], primary_key: ["id", "company_id"], name: "fk_csed_item_employment_event", on_delete: :restrict
  add_foreign_key "new_hire_report_submission_items", "new_hire_report_submissions", column: ["new_hire_report_submission_id", "company_id"], primary_key: ["id", "company_id"], name: "fk_csed_item_submission", on_delete: :restrict
  add_foreign_key "new_hire_report_submissions", "companies", on_delete: :restrict
  add_foreign_key "new_hire_report_submissions", "users", column: "recorded_by_id", on_delete: :restrict
  add_foreign_key "non_employee_check_edits", "non_employee_checks", column: ["non_employee_check_id", "company_id"], primary_key: ["id", "company_id"], name: "fk_non_employee_check_edits_company_parent", on_delete: :cascade
  add_foreign_key "non_employee_check_edits", "non_employee_checks", on_delete: :cascade
  add_foreign_key "non_employee_check_edits", "users", column: "edited_by_id"
  add_foreign_key "non_employee_check_line_items", "non_employee_checks", column: ["non_employee_check_id", "company_id"], primary_key: ["id", "company_id"], name: "fk_non_employee_check_line_items_company_parent", on_delete: :cascade
  add_foreign_key "non_employee_check_line_items", "non_employee_checks", on_delete: :cascade
  add_foreign_key "non_employee_check_supersessions", "companies"
  add_foreign_key "non_employee_check_supersessions", "non_employee_checks"
  add_foreign_key "non_employee_check_supersessions", "payroll_items"
  add_foreign_key "non_employee_check_supersessions", "users"
  add_foreign_key "non_employee_checks", "companies"
  add_foreign_key "non_employee_checks", "employees", column: ["payee_employee_id", "company_id"], primary_key: ["id", "company_id"], name: "fk_ne_checks_payee_employee_same_company"
  add_foreign_key "non_employee_checks", "pay_periods"
  add_foreign_key "non_employee_checks", "users", column: "created_by_id"
  add_foreign_key "non_employee_checks", "users", column: "paid_by_id", on_delete: :restrict
  add_foreign_key "organization_compliance_clearances", "organizations", on_delete: :restrict
  add_foreign_key "organization_compliance_clearances", "users", column: "granted_by_id", on_delete: :restrict
  add_foreign_key "organization_compliance_clearances", "users", column: "revoked_by_id", on_delete: :restrict
  add_foreign_key "organization_config_defaults", "organizations", on_delete: :restrict
  add_foreign_key "organization_config_defaults", "users", column: "changed_by_id", on_delete: :nullify
  add_foreign_key "organization_entitlements", "organizations", on_delete: :restrict
  add_foreign_key "organization_entitlements", "users", column: "changed_by_id", on_delete: :nullify
  add_foreign_key "organization_fulfillment_step_defaults", "organizations", on_delete: :restrict
  add_foreign_key "organization_fulfillment_step_defaults", "users", column: "updated_by_id", on_delete: :nullify
  add_foreign_key "organization_module_switches", "organizations", on_delete: :restrict
  add_foreign_key "organization_module_switches", "users", column: "turned_off_by_id", on_delete: :nullify
  add_foreign_key "organization_module_switches", "users", column: "turned_on_by_id", on_delete: :nullify
  add_foreign_key "organizations", "companies", column: "primary_company_id"
  add_foreign_key "pay_component_tax_rules", "companies", on_delete: :restrict
  add_foreign_key "pay_component_tax_rules", "users", column: "approved_by_id", on_delete: :nullify
  add_foreign_key "pay_period_correction_events", "companies", on_delete: :restrict
  add_foreign_key "pay_period_correction_events", "pay_periods", column: "resulting_pay_period_id", on_delete: :nullify
  add_foreign_key "pay_period_correction_events", "pay_periods", on_delete: :restrict
  add_foreign_key "pay_period_correction_events", "users", column: "actor_id", on_delete: :nullify
  add_foreign_key "pay_period_custom_checklist_items", "companies", on_delete: :restrict
  add_foreign_key "pay_period_custom_checklist_items", "pay_periods", on_delete: :restrict
  add_foreign_key "pay_period_custom_checklist_items", "users", column: "assignee_id", on_delete: :nullify
  add_foreign_key "pay_period_custom_checklist_items", "users", column: "completed_by_id", on_delete: :nullify
  add_foreign_key "pay_period_excluded_employees", "employees"
  add_foreign_key "pay_period_excluded_employees", "pay_periods"
  add_foreign_key "pay_period_excluded_employees", "pay_periods", column: ["pay_period_id", "company_id"], primary_key: ["id", "company_id"], name: "fk_pay_period_excluded_employees_company_parent"
  add_foreign_key "pay_period_excluded_employees", "users", column: "excluded_by_id"
  add_foreign_key "pay_period_fulfillment_step_events", "client_documents", column: ["client_document_id", "company_id"], primary_key: ["id", "company_id"], name: "fk_pay_period_fulfillment_step_events_document_tenant", on_delete: :restrict
  add_foreign_key "pay_period_fulfillment_step_events", "companies", on_delete: :restrict
  add_foreign_key "pay_period_fulfillment_step_events", "pay_period_fulfillment_steps", column: ["pay_period_fulfillment_step_id", "company_id"], primary_key: ["id", "company_id"], name: "fk_pay_period_fulfillment_step_events_step_tenant", on_delete: :restrict
  add_foreign_key "pay_period_fulfillment_step_events", "users", column: "actor_id", on_delete: :restrict
  add_foreign_key "pay_period_fulfillment_steps", "client_documents", column: ["proof_document_id", "company_id"], primary_key: ["id", "company_id"], name: "fk_pay_period_fulfillment_steps_proof_document_tenant", on_delete: :restrict
  add_foreign_key "pay_period_fulfillment_steps", "companies", on_delete: :restrict
  add_foreign_key "pay_period_fulfillment_steps", "pay_periods", column: ["pay_period_id", "company_id"], primary_key: ["id", "company_id"], name: "fk_pay_period_fulfillment_steps_pay_period_tenant", on_delete: :restrict
  add_foreign_key "pay_period_fulfillment_steps", "users", column: "assigned_to_id", on_delete: :nullify
  add_foreign_key "pay_period_fulfillment_steps", "users", column: "completed_by_id", on_delete: :nullify
  add_foreign_key "pay_period_loan_schedule_decisions", "companies", on_delete: :restrict
  add_foreign_key "pay_period_loan_schedule_decisions", "pay_periods", column: ["pay_period_id", "company_id"], primary_key: ["id", "company_id"], name: "fk_loan_schedule_decisions_pay_period", on_delete: :restrict
  add_foreign_key "pay_period_loan_schedule_decisions", "users", column: "decided_by_id", name: "fk_loan_schedule_decisions_decided_by", on_delete: :restrict
  add_foreign_key "pay_period_loan_schedule_decisions", "users", column: "revoked_by_id", name: "fk_loan_schedule_decisions_revoked_by", on_delete: :restrict
  add_foreign_key "pay_period_verification_acknowledgements", "companies", on_delete: :restrict
  add_foreign_key "pay_period_verification_acknowledgements", "employee_verification_items", column: ["employee_verification_item_id", "company_id"], primary_key: ["id", "company_id"], name: "fk_pp_verification_acks_item", on_delete: :restrict
  add_foreign_key "pay_period_verification_acknowledgements", "employees", column: ["employee_id", "company_id"], primary_key: ["id", "company_id"], name: "fk_pp_verification_acks_employee", on_delete: :restrict
  add_foreign_key "pay_period_verification_acknowledgements", "pay_periods", column: ["pay_period_id", "company_id"], primary_key: ["id", "company_id"], name: "fk_pp_verification_acks_pay_period", on_delete: :restrict
  add_foreign_key "pay_period_verification_acknowledgements", "users", column: "acknowledged_by_id", on_delete: :restrict
  add_foreign_key "pay_period_worksheet_drafts", "companies", on_delete: :restrict
  add_foreign_key "pay_period_worksheet_drafts", "pay_periods", column: ["pay_period_id", "company_id"], primary_key: ["id", "company_id"], name: "fk_pay_period_worksheet_drafts_pay_period_tenant", on_delete: :cascade
  add_foreign_key "pay_period_worksheet_drafts", "users", column: "updated_by_id", on_delete: :nullify
  add_foreign_key "pay_periods", "companies"
  add_foreign_key "pay_periods", "company_pay_schedules"
  add_foreign_key "pay_periods", "company_workweeks"
  add_foreign_key "pay_periods", "historical_import_batches", column: "retired_to_historical_import_batch_id"
  add_foreign_key "pay_periods", "historical_import_batches", column: ["retired_to_historical_import_batch_id", "company_id"], primary_key: ["id", "company_id"], name: "fk_retired_history_tenant"
  add_foreign_key "pay_periods", "pay_periods", column: "corrects_pay_period_id"
  add_foreign_key "pay_periods", "pay_periods", column: "promotion_source_pay_period_id", on_delete: :restrict
  add_foreign_key "pay_periods", "pay_periods", column: "source_pay_period_id", on_delete: :nullify
  add_foreign_key "pay_periods", "pay_periods", column: "superseded_by_id", on_delete: :nullify
  add_foreign_key "pay_periods", "pay_periods", column: "test_workspace_source_pay_period_id", on_delete: :restrict
  add_foreign_key "pay_periods", "payroll_intake_sessions", column: "intake_stale_session_id", on_delete: :nullify
  add_foreign_key "pay_periods", "users", column: "promoted_payment_prepared_by_id"
  add_foreign_key "pay_periods", "users", column: "supplemental_withholding_method_set_by_id"
  add_foreign_key "pay_periods", "users", column: "voided_by_id", on_delete: :nullify
  add_foreign_key "payroll_bridge_overlap_decisions", "companies", on_delete: :restrict
  add_foreign_key "payroll_bridge_overlap_decisions", "historical_paychecks", column: ["historical_paycheck_id", "company_id", "employee_id", "historical_import_batch_id"], primary_key: ["id", "company_id", "employee_id", "historical_import_batch_id"], name: "fk_bridge_overlap_import_identity", on_delete: :restrict
  add_foreign_key "payroll_bridge_overlap_decisions", "historical_ytd_bridges", column: ["historical_ytd_bridge_id", "company_id", "historical_import_batch_id", "bridge_revision"], primary_key: ["id", "company_id", "historical_import_batch_id", "revision"], name: "fk_bridge_overlap_revision", on_delete: :restrict
  add_foreign_key "payroll_bridge_overlap_decisions", "payroll_bridge_overlap_decisions", column: ["supersedes_id", "company_id", "payroll_item_id", "historical_import_batch_id"], primary_key: ["id", "company_id", "payroll_item_id", "historical_import_batch_id"], name: "fk_bridge_overlap_supersedes", on_delete: :restrict
  add_foreign_key "payroll_bridge_overlap_decisions", "payroll_items", column: ["payroll_item_id", "company_id", "employee_id"], primary_key: ["id", "company_id", "employee_id"], name: "fk_bridge_overlap_native_identity", on_delete: :restrict
  add_foreign_key "payroll_bridge_overlap_decisions", "users", column: "recorded_by_id", on_delete: :restrict
  add_foreign_key "payroll_bridge_overlap_heads", "payroll_bridge_overlap_decisions", column: ["decision_id", "company_id", "payroll_item_id", "historical_paycheck_id"], primary_key: ["id", "company_id", "payroll_item_id", "historical_paycheck_id"], name: "fk_bridge_overlap_head_target", on_delete: :restrict
  add_foreign_key "payroll_bridge_overlap_heads", "payroll_bridge_overlap_decisions", column: ["decision_id", "company_id"], primary_key: ["id", "company_id"], name: "fk_bridge_overlap_head_decision", on_delete: :restrict
  add_foreign_key "payroll_entry_resolutions", "employees"
  add_foreign_key "payroll_entry_resolutions", "pay_periods"
  add_foreign_key "payroll_entry_resolutions", "pay_periods", column: ["pay_period_id", "company_id"], primary_key: ["id", "company_id"], name: "fk_payroll_entry_resolutions_company_parent"
  add_foreign_key "payroll_entry_resolutions", "payroll_standing_changes"
  add_foreign_key "payroll_field_definitions", "companies"
  add_foreign_key "payroll_field_definitions", "employees", column: "owner_employee_id"
  add_foreign_key "payroll_filing_events", "audit_logs", column: "download_audit_id"
  add_foreign_key "payroll_filing_events", "client_documents", column: "evidence_document_id", on_delete: :restrict
  add_foreign_key "payroll_filing_events", "client_documents", column: ["evidence_document_id", "company_id"], primary_key: ["id", "company_id"], name: "fk_payroll_filing_events_document_tenant"
  add_foreign_key "payroll_filing_events", "companies", on_delete: :restrict
  add_foreign_key "payroll_filing_events", "payroll_filing_records", column: ["payroll_filing_record_id", "company_id"], primary_key: ["id", "company_id"], name: "fk_payroll_filing_events_record_tenant"
  add_foreign_key "payroll_filing_events", "payroll_filing_records", on_delete: :restrict
  add_foreign_key "payroll_filing_events", "users", column: "recorded_by_id", on_delete: :restrict
  add_foreign_key "payroll_filing_records", "client_documents", column: ["external_original_document_id", "company_id"], primary_key: ["id", "company_id"], name: "fk_payroll_filing_records_external_original_doc_tenant", on_delete: :restrict
  add_foreign_key "payroll_filing_records", "companies", on_delete: :restrict
  add_foreign_key "payroll_filing_records", "payroll_filing_records", column: ["effective_baseline_filing_record_id", "company_id"], primary_key: ["id", "company_id"], name: "fk_payroll_filing_records_effective_baseline_tenant", on_delete: :restrict
  add_foreign_key "payroll_filing_records", "payroll_filing_records", column: ["supersedes_filing_record_id", "company_id"], primary_key: ["id", "company_id"], name: "fk_payroll_filing_records_supersedes_tenant", on_delete: :restrict
  add_foreign_key "payroll_filing_responsibilities", "companies"
  add_foreign_key "payroll_filing_responsibilities", "users", column: "reviewed_by_id", on_delete: :nullify
  add_foreign_key "payroll_go_live_reviews", "companies", column: "source_company_id", on_delete: :restrict
  add_foreign_key "payroll_go_live_reviews", "companies", on_delete: :restrict
  add_foreign_key "payroll_go_live_reviews", "historical_import_batches", on_delete: :restrict
  add_foreign_key "payroll_go_live_reviews", "users", column: "company_setup_reviewed_by_id", on_delete: :nullify
  add_foreign_key "payroll_go_live_reviews", "users", column: "created_by_id", on_delete: :nullify
  add_foreign_key "payroll_go_live_reviews", "users", column: "operations_signed_by_id", on_delete: :nullify
  add_foreign_key "payroll_go_live_reviews", "users", column: "setup_applied_by_id", on_delete: :nullify
  add_foreign_key "payroll_go_live_reviews", "users", column: "technical_signed_by_id", on_delete: :nullify
  add_foreign_key "payroll_history_review_items", "companies", on_delete: :restrict
  add_foreign_key "payroll_history_review_items", "employees", on_delete: :restrict
  add_foreign_key "payroll_history_review_items", "historical_import_batches", on_delete: :restrict
  add_foreign_key "payroll_history_review_items", "pay_periods", on_delete: :restrict
  add_foreign_key "payroll_history_review_items", "payroll_items", on_delete: :restrict
  add_foreign_key "payroll_history_review_items", "users", column: "resolved_by_id", on_delete: :restrict
  add_foreign_key "payroll_imports", "pay_periods"
  add_foreign_key "payroll_imports", "pay_periods", column: ["pay_period_id", "company_id"], primary_key: ["id", "company_id"], name: "fk_payroll_imports_company_parent"
  add_foreign_key "payroll_imports", "payroll_intake_sessions", on_delete: :restrict
  add_foreign_key "payroll_intake_documents", "payroll_intake_sessions"
  add_foreign_key "payroll_intake_documents", "payroll_intake_sessions", column: ["payroll_intake_session_id", "company_id"], primary_key: ["id", "company_id"], name: "fk_payroll_intake_documents_company_parent"
  add_foreign_key "payroll_intake_documents", "payroll_submission_documents"
  add_foreign_key "payroll_intake_rows", "employees"
  add_foreign_key "payroll_intake_rows", "pay_periods", column: "target_pay_period_id", on_delete: :restrict
  add_foreign_key "payroll_intake_rows", "payroll_intake_sessions"
  add_foreign_key "payroll_intake_rows", "payroll_intake_sessions", column: ["payroll_intake_session_id", "company_id"], primary_key: ["id", "company_id"], name: "fk_payroll_intake_rows_company_parent"
  add_foreign_key "payroll_intake_rows", "payroll_items", column: "applied_payroll_item_id", on_delete: :nullify
  add_foreign_key "payroll_intake_rows", "users", column: "dispositioned_by_id", on_delete: :nullify
  add_foreign_key "payroll_intake_sessions", "companies"
  add_foreign_key "payroll_intake_sessions", "pay_periods"
  add_foreign_key "payroll_intake_sessions", "payroll_intake_sessions", column: "supersedes_id", on_delete: :restrict
  add_foreign_key "payroll_intake_sessions", "users", column: "applied_by_id", on_delete: :nullify
  add_foreign_key "payroll_intake_sessions", "users", column: "created_by_id", on_delete: :nullify
  add_foreign_key "payroll_intake_sessions", "users", column: "reviewed_by_id", on_delete: :nullify
  add_foreign_key "payroll_intake_sessions", "users", column: "superseded_by_user_id", on_delete: :nullify
  add_foreign_key "payroll_item_deductions", "deduction_types"
  add_foreign_key "payroll_item_deductions", "employee_loans"
  add_foreign_key "payroll_item_deductions", "payroll_items"
  add_foreign_key "payroll_item_deductions", "payroll_items", column: ["payroll_item_id", "company_id"], primary_key: ["id", "company_id"], name: "fk_payroll_item_deductions_company_parent"
  add_foreign_key "payroll_item_earnings", "payroll_items"
  add_foreign_key "payroll_item_earnings", "payroll_items", column: ["payroll_item_id", "company_id"], primary_key: ["id", "company_id"], name: "fk_payroll_item_earnings_company_parent"
  add_foreign_key "payroll_item_fica_basis_proofs", "companies", on_delete: :restrict
  add_foreign_key "payroll_item_fica_basis_proofs", "payroll_items", on_delete: :restrict
  add_foreign_key "payroll_item_fica_basis_proofs", "users", column: "created_by_id", on_delete: :restrict
  add_foreign_key "payroll_item_field_entries", "payroll_field_definitions"
  add_foreign_key "payroll_item_field_entries", "payroll_items"
  add_foreign_key "payroll_item_field_entries", "payroll_items", column: ["payroll_item_id", "company_id"], primary_key: ["id", "company_id"], name: "fk_payroll_item_field_entries_company_parent"
  add_foreign_key "payroll_item_legacy_dispositions", "companies", on_delete: :restrict
  add_foreign_key "payroll_item_legacy_dispositions", "payroll_items", on_delete: :restrict
  add_foreign_key "payroll_item_legacy_dispositions", "users", column: "created_by_id", on_delete: :restrict
  add_foreign_key "payroll_item_loan_schedule_lines", "companies", on_delete: :restrict
  add_foreign_key "payroll_item_loan_schedule_lines", "company_module_switches", column: ["switch_activation_id", "company_id"], primary_key: ["id", "company_id"], name: "fk_loan_schedule_lines_activation", on_delete: :restrict
  add_foreign_key "payroll_item_loan_schedule_lines", "company_pay_schedules", column: ["company_pay_schedule_id", "company_id"], primary_key: ["id", "company_id"], name: "fk_loan_schedule_lines_pay_schedule", on_delete: :restrict
  add_foreign_key "payroll_item_loan_schedule_lines", "employee_loans", column: ["employee_loan_id", "company_id"], primary_key: ["id", "company_id"], name: "fk_loan_schedule_lines_loan", on_delete: :restrict
  add_foreign_key "payroll_item_loan_schedule_lines", "pay_period_loan_schedule_decisions", column: ["decision_id", "pay_period_id", "company_id"], primary_key: ["id", "pay_period_id", "company_id"], name: "fk_loan_schedule_lines_decision", on_delete: :restrict
  add_foreign_key "payroll_item_loan_schedule_lines", "pay_periods", column: ["pay_period_id", "company_id"], primary_key: ["id", "company_id"], name: "fk_loan_schedule_lines_pay_period", on_delete: :restrict
  add_foreign_key "payroll_item_loan_schedule_lines", "payroll_items", column: ["payroll_item_id", "company_id"], primary_key: ["id", "company_id"], name: "fk_loan_schedule_lines_payroll_item", on_delete: :restrict
  add_foreign_key "payroll_items", "annual_tax_configs", on_delete: :restrict
  add_foreign_key "payroll_items", "companies", on_delete: :restrict
  add_foreign_key "payroll_items", "employees"
  add_foreign_key "payroll_items", "pay_periods"
  add_foreign_key "payroll_items", "payroll_items", column: "correction_for_payroll_item_id"
  add_foreign_key "payroll_items", "payroll_items", column: "financial_correction_origin_item_id", on_delete: :restrict
  add_foreign_key "payroll_items", "users", column: "payroll_reversed_by_id"
  add_foreign_key "payroll_items", "users", column: "voided_by_user_id", on_delete: :nullify
  add_foreign_key "payroll_late_correction_deliveries", "companies", on_delete: :restrict
  add_foreign_key "payroll_late_correction_deliveries", "pay_periods", column: ["target_pay_period_id", "company_id"], primary_key: ["id", "company_id"], name: "fk_payroll_late_correction_deliveries_target_period", on_delete: :restrict
  add_foreign_key "payroll_late_correction_deliveries", "payroll_late_correction_dispositions", column: ["payroll_late_correction_disposition_id", "company_id", "pay_period_id"], primary_key: ["id", "company_id", "pay_period_id"], name: "fk_payroll_late_correction_deliveries_disposition", on_delete: :restrict
  add_foreign_key "payroll_late_correction_deliveries", "users", column: "linked_by_id", on_delete: :restrict
  add_foreign_key "payroll_late_correction_dispositions", "companies", on_delete: :restrict
  add_foreign_key "payroll_late_correction_dispositions", "pay_periods", column: ["target_pay_period_id", "company_id"], primary_key: ["id", "company_id"], name: "fk_payroll_late_corrections_target_period", on_delete: :restrict
  add_foreign_key "payroll_late_correction_dispositions", "payroll_source_seals", column: ["payroll_source_seal_id", "company_id", "pay_period_id"], primary_key: ["id", "company_id", "pay_period_id"], name: "fk_payroll_late_corrections_seal", on_delete: :restrict
  add_foreign_key "payroll_late_correction_dispositions", "users", column: "approved_by_id", on_delete: :restrict
  add_foreign_key "payroll_liability_check_allocations", "companies", on_delete: :restrict
  add_foreign_key "payroll_liability_check_allocations", "non_employee_checks", on_delete: :restrict
  add_foreign_key "payroll_liability_check_allocations", "payroll_liability_entries", on_delete: :restrict
  add_foreign_key "payroll_liability_entries", "companies", on_delete: :restrict
  add_foreign_key "payroll_liability_entries", "pay_component_tax_rules", on_delete: :restrict
  add_foreign_key "payroll_liability_entries", "payroll_items", on_delete: :restrict
  add_foreign_key "payroll_liability_entries", "payroll_liability_postings", on_delete: :restrict
  add_foreign_key "payroll_liability_obligation_due_dates", "companies", on_delete: :restrict
  add_foreign_key "payroll_liability_obligation_due_dates", "pay_periods", on_delete: :restrict
  add_foreign_key "payroll_liability_obligation_due_dates", "users", column: "updated_by_id", on_delete: :nullify
  add_foreign_key "payroll_liability_postings", "companies", on_delete: :restrict
  add_foreign_key "payroll_liability_postings", "pay_periods", on_delete: :restrict
  add_foreign_key "payroll_liability_postings", "payroll_liability_postings", column: "source_posting_id", on_delete: :restrict
  add_foreign_key "payroll_liability_postings", "users", column: "posted_by_id", on_delete: :nullify
  add_foreign_key "payroll_parallel_run_reviews", "companies", on_delete: :restrict
  add_foreign_key "payroll_parallel_run_reviews", "pay_periods", on_delete: :restrict
  add_foreign_key "payroll_parallel_run_reviews", "payroll_go_live_reviews", on_delete: :restrict
  add_foreign_key "payroll_parallel_run_reviews", "users", column: "recorded_by_id", on_delete: :nullify
  add_foreign_key "payroll_reminder_configs", "companies"
  add_foreign_key "payroll_reminder_logs", "companies"
  add_foreign_key "payroll_reminder_logs", "pay_periods"
  add_foreign_key "payroll_review_packages", "companies", on_delete: :restrict
  add_foreign_key "payroll_review_packages", "pay_periods", on_delete: :restrict
  add_foreign_key "payroll_review_packages", "users", column: "approval_recorded_by_id", on_delete: :nullify
  add_foreign_key "payroll_review_packages", "users", column: "approved_by_id", on_delete: :nullify
  add_foreign_key "payroll_review_packages", "users", column: "changes_requested_by_id"
  add_foreign_key "payroll_review_packages", "users", column: "generated_by_id", on_delete: :nullify
  add_foreign_key "payroll_run_receipts", "companies", on_delete: :restrict
  add_foreign_key "payroll_run_receipts", "pay_periods", column: ["pay_period_id", "company_id"], primary_key: ["id", "company_id"], name: "fk_payroll_run_receipts_pay_period_tenant", on_delete: :restrict
  add_foreign_key "payroll_source_seals", "companies", on_delete: :restrict
  add_foreign_key "payroll_source_seals", "pay_periods", column: ["pay_period_id", "company_id"], primary_key: ["id", "company_id"], name: "fk_payroll_source_seals_pay_period", on_delete: :restrict
  add_foreign_key "payroll_source_seals", "payroll_review_packages", column: ["payroll_review_package_id", "company_id", "pay_period_id"], primary_key: ["id", "company_id", "pay_period_id"], name: "fk_payroll_source_seals_review_package", on_delete: :restrict
  add_foreign_key "payroll_source_seals", "users", column: "sealed_by_id", on_delete: :restrict
  add_foreign_key "payroll_standing_changes", "companies"
  add_foreign_key "payroll_standing_changes", "employee_wage_rates", on_delete: :nullify
  add_foreign_key "payroll_standing_changes", "employees"
  add_foreign_key "payroll_submission_documents", "client_documents", column: ["client_document_id", "company_id"], primary_key: ["id", "company_id"], name: "fk_payroll_submission_documents_document_tenant"
  add_foreign_key "payroll_submission_documents", "companies"
  add_foreign_key "payroll_submission_documents", "payroll_submissions", column: ["payroll_submission_id", "company_id"], primary_key: ["id", "company_id"], name: "fk_payroll_submission_documents_submission_tenant"
  add_foreign_key "payroll_submission_drafts", "client_documents", column: ["direct_deposit_document_id", "company_id"], primary_key: ["id", "company_id"], name: "fk_payroll_submission_drafts_direct_deposit_tenant"
  add_foreign_key "payroll_submission_drafts", "client_documents", column: ["paycheck_document_id", "company_id"], primary_key: ["id", "company_id"], name: "fk_payroll_submission_drafts_paycheck_tenant"
  add_foreign_key "payroll_submission_drafts", "companies"
  add_foreign_key "payroll_submission_drafts", "payroll_submission_periods", column: ["payroll_submission_period_id", "company_id"], primary_key: ["id", "company_id"], name: "fk_payroll_submission_drafts_period_tenant"
  add_foreign_key "payroll_submission_drafts", "users", column: "created_by_id"
  add_foreign_key "payroll_submission_drafts", "users", column: "posted_by_id"
  add_foreign_key "payroll_submission_imports", "payroll_imports"
  add_foreign_key "payroll_submission_imports", "payroll_intake_documents", column: "staff_workbook_document_id"
  add_foreign_key "payroll_submission_imports", "payroll_submissions"
  add_foreign_key "payroll_submission_imports", "payroll_submissions", column: "current_submission_id"
  add_foreign_key "payroll_submission_imports", "payroll_submissions", column: ["payroll_submission_id", "company_id"], primary_key: ["id", "company_id"], name: "fk_payroll_submission_imports_company_parent"
  add_foreign_key "payroll_submission_imports", "users", column: "selected_by_id"
  add_foreign_key "payroll_submission_imports", "users", column: "staff_workbook_attached_by_id"
  add_foreign_key "payroll_submission_period_read_receipts", "payroll_submission_periods"
  add_foreign_key "payroll_submission_period_read_receipts", "users"
  add_foreign_key "payroll_submission_periods", "client_portal_threads", column: ["client_portal_thread_id", "company_id"], primary_key: ["id", "company_id"], name: "fk_payroll_submission_periods_thread_tenant"
  add_foreign_key "payroll_submission_periods", "companies"
  add_foreign_key "payroll_submission_periods", "company_pay_schedules"
  add_foreign_key "payroll_submission_periods", "pay_periods", column: ["pay_period_id", "company_id"], primary_key: ["id", "company_id"], name: "fk_payroll_submission_periods_pay_period_tenant"
  add_foreign_key "payroll_submission_periods", "users", column: "status_changed_by_id"
  add_foreign_key "payroll_submission_status_events", "companies"
  add_foreign_key "payroll_submission_status_events", "payroll_submission_drafts", column: ["payroll_submission_draft_id", "company_id"], primary_key: ["id", "company_id"], name: "fk_payroll_submission_status_events_draft_tenant"
  add_foreign_key "payroll_submission_status_events", "payroll_submission_periods", column: ["payroll_submission_period_id", "company_id"], primary_key: ["id", "company_id"], name: "fk_payroll_submission_status_events_period_tenant"
  add_foreign_key "payroll_submission_status_events", "payroll_submissions", column: ["payroll_submission_id", "company_id"], primary_key: ["id", "company_id"], name: "fk_payroll_submission_status_events_submission_tenant"
  add_foreign_key "payroll_submission_status_events", "users", column: "actor_id"
  add_foreign_key "payroll_submissions", "companies"
  add_foreign_key "payroll_submissions", "payroll_submission_periods", column: ["payroll_submission_period_id", "company_id"], primary_key: ["id", "company_id"], name: "fk_payroll_submissions_period_tenant"
  add_foreign_key "payroll_submissions", "users", column: "acknowledged_by_id"
  add_foreign_key "payroll_submissions", "users", column: "submitted_by_id"
  add_foreign_key "payroll_time_allocations", "companies"
  add_foreign_key "payroll_time_allocations", "daily_time_records"
  add_foreign_key "payroll_time_allocations", "employees"
  add_foreign_key "payroll_time_allocations", "payroll_items"
  add_foreign_key "policy_acknowledgments", "companies", on_delete: :restrict
  add_foreign_key "policy_acknowledgments", "company_module_switches", column: ["module_switch_id", "company_id"], primary_key: ["id", "company_id"], name: "fk_policy_acknowledgments_activation", on_delete: :restrict
  add_foreign_key "policy_acknowledgments", "company_policy_versions", column: ["company_policy_version_id", "company_id"], primary_key: ["id", "company_id"], name: "fk_policy_acknowledgments_version", on_delete: :restrict
  add_foreign_key "policy_acknowledgments", "employees", column: ["employee_id", "company_id"], primary_key: ["id", "company_id"], name: "fk_policy_acknowledgments_employee", on_delete: :restrict
  add_foreign_key "policy_acknowledgments", "users", column: "recorded_by_id", on_delete: :restrict
  add_foreign_key "portal_document_read_receipts", "client_documents"
  add_foreign_key "portal_document_read_receipts", "users"
  add_foreign_key "portal_file_requests", "client_portal_messages", column: ["last_response_message_id", "company_id"], primary_key: ["id", "company_id"], name: "fk_portal_file_requests_response_message_tenant"
  add_foreign_key "portal_file_requests", "client_portal_messages", column: ["request_message_id", "company_id"], primary_key: ["id", "company_id"], name: "fk_portal_file_requests_request_message_tenant"
  add_foreign_key "portal_file_requests", "client_portal_threads", column: ["client_portal_thread_id", "company_id"], primary_key: ["id", "company_id"], name: "fk_portal_file_requests_thread_tenant"
  add_foreign_key "portal_file_requests", "companies"
  add_foreign_key "portal_file_requests", "employees", column: ["employee_id", "company_id"], primary_key: ["id", "company_id"], name: "fk_portal_file_requests_employee_tenant"
  add_foreign_key "portal_file_requests", "payroll_submission_periods", column: ["payroll_submission_period_id", "company_id"], primary_key: ["id", "company_id"], name: "fk_portal_file_requests_period_tenant"
  add_foreign_key "portal_file_requests", "users", column: "requested_by_id"
  add_foreign_key "portal_file_requests", "users", column: "resolved_by_id"
  add_foreign_key "portal_file_requests", "users", column: "responded_by_id"
  add_foreign_key "portal_message_attachments", "client_documents", column: ["client_document_id", "company_id"], primary_key: ["id", "company_id"], name: "fk_portal_message_attachments_document_tenant"
  add_foreign_key "portal_message_attachments", "client_portal_messages", column: ["client_portal_message_id", "company_id"], primary_key: ["id", "company_id"], name: "fk_portal_message_attachments_message_tenant"
  add_foreign_key "portal_message_attachments", "companies"
  add_foreign_key "portal_notification_deliveries", "companies", on_delete: :cascade
  add_foreign_key "portal_notification_deliveries", "portal_notification_events", on_delete: :cascade
  add_foreign_key "portal_notification_deliveries", "users", on_delete: :cascade
  add_foreign_key "portal_notification_events", "companies", on_delete: :cascade
  add_foreign_key "portal_notification_events", "company_module_switches", column: ["module_switch_id", "company_id"], primary_key: ["id", "company_id"], name: "fk_portal_notification_events_module_switch", on_delete: :restrict
  add_foreign_key "portal_notification_events", "organizations", on_delete: :cascade
  add_foreign_key "portal_notification_events", "users", column: "actor_id", on_delete: :nullify
  add_foreign_key "portal_notification_preferences", "users", on_delete: :cascade
  add_foreign_key "portal_notification_recipients", "companies", on_delete: :cascade
  add_foreign_key "portal_notification_recipients", "users", column: "added_by_id", on_delete: :nullify
  add_foreign_key "portal_notification_recipients", "users", on_delete: :cascade
  add_foreign_key "portal_thread_read_receipts", "client_portal_threads"
  add_foreign_key "portal_thread_read_receipts", "users"
  add_foreign_key "practice_client_operation_assignments", "organizations", on_delete: :restrict
  add_foreign_key "practice_client_operation_assignments", "practice_operation_templates", column: ["practice_operation_template_id", "organization_id"], primary_key: ["id", "organization_id"], name: "fk_practice_client_op_assignments_template_tenant", on_delete: :restrict
  add_foreign_key "practice_client_operation_assignments", "tax_clients", column: ["tax_client_id", "organization_id"], primary_key: ["id", "organization_id"], name: "fk_practice_client_op_assignments_tax_client_tenant", on_delete: :restrict
  add_foreign_key "practice_client_operation_assignments", "users", column: ["created_by_id", "organization_id"], primary_key: ["id", "organization_id"], name: "fk_practice_client_op_assignments_created_by_tenant", on_delete: :restrict
  add_foreign_key "practice_daily_tasks", "organizations", on_delete: :restrict
  add_foreign_key "practice_daily_tasks", "practice_daily_tasks", column: ["copied_from_id", "organization_id"], primary_key: ["id", "organization_id"], name: "fk_practice_daily_tasks_copied_from_tenant", on_delete: :restrict
  add_foreign_key "practice_daily_tasks", "practice_service_types", column: ["practice_service_type_id", "organization_id"], primary_key: ["id", "organization_id"], name: "fk_practice_daily_tasks_practice_service_type_tenant", on_delete: :restrict
  add_foreign_key "practice_daily_tasks", "tax_clients", column: ["tax_client_id", "organization_id"], primary_key: ["id", "organization_id"], name: "fk_practice_daily_tasks_tax_client_tenant", on_delete: :restrict
  add_foreign_key "practice_daily_tasks", "tax_returns", column: ["tax_return_id", "organization_id"], primary_key: ["id", "organization_id"], name: "fk_practice_daily_tasks_tax_return_tenant", on_delete: :restrict
  add_foreign_key "practice_daily_tasks", "users", column: ["assigned_to_id", "organization_id"], primary_key: ["id", "organization_id"], name: "fk_practice_daily_tasks_assigned_to_tenant", on_delete: :restrict
  add_foreign_key "practice_daily_tasks", "users", column: ["completed_by_id", "organization_id"], primary_key: ["id", "organization_id"], name: "fk_practice_daily_tasks_completed_by_tenant", on_delete: :restrict
  add_foreign_key "practice_daily_tasks", "users", column: ["created_by_id", "organization_id"], primary_key: ["id", "organization_id"], name: "fk_practice_daily_tasks_created_by_tenant", on_delete: :restrict
  add_foreign_key "practice_operation_cycles", "organizations", on_delete: :restrict
  add_foreign_key "practice_operation_cycles", "practice_client_operation_assignments", column: ["practice_client_operation_assignment_id", "organization_id"], primary_key: ["id", "organization_id"], name: "fk_practice_op_cycles_assignment_tenant", on_delete: :restrict
  add_foreign_key "practice_operation_cycles", "practice_operation_templates", column: ["practice_operation_template_id", "organization_id"], primary_key: ["id", "organization_id"], name: "fk_practice_op_cycles_template_tenant", on_delete: :restrict
  add_foreign_key "practice_operation_cycles", "tax_clients", column: ["tax_client_id", "organization_id"], primary_key: ["id", "organization_id"], name: "fk_practice_op_cycles_tax_client_tenant", on_delete: :restrict
  add_foreign_key "practice_operation_cycles", "users", column: ["generated_by_id", "organization_id"], primary_key: ["id", "organization_id"], name: "fk_practice_op_cycles_generated_by_tenant", on_delete: :restrict
  add_foreign_key "practice_operation_tasks", "organizations", on_delete: :restrict
  add_foreign_key "practice_operation_tasks", "practice_operation_cycles", column: ["practice_operation_cycle_id", "organization_id"], primary_key: ["id", "organization_id"], name: "fk_practice_op_tasks_cycle_tenant", on_delete: :restrict
  add_foreign_key "practice_operation_tasks", "practice_operation_template_tasks", column: ["practice_operation_template_task_id", "organization_id"], primary_key: ["id", "organization_id"], name: "fk_practice_op_tasks_template_task_tenant", on_delete: :restrict
  add_foreign_key "practice_operation_tasks", "users", column: ["assigned_to_id", "organization_id"], primary_key: ["id", "organization_id"], name: "fk_practice_op_tasks_assigned_to_tenant", on_delete: :restrict
  add_foreign_key "practice_operation_tasks", "users", column: ["completed_by_id", "organization_id"], primary_key: ["id", "organization_id"], name: "fk_practice_op_tasks_completed_by_tenant", on_delete: :restrict
  add_foreign_key "practice_operation_template_tasks", "organizations", on_delete: :restrict
  add_foreign_key "practice_operation_template_tasks", "practice_operation_templates", column: ["practice_operation_template_id", "organization_id"], primary_key: ["id", "organization_id"], name: "fk_practice_op_template_tasks_template_tenant", on_delete: :restrict
  add_foreign_key "practice_operation_template_tasks", "users", column: ["default_assignee_id", "organization_id"], primary_key: ["id", "organization_id"], name: "fk_practice_op_template_tasks_default_assignee_tenant", on_delete: :restrict
  add_foreign_key "practice_operation_templates", "organizations", on_delete: :restrict
  add_foreign_key "practice_operation_templates", "users", column: ["created_by_id", "organization_id"], primary_key: ["id", "organization_id"], name: "fk_practice_op_templates_created_by_tenant", on_delete: :restrict
  add_foreign_key "practice_service_tasks", "organizations", on_delete: :restrict
  add_foreign_key "practice_service_tasks", "practice_service_types", column: ["practice_service_type_id", "organization_id"], primary_key: ["id", "organization_id"], name: "fk_practice_service_tasks_practice_service_type_tenant", on_delete: :restrict
  add_foreign_key "practice_service_types", "organizations", on_delete: :restrict
  add_foreign_key "printer_profiles", "organizations"
  add_foreign_key "printer_profiles", "printer_profiles", column: "source_profile_id", on_delete: :nullify
  add_foreign_key "printer_profiles", "users", column: "created_by_id", on_delete: :nullify
  add_foreign_key "printer_profiles", "users", column: "updated_by_id", on_delete: :nullify
  add_foreign_key "prior_provider_history_drafts", "companies"
  add_foreign_key "prior_provider_history_drafts", "users", column: "updated_by_id"
  add_foreign_key "prior_provider_history_onboardings", "companies"
  add_foreign_key "prior_provider_history_onboardings", "historical_import_batches"
  add_foreign_key "prior_provider_history_onboardings", "historical_import_batches", column: ["historical_import_batch_id", "company_id"], primary_key: ["id", "company_id"], name: "fk_prior_provider_batch_tenant"
  add_foreign_key "prior_provider_history_onboardings", "users", column: "activated_by_id"
  add_foreign_key "prior_provider_history_onboardings", "users", column: "created_by_id"
  add_foreign_key "prior_provider_history_onboardings", "users", column: "reversed_by_id"
  add_foreign_key "prior_provider_history_onboardings", "users", column: "takeover_quarter_confirmed_by_id"
  add_foreign_key "punch_entries", "timecards"
  add_foreign_key "punch_entries", "timecards", column: ["timecard_id", "company_id"], primary_key: ["id", "company_id"], name: "fk_punch_entries_company_parent"
  add_foreign_key "quarterly_compliance_packets", "companies"
  add_foreign_key "quarterly_compliance_packets", "users", column: "assigned_to_id"
  add_foreign_key "quarterly_compliance_packets", "users", column: "reviewed_by_id"
  add_foreign_key "quarterly_compliance_tasks", "quarterly_compliance_packets"
  add_foreign_key "quarterly_compliance_tasks", "users", column: "assigned_to_id"
  add_foreign_key "quarterly_compliance_tasks", "users", column: "reviewed_by_id"
  add_foreign_key "release_note_reads", "organizations", on_delete: :restrict
  add_foreign_key "release_note_reads", "release_notes", on_delete: :cascade
  add_foreign_key "release_note_reads", "users", on_delete: :cascade
  add_foreign_key "release_note_screenshot_cleanups", "organizations", on_delete: :restrict
  add_foreign_key "release_note_screenshots", "organizations", on_delete: :restrict
  add_foreign_key "release_note_screenshots", "release_notes", column: ["organization_id", "release_note_id"], primary_key: ["organization_id", "id"], name: "fk_release_note_screenshots_org_note", on_delete: :cascade
  add_foreign_key "release_note_screenshots", "users", column: "uploaded_by_id", on_delete: :nullify
  add_foreign_key "release_notes", "organizations", on_delete: :restrict
  add_foreign_key "release_notes", "users", column: "approved_by_id", on_delete: :restrict
  add_foreign_key "release_notes", "users", column: "created_by_id", on_delete: :nullify
  add_foreign_key "release_notes", "users", column: "published_by_id", on_delete: :nullify
  add_foreign_key "release_notes", "users", column: "updated_by_id", on_delete: :nullify
  add_foreign_key "remittance_settlement_applications", "companies", on_delete: :restrict
  add_foreign_key "remittance_settlement_applications", "non_employee_checks", column: ["non_employee_check_id", "company_id"], primary_key: ["id", "company_id"]
  add_foreign_key "remittance_settlement_applications", "remittance_settlements", column: ["settlement_id", "company_id"], primary_key: ["id", "company_id"]
  add_foreign_key "remittance_settlement_applications", "users", column: "released_by_id", on_delete: :restrict
  add_foreign_key "remittance_settlements", "companies", on_delete: :restrict
  add_foreign_key "remittance_settlements", "company_module_switches", column: ["module_switch_id", "company_id"], primary_key: ["id", "company_id"]
  add_foreign_key "remittance_settlements", "non_employee_checks", column: ["instrument_check_id", "company_id"], primary_key: ["id", "company_id"]
  add_foreign_key "remittance_settlements", "non_employee_checks", column: ["issued_reservation_id", "company_id"], primary_key: ["id", "company_id"]
  add_foreign_key "remittance_settlements", "remittance_settlements", column: ["superseded_by_id", "company_id"], primary_key: ["id", "company_id"]
  add_foreign_key "remittance_settlements", "users", column: "date_attested_by_id", on_delete: :restrict
  add_foreign_key "remittance_settlements", "users", column: "recorded_by_id", on_delete: :restrict
  add_foreign_key "remittance_settlements", "users", column: "verified_by_id", on_delete: :restrict
  add_foreign_key "solid_queue_blocked_executions", "solid_queue_jobs", column: "job_id", on_delete: :cascade
  add_foreign_key "solid_queue_claimed_executions", "solid_queue_jobs", column: "job_id", on_delete: :cascade
  add_foreign_key "solid_queue_failed_executions", "solid_queue_jobs", column: "job_id", on_delete: :cascade
  add_foreign_key "solid_queue_ready_executions", "solid_queue_jobs", column: "job_id", on_delete: :cascade
  add_foreign_key "solid_queue_recurring_executions", "solid_queue_jobs", column: "job_id", on_delete: :cascade
  add_foreign_key "solid_queue_scheduled_executions", "solid_queue_jobs", column: "job_id", on_delete: :cascade
  add_foreign_key "tax_audit_logs", "organizations", on_delete: :restrict
  add_foreign_key "tax_audit_logs", "users", column: "actor_user_id", on_delete: :restrict
  add_foreign_key "tax_brackets", "filing_status_configs"
  add_foreign_key "tax_client_account_links", "organizations", on_delete: :restrict
  add_foreign_key "tax_client_account_links", "tax_clients", column: ["tax_client_id", "organization_id"], primary_key: ["id", "organization_id"], name: "fk_tax_client_account_links_tax_client_tenant", on_delete: :restrict
  add_foreign_key "tax_client_account_links", "tax_return_consents", column: ["tax_return_consent_id", "tax_client_id", "organization_id"], primary_key: ["id", "tax_client_id", "organization_id"], name: "fk_tax_client_account_links_consent_client_tenant", on_delete: :restrict
  add_foreign_key "tax_client_account_links", "tax_return_documents", column: ["authority_document_id", "tax_client_id", "organization_id"], primary_key: ["id", "tax_client_id", "organization_id"], name: "fk_tax_client_account_links_authority_document_client_tenant", on_delete: :restrict
  add_foreign_key "tax_client_account_links", "users", column: "invited_by_id", name: "fk_tax_client_account_links_invited_by", on_delete: :restrict
  add_foreign_key "tax_client_account_links", "users", column: "revoked_by_id", name: "fk_tax_client_account_links_revoked_by", on_delete: :restrict
  add_foreign_key "tax_client_account_links", "users", name: "fk_tax_client_account_links_user", on_delete: :restrict
  add_foreign_key "tax_client_contacts", "organizations", on_delete: :restrict
  add_foreign_key "tax_client_contacts", "tax_clients", column: ["tax_client_id", "organization_id"], primary_key: ["id", "organization_id"], name: "fk_tax_client_contacts_tax_client_tenant", on_delete: :restrict
  add_foreign_key "tax_client_service_types", "organizations", on_delete: :restrict
  add_foreign_key "tax_client_service_types", "practice_service_types", column: ["practice_service_type_id", "organization_id"], primary_key: ["id", "organization_id"], name: "fk_tax_client_service_types_practice_service_type_tenant", on_delete: :restrict
  add_foreign_key "tax_client_service_types", "tax_clients", column: ["tax_client_id", "organization_id"], primary_key: ["id", "organization_id"], name: "fk_tax_client_service_types_tax_client_tenant", on_delete: :restrict
  add_foreign_key "tax_clients", "companies", column: ["linked_company_id", "organization_id"], primary_key: ["id", "organization_id"], name: "fk_tax_clients_linked_company_tenant", on_delete: :restrict
  add_foreign_key "tax_clients", "organizations", on_delete: :restrict
  add_foreign_key "tax_clients", "users", column: "archived_by_id", on_delete: :restrict
  add_foreign_key "tax_compliance_templates", "organizations", on_delete: :restrict
  add_foreign_key "tax_compliance_templates", "tax_compliance_templates", column: ["supersedes_id", "organization_id"], primary_key: ["id", "organization_id"], name: "fk_tax_compliance_templates_supersedes_tenant", on_delete: :restrict
  add_foreign_key "tax_compliance_templates", "users", column: "created_by_id", name: "fk_tax_compliance_templates_created_by", on_delete: :restrict
  add_foreign_key "tax_compliance_templates", "users", column: "published_by_id", name: "fk_tax_compliance_templates_published_by", on_delete: :restrict
  add_foreign_key "tax_config_audit_logs", "annual_tax_configs"
  add_foreign_key "tax_dependents", "organizations", on_delete: :restrict
  add_foreign_key "tax_dependents", "tax_clients", column: ["tax_client_id", "organization_id"], primary_key: ["id", "organization_id"], name: "fk_tax_dependents_tax_client_tenant", on_delete: :restrict
  add_foreign_key "tax_intake_submissions", "organizations", on_delete: :restrict
  add_foreign_key "tax_intake_submissions", "tax_clients", column: ["matched_tax_client_id", "organization_id"], primary_key: ["id", "organization_id"], name: "fk_tax_intake_submissions_matched_tax_client_tenant", on_delete: :restrict
  add_foreign_key "tax_intake_submissions", "tax_clients", column: ["tax_client_id", "organization_id"], primary_key: ["id", "organization_id"], name: "fk_tax_intake_submissions_tax_client_tenant", on_delete: :restrict
  add_foreign_key "tax_intake_submissions", "tax_returns", column: ["tax_return_id", "tax_client_id", "organization_id"], primary_key: ["id", "tax_client_id", "organization_id"], name: "fk_tax_intake_submissions_tax_return_client_tenant", on_delete: :restrict
  add_foreign_key "tax_intake_submissions", "users", column: "reviewed_by_id", name: "fk_tax_intake_submissions_reviewed_by", on_delete: :restrict
  add_foreign_key "tax_practice_notifications", "organizations", on_delete: :restrict
  add_foreign_key "tax_practice_notifications", "tax_clients", column: ["tax_client_id", "organization_id"], primary_key: ["id", "organization_id"], name: "fk_tax_practice_notifications_tax_client_tenant", on_delete: :restrict
  add_foreign_key "tax_practice_notifications", "tax_returns", column: ["tax_return_id", "tax_client_id", "organization_id"], primary_key: ["id", "tax_client_id", "organization_id"], name: "fk_tax_practice_notifications_tax_return_client", on_delete: :restrict
  add_foreign_key "tax_practice_notifications", "tax_transmittals", column: ["tax_transmittal_id", "tax_client_id", "organization_id"], primary_key: ["id", "tax_client_id", "organization_id"], name: "fk_tax_practice_notifications_tax_transmittal_client", on_delete: :restrict
  add_foreign_key "tax_practice_notifications", "users", column: ["created_by_id", "organization_id"], primary_key: ["id", "organization_id"], name: "fk_tax_practice_notifications_created_by_tenant", on_delete: :restrict
  add_foreign_key "tax_practice_settings", "organizations", on_delete: :restrict
  add_foreign_key "tax_return_consents", "organizations", on_delete: :restrict
  add_foreign_key "tax_return_consents", "tax_clients", column: ["tax_client_id", "organization_id"], primary_key: ["id", "organization_id"], name: "fk_tax_return_consents_tax_client_tenant", on_delete: :restrict
  add_foreign_key "tax_return_consents", "tax_return_documents", column: ["signature_evidence_document_id", "tax_client_id", "organization_id"], primary_key: ["id", "tax_client_id", "organization_id"], name: "fk_tax_return_consents_evidence_document_client_tenant", on_delete: :restrict
  add_foreign_key "tax_return_consents", "tax_returns", column: ["tax_return_id", "organization_id"], primary_key: ["id", "organization_id"], name: "fk_tax_return_consents_tax_return_tenant", on_delete: :restrict
  add_foreign_key "tax_return_consents", "tax_returns", column: ["tax_return_id", "tax_client_id", "organization_id"], primary_key: ["id", "tax_client_id", "organization_id"], name: "fk_tax_return_consents_tax_return_client_tenant", on_delete: :restrict
  add_foreign_key "tax_return_consents", "users", column: "created_by_id", name: "fk_tax_return_consents_created_by", on_delete: :restrict
  add_foreign_key "tax_return_consents", "users", column: "revoked_by_id", name: "fk_tax_return_consents_revoked_by", on_delete: :restrict
  add_foreign_key "tax_return_consents", "users", column: "signer_user_id", name: "fk_tax_return_consents_signer_user", on_delete: :restrict
  add_foreign_key "tax_return_documents", "organizations", on_delete: :restrict
  add_foreign_key "tax_return_documents", "tax_clients", column: ["tax_client_id", "organization_id"], primary_key: ["id", "organization_id"], name: "fk_tax_return_documents_tax_client_tenant", on_delete: :restrict
  add_foreign_key "tax_return_documents", "tax_intake_submissions", column: ["tax_intake_submission_id", "organization_id"], primary_key: ["id", "organization_id"], name: "fk_tax_return_documents_intake_submission_tenant", on_delete: :restrict
  add_foreign_key "tax_return_documents", "tax_returns", column: ["tax_return_id", "organization_id"], primary_key: ["id", "organization_id"], name: "fk_tax_return_documents_tax_return_tenant", on_delete: :restrict
  add_foreign_key "tax_return_documents", "tax_returns", column: ["tax_return_id", "tax_client_id", "organization_id"], primary_key: ["id", "tax_client_id", "organization_id"], name: "fk_tax_return_documents_tax_return_client_tenant", on_delete: :restrict
  add_foreign_key "tax_return_documents", "users", column: ["deleted_by_id", "organization_id"], primary_key: ["id", "organization_id"], name: "fk_tax_return_documents_deleted_by_tenant", on_delete: :restrict
  add_foreign_key "tax_return_documents", "users", column: ["uploaded_by_id", "organization_id"], primary_key: ["id", "organization_id"], name: "fk_tax_return_documents_uploaded_by_tenant", on_delete: :restrict
  add_foreign_key "tax_return_income_sources", "organizations", on_delete: :restrict
  add_foreign_key "tax_return_income_sources", "tax_returns", column: ["tax_return_id", "organization_id"], primary_key: ["id", "organization_id"], name: "fk_tax_return_income_sources_tax_return_tenant", on_delete: :restrict
  add_foreign_key "tax_return_workflow_events", "organizations", on_delete: :restrict
  add_foreign_key "tax_return_workflow_events", "tax_returns", column: ["tax_return_id", "organization_id"], primary_key: ["id", "organization_id"], name: "fk_tax_return_workflow_events_tax_return_tenant", on_delete: :restrict
  add_foreign_key "tax_return_workflow_events", "users", column: "actor_user_id", on_delete: :restrict
  add_foreign_key "tax_returns", "invoices", column: ["linked_invoice_id", "organization_id"], primary_key: ["id", "organization_id"], name: "fk_tax_returns_linked_invoice_tenant", on_delete: :restrict
  add_foreign_key "tax_returns", "organizations", on_delete: :restrict
  add_foreign_key "tax_returns", "tax_clients", column: ["tax_client_id", "organization_id"], primary_key: ["id", "organization_id"], name: "fk_tax_returns_tax_client_tenant", on_delete: :restrict
  add_foreign_key "tax_returns", "tax_returns", column: ["related_tax_return_id", "organization_id"], primary_key: ["id", "organization_id"], name: "fk_tax_returns_related_tax_return_tenant", on_delete: :restrict
  add_foreign_key "tax_returns", "tax_workflow_stages", column: ["tax_workflow_stage_id", "organization_id"], primary_key: ["id", "organization_id"], name: "fk_tax_returns_tax_workflow_stage_tenant", on_delete: :restrict
  add_foreign_key "tax_returns", "users", column: ["assigned_to_id", "organization_id"], primary_key: ["id", "organization_id"], name: "fk_tax_returns_assigned_to_tenant", on_delete: :restrict
  add_foreign_key "tax_returns", "users", column: ["reviewed_by_id", "organization_id"], primary_key: ["id", "organization_id"], name: "fk_tax_returns_reviewed_by_tenant", on_delete: :restrict
  add_foreign_key "tax_staff_access_grants", "organizations", on_delete: :restrict
  add_foreign_key "tax_staff_access_grants", "users", column: "granted_by_id", on_delete: :nullify
  add_foreign_key "tax_staff_access_grants", "users", column: "revoked_by_id", on_delete: :nullify
  add_foreign_key "tax_staff_access_grants", "users", column: ["user_id", "organization_id"], primary_key: ["id", "organization_id"], name: "fk_tax_staff_access_grants_user_organization", on_delete: :restrict
  add_foreign_key "tax_staff_access_grants", "users", on_delete: :restrict
  add_foreign_key "tax_transmittals", "organizations", on_delete: :restrict
  add_foreign_key "tax_transmittals", "tax_clients", column: ["tax_client_id", "organization_id"], primary_key: ["id", "organization_id"], name: "fk_tax_transmittals_tax_client_tenant", on_delete: :restrict
  add_foreign_key "tax_transmittals", "tax_returns", column: ["tax_return_id", "tax_client_id", "organization_id"], primary_key: ["id", "tax_client_id", "organization_id"], name: "fk_tax_transmittals_tax_return_client", on_delete: :restrict
  add_foreign_key "tax_transmittals", "users", column: ["created_by_id", "organization_id"], primary_key: ["id", "organization_id"], name: "fk_tax_transmittals_created_by_tenant", on_delete: :restrict
  add_foreign_key "tax_workflow_stages", "organizations", on_delete: :restrict
  add_foreign_key "tenant_domains", "organizations", on_delete: :restrict
  add_foreign_key "tenant_domains", "tenant_sites", column: ["tenant_site_id", "organization_id", "company_scope_id"], primary_key: ["id", "organization_id", "company_scope_id"], name: "fk_tenant_domains_site_scope", on_delete: :restrict
  add_foreign_key "tenant_site_pages", "organizations", on_delete: :restrict
  add_foreign_key "tenant_site_pages", "tenant_sites", column: ["tenant_site_id", "organization_id", "company_scope_id"], primary_key: ["id", "organization_id", "company_scope_id"], name: "fk_tenant_site_pages_site_scope", on_delete: :restrict
  add_foreign_key "tenant_site_releases", "organizations", on_delete: :restrict
  add_foreign_key "tenant_site_releases", "tenant_sites", column: ["tenant_site_id", "organization_id", "company_scope_id"], primary_key: ["id", "organization_id", "company_scope_id"], name: "fk_tenant_site_releases_site_scope", on_delete: :restrict
  add_foreign_key "tenant_site_releases", "users", column: "published_by_id", on_delete: :restrict
  add_foreign_key "tenant_sites", "companies", column: ["company_id", "organization_id"], primary_key: ["id", "organization_id"], name: "fk_tenant_sites_company_org", on_delete: :restrict
  add_foreign_key "tenant_sites", "organizations", on_delete: :restrict
  add_foreign_key "tenant_sites", "tenant_site_releases", column: ["published_release_id", "id", "organization_id", "company_scope_id"], primary_key: ["id", "tenant_site_id", "organization_id", "company_scope_id"], name: "fk_tenant_sites_published_release", on_delete: :restrict
  add_foreign_key "time_tracking_category_mappings", "companies"
  add_foreign_key "time_tracking_category_mappings", "time_tracking_sources"
  add_foreign_key "time_tracking_category_mappings", "users", column: "reviewed_by_id"
  add_foreign_key "time_tracking_classification_reconciliations", "companies"
  add_foreign_key "time_tracking_classification_reconciliations", "employees"
  add_foreign_key "time_tracking_classification_reconciliations", "pay_periods"
  add_foreign_key "time_tracking_classification_reconciliations", "payroll_items"
  add_foreign_key "time_tracking_classification_reconciliations", "time_tracking_sources"
  add_foreign_key "time_tracking_classification_reconciliations", "users", column: "created_by_id"
  add_foreign_key "time_tracking_correction_dispositions", "companies"
  add_foreign_key "time_tracking_correction_dispositions", "payroll_items", column: "corrective_payroll_item_id"
  add_foreign_key "time_tracking_correction_dispositions", "time_tracking_entry_allocations", column: "original_allocation_id"
  add_foreign_key "time_tracking_correction_dispositions", "time_tracking_imports"
  add_foreign_key "time_tracking_correction_dispositions", "time_tracking_sources"
  add_foreign_key "time_tracking_correction_dispositions", "users", column: "created_by_id"
  add_foreign_key "time_tracking_correction_receipts", "time_tracking_correction_dispositions"
  add_foreign_key "time_tracking_delegations", "companies", on_delete: :cascade
  add_foreign_key "time_tracking_delegations", "time_tracking_sources", column: ["time_tracking_source_id", "company_id"], primary_key: ["id", "company_id"], name: "fk_time_tracking_delegations_source_tenant", on_delete: :cascade
  add_foreign_key "time_tracking_delegations", "time_tracking_sources", on_delete: :cascade
  add_foreign_key "time_tracking_delegations", "users", on_delete: :cascade
  add_foreign_key "time_tracking_earning_choices", "employee_wage_rates"
  add_foreign_key "time_tracking_earning_choices", "employees"
  add_foreign_key "time_tracking_earning_choices", "employees", column: ["employee_id", "company_id"], primary_key: ["id", "company_id"], name: "fk_time_tracking_earning_choices_company_parent"
  add_foreign_key "time_tracking_earning_choices", "time_tracking_sources"
  add_foreign_key "time_tracking_earning_choices", "users", column: "reviewed_by_id"
  add_foreign_key "time_tracking_employee_mappings", "companies"
  add_foreign_key "time_tracking_employee_mappings", "employees"
  add_foreign_key "time_tracking_employee_mappings", "time_tracking_sources"
  add_foreign_key "time_tracking_entry_allocations", "companies"
  add_foreign_key "time_tracking_entry_allocations", "employees"
  add_foreign_key "time_tracking_entry_allocations", "pay_periods"
  add_foreign_key "time_tracking_entry_allocations", "payroll_items"
  add_foreign_key "time_tracking_entry_allocations", "time_tracking_imports"
  add_foreign_key "time_tracking_entry_allocations", "time_tracking_sources"
  add_foreign_key "time_tracking_financial_correction_links", "payroll_items", column: "predecessor_payroll_item_id", on_delete: :restrict
  add_foreign_key "time_tracking_financial_correction_links", "payroll_items", column: ["payroll_item_id", "company_id"], primary_key: ["id", "company_id"], name: "fk_time_tracking_financial_correction_links_company_parent", on_delete: :restrict
  add_foreign_key "time_tracking_financial_correction_links", "payroll_items", on_delete: :restrict
  add_foreign_key "time_tracking_financial_correction_links", "time_tracking_entry_allocations", column: "original_allocation_id", on_delete: :restrict
  add_foreign_key "time_tracking_imports", "pay_periods"
  add_foreign_key "time_tracking_imports", "pay_periods", column: ["pay_period_id", "company_id"], primary_key: ["id", "company_id"], name: "fk_time_tracking_imports_company_parent"
  add_foreign_key "time_tracking_imports", "time_tracking_sources"
  add_foreign_key "time_tracking_imports", "users", column: "applied_by_id"
  add_foreign_key "time_tracking_imports", "users", column: "reconciled_by_id"
  add_foreign_key "time_tracking_late_hours_runs", "companies"
  add_foreign_key "time_tracking_late_hours_runs", "pay_periods", column: "adjustment_pay_period_id"
  add_foreign_key "time_tracking_late_hours_runs", "pay_periods", column: "origin_pay_period_id"
  add_foreign_key "time_tracking_late_hours_runs", "time_tracking_sources"
  add_foreign_key "time_tracking_late_hours_runs", "users", column: "created_by_id"
  add_foreign_key "time_tracking_late_hours_runs", "users", column: "resolved_by_id"
  add_foreign_key "time_tracking_legacy_identity_bindings", "companies"
  add_foreign_key "time_tracking_legacy_identity_bindings", "employees"
  add_foreign_key "time_tracking_legacy_identity_bindings", "time_tracking_employee_mappings"
  add_foreign_key "time_tracking_legacy_identity_bindings", "time_tracking_entry_allocations"
  add_foreign_key "time_tracking_legacy_identity_bindings", "time_tracking_sources"
  add_foreign_key "time_tracking_legacy_identity_bindings", "users", column: "approved_by_id"
  add_foreign_key "time_tracking_lock_rollout_selections", "time_tracking_sources"
  add_foreign_key "time_tracking_manual_allocations", "companies"
  add_foreign_key "time_tracking_manual_allocations", "employees"
  add_foreign_key "time_tracking_manual_allocations", "pay_periods"
  add_foreign_key "time_tracking_manual_allocations", "payroll_items"
  add_foreign_key "time_tracking_manual_allocations", "time_tracking_classification_reconciliations", column: "classification_reconciliation_id"
  add_foreign_key "time_tracking_manual_allocations", "time_tracking_sources"
  add_foreign_key "time_tracking_manual_allocations", "users", column: "created_by_id"
  add_foreign_key "time_tracking_sources", "companies"
  add_foreign_key "timecards", "companies"
  add_foreign_key "timecards", "employees", column: "applied_employee_id"
  add_foreign_key "timecards", "pay_periods"
  add_foreign_key "timecards", "payroll_items", column: "applied_payroll_item_id"
  add_foreign_key "timekeeping_breaks", "companies", on_delete: :restrict
  add_foreign_key "timekeeping_breaks", "company_module_switches", column: ["module_switch_id", "company_id"], primary_key: ["id", "company_id"], name: "fk_timekeeping_breaks_module_switch", on_delete: :restrict
  add_foreign_key "timekeeping_breaks", "employee_account_links", column: ["employee_account_link_id", "employee_id", "company_id", "actor_user_id"], primary_key: ["id", "employee_id", "company_id", "user_id"], name: "fk_timekeeping_breaks_employee_account_link", on_delete: :restrict
  add_foreign_key "timekeeping_breaks", "timekeeping_clock_subjects", column: ["clock_subject_id", "company_id", "employee_id"], primary_key: ["id", "company_id", "employee_id"], name: "fk_timekeeping_breaks_subject_employee", on_delete: :restrict
  add_foreign_key "timekeeping_breaks", "timekeeping_clock_subjects", column: ["clock_subject_id", "company_id"], primary_key: ["id", "company_id"], name: "fk_timekeeping_breaks_subject", on_delete: :restrict
  add_foreign_key "timekeeping_breaks", "timekeeping_kiosk_devices", column: ["kiosk_device_id", "company_id"], primary_key: ["id", "company_id"], name: "fk_timekeeping_breaks_kiosk_device", on_delete: :restrict
  add_foreign_key "timekeeping_breaks", "timekeeping_kiosk_sessions", column: ["kiosk_session_id", "company_id", "kiosk_device_id", "clock_subject_id"], primary_key: ["id", "company_id", "kiosk_device_id", "clock_subject_id"], name: "fk_timekeeping_breaks_kiosk_session", on_delete: :restrict
  add_foreign_key "timekeeping_breaks", "timekeeping_shifts", column: ["shift_id", "company_id", "clock_subject_id"], primary_key: ["id", "company_id", "clock_subject_id"], name: "fk_timekeeping_breaks_shift", on_delete: :restrict
  add_foreign_key "timekeeping_breaks", "users", column: "actor_user_id", on_delete: :restrict
  add_foreign_key "timekeeping_clock_actions", "companies", on_delete: :restrict
  add_foreign_key "timekeeping_clock_actions", "employee_account_links", column: ["employee_account_link_id", "employee_id", "company_id", "actor_user_id"], primary_key: ["id", "employee_id", "company_id", "user_id"], name: "fk_timekeeping_clock_actions_employee_account_link", on_delete: :restrict
  add_foreign_key "timekeeping_clock_actions", "timekeeping_clock_subjects", column: ["clock_subject_id", "company_id", "employee_id"], primary_key: ["id", "company_id", "employee_id"], name: "fk_timekeeping_clock_actions_subject_employee", on_delete: :restrict
  add_foreign_key "timekeeping_clock_actions", "timekeeping_clock_subjects", column: ["clock_subject_id", "company_id"], primary_key: ["id", "company_id"], name: "fk_timekeeping_clock_actions_subject", on_delete: :restrict
  add_foreign_key "timekeeping_clock_actions", "timekeeping_kiosk_devices", column: ["kiosk_device_id", "company_id"], primary_key: ["id", "company_id"], name: "fk_timekeeping_clock_actions_kiosk_device", on_delete: :restrict
  add_foreign_key "timekeeping_clock_actions", "timekeeping_kiosk_sessions", column: ["kiosk_session_id", "company_id", "kiosk_device_id", "clock_subject_id"], primary_key: ["id", "company_id", "kiosk_device_id", "clock_subject_id"], name: "fk_timekeeping_clock_actions_kiosk_session", on_delete: :restrict
  add_foreign_key "timekeeping_clock_actions", "timekeeping_punches", column: ["punch_id", "company_id", "clock_subject_id", "shift_id", "action_type", "capture_channel", "action_key", "actor_user_id"], primary_key: ["id", "company_id", "clock_subject_id", "shift_id", "punch_type", "capture_channel", "client_action_key", "actor_user_id"], name: "fk_timekeeping_clock_actions_punch", on_delete: :restrict
  add_foreign_key "timekeeping_clock_actions", "timekeeping_punches", column: ["punch_id", "company_id", "clock_subject_id", "shift_id", "action_type", "capture_channel", "action_key"], primary_key: ["id", "company_id", "clock_subject_id", "shift_id", "punch_type", "capture_channel", "client_action_key"], name: "fk_timekeeping_clock_actions_punch_identity", on_delete: :restrict
  add_foreign_key "timekeeping_clock_actions", "timekeeping_punches", column: ["punch_id", "company_id", "employee_account_link_id"], primary_key: ["id", "company_id", "employee_account_link_id"], name: "fk_timekeeping_clock_actions_punch_link", on_delete: :restrict
  add_foreign_key "timekeeping_clock_actions", "timekeeping_punches", column: ["punch_id", "company_id", "kiosk_device_id", "kiosk_session_id"], primary_key: ["id", "company_id", "kiosk_device_id", "kiosk_session_id"], name: "fk_timekeeping_clock_actions_punch_kiosk", on_delete: :restrict
  add_foreign_key "timekeeping_clock_actions", "timekeeping_shifts", column: ["shift_id", "company_id", "clock_subject_id"], primary_key: ["id", "company_id", "clock_subject_id"], name: "fk_timekeeping_clock_actions_shift", on_delete: :restrict
  add_foreign_key "timekeeping_clock_actions", "users", column: "actor_user_id", on_delete: :restrict
  add_foreign_key "timekeeping_clock_subjects", "companies", on_delete: :restrict
  add_foreign_key "timekeeping_clock_subjects", "employees", column: ["employee_id", "company_id"], primary_key: ["id", "company_id"], name: "fk_timekeeping_clock_subjects_employee", on_delete: :restrict
  add_foreign_key "timekeeping_history_entry_revisions", "companies", on_delete: :restrict
  add_foreign_key "timekeeping_history_entry_revisions", "timekeeping_history_imports", column: ["import_id", "company_id"], primary_key: ["id", "company_id"], name: "fk_tk_history_entry_revisions_import", on_delete: :restrict
  add_foreign_key "timekeeping_history_exports", "companies", on_delete: :restrict
  add_foreign_key "timekeeping_history_exports", "timekeeping_history_imports", column: ["import_id", "company_id"], primary_key: ["id", "company_id"], name: "fk_tk_history_exports_import", on_delete: :restrict
  add_foreign_key "timekeeping_history_imports", "companies", on_delete: :restrict
  add_foreign_key "timekeeping_history_imports", "users", column: "started_by_user_id", on_delete: :restrict
  add_foreign_key "timekeeping_history_imports", "users", column: "stopped_by_user_id", on_delete: :restrict
  add_foreign_key "timekeeping_history_practice_references", "companies", on_delete: :restrict
  add_foreign_key "timekeeping_history_practice_references", "timekeeping_history_imports", column: ["import_id", "company_id"], primary_key: ["id", "company_id"], name: "fk_tk_history_practice_references_import", on_delete: :restrict
  add_foreign_key "timekeeping_history_reconciliation_items", "companies", on_delete: :restrict
  add_foreign_key "timekeeping_history_reconciliation_items", "timekeeping_history_imports", column: ["first_import_id", "company_id"], primary_key: ["id", "company_id"], name: "fk_tk_history_items_first_import", on_delete: :restrict
  add_foreign_key "timekeeping_history_reconciliation_items", "timekeeping_history_imports", column: ["last_import_id", "company_id"], primary_key: ["id", "company_id"], name: "fk_tk_history_items_last_import", on_delete: :restrict
  add_foreign_key "timekeeping_history_reconciliation_items", "users", column: "disposed_by_user_id", on_delete: :restrict
  add_foreign_key "timekeeping_hours_report_exports", "companies", on_delete: :restrict
  add_foreign_key "timekeeping_hours_report_exports", "users", column: "created_by_user_id", on_delete: :restrict
  add_foreign_key "timekeeping_kiosk_action_intents", "companies", on_delete: :restrict
  add_foreign_key "timekeeping_kiosk_action_intents", "timekeeping_clock_actions", column: ["clock_action_id", "company_id"], primary_key: ["id", "company_id"], name: "fk_tk_kiosk_intents_clock_action", on_delete: :restrict
  add_foreign_key "timekeeping_kiosk_action_intents", "timekeeping_clock_subjects", column: ["clock_subject_id", "company_id", "employee_id"], primary_key: ["id", "company_id", "employee_id"], name: "fk_tk_kiosk_intents_subject", on_delete: :restrict
  add_foreign_key "timekeeping_kiosk_action_intents", "timekeeping_kiosk_devices", column: ["kiosk_device_id", "company_id"], primary_key: ["id", "company_id"], name: "fk_tk_kiosk_intents_device", on_delete: :restrict
  add_foreign_key "timekeeping_kiosk_action_intents", "timekeeping_kiosk_sessions", column: ["kiosk_session_id", "company_id", "kiosk_device_id", "clock_subject_id"], primary_key: ["id", "company_id", "kiosk_device_id", "clock_subject_id"], name: "fk_tk_kiosk_intents_session", on_delete: :restrict
  add_foreign_key "timekeeping_kiosk_devices", "companies", on_delete: :restrict
  add_foreign_key "timekeeping_kiosk_devices", "company_module_switches", column: ["module_switch_id", "company_id"], primary_key: ["id", "company_id"], name: "fk_tk_kiosk_devices_module_switch", on_delete: :restrict
  add_foreign_key "timekeeping_kiosk_devices", "timekeeping_sites", column: ["site_id", "company_id"], primary_key: ["id", "company_id"], name: "fk_tk_kiosk_devices_site", on_delete: :restrict
  add_foreign_key "timekeeping_kiosk_devices", "users", column: "created_by_user_id", on_delete: :restrict
  add_foreign_key "timekeeping_kiosk_devices", "users", column: "revoked_by_user_id", on_delete: :restrict
  add_foreign_key "timekeeping_kiosk_leaving_reports", "companies", on_delete: :restrict
  add_foreign_key "timekeeping_kiosk_leaving_reports", "timekeeping_clock_subjects", column: ["clock_subject_id", "company_id", "employee_id"], primary_key: ["id", "company_id", "employee_id"], name: "fk_tk_kiosk_leaving_subject", on_delete: :restrict
  add_foreign_key "timekeeping_kiosk_leaving_reports", "timekeeping_kiosk_action_intents", column: ["intent_id", "company_id"], primary_key: ["id", "company_id"], name: "fk_tk_kiosk_leaving_intent", on_delete: :restrict
  add_foreign_key "timekeeping_kiosk_leaving_reports", "timekeeping_kiosk_devices", column: ["kiosk_device_id", "company_id"], primary_key: ["id", "company_id"], name: "fk_tk_kiosk_leaving_device", on_delete: :restrict
  add_foreign_key "timekeeping_kiosk_leaving_reports", "timekeeping_kiosk_sessions", column: ["kiosk_session_id", "company_id", "kiosk_device_id", "clock_subject_id"], primary_key: ["id", "company_id", "kiosk_device_id", "clock_subject_id"], name: "fk_tk_kiosk_leaving_session", on_delete: :restrict
  add_foreign_key "timekeeping_kiosk_lock_events", "companies", on_delete: :restrict
  add_foreign_key "timekeeping_kiosk_lock_events", "timekeeping_kiosk_devices", column: ["kiosk_device_id", "company_id"], primary_key: ["id", "company_id"], name: "fk_tk_kiosk_lock_events_device", on_delete: :restrict
  add_foreign_key "timekeeping_kiosk_lock_events", "users", column: "actor_user_id", on_delete: :restrict
  add_foreign_key "timekeeping_kiosk_sessions", "companies", on_delete: :restrict
  add_foreign_key "timekeeping_kiosk_sessions", "company_module_switches", column: ["module_switch_id", "company_id"], primary_key: ["id", "company_id"], name: "fk_tk_kiosk_sessions_module_switch", on_delete: :restrict
  add_foreign_key "timekeeping_kiosk_sessions", "timekeeping_clock_subjects", column: ["clock_subject_id", "company_id", "employee_id"], primary_key: ["id", "company_id", "employee_id"], name: "fk_tk_kiosk_sessions_subject", on_delete: :restrict
  add_foreign_key "timekeeping_kiosk_sessions", "timekeeping_kiosk_devices", column: ["kiosk_device_id", "company_id", "site_id"], primary_key: ["id", "company_id", "site_id"], name: "fk_tk_kiosk_sessions_device", on_delete: :restrict
  add_foreign_key "timekeeping_kiosk_settings", "companies", on_delete: :restrict
  add_foreign_key "timekeeping_kiosk_settings", "users", column: "updated_by_user_id", on_delete: :restrict
  add_foreign_key "timekeeping_kiosk_worker_credentials", "companies", on_delete: :restrict
  add_foreign_key "timekeeping_kiosk_worker_credentials", "timekeeping_clock_subjects", column: ["clock_subject_id", "company_id", "employee_id"], primary_key: ["id", "company_id", "employee_id"], name: "fk_tk_kiosk_creds_subject", on_delete: :restrict
  add_foreign_key "timekeeping_kiosk_worker_credentials", "users", column: "configured_by_user_id", on_delete: :restrict
  add_foreign_key "timekeeping_kiosk_worker_credentials", "users", column: "disabled_by_user_id", on_delete: :restrict
  add_foreign_key "timekeeping_location_policies", "companies", on_delete: :restrict
  add_foreign_key "timekeeping_location_policies", "users", column: "updated_by_user_id", on_delete: :restrict
  add_foreign_key "timekeeping_period_locks", "companies", on_delete: :restrict
  add_foreign_key "timekeeping_period_locks", "users", column: "locked_by_user_id", on_delete: :restrict
  add_foreign_key "timekeeping_period_locks", "users", column: "unlocked_by_user_id", on_delete: :restrict
  add_foreign_key "timekeeping_policy_settings", "companies", on_delete: :restrict
  add_foreign_key "timekeeping_policy_settings", "users", column: "kiosk_wording_approved_by_user_id", on_delete: :restrict
  add_foreign_key "timekeeping_policy_settings", "users", column: "updated_by_user_id", on_delete: :restrict
  add_foreign_key "timekeeping_practice_choice_syncs", "companies", on_delete: :restrict
  add_foreign_key "timekeeping_practice_choice_syncs", "users", column: "requested_by_user_id", on_delete: :nullify
  add_foreign_key "timekeeping_practice_choices", "companies", on_delete: :restrict
  add_foreign_key "timekeeping_punches", "companies", on_delete: :restrict
  add_foreign_key "timekeeping_punches", "company_module_switches", column: ["module_switch_id", "company_id"], primary_key: ["id", "company_id"], name: "fk_timekeeping_punches_module_switch", on_delete: :restrict
  add_foreign_key "timekeeping_punches", "employee_account_links", column: ["employee_account_link_id", "employee_id", "company_id", "actor_user_id"], primary_key: ["id", "employee_id", "company_id", "user_id"], name: "fk_timekeeping_punches_employee_account_link", on_delete: :restrict
  add_foreign_key "timekeeping_punches", "timekeeping_clock_subjects", column: ["clock_subject_id", "company_id", "employee_id"], primary_key: ["id", "company_id", "employee_id"], name: "fk_timekeeping_punches_subject_employee", on_delete: :restrict
  add_foreign_key "timekeeping_punches", "timekeeping_clock_subjects", column: ["clock_subject_id", "company_id"], primary_key: ["id", "company_id"], name: "fk_timekeeping_punches_subject", on_delete: :restrict
  add_foreign_key "timekeeping_punches", "timekeeping_kiosk_devices", column: ["kiosk_device_id", "company_id"], primary_key: ["id", "company_id"], name: "fk_timekeeping_punches_kiosk_device", on_delete: :restrict
  add_foreign_key "timekeeping_punches", "timekeeping_kiosk_sessions", column: ["kiosk_session_id", "company_id", "kiosk_device_id", "clock_subject_id"], primary_key: ["id", "company_id", "kiosk_device_id", "clock_subject_id"], name: "fk_timekeeping_punches_kiosk_session", on_delete: :restrict
  add_foreign_key "timekeeping_punches", "timekeeping_shifts", column: ["shift_id", "company_id", "clock_subject_id"], primary_key: ["id", "company_id", "clock_subject_id"], name: "fk_timekeeping_punches_shift", on_delete: :restrict
  add_foreign_key "timekeeping_punches", "users", column: "actor_user_id", on_delete: :restrict
  add_foreign_key "timekeeping_recovery_events", "companies", on_delete: :restrict
  add_foreign_key "timekeeping_recovery_events", "company_module_switches", column: ["module_switch_id", "company_id"], primary_key: ["id", "company_id"], name: "fk_timekeeping_recovery_events_module_switch", on_delete: :restrict
  add_foreign_key "timekeeping_recovery_events", "employee_account_links", column: ["employee_account_link_id", "employee_id", "company_id", "actor_user_id"], primary_key: ["id", "employee_id", "company_id", "user_id"], name: "fk_timekeeping_recovery_events_employee_account_link", on_delete: :restrict
  add_foreign_key "timekeeping_recovery_events", "timekeeping_clock_subjects", column: ["clock_subject_id", "company_id", "employee_id"], primary_key: ["id", "company_id", "employee_id"], name: "fk_timekeeping_recovery_events_subject_employee", on_delete: :restrict
  add_foreign_key "timekeeping_recovery_events", "timekeeping_clock_subjects", column: ["clock_subject_id", "company_id"], primary_key: ["id", "company_id"], name: "fk_timekeeping_recovery_events_subject", on_delete: :restrict
  add_foreign_key "timekeeping_recovery_events", "timekeeping_shifts", column: ["shift_id", "company_id", "clock_subject_id"], primary_key: ["id", "company_id", "clock_subject_id"], name: "fk_timekeeping_recovery_events_shift", on_delete: :restrict
  add_foreign_key "timekeeping_recovery_events", "users", column: "actor_user_id", on_delete: :restrict
  add_foreign_key "timekeeping_review_group_reviewers", "companies", on_delete: :restrict
  add_foreign_key "timekeeping_review_group_reviewers", "timekeeping_review_groups", column: ["review_group_id", "company_id"], primary_key: ["id", "company_id"], name: "fk_tk_review_group_reviewers_group", on_delete: :restrict
  add_foreign_key "timekeeping_review_group_reviewers", "users", column: "assigned_by_user_id", on_delete: :restrict
  add_foreign_key "timekeeping_review_group_reviewers", "users", column: "revoked_by_user_id", on_delete: :restrict
  add_foreign_key "timekeeping_review_group_reviewers", "users", on_delete: :restrict
  add_foreign_key "timekeeping_review_groups", "companies", on_delete: :restrict
  add_foreign_key "timekeeping_review_groups", "users", column: "archived_by_user_id", on_delete: :restrict
  add_foreign_key "timekeeping_review_groups", "users", column: "created_by_user_id", on_delete: :restrict
  add_foreign_key "timekeeping_schedule_presets", "companies", on_delete: :restrict
  add_foreign_key "timekeeping_schedule_presets", "users", column: "archived_by_user_id", on_delete: :restrict
  add_foreign_key "timekeeping_schedule_presets", "users", column: "created_by_user_id", on_delete: :restrict
  add_foreign_key "timekeeping_scheduled_shifts", "companies", on_delete: :restrict
  add_foreign_key "timekeeping_scheduled_shifts", "timekeeping_clock_subjects", column: ["clock_subject_id", "company_id", "employee_id"], primary_key: ["id", "company_id", "employee_id"], name: "fk_tk_scheduled_shifts_subject", on_delete: :restrict
  add_foreign_key "timekeeping_scheduled_shifts", "timekeeping_schedule_presets", column: ["preset_id", "company_id"], primary_key: ["id", "company_id"], name: "fk_tk_scheduled_shifts_preset", on_delete: :restrict
  add_foreign_key "timekeeping_scheduled_shifts", "users", column: "cleared_by_user_id", on_delete: :restrict
  add_foreign_key "timekeeping_scheduled_shifts", "users", column: "created_by_user_id", on_delete: :restrict
  add_foreign_key "timekeeping_schedules", "companies", on_delete: :restrict
  add_foreign_key "timekeeping_schedules", "users", column: "archived_by_user_id", on_delete: :restrict
  add_foreign_key "timekeeping_schedules", "users", column: "created_by_user_id", on_delete: :restrict
  add_foreign_key "timekeeping_shift_attendances", "companies", on_delete: :restrict
  add_foreign_key "timekeeping_shift_attendances", "timekeeping_clock_subjects", column: ["clock_subject_id", "company_id"], primary_key: ["id", "company_id"], name: "fk_tk_shift_attendances_subject", on_delete: :restrict
  add_foreign_key "timekeeping_shift_attendances", "timekeeping_scheduled_shifts", column: ["scheduled_shift_id", "company_id", "clock_subject_id"], primary_key: ["id", "company_id", "clock_subject_id"], name: "fk_tk_shift_attendances_scheduled_shift", on_delete: :restrict
  add_foreign_key "timekeeping_shift_attendances", "timekeeping_shifts", column: ["shift_id", "company_id", "clock_subject_id"], primary_key: ["id", "company_id", "clock_subject_id"], name: "fk_tk_shift_attendances_shift", on_delete: :restrict
  add_foreign_key "timekeeping_shift_auto_closures", "companies", on_delete: :restrict
  add_foreign_key "timekeeping_shift_auto_closures", "timekeeping_breaks", column: ["closed_break_id", "company_id"], primary_key: ["id", "company_id"], name: "fk_tk_shift_auto_closures_break", on_delete: :restrict
  add_foreign_key "timekeeping_shift_auto_closures", "timekeeping_clock_subjects", column: ["clock_subject_id", "company_id"], primary_key: ["id", "company_id"], name: "fk_tk_shift_auto_closures_subject", on_delete: :restrict
  add_foreign_key "timekeeping_shift_auto_closures", "timekeeping_shifts", column: ["shift_id", "company_id", "clock_subject_id"], primary_key: ["id", "company_id", "clock_subject_id"], name: "fk_tk_shift_auto_closures_shift", on_delete: :restrict
  add_foreign_key "timekeeping_shift_corrections", "companies", on_delete: :restrict
  add_foreign_key "timekeeping_shift_corrections", "company_module_switches", column: ["module_switch_id", "company_id"], primary_key: ["id", "company_id"], name: "fk_tk_shift_corrections_module_switch", on_delete: :restrict
  add_foreign_key "timekeeping_shift_corrections", "employees", on_delete: :restrict
  add_foreign_key "timekeeping_shift_corrections", "timekeeping_clock_subjects", column: ["clock_subject_id", "company_id", "employee_id"], primary_key: ["id", "company_id", "employee_id"], name: "fk_tk_shift_corrections_subject", on_delete: :restrict
  add_foreign_key "timekeeping_shift_corrections", "timekeeping_review_groups", column: ["review_group_id", "company_id"], primary_key: ["id", "company_id"], name: "fk_tk_shift_corrections_review_group", on_delete: :restrict
  add_foreign_key "timekeeping_shift_corrections", "timekeeping_shift_corrections", column: ["supersedes_correction_id", "company_id", "shift_id"], primary_key: ["id", "company_id", "shift_id"], name: "fk_tk_shift_corrections_supersedes", on_delete: :restrict
  add_foreign_key "timekeeping_shift_corrections", "timekeeping_shifts", column: ["shift_id", "company_id", "clock_subject_id"], primary_key: ["id", "company_id", "clock_subject_id"], name: "fk_tk_shift_corrections_shift", on_delete: :restrict
  add_foreign_key "timekeeping_shift_corrections", "users", column: "actor_user_id", on_delete: :restrict
  add_foreign_key "timekeeping_shift_exceptions", "companies", on_delete: :restrict
  add_foreign_key "timekeeping_shift_exceptions", "company_module_switches", column: ["module_switch_id", "company_id"], primary_key: ["id", "company_id"], name: "fk_timekeeping_shift_exceptions_module_switch", on_delete: :restrict
  add_foreign_key "timekeeping_shift_exceptions", "employee_account_links", column: ["employee_account_link_id", "employee_id", "company_id", "actor_user_id"], primary_key: ["id", "employee_id", "company_id", "user_id"], name: "fk_timekeeping_shift_exceptions_employee_account_link", on_delete: :restrict
  add_foreign_key "timekeeping_shift_exceptions", "timekeeping_clock_subjects", column: ["clock_subject_id", "company_id", "employee_id"], primary_key: ["id", "company_id", "employee_id"], name: "fk_timekeeping_shift_exceptions_subject_employee", on_delete: :restrict
  add_foreign_key "timekeeping_shift_exceptions", "timekeeping_clock_subjects", column: ["clock_subject_id", "company_id"], primary_key: ["id", "company_id"], name: "fk_timekeeping_shift_exceptions_subject", on_delete: :restrict
  add_foreign_key "timekeeping_shift_exceptions", "timekeeping_kiosk_devices", column: ["kiosk_device_id", "company_id"], primary_key: ["id", "company_id"], name: "fk_timekeeping_shift_exceptions_kiosk_device", on_delete: :restrict
  add_foreign_key "timekeeping_shift_exceptions", "timekeeping_kiosk_sessions", column: ["kiosk_session_id", "company_id", "kiosk_device_id", "clock_subject_id"], primary_key: ["id", "company_id", "kiosk_device_id", "clock_subject_id"], name: "fk_timekeeping_shift_exceptions_kiosk_session", on_delete: :restrict
  add_foreign_key "timekeeping_shift_exceptions", "timekeeping_shifts", column: ["related_shift_id", "company_id", "clock_subject_id"], primary_key: ["id", "company_id", "clock_subject_id"], name: "fk_timekeeping_shift_exceptions_related_shift", on_delete: :restrict
  add_foreign_key "timekeeping_shift_exceptions", "timekeeping_shifts", column: ["shift_id", "company_id", "clock_subject_id"], primary_key: ["id", "company_id", "clock_subject_id"], name: "fk_timekeeping_shift_exceptions_shift", on_delete: :restrict
  add_foreign_key "timekeeping_shift_exceptions", "users", column: "actor_user_id", on_delete: :restrict
  add_foreign_key "timekeeping_shift_review_decisions", "companies", on_delete: :restrict
  add_foreign_key "timekeeping_shift_review_decisions", "company_module_switches", column: ["module_switch_id", "company_id"], primary_key: ["id", "company_id"], name: "fk_tk_shift_review_decisions_module_switch", on_delete: :restrict
  add_foreign_key "timekeeping_shift_review_decisions", "employees", on_delete: :restrict
  add_foreign_key "timekeeping_shift_review_decisions", "timekeeping_clock_subjects", column: ["clock_subject_id", "company_id", "employee_id"], primary_key: ["id", "company_id", "employee_id"], name: "fk_tk_shift_review_decisions_subject", on_delete: :restrict
  add_foreign_key "timekeeping_shift_review_decisions", "timekeeping_review_groups", column: ["review_group_id", "company_id"], primary_key: ["id", "company_id"], name: "fk_tk_shift_review_decisions_review_group", on_delete: :restrict
  add_foreign_key "timekeeping_shift_review_decisions", "timekeeping_shift_corrections", column: ["shift_correction_id", "company_id", "shift_id", "target_source_revision"], primary_key: ["id", "company_id", "shift_id", "revision_number"], name: "fk_tk_shift_review_decisions_correction", on_delete: :restrict
  add_foreign_key "timekeeping_shift_review_decisions", "timekeeping_shift_review_decisions", column: ["supersedes_decision_id", "company_id", "shift_id"], primary_key: ["id", "company_id", "shift_id"], name: "fk_tk_shift_review_decisions_supersedes", on_delete: :restrict
  add_foreign_key "timekeeping_shift_review_decisions", "timekeeping_shifts", column: ["shift_id", "company_id", "clock_subject_id"], primary_key: ["id", "company_id", "clock_subject_id"], name: "fk_tk_shift_review_decisions_shift", on_delete: :restrict
  add_foreign_key "timekeeping_shift_review_decisions", "users", column: "actor_user_id", on_delete: :restrict
  add_foreign_key "timekeeping_shifts", "companies", on_delete: :restrict
  add_foreign_key "timekeeping_shifts", "company_module_switches", column: ["module_switch_id", "company_id"], primary_key: ["id", "company_id"], name: "fk_timekeeping_shifts_module_switch", on_delete: :restrict
  add_foreign_key "timekeeping_shifts", "timekeeping_clock_subjects", column: ["clock_subject_id", "company_id"], primary_key: ["id", "company_id"], name: "fk_timekeeping_shifts_subject", on_delete: :restrict
  add_foreign_key "timekeeping_sites", "companies", on_delete: :restrict
  add_foreign_key "timekeeping_sites", "users", column: "archived_by_user_id", on_delete: :restrict
  add_foreign_key "timekeeping_sites", "users", column: "created_by_user_id", on_delete: :restrict
  add_foreign_key "timekeeping_sites", "users", column: "location_set_by_user_id", on_delete: :restrict
  add_foreign_key "timekeeping_time_authority_boundaries", "companies", on_delete: :restrict
  add_foreign_key "timekeeping_time_authority_boundaries", "users", column: "retired_by_user_id", on_delete: :restrict
  add_foreign_key "timekeeping_time_authority_boundaries", "users", column: "set_by_user_id", on_delete: :restrict
  add_foreign_key "timekeeping_time_authority_boundaries", "users", on_delete: :restrict
  add_foreign_key "timekeeping_time_only_entries", "companies", on_delete: :restrict
  add_foreign_key "timekeeping_time_only_entries", "timekeeping_time_only_grants", column: ["grant_id", "company_id", "user_id"], primary_key: ["id", "company_id", "user_id"], name: "fk_tk_time_only_entries_grant", on_delete: :restrict
  add_foreign_key "timekeeping_time_only_entries", "users", on_delete: :restrict
  add_foreign_key "timekeeping_time_only_grants", "companies", on_delete: :restrict
  add_foreign_key "timekeeping_time_only_grants", "users", column: "granted_by_user_id", on_delete: :restrict
  add_foreign_key "timekeeping_time_only_grants", "users", column: "revoked_by_user_id", on_delete: :restrict
  add_foreign_key "timekeeping_time_only_grants", "users", on_delete: :restrict
  add_foreign_key "timekeeping_work_attributions", "companies", on_delete: :restrict
  add_foreign_key "timekeeping_work_attributions", "timekeeping_clock_subjects", column: ["clock_subject_id", "company_id", "employee_id"], primary_key: ["id", "company_id", "employee_id"], name: "fk_tk_work_attributions_subject", on_delete: :restrict
  add_foreign_key "timekeeping_work_attributions", "timekeeping_practice_choices", column: ["category_choice_id", "company_id"], primary_key: ["id", "company_id"], name: "fk_tk_work_attributions_category_choice", on_delete: :restrict
  add_foreign_key "timekeeping_work_attributions", "timekeeping_practice_choices", column: ["client_choice_id", "company_id"], primary_key: ["id", "company_id"], name: "fk_tk_work_attributions_client_choice", on_delete: :restrict
  add_foreign_key "timekeeping_work_attributions", "timekeeping_practice_choices", column: ["task_choice_id", "company_id"], primary_key: ["id", "company_id"], name: "fk_tk_work_attributions_task_choice", on_delete: :restrict
  add_foreign_key "timekeeping_work_attributions", "timekeeping_punches", column: ["punch_id", "company_id"], primary_key: ["id", "company_id"], name: "fk_tk_work_attributions_punch", on_delete: :restrict
  add_foreign_key "timekeeping_work_attributions", "timekeeping_shifts", column: ["shift_id", "company_id", "clock_subject_id"], primary_key: ["id", "company_id", "clock_subject_id"], name: "fk_tk_work_attributions_shift", on_delete: :restrict
  add_foreign_key "timekeeping_work_categories", "companies", on_delete: :restrict
  add_foreign_key "timekeeping_work_categories", "users", column: "archived_by_user_id", on_delete: :restrict
  add_foreign_key "timekeeping_work_categories", "users", column: "created_by_user_id", on_delete: :restrict
  add_foreign_key "timekeeping_work_choice_records", "companies", on_delete: :restrict
  add_foreign_key "timekeeping_work_choice_records", "company_module_switches", column: ["module_switch_id", "company_id"], primary_key: ["id", "company_id"], name: "fk_tk_work_choice_records_module_switch", on_delete: :restrict
  add_foreign_key "timekeeping_work_choice_records", "employee_account_links", column: ["employee_account_link_id", "employee_id", "company_id", "actor_user_id"], primary_key: ["id", "employee_id", "company_id", "user_id"], name: "fk_tk_work_choice_records_employee_account_link", on_delete: :restrict
  add_foreign_key "timekeeping_work_choice_records", "timekeeping_clock_subjects", column: ["clock_subject_id", "company_id", "employee_id"], primary_key: ["id", "company_id", "employee_id"], name: "fk_tk_work_choice_records_subject", on_delete: :restrict
  add_foreign_key "timekeeping_work_choice_records", "timekeeping_kiosk_devices", column: ["kiosk_device_id", "company_id"], primary_key: ["id", "company_id"], name: "fk_tk_work_choice_records_kiosk_device", on_delete: :restrict
  add_foreign_key "timekeeping_work_choice_records", "timekeeping_kiosk_sessions", column: ["kiosk_session_id", "company_id", "kiosk_device_id", "clock_subject_id", "site_id"], primary_key: ["id", "company_id", "kiosk_device_id", "clock_subject_id", "site_id"], name: "fk_tk_work_choice_records_kiosk_session_site", on_delete: :restrict
  add_foreign_key "timekeeping_work_choice_records", "timekeeping_kiosk_sessions", column: ["kiosk_session_id", "company_id", "kiosk_device_id", "clock_subject_id"], primary_key: ["id", "company_id", "kiosk_device_id", "clock_subject_id"], name: "fk_tk_work_choice_records_kiosk_session", on_delete: :restrict
  add_foreign_key "timekeeping_work_choice_records", "timekeeping_punches", column: ["punch_id", "company_id", "clock_subject_id", "shift_id", "punch_type", "capture_channel", "client_action_key", "actor_user_id"], primary_key: ["id", "company_id", "clock_subject_id", "shift_id", "punch_type", "capture_channel", "client_action_key", "actor_user_id"], name: "fk_tk_work_choice_records_punch_action", on_delete: :restrict
  add_foreign_key "timekeeping_work_choice_records", "timekeeping_punches", column: ["punch_id", "company_id", "clock_subject_id", "shift_id", "punch_type", "capture_channel", "client_action_key"], primary_key: ["id", "company_id", "clock_subject_id", "shift_id", "punch_type", "capture_channel", "client_action_key"], name: "fk_tk_work_choice_records_punch_identity", on_delete: :restrict
  add_foreign_key "timekeeping_work_choice_records", "timekeeping_punches", column: ["punch_id", "company_id", "employee_account_link_id"], primary_key: ["id", "company_id", "employee_account_link_id"], name: "fk_tk_work_choice_records_punch_link", on_delete: :restrict
  add_foreign_key "timekeeping_work_choice_records", "timekeeping_punches", column: ["punch_id", "company_id", "kiosk_device_id", "kiosk_session_id"], primary_key: ["id", "company_id", "kiosk_device_id", "kiosk_session_id"], name: "fk_tk_work_choice_records_punch_kiosk", on_delete: :restrict
  add_foreign_key "timekeeping_work_choice_records", "timekeeping_review_groups", column: ["review_group_id", "company_id"], primary_key: ["id", "company_id"], name: "fk_tk_work_choice_records_review_group", on_delete: :restrict
  add_foreign_key "timekeeping_work_choice_records", "timekeeping_schedules", column: ["schedule_id", "company_id"], primary_key: ["id", "company_id"], name: "fk_tk_work_choice_records_schedule", on_delete: :restrict
  add_foreign_key "timekeeping_work_choice_records", "timekeeping_shifts", column: ["shift_id", "company_id", "clock_subject_id"], primary_key: ["id", "company_id", "clock_subject_id"], name: "fk_tk_work_choice_records_shift", on_delete: :restrict
  add_foreign_key "timekeeping_work_choice_records", "timekeeping_sites", column: ["site_id", "company_id"], primary_key: ["id", "company_id"], name: "fk_tk_work_choice_records_site", on_delete: :restrict
  add_foreign_key "timekeeping_work_choice_records", "timekeeping_work_categories", column: ["work_category_id", "company_id"], primary_key: ["id", "company_id"], name: "fk_tk_work_choice_records_category", on_delete: :restrict
  add_foreign_key "timekeeping_work_choice_records", "timekeeping_worker_assignment_categories", column: ["worker_assignment_id", "work_category_id"], primary_key: ["worker_assignment_id", "work_category_id"], name: "fk_tk_work_choice_records_assigned_category", on_delete: :restrict
  add_foreign_key "timekeeping_work_choice_records", "timekeeping_worker_assignment_sites", column: ["worker_assignment_id", "site_id"], primary_key: ["worker_assignment_id", "site_id"], name: "fk_tk_work_choice_records_assigned_site", on_delete: :restrict
  add_foreign_key "timekeeping_work_choice_records", "timekeeping_worker_assignments", column: ["worker_assignment_id", "company_id", "clock_subject_id", "assignment_version"], primary_key: ["id", "company_id", "clock_subject_id", "version"], name: "fk_tk_work_choice_records_assignment", on_delete: :restrict
  add_foreign_key "timekeeping_work_choice_records", "users", column: "actor_user_id", on_delete: :restrict
  add_foreign_key "timekeeping_work_detail_settings", "companies", on_delete: :restrict
  add_foreign_key "timekeeping_work_detail_settings", "users", column: "updated_by_user_id", on_delete: :restrict
  add_foreign_key "timekeeping_work_lines", "companies", on_delete: :restrict
  add_foreign_key "timekeeping_work_lines", "timekeeping_practice_choices", column: ["category_choice_id", "company_id"], primary_key: ["id", "company_id"], name: "fk_tk_work_lines_category_choice", on_delete: :restrict
  add_foreign_key "timekeeping_work_lines", "timekeeping_practice_choices", column: ["client_choice_id", "company_id"], primary_key: ["id", "company_id"], name: "fk_tk_work_lines_client_choice", on_delete: :restrict
  add_foreign_key "timekeeping_work_lines", "timekeeping_practice_choices", column: ["task_choice_id", "company_id"], primary_key: ["id", "company_id"], name: "fk_tk_work_lines_task_choice", on_delete: :restrict
  add_foreign_key "timekeeping_work_lines", "timekeeping_work_log_revisions", column: ["revision_id", "work_log_id", "company_id"], primary_key: ["id", "work_log_id", "company_id"], name: "fk_tk_work_lines_revision", on_delete: :restrict
  add_foreign_key "timekeeping_work_log_revisions", "companies", on_delete: :restrict
  add_foreign_key "timekeeping_work_log_revisions", "timekeeping_work_logs", column: ["work_log_id", "company_id"], primary_key: ["id", "company_id"], name: "fk_tk_work_log_revisions_log", on_delete: :restrict
  add_foreign_key "timekeeping_work_log_revisions", "users", column: "author_user_id", on_delete: :restrict
  add_foreign_key "timekeeping_work_logs", "companies", on_delete: :restrict
  add_foreign_key "timekeeping_work_logs", "timekeeping_clock_subjects", column: ["clock_subject_id", "company_id", "employee_id"], primary_key: ["id", "company_id", "employee_id"], name: "fk_tk_work_logs_subject", on_delete: :restrict
  add_foreign_key "timekeeping_work_logs", "timekeeping_shifts", column: ["shift_id", "company_id", "clock_subject_id"], primary_key: ["id", "company_id", "clock_subject_id"], name: "fk_tk_work_logs_shift", on_delete: :restrict
  add_foreign_key "timekeeping_work_logs", "users", column: "created_by_user_id", on_delete: :restrict
  add_foreign_key "timekeeping_work_logs", "users", column: "reviewed_by_user_id", on_delete: :restrict
  add_foreign_key "timekeeping_worker_assignment_categories", "companies", on_delete: :restrict
  add_foreign_key "timekeeping_worker_assignment_categories", "timekeeping_work_categories", column: ["work_category_id", "company_id"], primary_key: ["id", "company_id"], name: "fk_tk_assignment_categories_category", on_delete: :restrict
  add_foreign_key "timekeeping_worker_assignment_categories", "timekeeping_worker_assignments", column: ["worker_assignment_id", "company_id"], primary_key: ["id", "company_id"], name: "fk_tk_assignment_categories_assignment", on_delete: :restrict
  add_foreign_key "timekeeping_worker_assignment_sites", "companies", on_delete: :restrict
  add_foreign_key "timekeeping_worker_assignment_sites", "timekeeping_sites", column: ["site_id", "company_id"], primary_key: ["id", "company_id"], name: "fk_tk_assignment_sites_site", on_delete: :restrict
  add_foreign_key "timekeeping_worker_assignment_sites", "timekeeping_worker_assignments", column: ["worker_assignment_id", "company_id"], primary_key: ["id", "company_id"], name: "fk_tk_assignment_sites_assignment", on_delete: :restrict
  add_foreign_key "timekeeping_worker_assignments", "companies", on_delete: :restrict
  add_foreign_key "timekeeping_worker_assignments", "timekeeping_clock_subjects", column: ["clock_subject_id", "company_id", "employee_id"], primary_key: ["id", "company_id", "employee_id"], name: "fk_timekeeping_worker_assignments_subject", on_delete: :restrict
  add_foreign_key "timekeeping_worker_assignments", "timekeeping_review_groups", column: ["review_group_id", "company_id"], primary_key: ["id", "company_id"], name: "fk_timekeeping_worker_assignments_review_group", on_delete: :restrict
  add_foreign_key "timekeeping_worker_assignments", "timekeeping_schedules", column: ["schedule_id", "company_id"], primary_key: ["id", "company_id"], name: "fk_timekeeping_worker_assignments_schedule", on_delete: :restrict
  add_foreign_key "timekeeping_worker_assignments", "users", column: "assigned_by_user_id", on_delete: :restrict
  add_foreign_key "timekeeping_worker_assignments", "users", column: "superseded_by_user_id", on_delete: :restrict
  add_foreign_key "training_replay_benchmarks", "companies", column: "source_company_id", on_delete: :restrict
  add_foreign_key "training_replay_benchmarks", "companies", on_delete: :restrict
  add_foreign_key "training_replay_benchmarks", "pay_periods", column: "source_pay_period_id", on_delete: :restrict
  add_foreign_key "training_replay_benchmarks", "pay_periods", on_delete: :restrict
  add_foreign_key "training_replay_benchmarks", "users", column: "captured_by_id", on_delete: :nullify
  add_foreign_key "transmittals", "companies"
  add_foreign_key "transmittals", "pay_periods"
  add_foreign_key "transmittals", "users", column: "created_by_id"
  add_foreign_key "transmittals", "users", column: "updated_by_id"
  add_foreign_key "user_daily_activities", "organizations", on_delete: :cascade
  add_foreign_key "user_daily_activities", "users", on_delete: :cascade
  add_foreign_key "user_printer_profile_selections", "organizations", on_delete: :cascade
  add_foreign_key "user_printer_profile_selections", "printer_profiles", column: ["printer_profile_id", "organization_id", "check_stock_type"], primary_key: ["id", "organization_id", "check_stock_type"], name: "fk_user_printer_selections_profile_scope", on_delete: :cascade
  add_foreign_key "user_printer_profile_selections", "printer_profiles", on_delete: :cascade
  add_foreign_key "user_printer_profile_selections", "users", on_delete: :cascade
  add_foreign_key "user_sessions", "users"
  add_foreign_key "users", "companies"
  add_foreign_key "users", "companies", column: "last_active_company_id", on_delete: :nullify
  add_foreign_key "users", "companies", column: "practice_company_id"
  add_foreign_key "users", "organizations"
  add_foreign_key "users", "pay_periods", column: "last_active_pay_period_id", on_delete: :nullify
  add_foreign_key "users", "users", column: "invited_by_id", on_delete: :nullify
  add_foreign_key "view_as_grants", "companies", on_delete: :cascade
  add_foreign_key "w2_filing_readinesses", "companies"
  add_foreign_key "w2_filing_readinesses", "users", column: "marked_ready_by_id"
  add_foreign_key "w2c_correction_batches", "client_documents", column: ["drt_external_original_document_id", "company_id"], primary_key: ["id", "company_id"], name: "fk_w2c_batches_drt_external_original_document_tenant", on_delete: :restrict
  add_foreign_key "w2c_correction_batches", "client_documents", column: ["ssa_external_original_document_id", "company_id"], primary_key: ["id", "company_id"], name: "fk_w2c_batches_ssa_external_original_document_tenant", on_delete: :restrict
  add_foreign_key "w2c_correction_batches", "companies", on_delete: :restrict
  add_foreign_key "w2c_correction_batches", "payroll_filing_records", column: ["drt_filing_record_id", "company_id"], primary_key: ["id", "company_id"], name: "fk_w2c_batches_drt_filing_record_tenant", on_delete: :restrict
  add_foreign_key "w2c_correction_batches", "payroll_filing_records", column: ["drt_original_filing_record_id", "company_id"], primary_key: ["id", "company_id"], name: "fk_w2c_batches_drt_original_filing_record_tenant", on_delete: :restrict
  add_foreign_key "w2c_correction_batches", "payroll_filing_records", column: ["ssa_filing_record_id", "company_id"], primary_key: ["id", "company_id"], name: "fk_w2c_batches_ssa_filing_record_tenant", on_delete: :restrict
  add_foreign_key "w2c_correction_batches", "payroll_filing_records", column: ["ssa_original_filing_record_id", "company_id"], primary_key: ["id", "company_id"], name: "fk_w2c_batches_ssa_original_filing_record_tenant", on_delete: :restrict
  add_foreign_key "w2c_correction_batches", "users", column: "baseline_verified_by_id", on_delete: :restrict
  add_foreign_key "w2c_correction_batches", "users", column: "prepared_by_id", on_delete: :restrict
  add_foreign_key "w2c_correction_batches", "users", column: "reviewed_by_id", on_delete: :restrict
  add_foreign_key "w2c_correction_items", "companies", on_delete: :restrict
  add_foreign_key "w2c_correction_items", "employees", column: ["employee_id", "company_id"], primary_key: ["id", "company_id"], name: "fk_w2c_items_employee_tenant", on_delete: :restrict
  add_foreign_key "w2c_correction_items", "users", column: "furnished_by_id", on_delete: :restrict
  add_foreign_key "w2c_correction_items", "w2c_correction_batches", column: ["w2c_correction_batch_id", "company_id"], primary_key: ["id", "company_id"], name: "fk_w2c_items_batch_tenant", on_delete: :restrict
  add_foreign_key "w4_ceremony_versions", "companies", on_delete: :restrict
  add_foreign_key "wage_delivery_attestations", "companies", on_delete: :restrict
  add_foreign_key "wage_delivery_attestations", "company_module_switches", column: ["module_switch_id", "company_id"], primary_key: ["id", "company_id"]
  add_foreign_key "wage_delivery_attestations", "pay_periods", column: ["pay_period_id", "company_id"], primary_key: ["id", "company_id"]
  add_foreign_key "wage_delivery_attestations", "users", column: "attested_by_id", on_delete: :restrict
  add_foreign_key "wage_delivery_attestations", "wage_delivery_attestations", column: ["superseded_by_id", "company_id"], primary_key: ["id", "company_id"], deferrable: :deferred
  add_foreign_key "website_audit_logs", "organizations", on_delete: :restrict
  add_foreign_key "website_audit_logs", "users", column: "actor_user_id", on_delete: :restrict
  add_foreign_key "website_form_submissions", "organizations", on_delete: :restrict
  add_foreign_key "website_form_submissions", "tenant_sites", column: ["tenant_site_id", "organization_id", "company_scope_id"], primary_key: ["id", "organization_id", "company_scope_id"], name: "fk_website_form_submissions_site_scope", on_delete: :restrict
  add_foreign_key "work_hour_client_links", "companies", on_delete: :cascade
  add_foreign_key "work_hour_client_links", "invoice_recipients"
  add_foreign_key "work_hour_client_links", "organizations"
  add_foreign_key "work_hour_client_links", "users", column: "linked_by_id"
  add_foreign_key "work_hour_imports", "organizations"
  add_foreign_key "work_hour_imports", "users", column: "requested_by_id"
  add_foreign_key "work_hour_rows", "organizations"
  add_foreign_key "work_hour_rows", "work_hour_imports"
  add_foreign_key "work_hour_staff_links", "employees", on_delete: :cascade
  add_foreign_key "work_hour_staff_links", "organizations"
  add_foreign_key "work_hour_staff_links", "users", column: "linked_by_id"
  add_foreign_key "year_end_acknowledgements", "companies"
  add_foreign_key "year_end_acknowledgements", "users", column: "acknowledged_by_id", on_delete: :nullify
  add_foreign_key "year_end_box12_classifications", "companies", on_delete: :restrict
  add_foreign_key "year_end_box12_classifications", "employees", column: ["employee_id", "company_id"], primary_key: ["id", "company_id"], name: "fk_year_end_box12_employee_tenant", on_delete: :restrict
  add_foreign_key "year_end_box12_classifications", "historical_employee_ytd_balances", column: ["historical_employee_ytd_balance_id", "company_id"], primary_key: ["id", "company_id"], name: "fk_year_end_box12_historical_balance_tenant", on_delete: :restrict
  add_foreign_key "year_end_box12_classifications", "historical_paychecks", column: ["historical_paycheck_id", "company_id"], primary_key: ["id", "company_id"], name: "fk_year_end_box12_historical_paycheck_tenant", on_delete: :restrict
  add_foreign_key "year_end_box12_classifications", "payroll_items", column: ["payroll_item_id", "company_id"], primary_key: ["id", "company_id"], name: "fk_year_end_box12_payroll_item_tenant", on_delete: :restrict
  add_foreign_key "year_end_box12_classifications", "users", column: "reviewed_by_id", on_delete: :nullify
end
