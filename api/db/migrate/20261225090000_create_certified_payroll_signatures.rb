# frozen_string_literal: true

require_relative "support/certified_payroll_report_guards"
require_relative "support/certified_payroll_signature_guards"

# Certified payroll CP-1.7 (docs/certified-payroll/BUILD_PLAN.md, SPEC.md §4.4
# item 13, §6 item 2): the Statement of Compliance signature.
#
# certified_payroll_certifying_officials: the people a company designates to
# sign its weekly certified payrolls, with the title, phone and email the
# WH-347 prints. Revoked, never deleted.
#
# certified_payroll_signatures: one per report, on the EmployeeW4Signature
# pattern (ceremony version and digest, payload, PDF and session SHA-256,
# auth_level second_factor). An electronic signature stores the stamped
# WH-347; a wet signature stores the signed scan. Never changed or removed.
#
# The reports guard is reinstalled with require_signature: ready_for_signature
# -> signed now needs the report's one signature row.
#
# Additive: two tables under the standard company RLS policy (EXPECT_RLS
# 333 -> 335). Nothing writes to them unless the demo-only
# payroll.certified_payroll switch is open. down refuses while any signature
# exists (29 CFR 5.5(a)(3)(i)).
class CreateCertifiedPayrollSignatures < ActiveRecord::Migration[8.1]
  OFFICIALS = :certified_payroll_certifying_officials
  SIGNATURES = :certified_payroll_signatures
  ROLLBACK_LOCK_ORDER = %i[
    companies users certified_payroll_reports certified_payroll_certifying_officials certified_payroll_signatures
  ].freeze
  HEX = "'^[0-9a-f]{64}$'"

  def up
    execute "SET LOCAL lock_timeout = '5s'"

    create_table OFFICIALS do |t|
      t.bigint :company_id, null: false
      t.bigint :user_id, null: false
      t.string :title, null: false, limit: 120
      t.string :phone, null: false, limit: 40
      t.string :email, null: false, limit: 255
      t.datetime :designated_at, null: false
      t.bigint :designated_by_user_id, null: false
      t.datetime :revoked_at
      t.bigint :revoked_by_user_id
      t.timestamps null: false

      t.index %i[id company_id], unique: true, name: "idx_certified_officials_tenant_key"
      t.index %i[id company_id user_id], unique: true, name: "idx_certified_officials_signer_key"
      t.index %i[company_id user_id], unique: true, where: "revoked_at IS NULL", name: "idx_certified_officials_active_user"
      t.index :user_id, name: "idx_certified_officials_user"
      t.index :designated_by_user_id, name: "idx_certified_officials_designated_by"
      t.index :revoked_by_user_id, where: "revoked_by_user_id IS NOT NULL", name: "idx_certified_officials_revoked_by"

      t.check_constraint "btrim(title) <> '' AND btrim(phone) <> '' AND btrim(email) <> ''", name: "certified_officials_details_check"
      t.check_constraint "(revoked_at IS NULL) = (revoked_by_user_id IS NULL)", name: "certified_officials_revoked_pair_check"
    end

    add_foreign_key OFFICIALS, :companies, on_delete: :restrict
    add_foreign_key OFFICIALS, :users, column: :user_id, name: "fk_certified_officials_user", on_delete: :restrict
    add_foreign_key OFFICIALS, :users, column: :designated_by_user_id, name: "fk_certified_officials_designated_by", on_delete: :restrict
    add_foreign_key OFFICIALS, :users, column: :revoked_by_user_id, name: "fk_certified_officials_revoked_by", on_delete: :restrict

    create_table SIGNATURES do |t|
      t.bigint :company_id, null: false
      t.bigint :certified_payroll_report_id, null: false
      t.bigint :certifying_official_id, null: false
      t.bigint :signer_user_id, null: false
      # electronic: signed in the app, the stamped WH-347 stored. wet: signed in ink, the uploaded scan stored.
      t.string :signing_method, null: false, limit: 20
      t.string :ceremony_version, null: false, limit: 60
      t.string :ceremony_digest, null: false, limit: 64
      t.jsonb :payload, null: false
      t.string :payload_sha256, null: false, limit: 64
      t.string :snapshot_sha256, null: false, limit: 64
      t.string :session_ref_sha256, null: false, limit: 64
      t.string :auth_level, null: false, limit: 30
      t.datetime :second_factor_verified_at, null: false
      t.string :signer_typed_name, null: false, limit: 120
      t.string :signer_title, null: false, limit: 120
      t.string :signer_phone, null: false, limit: 40
      t.string :signer_email, null: false, limit: 255
      # The six Statement of Compliance boxes as signed, and the official's own answer for box 5 (fringe benefits).
      t.jsonb :statement_boxes, null: false
      t.boolean :box5_fringe_benefits, null: false
      t.boolean :box5_confirmed, null: false
      # The DOL form the report was drawn on (CertifiedPayroll::ReportFormats) and the renderer that drew it.
      t.string :form_version, null: false, limit: 40
      t.string :form_template_sha256, null: false, limit: 64
      t.string :renderer_version, null: false, limit: 40
      # The stored document: the stamped WH-347 (electronic) or the signed scan (wet).
      t.string :pdf_storage_key, null: false, limit: 500
      t.string :pdf_sha256, null: false, limit: 64
      t.string :pdf_content_type, null: false, limit: 60
      t.bigint :pdf_byte_size, null: false
      t.string :original_filename, limit: 255
      t.datetime :signed_at, null: false
      t.string :ip_address, null: false, limit: 64
      t.string :user_agent, limit: 1024
      t.datetime :created_at, null: false

      t.index :certified_payroll_report_id, unique: true, name: "idx_certified_signatures_report"
      t.index %i[certified_payroll_report_id company_id], name: "idx_certified_signatures_report_tenant"
      t.index %i[certifying_official_id company_id signer_user_id], name: "idx_certified_signatures_official"
      t.index :signer_user_id, name: "idx_certified_signatures_signer"
      t.index :pdf_storage_key, unique: true, name: "idx_certified_signatures_storage_key"

      t.check_constraint "signing_method IN ('electronic', 'wet')", name: "certified_signatures_method_check"
      t.check_constraint "auth_level = 'second_factor'", name: "certified_signatures_auth_check"
      t.check_constraint "box5_confirmed", name: "certified_signatures_box5_check"
      t.check_constraint <<~SQL.squish, name: "certified_signatures_digest_check"
        ceremony_digest ~ #{HEX} AND payload_sha256 ~ #{HEX} AND snapshot_sha256 ~ #{HEX}
        AND session_ref_sha256 ~ #{HEX} AND pdf_sha256 ~ #{HEX} AND form_template_sha256 ~ #{HEX}
      SQL
      t.check_constraint <<~SQL.squish, name: "certified_signatures_boxes_check"
        jsonb_typeof(statement_boxes) = 'array' AND jsonb_array_length(statement_boxes) = 6
        AND statement_boxes->4 = to_jsonb(box5_fringe_benefits) AND jsonb_typeof(payload) = 'object'
      SQL
      t.check_constraint "btrim(signer_typed_name) <> '' AND btrim(signer_title) <> ''", name: "certified_signatures_signer_check"
      # Verified within the step-up window (MfaPolicy::STEP_UP_MAX_AGE_MINUTES, 10 when written) before signing.
      t.check_constraint "second_factor_verified_at <= signed_at AND second_factor_verified_at >= signed_at - interval '10 minutes'",
        name: "certified_signatures_factor_order_check"
      t.check_constraint "pdf_byte_size > 0 AND pdf_storage_key !~ '://'", name: "certified_signatures_document_check"
      t.check_constraint <<~SQL.squish, name: "certified_signatures_document_type_check"
        (signing_method = 'electronic' AND pdf_content_type = 'application/pdf')
        OR (signing_method = 'wet' AND pdf_content_type IN ('application/pdf', 'image/png', 'image/jpeg'))
      SQL
    end

    add_foreign_key SIGNATURES, :companies, on_delete: :restrict
    add_foreign_key SIGNATURES, :certified_payroll_reports, column: %i[certified_payroll_report_id company_id],
      primary_key: %i[id company_id], name: "fk_certified_signatures_report", on_delete: :restrict
    add_foreign_key SIGNATURES, OFFICIALS, column: %i[certifying_official_id company_id signer_user_id],
      primary_key: %i[id company_id user_id], name: "fk_certified_signatures_official", on_delete: :restrict
    add_foreign_key SIGNATURES, :users, column: :signer_user_id, name: "fk_certified_signatures_signer", on_delete: :restrict

    schema = connection.select_value("SELECT current_schema()")
    execute CertifiedPayrollSignatureGuards.schema_sql(schema)
    execute CertifiedPayrollReportGuards.schema_sql(schema, require_signature: true)
    install_rls_policies
  end

  def down
    execute "SET LOCAL lock_timeout = '5s'"
    execute "SET LOCAL row_security = off"
    execute "LOCK TABLE #{SIGNATURES} IN SHARE MODE NOWAIT"
    if connection.select_value("SELECT EXISTS (SELECT 1 FROM #{SIGNATURES})")
      raise ActiveRecord::IrreversibleMigration,
        "Statement of Compliance signatures must be retained (29 CFR 5.5(a)(3)(i)), so this schema stays: roll forward. " \
        "If application code must go back past CP-1.7, first close the payroll.certified_payroll module switch for every " \
        "company with a signature, so older code can't serve DRAFT PDFs for signed reports; reopen it only on a " \
        "signature-aware build."
    end

    execute "LOCK TABLE #{ROLLBACK_LOCK_ORDER.join(', ')} IN ACCESS EXCLUSIVE MODE NOWAIT"
    execute CertifiedPayrollReportGuards.schema_sql(connection.select_value("SELECT current_schema()"))
    execute CertifiedPayrollSignatureGuards.drop_sql
    drop_table SIGNATURES
    drop_table OFFICIALS
  end

  private

  def install_rls_policies
    execute File.read(Rails.root.join("db/rls_policies.sql"))
    enforced = connection.select_value("SELECT relrowsecurity FROM pg_class WHERE oid = 'non_employee_checks'::regclass")
    [ OFFICIALS, SIGNATURES ].each do |table|
      execute "SELECT pg_temp.install_company_policy(current_schema(), '#{table}', NULL, NULL, false)"
      next unless enforced

      execute "ALTER TABLE #{table} ENABLE ROW LEVEL SECURITY"
      execute "ALTER TABLE #{table} FORCE ROW LEVEL SECURITY"
    end
  end
end
