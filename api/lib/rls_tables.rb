# frozen_string_literal: true

require "set"

# Milestone 3 build plan §2.1, plus employee notes and payroll history review.
module RlsTables
  RLS_PROTECTED_TABLES = %w[
    accounting_handoff_measurements admin_overrides agency_notice_documents agency_notice_events agency_notices
    aire_history_operations aire_history_reviews aire_payroll_calendar_periods
    aire_payroll_cutoff_overrides aire_payroll_entry_acknowledgements
    aire_verified_history_rollout_receipts audit_logs
    books_account_choices books_accounts books_export_batch_entries books_export_batches books_export_settings
    books_journal_numbers books_signed_entries books_signed_entry_events
    certified_payroll_certifying_officials certified_payroll_classifications
    certified_payroll_portal_mappings certified_payroll_project_regimes certified_payroll_projects certified_payroll_reports
    certified_payroll_signatures certified_payroll_time_entries
    certified_payroll_wage_determinations certified_payroll_wd_rates
    check_catch_up_previews check_catch_ups check_events check_non_clearing_proofs check_payees
    check_payment_templates check_print_generations
    check_print_runs check_reconciliation_events check_signoff_sheets
    check_supersession_rollout_approvals client_documents client_operating_profiles
    client_portal_messages client_portal_threads company_checklist_item_overrides company_credential_types company_entitlements company_fulfillment_step_defaults company_help_contacts company_hr_task_options company_job_roles company_module_switches company_pay_schedules company_policies company_policy_versions company_workweeks
    company_ytd_totals daily_time_records deduction_types delivery_consents delivery_preferences demo_access_settings demo_email_approvals demo_organization_email_approvals demo_shape_conversions department_ytd_totals departments
    direct_deposit_payment_confirmations employee_account_links employee_app_activations employee_app_clerk_revocations
    employee_app_invite_group_results employee_app_invite_groups
    employee_change_requests employee_compensation_changes employee_configuration_review_resolutions employee_contact_changes_to_confirm employee_credentials employee_deductions
    employee_document_notices employee_document_requirement_events employee_document_requirements employee_documents employee_email_change_notices employee_emergency_contacts employee_hr_task_events employee_hr_tasks employee_i9_records employee_loan_schedule_entries employee_loans employee_notes
    employee_payroll_fields employee_readiness_overrides employee_retirement_elections employee_retirement_year_inputs
    employee_form_searches employee_signed_form_upload_scans employee_signed_form_uploads employee_status_events employee_tax_id_history employee_tin_match_results employee_tipped_occupations employee_verification_items employee_w4_assisted_sessions employee_w4_drafts employee_w4_elections employee_w4_invites employee_w4_signatures employee_w9_invites employee_w9_review_requests employee_w9_submissions employee_wage_rate_versions
    employee_wage_rates employee_withholding_letters employee_work_profiles employee_year_fica_source_reviews employee_ytd_totals
    employees external_workforce_conversion_items external_workforce_conversion_links external_workforce_conversion_runs
    external_workforce_cutoff_carry_records external_workforce_cutoff_carry_runs external_workforce_evidence_holds
    external_workforce_identity_mappings
    external_workforce_payroll_obligations external_workforce_snapshot_records external_workforce_snapshots
    external_workforce_statement_imports external_workforce_statement_records
    federal_deposit_schedule_determinations federal_deposit_schedule_second_reviews form500_filings form_1099_filing_readinesses form_941x_corrections general_transmittal_artifacts
    general_transmittal_items general_transmittals historical_client_bootstraps
    historical_employee_ytd_balances historical_import_batches historical_import_cutover_reviews
    historical_import_source_files historical_pay_periods historical_paycheck_adjustment_events
    historical_paycheck_adjustments historical_paycheck_fica_basis_proofs historical_paychecks
    historical_tax_wage_reports historical_workers historical_ytd_bridges loan_transactions
    native_time_pay_applications native_time_pay_authorizations
    new_hire_report_submission_items new_hire_report_submissions
    non_employee_check_edits non_employee_check_line_items non_employee_check_supersessions
    non_employee_checks onboarding_form_batches onboarding_form_requests onboarding_form_sends onboarding_form_settings organization_compliance_clearances organization_config_defaults organization_entitlements organization_fulfillment_step_defaults organization_module_switches
    pay_component_tax_rules pay_period_correction_events pay_period_custom_checklist_items
    pay_period_fulfillment_step_events pay_period_fulfillment_steps
    pay_period_excluded_employees pay_period_loan_schedule_decisions pay_period_verification_acknowledgements pay_period_worksheet_drafts pay_periods payroll_bridge_overlap_decisions payroll_bridge_overlap_heads payroll_entry_resolutions payroll_field_definitions
    payroll_filing_events payroll_filing_records payroll_filing_responsibilities payroll_go_live_reviews
    payroll_history_review_items payroll_imports payroll_intake_documents payroll_intake_rows
    payroll_intake_sessions payroll_item_certified_lines payroll_item_deductions payroll_item_earnings payroll_item_fica_basis_proofs
    payroll_item_field_entries payroll_item_legacy_dispositions payroll_item_loan_schedule_lines payroll_items
    payroll_late_correction_deliveries payroll_late_correction_dispositions payroll_liability_check_allocations payroll_liability_entries payroll_liability_obligation_due_dates
    payroll_liability_postings payroll_parallel_run_reviews payroll_reminder_configs
    payroll_reminder_logs payroll_review_packages payroll_run_receipts payroll_source_seals payroll_standing_changes payroll_submission_documents
    payroll_submission_drafts payroll_submission_imports payroll_submission_periods
    payroll_submission_status_events payroll_submissions payroll_time_allocations policy_acknowledgments portal_file_requests
    portal_message_attachments portal_notification_deliveries portal_notification_events
    portal_notification_recipients portal_upload_cleanups practice_sessions prior_provider_history_drafts
    prior_provider_history_onboardings punch_entries quarterly_compliance_packets
    release_note_reads release_note_screenshot_cleanups release_note_screenshots release_notes
    remittance_settlement_applications remittance_settlements tax_staff_access_grants
    time_tracking_category_mappings time_tracking_classification_reconciliations
    time_tracking_correction_dispositions time_tracking_delegations time_tracking_earning_choices
    time_tracking_employee_mappings time_tracking_entry_allocations
    time_tracking_financial_correction_links time_tracking_imports time_tracking_late_hours_runs
    time_tracking_legacy_identity_bindings time_tracking_manual_allocations time_tracking_sources
    timecards timekeeping_break_types timekeeping_breaks timekeeping_clock_actions timekeeping_clock_rules timekeeping_clock_subjects
    timekeeping_cutoff_acknowledgements timekeeping_cutoff_events timekeeping_cutoff_reminder_deliveries timekeeping_cutoffs
    timekeeping_final_pay_rehearsal_events timekeeping_final_pay_rehearsals
    timekeeping_handoff_rehearsal_items timekeeping_handoff_rehearsals
    timekeeping_history_entry_revisions timekeeping_history_exports timekeeping_history_imports
    timekeeping_history_practice_references timekeeping_history_reconciliation_items
    timekeeping_hours_report_exports timekeeping_kiosk_action_intent_reviews timekeeping_kiosk_action_intents timekeeping_kiosk_devices
    timekeeping_kiosk_leaving_reports timekeeping_kiosk_legacy_pins timekeeping_kiosk_lock_events timekeeping_kiosk_sessions
    timekeeping_kiosk_settings
    timekeeping_kiosk_worker_credentials timekeeping_leave_request_events timekeeping_leave_requests
    timekeeping_location_policies timekeeping_lock_grants timekeeping_period_locks
    timekeeping_period_ownership_fence_events timekeeping_period_ownership_fences timekeeping_policy_settings
    timekeeping_practice_choice_syncs timekeeping_practice_choices
    timekeeping_punches timekeeping_recovery_events timekeeping_review_batches timekeeping_review_group_reviewers
    timekeeping_review_groups timekeeping_schedule_presets timekeeping_scheduled_shifts
    timekeeping_schedules timekeeping_self_approval_grants timekeeping_shift_attendances timekeeping_shift_auto_closures timekeeping_shift_change_requests timekeeping_shift_corrections
    timekeeping_shift_exceptions timekeeping_shift_review_decisions timekeeping_shifts
    timekeeping_sites timekeeping_time_authority_boundaries timekeeping_time_only_entries timekeeping_time_only_grants timekeeping_work_categories
    timekeeping_work_attributions timekeeping_work_category_switches timekeeping_work_choice_records timekeeping_work_detail_settings
    timekeeping_work_lines timekeeping_work_log_revisions timekeeping_work_logs timekeeping_worker_assignment_categories
    timekeeping_worker_assignment_sites timekeeping_worker_assignments
    training_replay_benchmarks transmittals view_as_grants w2_filing_readinesses w2c_correction_batches
    w2c_correction_items w4_ceremony_versions
    wage_delivery_attestations worker_statement_links worker_statement_requests year_end_acknowledgements
    year_end_box12_classifications
  ].freeze

  # Child => [parent, foreign key]
  RLS_PARENT_PROTECTED_TABLES = {
    "aire_payroll_acknowledgements" => %w[time_tracking_imports time_tracking_import_id].freeze,
    "aire_payroll_calendar_publications" => %w[aire_payroll_calendar_periods aire_payroll_calendar_period_id].freeze,
    "aire_payroll_events" => %w[time_tracking_sources time_tracking_source_id].freeze,
    "historical_client_bootstrap_dispatches" => %w[historical_client_bootstraps historical_client_bootstrap_id].freeze,
    "payroll_submission_period_read_receipts" => %w[payroll_submission_periods payroll_submission_period_id].freeze,
    "portal_document_read_receipts" => %w[client_documents client_document_id].freeze,
    "portal_thread_read_receipts" => %w[client_portal_threads client_portal_thread_id].freeze,
    "quarterly_compliance_tasks" => %w[quarterly_compliance_packets quarterly_compliance_packet_id].freeze,
    "time_tracking_correction_receipts" => %w[time_tracking_correction_dispositions time_tracking_correction_disposition_id].freeze,
    "time_tracking_lock_rollout_selections" => %w[time_tracking_sources time_tracking_source_id].freeze
  }.freeze

  RLS_EXEMPT_TABLES = %w[
    cable_connection_tickets client_profitability_settings companies company_assignments
    employee_app_early_access_windows employee_placeholder_emails
    expense_artifacts expense_payments expense_vendors expenses filing_submitters finance_api_requests
    finance_api_tokens finance_books invoice_artifacts invoice_billing_profiles invoice_chat_messages
    invoice_chat_sessions invoice_credit_notes invoice_deliveries invoice_events invoice_line_items
    invoice_number_sequences invoice_payments invoice_recipients invoice_recurrences
    invoice_send_schedules invoices organizations portal_notification_preferences printer_profiles
    user_daily_activities user_printer_profile_selections user_sessions users work_hour_client_links
    work_hour_imports work_hour_rows work_hour_staff_links
  ].freeze

  RLS_GLOBAL_TABLES = %w[
    annual_retirement_limits annual_tax_configs certified_payroll_rule_sets delivery_disclosures email_provider_events
    employee_legal_texts employee_terms_versions filing_status_configs guam_ccpwr_schedules information_return_thresholds
    operational_queue_probes solid_queue_blocked_executions solid_queue_claimed_executions
    solid_queue_failed_executions solid_queue_jobs solid_queue_pauses solid_queue_processes
    solid_queue_ready_executions solid_queue_recurring_executions solid_queue_recurring_tasks
    solid_queue_scheduled_executions solid_queue_semaphores storage_backup_runs tax_brackets tax_config_audit_logs tax_tables w9_ceremony_versions
  ].freeze

  # Provisioned independently of the primary Rails schema.
  INFRASTRUCTURE_TABLES = %w[
    ar_internal_metadata schema_migrations solid_cache_entries solid_cable_messages staging_quarantines
  ].freeze

  RLS_SHARED_READ_TABLES = %w[pay_component_tax_rules].freeze
  RLS_ORG_PROTECTED_TABLES = %w[
    demo_organization_email_approvals organization_compliance_clearances organization_config_defaults organization_entitlements organization_fulfillment_step_defaults organization_module_switches
    release_note_reads release_note_screenshot_cleanups release_note_screenshots release_notes tax_staff_access_grants
  ].freeze

  PROTECTED_TABLES = (RLS_PROTECTED_TABLES + RLS_PARENT_PROTECTED_TABLES.keys).to_set.freeze

  # Tax Practice and Website tables (#968). They are never part of
  # RLS_PROTECTED_TABLES or PROTECTED_TABLES, so install_company_policy,
  # rls:enforce, rls:disable, the kill switch and Payroll's table_status and
  # verify_runtime! never touch them. Their creation migrations ENABLE and
  # FORCE row level security unconditionally, and RlsDatabase.isolated_table_status
  # and verify_isolated_runtime! verify them separately. p2.02+ and p3.05
  # register their tables here.
  RLS_TAX_PROTECTED_TABLES = %w[
    legacy_tax_id_mappings practice_client_operation_assignments practice_daily_tasks practice_operation_cycles practice_operation_tasks
    practice_operation_template_tasks practice_operation_templates practice_service_tasks practice_service_types
    tax_audit_logs tax_client_account_links tax_client_contacts tax_client_service_types tax_clients
    tax_compliance_templates tax_dependents tax_document_requests tax_intake_submissions tax_portal_invite_batches tax_portal_share_requests
    tax_practice_notifications tax_practice_settings tax_return_bulk_runs tax_return_consents
    tax_return_documents tax_return_income_sources tax_return_payments tax_return_workflow_events tax_returns tax_transmittals
    tax_workflow_stages
  ].freeze
  RLS_WEBSITE_PROTECTED_TABLES = %w[
    tenant_domains tenant_site_media_assets tenant_site_pages tenant_site_releases tenant_sites website_audit_logs website_form_submissions
  ].freeze

  # The return a tax_return_documents row belongs to, for its portal policies.
  PORTAL_DOCUMENT_RETURN = "SELECT FROM tax_returns r WHERE r.id = tax_return_documents.tax_return_id " \
    "AND r.organization_id = tax_return_documents.organization_id " \
    "AND r.tax_client_id = tax_return_documents.tax_client_id"
  # The return, client and acting link a tax_document_requests row is checked
  # against, for its portal policies. The last list is
  # TaxPortal::LinkPermissions::VIEW_ONLY_AUTHORIZATION_BASES.
  PORTAL_REQUEST_RETURN = "SELECT FROM tax_returns r WHERE r.id = tax_document_requests.tax_return_id " \
    "AND r.organization_id = tax_document_requests.organization_id " \
    "AND r.tax_client_id = tax_document_requests.tax_client_id AND r.portal_visible = true"
  PORTAL_REQUEST_CLIENT = "SELECT FROM tax_clients c WHERE c.id = tax_document_requests.tax_client_id " \
    "AND c.organization_id = tax_document_requests.organization_id AND c.archived_at IS NULL"
  PORTAL_REQUEST_LINK = "SELECT FROM tax_client_account_links l WHERE l.id = app_try_tax_portal_link_id() " \
    "AND l.organization_id = tax_document_requests.organization_id " \
    "AND l.tax_client_id = tax_document_requests.tax_client_id AND l.status = 'active' " \
    "AND COALESCE(l.authorization_basis, 'self') NOT IN ('form_8821', 'sec_7216_disclosure_consent')"

  # The acting portal link is the taxpayer's own, an entity officer's or a
  # joint return spouse's: the links ActingLinkAuthority lets sign a consent.
  PORTAL_SHARE_AUTHORITY = "EXISTS (SELECT FROM tax_client_account_links l WHERE l.id = app_try_tax_portal_link_id() " \
    "AND l.organization_id = tax_portal_share_requests.organization_id " \
    "AND l.tax_client_id = tax_portal_share_requests.tax_client_id AND l.status = 'active' " \
    "AND (l.relationship = 'self' OR l.authorization_basis IN ('entity_officer', 'joint_return_spouse')))"

  # RlsDatabase.install_tax_policy! options per Tax table (portal: and
  # intake: contexts); a table without an entry gets the staff and
  # as_tax_system policies only. verify_isolated_runtime! derives the
  # expected policies from the same options.
  RLS_TAX_POLICY_OPTIONS = {
    # Staff read their own organization's entries; tax_audit_log_append writes.
    "tax_audit_logs" => { staff: :select }.freeze,
    # A portal session reads only active links belonging to its own client
    # (never pending invitations with invite_token_digest/invited_email). It
    # may update only the acting link (app.tax_portal_link_id), and
    # tax_client_account_links_portal_update_guarded limits that update to
    # notification_preference (#984).
    "tax_client_account_links" => {
      portal: { client_column: "tax_client_id", condition: "status = 'active'", commands: %i[select update],
                update_condition: "id = app_try_tax_portal_link_id()" }.freeze
    }.freeze,
    # A portal session reads only its own, unarchived, non-internal client (#984).
    "tax_clients" => {
      portal: { client_column: "id", condition: "archived_at IS NULL AND system_kind IS NULL" }.freeze
    }.freeze,
    # A portal session reads only its own client's published returns (#984).
    "tax_returns" => {
      portal: { client_column: "tax_client_id", visible_column: "portal_visible" }.freeze
    }.freeze,
    # A portal session reads its organization's active stages for the
    # return progress stepper (#984).
    "tax_workflow_stages" => {
      portal: { organization_wide: true, condition: "is_active = true" }.freeze
    }.freeze,
    # A portal session reads its own client's §7216 consents, records the
    # taxpayer's e-signed ones and revokes them; TaxReturnConsentGuards keeps
    # terms immutable and revocation one-way (#985).
    "tax_return_consents" => {
      portal: { client_column: "tax_client_id", commands: %i[select insert update] }.freeze
    }.freeze,
    # A portal session records whom its own consent asked to share with, only
    # as an open request from the acting link, and reads only what a link with
    # the taxpayer's own authority may see (p2.57). A view-only link (Form 8821
    # or a sec. 7216 consent) reads none, so one invited person never sees
    # another's name or email. Closing a request is a staff action.
    "tax_portal_share_requests" => {
      portal: { client_column: "tax_client_id", condition: PORTAL_SHARE_AUTHORITY, commands: %i[select insert],
                insert_condition: "status = 'open' AND requested_by_link_id = app_try_tax_portal_link_id()" }.freeze
    }.freeze,
    # A portal session reads its organization's published and superseded
    # consent templates, never drafts (#985).
    "tax_compliance_templates" => {
      portal: { organization_wide: true, condition: "status <> 'draft'" }.freeze
    }.freeze,
    # An anonymous intake session (#987) reads, inserts and updates only its
    # own submission, and inserts or updates it only while it is pending
    # review with an unrevoked, unexpired upload token, so staff review
    # revokes the token in PostgreSQL too.
    "tax_intake_submissions" => {
      intake: {
        submission_column: "id", commands: %i[select insert update],
        insert_condition: "status = 'pending_review' AND upload_token_revoked_at IS NULL AND tax_client_id IS NULL " \
          "AND tax_return_id IS NULL AND reviewed_at IS NULL AND reviewed_by_id IS NULL",
        update_condition: "status = 'pending_review' AND upload_token_revoked_at IS NULL " \
          "AND upload_token_expires_at > now() AND tax_client_id IS NULL AND tax_return_id IS NULL"
      }.freeze
    }.freeze,
    # A portal session reads only its own client's undeleted, client_visible
    # documents on a published (portal_visible) return that scanned clean,
    # plus its own portal uploads in any scan state (downloads still require
    # clean, #973). A document on a return unpublished later, or staged with
    # no return, stays invisible. It inserts only pending, client_visible
    # portal uploads in quarantine on a published return that takes
    # documents (#984). An intake session reads its own submission's
    # unattached public intake uploads only while that submission's token is
    # open, and stages one only as a live, pending upload (#987), so a revoked
    # or expired token reads and writes nothing.
    "tax_return_documents" => {
      portal: { client_column: "tax_client_id", visible_column: "client_visible",
                condition: "deleted_at IS NULL AND (scan_status = 'clean' OR upload_source = 'portal') " \
                  "AND EXISTS (#{PORTAL_DOCUMENT_RETURN} AND r.portal_visible = true)",
                commands: %i[select insert],
                insert_condition: "upload_source = 'portal' AND scan_status = 'pending' AND storage_key IS NULL " \
                  "AND EXISTS (#{PORTAL_DOCUMENT_RETURN} AND r.portal_visible = true AND r.documents_enabled = true)" }.freeze,
      intake: {
        submission_column: "tax_intake_submission_id",
        condition: "tax_return_id IS NULL AND tax_client_id IS NULL AND upload_source = 'public_intake' AND EXISTS (" \
          "SELECT 1 FROM tax_intake_submissions s WHERE s.id = tax_return_documents.tax_intake_submission_id " \
          "AND s.organization_id = tax_return_documents.organization_id AND s.status = 'pending_review' " \
          "AND s.upload_token_revoked_at IS NULL AND s.upload_token_expires_at > now())",
        insert_condition: "scan_status = 'pending' AND deleted_at IS NULL"
      }.freeze
    }.freeze,
    # A portal session reads what its own, unarchived client was asked for on
    # a published return (p2.56). It updates one only on a return that takes
    # documents and with an acting link that isn't view-only;
    # TaxDocumentRequestGuards then allows just needed to received, with the
    # portal's own upload.
    "tax_document_requests" => {
      portal: { client_column: "tax_client_id", commands: %i[select update],
                condition: "EXISTS (#{PORTAL_REQUEST_RETURN}) AND EXISTS (#{PORTAL_REQUEST_CLIENT})",
                update_condition: "EXISTS (#{PORTAL_REQUEST_RETURN} AND r.documents_enabled = true) " \
                  "AND EXISTS (#{PORTAL_REQUEST_LINK})" }.freeze
    }.freeze
  }.freeze
  # RlsDatabase.install_website_policy! options per Website table (#986).
  # A table without an entry gets dual-scope org/company + website_system
  # policies; website_form_submissions adds INSERT-only website_public_write,
  # and website_audit_logs restricts org/company scopes to SELECT only.
  RLS_WEBSITE_POLICY_OPTIONS = {
    "website_audit_logs" => { scope_access: :select }.freeze,
    "website_form_submissions" => { public_write: true }.freeze
  }.freeze
  # Website table => expected "name:cmd:permissive|restrictive" policy
  # signatures, registered with the Website policies in p3.05. A Website table
  # without an entry fails verify_isolated_runtime!.
  RLS_WEBSITE_POLICY_SIGNATURES = {
    "tenant_domains" => %w[
      website_company:*:permissive website_isolation:*:restrictive website_org:*:permissive website_system:*:permissive
    ].freeze,
    "tenant_site_media_assets" => %w[
      website_company:*:permissive website_isolation:*:restrictive website_org:*:permissive website_system:*:permissive
    ].freeze,
    "tenant_site_pages" => %w[
      website_company:*:permissive website_isolation:*:restrictive website_org:*:permissive website_system:*:permissive
    ].freeze,
    "tenant_site_releases" => %w[
      website_company:*:permissive website_isolation:*:restrictive website_org:*:permissive website_system:*:permissive
    ].freeze,
    "tenant_sites" => %w[
      website_company:*:permissive website_isolation:*:restrictive website_org:*:permissive website_system:*:permissive
    ].freeze,
    "website_audit_logs" => %w[
      website_company_select:r:permissive website_isolation:*:restrictive website_org_select:r:permissive website_system:*:permissive
    ].freeze,
    "website_form_submissions" => %w[
      website_company:*:permissive website_isolation:*:restrictive website_org:*:permissive website_public_insert:a:permissive
      website_system:*:permissive
    ].freeze
  }.freeze

  # The guard's separate union for unscoped-query reporting; never merged into
  # PROTECTED_TABLES.
  ISOLATED_PROTECTED_TABLES = (RLS_TAX_PROTECTED_TABLES + RLS_WEBSITE_PROTECTED_TABLES).to_set.freeze
end
