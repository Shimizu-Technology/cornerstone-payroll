# frozen_string_literal: true

require_relative "../db/migrate/support/m3_7_child_companies"
require_relative "../db/migrate/support/login_link_decision_function"
require_relative "../db/migrate/support/login_eligible_link_function"
require_relative "../db/migrate/support/demo_email_approval_function"
require_relative "../db/migrate/support/demo_organization_email_approval_function"
require_relative "../db/migrate/support/demo_shape_migration_functions"
require_relative "../db/migrate/support/payroll_bridge_overlap_evidence_guards"
require_relative "../db/migrate/support/timekeeping_phone_clock_guards"
require_relative "../db/migrate/support/timekeeping_breaks_and_recovery_guards"
require_relative "../db/migrate/support/timekeeping_assignment_guards"
require_relative "../db/migrate/support/timekeeping_practice_choice_guards"
require_relative "../db/migrate/support/timekeeping_kiosk_guards"
require_relative "../db/migrate/support/timekeeping_policy_settings_guards"
require_relative "../db/migrate/support/timekeeping_shift_review_guards"
require_relative "../db/migrate/support/timekeeping_shift_change_request_guards"
require_relative "../db/migrate/support/timekeeping_time_only_guards"
require_relative "../db/migrate/support/timekeeping_work_line_guards"
require_relative "../db/migrate/support/timekeeping_hours_report_export_guards"
require_relative "../db/migrate/support/timekeeping_staff_time_history_guards"
require_relative "../db/migrate/support/timekeeping_time_authority_guards"
require_relative "../db/migrate/support/timekeeping_schedule_board_guards"
require_relative "../db/migrate/support/timekeeping_period_lock_guards"
require_relative "../db/migrate/support/timekeeping_lock_grant_guards"
require_relative "../db/migrate/support/timekeeping_self_approval_grant_guards"
require_relative "../db/migrate/support/timekeeping_leave_request_guards"
require_relative "../db/migrate/support/timekeeping_clock_rule_guards"
require_relative "../db/migrate/support/timekeeping_review_batch_guards"
require_relative "../db/migrate/support/audit_log_append_only_guards"
require_relative "../db/migrate/support/payroll_source_seal_guards"
require_relative "../db/migrate/support/native_time_pay_guards"
require_relative "../db/migrate/support/final_pay_rehearsal_guards"
require_relative "../db/migrate/support/company_organization_move_guard"
require_relative "../db/migrate/support/loan_schedule_guards"
require_relative "../db/migrate/support/isolated_tax_rls_runtime_functions"
require_relative "../db/migrate/support/tax_audit_log_guards"
require_relative "../db/migrate/support/tax_practice_access_guards"
require_relative "../db/migrate/support/tax_client_master_guards"
require_relative "../db/migrate/support/tax_return_workflow_guards"
require_relative "../db/migrate/support/tax_return_review_guards"
require_relative "../db/migrate/support/tax_return_document_guards"
require_relative "../db/migrate/support/tax_return_consent_guards"
require_relative "../db/migrate/support/invoice_tax_practice_origin_guards"
require_relative "../db/migrate/support/practice_operations_guards"
require_relative "../db/migrate/support/tax_transmittal_guards"
require_relative "../db/migrate/support/tax_compliance_template_guards"
require_relative "../db/migrate/support/tax_client_portal_guards"
require_relative "../db/migrate/support/website_module_guards"
require_relative "../db/migrate/support/tax_client_portal_core_guards"
require_relative "../db/migrate/support/books_account_guards"
require_relative "../db/migrate/support/books_signed_entry_guards"
require_relative "../db/migrate/support/books_export_guards"
require_relative "../db/migrate/support/certified_payroll_guards"
require_relative "../db/migrate/support/certified_payroll_line_guards"
require_relative "../db/migrate/support/certified_payroll_report_guards"
require_relative "../db/migrate/support/certified_payroll_signature_guards"
require_relative "../db/migrate/support/certified_payroll_retention_guards"
require_relative "../db/migrate/support/tax_intake_guards"
require_relative "../db/migrate/support/legacy_tax_id_mapping_guards"
require_relative "../db/migrate/support/legacy_tax_redirect_guards"
require_relative "../db/migrate/support/tax_return_bulk_run_guards"
require_relative "../db/migrate/support/external_workforce_history_guards"
require_relative "../db/migrate/support/external_workforce_cutoff_carry_guards"
require_relative "../db/migrate/support/external_workforce_statement_obligation_guards"
require_relative "../db/migrate/support/timekeeping_period_ownership_fence_guards"
require_relative "../db/migrate/support/external_workforce_conversion_guards"
require_relative "../db/migrate/support/timekeeping_handoff_rehearsal_guards"
require_relative "../db/migrate/support/external_workforce_evidence_hold_guards"
require_relative "../db/migrate/support/employee_tin_match_result_guards"
require_relative "../db/migrate/support/check_non_clearing_proof_guards"
require_relative "../db/migrate/support/employee_document_tax_form_guards"
require_relative "../db/migrate/support/tax_portal_invite_batch_guards"
require_relative "../db/migrate/support/tax_bill_sharing_guards"
require_relative "../db/migrate/support/tax_document_request_guards"

# Ruby schema dumps cannot represent PostgreSQL functions and triggers. This
# versioned snapshot restores the current migration-defined guards without
# replaying data migrations or rebuilding any application table.
module DatabaseIntegrity
  PATH = File.expand_path("../db/integrity.sql", __dir__)
  # Function attributes the body comparison can't see. A trigger guard keyed on
  # current_user must stay SECURITY INVOKER with a pinned search_path.
  FUNCTION_ATTRIBUTES = {
    DemoOrganizationEmailApprovalFunction::NAME => DemoOrganizationEmailApprovalFunction::FUNCTION_ATTRIBUTES,
    CompanyOrganizationMoveGuard::FUNCTION_NAME => CompanyOrganizationMoveGuard::FUNCTION_ATTRIBUTES,
    IsolatedTaxRlsRuntimeFunctions::RUNTIME_STATE_NAME => IsolatedTaxRlsRuntimeFunctions::RUNTIME_STATE_ATTRIBUTES,
    TaxAuditLogGuards::TRIGGER_FUNCTION_NAME => TaxAuditLogGuards::TRIGGER_FUNCTION_ATTRIBUTES,
    TaxAuditLogGuards::APPEND_NAME => TaxAuditLogGuards::APPEND_ATTRIBUTES,
    TaxPracticeAccessGuards::DEMO_TRIGGER_FUNCTION_NAME => TaxPracticeAccessGuards::DEMO_TRIGGER_FUNCTION_ATTRIBUTES,
    TaxPracticeAccessGuards::GRANT_LOOKUP_NAME => TaxPracticeAccessGuards::GRANT_LOOKUP_ATTRIBUTES,
    TaxClientMasterGuards::ORGANIZATION_TRIGGER_FUNCTION_NAME => TaxClientMasterGuards::TRIGGER_FUNCTION_ATTRIBUTES,
    TaxClientMasterGuards::INTERNAL_TRIGGER_FUNCTION_NAME => TaxClientMasterGuards::TRIGGER_FUNCTION_ATTRIBUTES,
    TaxClientMasterGuards::EMAIL_MATCH_NAME => TaxClientMasterGuards::FUNCTION_ATTRIBUTES,
    TaxClientMasterGuards::COMPANY_LINKS_NAME => TaxClientMasterGuards::FUNCTION_ATTRIBUTES,
    **TaxReturnWorkflowGuards::FUNCTION_NAMES.to_h { |name| [ name, TaxReturnWorkflowGuards::TRIGGER_FUNCTION_ATTRIBUTES ] },
    **TaxReturnReviewGuards::FUNCTION_NAMES.to_h { |name| [ name, TaxReturnReviewGuards::TRIGGER_FUNCTION_ATTRIBUTES ] },
    **TaxReturnDocumentGuards::FUNCTION_NAMES.to_h { |name| [ name, TaxReturnDocumentGuards::TRIGGER_FUNCTION_ATTRIBUTES ] },
    **TaxReturnConsentGuards::FUNCTION_NAMES.to_h { |name| [ name, TaxReturnConsentGuards::TRIGGER_FUNCTION_ATTRIBUTES ] },
    **InvoiceTaxPracticeOriginGuards::FUNCTION_NAMES.to_h { |name| [ name, InvoiceTaxPracticeOriginGuards::TRIGGER_FUNCTION_ATTRIBUTES ] },
    **PracticeOperationsGuards::FUNCTION_NAMES.to_h { |name| [ name, PracticeOperationsGuards::TRIGGER_FUNCTION_ATTRIBUTES ] },
    **TaxTransmittalGuards::FUNCTION_NAMES.to_h { |name| [ name, TaxTransmittalGuards::TRIGGER_FUNCTION_ATTRIBUTES ] },
    **TaxComplianceTemplateGuards::FUNCTION_NAMES.to_h { |name| [ name, TaxComplianceTemplateGuards::TRIGGER_FUNCTION_ATTRIBUTES ] },
    TaxComplianceTemplateGuards::REGION_POLICY_LOOKUP_NAME => TaxComplianceTemplateGuards::REGION_POLICY_LOOKUP_ATTRIBUTES,
    TaxClientPortalGuards::LINKS_FOR_USER_NAME => TaxClientPortalGuards::FUNCTION_ATTRIBUTES,
    TaxClientPortalGuards::INVITE_BY_DIGEST_NAME => TaxClientPortalGuards::FUNCTION_ATTRIBUTES,
    WebsiteModuleGuards::AUDIT_TRIGGER_FUNCTION_NAME => WebsiteModuleGuards::TRIGGER_FUNCTION_ATTRIBUTES,
    WebsiteModuleGuards::SITE_GUARD_FUNCTION_NAME => WebsiteModuleGuards::TRIGGER_FUNCTION_ATTRIBUTES,
    WebsiteModuleGuards::APPEND_NAME => WebsiteModuleGuards::SECURITY_DEFINER_ATTRIBUTES,
    WebsiteModuleGuards::DOMAIN_RESOLVE_NAME => WebsiteModuleGuards::SECURITY_DEFINER_ATTRIBUTES,
    TaxClientPortalCoreGuards::GUARD_FUNCTION_NAME => TaxClientPortalCoreGuards::TRIGGER_FUNCTION_ATTRIBUTES,
    **BooksAccountGuards::FUNCTION_NAMES.to_h { |name| [ name, BooksAccountGuards::TRIGGER_FUNCTION_ATTRIBUTES ] },
    **BooksSignedEntryGuards::FUNCTION_NAMES.to_h { |name| [ name, BooksSignedEntryGuards::TRIGGER_FUNCTION_ATTRIBUTES ] },
    **BooksExportGuards::FUNCTION_NAMES.to_h { |name| [ name, BooksExportGuards::TRIGGER_FUNCTION_ATTRIBUTES ] },
    CertifiedPayrollGuards::TRIGGER_FUNCTION_NAME => CertifiedPayrollGuards::TRIGGER_FUNCTION_ATTRIBUTES,
    **CertifiedPayrollGuards::PROJECT_TRIGGER_FUNCTION_NAMES.to_h { |name| [ name, CertifiedPayrollGuards::TRIGGER_FUNCTION_ATTRIBUTES ] },
    **CertifiedPayrollGuards::WD_TRIGGER_FUNCTION_NAMES.to_h { |name| [ name, CertifiedPayrollGuards::TRIGGER_FUNCTION_ATTRIBUTES ] },
    CertifiedPayrollGuards::TIME_ENTRY_TRIGGER_FUNCTION_NAME => CertifiedPayrollGuards::TRIGGER_FUNCTION_ATTRIBUTES,
    CertifiedPayrollGuards::CCPWR_TRIGGER_FUNCTION_NAME => CertifiedPayrollGuards::TRIGGER_FUNCTION_ATTRIBUTES,
    **CertifiedPayrollLineGuards::FUNCTION_NAMES.to_h { |name| [ name, CertifiedPayrollLineGuards::TRIGGER_FUNCTION_ATTRIBUTES ] },
    CertifiedPayrollReportGuards::TRIGGER_FUNCTION_NAME => CertifiedPayrollReportGuards::TRIGGER_FUNCTION_ATTRIBUTES,
    **CertifiedPayrollSignatureGuards::FUNCTION_NAMES.to_h { |name| [ name, CertifiedPayrollSignatureGuards::TRIGGER_FUNCTION_ATTRIBUTES ] },
    **CertifiedPayrollRetentionGuards::INVOKER_FUNCTION_NAMES.to_h { |name| [ name, CertifiedPayrollRetentionGuards::TRIGGER_FUNCTION_ATTRIBUTES ] },
    CertifiedPayrollRetentionGuards::HELD_KEY => CertifiedPayrollRetentionGuards::HELD_KEY_FUNCTION_ATTRIBUTES,
    CertifiedPayrollRetentionGuards::EMPLOYEE_FUNCTION_NAME => CertifiedPayrollRetentionGuards::TRIGGER_FUNCTION_ATTRIBUTES,
    CertifiedPayrollRetentionGuards::EMPLOYEE_HOLD_FUNCTION => CertifiedPayrollRetentionGuards::TRIGGER_FUNCTION_ATTRIBUTES,
    CertifiedPayrollRetentionGuards::EMPLOYEE_SSN_BLANK_FUNCTION => CertifiedPayrollRetentionGuards::TRIGGER_FUNCTION_ATTRIBUTES,
    TaxIntakeGuards::GUARD_FUNCTION_NAME => TaxIntakeGuards::TRIGGER_FUNCTION_ATTRIBUTES,
    **TaxBillSharingGuards::FUNCTION_NAMES.to_h { |name| [ name, TaxBillSharingGuards::TRIGGER_FUNCTION_ATTRIBUTES ] },
    TaxBillSharingGuards::INSTRUCTIONS_NAME => TaxBillSharingGuards::INSTRUCTIONS_ATTRIBUTES,
    LegacyTaxIdMappingGuards::GUARD_FUNCTION_NAME => LegacyTaxIdMappingGuards::TRIGGER_FUNCTION_ATTRIBUTES,
    TimekeepingWorkLineGuards::NATIVE_ID_FUNCTION_NAME => TimekeepingWorkLineGuards::TRIGGER_FUNCTION_ATTRIBUTES,
    LegacyTaxRedirectGuards::LOOKUP_NAME => LegacyTaxRedirectGuards::LOOKUP_ATTRIBUTES,
    EmployeeDocumentTaxFormGuards::FUNCTION_NAME => EmployeeDocumentTaxFormGuards::FUNCTION_ATTRIBUTES,
    **TaxDocumentRequestGuards::FUNCTION_NAMES.to_h { |name| [ name, TaxDocumentRequestGuards::TRIGGER_FUNCTION_ATTRIBUTES ] }
  }.freeze

  def self.install!(connection = ActiveRecord::Base.connection)
    raise "Payroll database integrity requires PostgreSQL" unless connection.adapter_name == "PostgreSQL"
    connection.transaction do
      connection.execute(snapshot_sql(connection))
      verify!(connection)
    end
    true
  end

  def self.verify!(connection = ActiveRecord::Base.connection)
    sql = snapshot_sql(connection)
    expected = sql.scan(/CREATE (?:OR REPLACE )?(?:CONSTRAINT )?TRIGGER\s+(\w+).*?\bON\s+(\w+)/m).uniq
    actual = connection.select_rows(<<~SQL)
      SELECT t.tgname, c.relname FROM pg_trigger t
      JOIN pg_class c ON c.oid = t.tgrelid
      JOIN pg_namespace n ON n.oid = c.relnamespace
      WHERE n.nspname = current_schema() AND NOT t.tgisinternal AND t.tgenabled IN ('O', 'A')
    SQL
    missing = expected - actual
    raise "Payroll database integrity guards missing: #{missing.map(&:first).join(', ')}" if missing.any?
    namespace = connection.select_value("SELECT current_schema()")
    expected_triggers = sql.scan(/CREATE (?:OR REPLACE )?((?:CONSTRAINT )?TRIGGER)\s+(\w+)(.*?);/m).to_h do |kind, name, definition|
      [ name, normalize_trigger("CREATE #{kind} #{name}#{definition}", namespace) ]
    end
    installed_triggers = connection.select_rows(<<~SQL).to_h
      SELECT t.tgname, pg_get_triggerdef(t.oid) FROM pg_trigger t
      JOIN pg_class c ON c.oid = t.tgrelid
      JOIN pg_namespace n ON n.oid = c.relnamespace
      WHERE n.nspname = current_schema() AND NOT t.tgisinternal
    SQL
    changed = expected_triggers.reject { |name, definition| normalize_trigger(installed_triggers.fetch(name), namespace) == definition }.keys
    raise "Payroll database integrity trigger definitions differ: #{changed.join(', ')}" if changed.any?
    declarations = sql.scan(/CREATE OR REPLACE FUNCTION\s+(\w+)/).flatten
    definitions = sql.scan(/CREATE OR REPLACE FUNCTION\s+(\w+)\([^)]*\)(.*?)(\$[a-zA-Z0-9_]*\$)(.*?)\3(.*?);/m)
    unless definitions.map(&:first) == declarations
      raise "Payroll integrity snapshot contains an unrecognized function definition"
    end
    expected_functions = definitions.to_h do |name, header, _delimiter, body, tail|
      language = "#{header} #{tail}"[/LANGUAGE\s+(\w+)/, 1]
      raise "Payroll integrity function language missing: #{name}" unless language
      [ name, [ body.strip, language ] ]
    end
    functions = connection.select_rows(<<~SQL).to_h { |name, body, language| [ name, [ body.strip, language ] ] }
      SELECT p.proname, p.prosrc, l.lanname FROM pg_proc p
      JOIN pg_namespace n ON n.oid = p.pronamespace
      JOIN pg_language l ON l.oid = p.prolang
      WHERE n.nspname = current_schema()
    SQL
    altered = expected_functions.reject { |name, definition| functions[name] == definition }.keys
    raise "Payroll database integrity functions differ: #{altered.join(', ')}" if altered.any?
    canonical_namespace = connection.select_value("SELECT quote_ident(current_schema())")
    function_attributes = FUNCTION_ATTRIBUTES.merge(
      NativeTimePayGuards::AUTHORIZATION_INSERT_FUNCTION_NAME =>
        NativeTimePayGuards.authorization_insert_function_attributes(canonical_namespace),
      FinalPayRehearsalGuards::INSERT_FUNCTION_NAME => FinalPayRehearsalGuards.insert_function_attributes(canonical_namespace)
    )
    drifted = function_attributes.reject do |name, attributes|
      config = attributes.fetch(:config).map { |setting| connection.quote(setting) }.join(", ")
      connection.select_value(<<~SQL) == true
        SELECT p.prosecdef = #{attributes.fetch(:security_definer)} AND coalesce(p.proconfig, '{}') = ARRAY[#{config}]::text[]
        FROM pg_proc p JOIN pg_namespace n ON n.oid = p.pronamespace
        WHERE n.nspname = current_schema() AND p.proname = #{connection.quote(name)}
      SQL
    end.keys
    raise "Payroll database integrity function attributes differ: #{drifted.join(', ')}" if drifted.any?
    true
  end

  # The login link decision reads only from the schema it's installed into.
  def self.snapshot_sql(connection = ActiveRecord::Base.connection)
    schema = connection.select_value("SELECT current_schema()")
    File.read(PATH) + M3_7ChildCompanies.schema_sql + LoginLinkDecisionFunction.schema_sql(schema) +
      LoginEligibleLinkFunction.schema_sql(schema) + DemoEmailApprovalFunction.schema_sql(schema) +
      DemoOrganizationEmailApprovalFunction.schema_sql(schema) +
      DemoShapeMigrationFunctions.schema_sql(schema, include_agency_notices: true, include_form_941x: true, include_w2c: true) +
      PayrollBridgeOverlapEvidenceGuards.schema_sql + TimekeepingPhoneClockGuards.schema_sql(include_worker_undo: true, include_withdrawal: true) +
      TimekeepingBreaksAndRecoveryGuards.schema_sql(include_kiosk: true, include_worker_undo: true, include_meal_minimum: true) +
      TimekeepingAssignmentGuards.schema_sql +
      TimekeepingKioskGuards.schema_sql(include_lock_events: true, include_settings: true, include_session_extension: true,
        include_delivery: true, include_leaving_reports: true) +
      TimekeepingPolicySettingsGuards.schema_sql +
      TimekeepingShiftReviewGuards.schema_sql +
      TimekeepingShiftChangeRequestGuards.schema_sql +
      TimekeepingTimeOnlyGuards.schema_sql +
      TimekeepingPracticeChoiceGuards.schema_sql +
      TimekeepingWorkLineGuards.schema_sql(include_native_ids: true) +
      TimekeepingHoursReportExportGuards.schema_sql +
      TimekeepingStaffTimeHistoryGuards.schema_sql +
      TimekeepingTimeAuthorityGuards.schema_sql +
      TimekeepingScheduleBoardGuards.schema_sql +
      TimekeepingPeriodLockGuards.schema_sql(with_actor_kinds: true) +
      TimekeepingLockGrantGuards.schema_sql +
      TimekeepingSelfApprovalGrantGuards.schema_sql +
      TimekeepingLeaveRequestGuards.schema_sql +
      PayrollSourceSealGuards.schema_sql +
      PayrollSourceSealGuards.confirmation_schema_sql +
      NativeTimePayGuards.schema_sql(allow_real_companies: true, schema: schema) +
      FinalPayRehearsalGuards.schema_sql(allow_real_companies: true, schema: schema) +
      TimekeepingClockRuleGuards.schema_sql +
      TimekeepingReviewBatchGuards.schema_sql +
      AuditLogAppendOnlyGuards.schema_sql(schema) +
      CompanyOrganizationMoveGuard.schema_sql(schema) +
      LoanScheduleGuards.schema_sql +
      IsolatedTaxRlsRuntimeFunctions.schema_sql(schema) +
      TaxAuditLogGuards.schema_sql(schema) +
      TaxPracticeAccessGuards.schema_sql(schema) +
      TaxClientMasterGuards.schema_sql(schema, include_website: true) +
      TaxReturnWorkflowGuards.schema_sql(schema, include_legacy_source_id: true) +
      TaxReturnReviewGuards.schema_sql(schema) +
      TaxReturnDocumentGuards.schema_sql(schema, include_intake: true, include_legacy_source_id: true) +
      TaxReturnConsentGuards.schema_sql(schema, include_rendered_text: true, include_paper_on_file: true) +
      InvoiceTaxPracticeOriginGuards.schema_sql(schema) +
      PracticeOperationsGuards.schema_sql(schema) +
      TaxTransmittalGuards.schema_sql(schema) +
      TaxComplianceTemplateGuards.schema_sql(schema) +
      TaxClientPortalGuards.schema_sql(schema) +
      WebsiteModuleGuards.schema_sql(schema) +
      TaxClientPortalCoreGuards.schema_sql(schema) +
      BooksAccountGuards.schema_sql +
      BooksSignedEntryGuards.schema_sql(schema) +
      BooksExportGuards.schema_sql +
      CertifiedPayrollGuards.schema_sql(schema) +
      CertifiedPayrollGuards.project_schema_sql(retention_lock: true) +
      CertifiedPayrollGuards.wd_schema_sql(schema, retention_lock: true) +
      CertifiedPayrollGuards.time_entry_schema_sql(schema) +
      CertifiedPayrollGuards.ccpwr_schema_sql(schema) +
      CertifiedPayrollLineGuards.schema_sql(schema) +
      CertifiedPayrollSignatureGuards.schema_sql(schema, retention_lock: true) +
      CertifiedPayrollReportGuards.schema_sql(schema, require_signature: true, retention_lock: true) +
      CertifiedPayrollRetentionGuards.schema_sql(schema, include_lines: true) +
      CertifiedPayrollRetentionGuards.employee_schema_sql(schema) +
      TaxIntakeGuards.schema_sql(schema, include_legacy_source_id: true) +
      LegacyTaxIdMappingGuards.schema_sql(schema) +
      LegacyTaxRedirectGuards.schema_sql(schema) +
      TaxReturnBulkRunGuards.schema_sql(schema) +
      ExternalWorkforceHistoryGuards.schema_sql +
      ExternalWorkforceCutoffCarryGuards.schema_sql +
      ExternalWorkforceStatementObligationGuards.schema_sql +
      TimekeepingPeriodOwnershipFenceGuards.schema_sql +
      ExternalWorkforceConversionGuards.schema_sql +
      TimekeepingHandoffRehearsalGuards.schema_sql +
      ExternalWorkforceEvidenceHoldGuards.schema_sql +
      CheckNonClearingProofGuards.schema_sql +
      EmployeeTinMatchResultGuards.schema_sql +
      EmployeeDocumentTaxFormGuards.schema_sql +
      TaxPortalInviteBatchGuards.schema_sql +
      TaxBillSharingGuards.schema_sql(schema) +
      TaxDocumentRequestGuards.schema_sql(schema)
  end

  def self.normalize_trigger(definition, namespace)
    # PostgreSQL qualifies table names and canonicalizes event order. Preserve
    # every other clause, including UPDATE columns, row/statement scope,
    # predicate and invoked function, so a rewired named guard cannot pass.
    definition.gsub(/(?:#{Regexp.escape(namespace)}|#{Regexp.escape(%("#{namespace}"))})\./, "")
      .gsub(/\s+/, " ").strip.sub(/;\z/, "")
      .sub(/\b(BEFORE|AFTER|INSTEAD OF) (.*?) ON /) { "#{$1} #{$2.split(' OR ').sort.join(' OR ')} ON " }
  end

  module SchemaDefinition
    def define(*args, **options, &block)
      # Rails temporarily selects the schema target pool while loading each
      # database. Secondary Solid Cache/Queue/Cable schemas have no payroll tables.
      schema_pool = connection_pool
      return super unless schema_pool.db_config.primary?

      TenantScope.as_system(reason: "Load the primary database schema") do
        result = super
        schema_pool.with_connection do |connection|
          DatabaseIntegrity.install!(connection)
          RlsDatabase.install!(connection)
        end
        result
      end
    end
  end
end
