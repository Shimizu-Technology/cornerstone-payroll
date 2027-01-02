# frozen_string_literal: true

class StaffRolePolicy
  DELEGATABLE_CAPABILITIES = %i[manage_client_configuration manage_client_check_settings manage_client_administration].freeze
  ROLE_ONLY_CAPABILITIES = %i[manage_source_delegations manage_payroll_go_live_setup].freeze
  # Organization admins can reset other people's two-step sign-in, so these
  # roles are granted, removed and invited only by a super admin.
  PRIVILEGED_ROLES = %w[super_admin org_admin].freeze

  CAPABILITY_ROLES = {
    catch_up_checks: %w[super_admin org_admin admin],
    break_glass: %w[super_admin org_admin admin],
    override_client_approval: %w[super_admin org_admin admin],
    # Pay a time change found after approval or commit through one later
    # payroll instead of recalculating (p2.10).
    approve_late_time_correction: %w[super_admin org_admin admin],
    override_employee_readiness: %w[super_admin org_admin],
    manage_source_delegations: %w[super_admin org_admin admin manager],
    manage_payroll_go_live_setup: %w[super_admin org_admin admin manager],
    staff_workspace: %w[super_admin org_admin admin manager accountant],
    payroll_operations: %w[super_admin org_admin admin manager accountant],
    manage_payroll_fields: %w[super_admin org_admin admin manager accountant],
    use_printer_profiles: %w[super_admin org_admin admin manager accountant],
    create_printer_profiles: %w[super_admin org_admin admin manager accountant],
    manage_printer_profile_library: %w[super_admin org_admin admin manager],
    manage_client_check_settings: %w[super_admin org_admin admin manager],
    view_record_activity: %w[super_admin org_admin admin manager accountant],
    review_payroll_history: %w[super_admin org_admin admin],
    manage_filing_review: %w[super_admin org_admin admin manager accountant],
    # Waive a carried scheduled loan amount and make run decisions for
    # scheduled loan deductions (docs/payroll/LOAN_DEDUCTION_SCHEDULES.md §6.1).
    manage_loan_schedule_exceptions: %w[super_admin org_admin admin accountant],
    view_audit_history: %w[super_admin org_admin admin accountant],
    manage_client_configuration: %w[super_admin org_admin admin manager],
    # Lock now or move an AIRE pay period's lock time, and choose who else may
    # lock native time for a company (Timekeeping::LockGrants). Deliberately
    # narrower than client configuration: platform and organization admins only.
    manage_time_tracking_lock: %w[super_admin org_admin],
    # Say whether native time recorded on a committed payroll's dates was
    # already paid or is still owed (W-F). Organization admins and above
    # only; never delegated, never a client user.
    confirm_payroll_time_source: %w[super_admin org_admin],
    manage_client_administration: %w[super_admin org_admin admin manager],
    # Mark a worker inactive or bring an inactive or terminated worker back.
    # Termination stays on client configuration.
    manage_employee_status: %w[super_admin org_admin admin manager accountant],
    manage_own_aire_account_link: %w[super_admin org_admin admin manager accountant],
    manage_historical_time_reconciliation: %w[super_admin org_admin admin manager accountant],
    recover_clerk_invitation: %w[super_admin org_admin],
    # Remove someone's two-step sign-in after a lost phone or lost backup
    # codes: platform and organization admins only.
    reset_two_step_sign_in: %w[super_admin org_admin],
    manage_organization: %w[super_admin org_admin admin],
    # 8 CFR 274a.2(b)(4): Form I-9 scans are restricted to compliance/admin roles
    # with an explicit verification need, never general payroll_operations.
    manage_i9_verification: %w[super_admin org_admin admin],
    # Cost and margin per client from the practice's own staff pay: owners
    # and admins only, never managers or accountants.
    view_client_profitability: %w[super_admin org_admin admin],
    # See everyone clocked in at a company they can open, without being in a
    # review group. Looking only: approving, fixing or exporting time still
    # needs the review group (Timekeeping::TeamActivity).
    view_whole_team_clocked_in: %w[super_admin org_admin admin],
    # Live user presence, cross-client work in progress, and 30-day usage:
    # organization/platform admins only (staff-sensitive & cross-client).
    view_system_activity: %w[super_admin org_admin admin],
    # Platform-wide deploy-readiness verdict and queue status: super_admin only.
    view_deploy_readiness: %w[super_admin],
    # Viewing the original body of a hidden staff note is restricted to
    # platform and organization admins.
    reveal_hidden_employee_notes: %w[super_admin org_admin],
    start_view_as: %w[super_admin],
    # Lift the Milestone 4 lock for one company's employee app (M4-9d), set
    # demo early access, and use the demo kill switch.
    manage_employee_app_switch: %w[super_admin org_admin],
    # Organization-level operational module switches (#955) and delegated Tax shared login toggle.
    manage_organization_modules: %w[super_admin org_admin],
    # Organization-level Tax staff shared login feature gate (#866).
    manage_tax_staff_shared_login: %w[super_admin org_admin],
    # Create, invite, update or revoke a Tax staff access grant (#970). Never
    # a plain Payroll admin; callers also require a fresh second factor.
    manage_tax_staff_access: %w[super_admin org_admin],
    # Author, edit, publish, and unpublish organization "What's new" release notes.
    manage_release_notes: %w[super_admin org_admin],
    # Approve client-facing "What's new" release notes before they can be published.
    approve_release_notes: %w[super_admin],
    # Read the shared Employee app legal text; only manage_platform changes it.
    view_employee_legal_text: %w[super_admin org_admin],
    # External workforce history snapshots and worker identity decisions
    # (p3.12): firm admins only, never managers, accountants or supervisors.
    manage_external_workforce_history: %w[super_admin org_admin admin],
    # Dated period ownership fence (p3.16): who may hand a company's pay
    # periods between the external time source and native timekeeping.
    manage_period_ownership_fence: %w[super_admin org_admin admin],
    manage_platform: %w[super_admin]
  }.freeze

  CAPABILITY_ERRORS = {
    catch_up_checks: "Firm admin access required",
    break_glass: "Admin access required",
    override_client_approval: "Admin access required",
    approve_late_time_correction: "Admin access required to approve a late-correction plan",
    confirm_payroll_time_source: "Organization Admin access is required to confirm payroll time.",
    override_employee_readiness: "Organization or platform admin access required",
    manage_source_delegations: "Manager or admin access required",
    manage_payroll_go_live_setup: "Manager or admin access required",
    staff_workspace: "Staff access required",
    payroll_operations: "Payroll operations access required",
    manage_payroll_fields: "Payroll field management access required",
    use_printer_profiles: "Printer profile access required",
    create_printer_profiles: "Printer profile creation access required",
    manage_printer_profile_library: "Printer profile library management access required",
    manage_client_check_settings: "Manager, admin, or Client management access required",
    view_record_activity: "Record activity access required",
    review_payroll_history: "Payroll history review access required",
    manage_filing_review: "Filing review access required",
    manage_loan_schedule_exceptions: "Admin, organization admin or accountant access required for scheduled loan exceptions",
    view_audit_history: "Admin or accountant access required",
    manage_client_configuration: "Manager, admin, or Client management access required",
    manage_time_tracking_lock: "Only organization admins can change the time tracking lock time",
    manage_client_administration: "Manager or admin access required, or Client management for this client",
    manage_employee_status: "Payroll staff access required to change a worker's status",
    manage_own_aire_account_link: "Payroll staff access required to connect your own AIRE account",
    manage_historical_time_reconciliation: "Historical time reconciliation access required",
    recover_clerk_invitation: "Organization or platform admin access required",
    reset_two_step_sign_in: "Only organization admins can reset two-step sign-in",
    manage_organization: "Admin access required",
    manage_i9_verification: "Form I-9 verification access required",
    view_client_profitability: "Admin access required to see client profitability",
    view_whole_team_clocked_in: "Firm admin access required to see everyone clocked in",
    view_system_activity: "Admin access required to view live activity",
    view_deploy_readiness: "Super admin access required to view deploy readiness",
    reveal_hidden_employee_notes: "Only super admins and organization admins can view hidden staff notes",
    start_view_as: "Support view permission required",
    manage_employee_app_switch: "Only organization admins can change the employee app switch",
    manage_organization_modules: "Only organization admins can manage organization module switches",
    manage_tax_staff_shared_login: "Only organization admins can change Tax staff shared login settings",
    manage_tax_staff_access: "Only organization admins can manage Tax staff access",
    manage_release_notes: "Only organization or platform admins can manage release notes",
    approve_release_notes: "Only super admins can approve client-facing release notes",
    view_employee_legal_text: "Only an administrator can view the employee app legal text.",
    manage_external_workforce_history: "Firm admin access required for external workforce history",
    manage_period_ownership_fence: "Firm admin access required to hand pay periods between timekeeping writers",
    manage_platform: "Super admin access required"
  }.freeze

  CONTROLLER_CAPABILITIES = {
    "api/v1/admin/employee_legal_texts" => :view_employee_legal_text,
    "api/v1/admin/external_workforce_history" => :manage_external_workforce_history,
    "api/v1/admin/external_workforce_conversions" => :manage_external_workforce_history,
    "api/v1/admin/external_workforce_cutoff_carries" => :manage_external_workforce_history,
    "api/v1/admin/workforce_evidence" => :manage_external_workforce_history,
    "api/v1/admin/timekeeping_period_ownership_fences" => :manage_period_ownership_fence,
    "api/v1/admin/timekeeping_handoff_rehearsals" => :manage_period_ownership_fence,
    "api/v1/admin/overrides_report" => :manage_client_administration,
    "api/v1/admin/payroll_entry_resolutions" => :payroll_operations,
    "api/v1/admin/payroll_standing_changes" => :manage_client_configuration,
    "api/v1/admin/time_tracking_imports" => :payroll_operations,
    "api/v1/admin/aire_history_approvals" => :payroll_operations,
    "api/v1/admin/time_tracking_source_health" => :payroll_operations,
    "api/v1/admin/employee_hours_evidence" => :payroll_operations,
    "api/v1/admin/employee_w4_summaries" => :payroll_operations,
    "api/v1/admin/employee_withholding_letters" => :manage_client_configuration,
    "api/v1/admin/employee_tin_match_results" => :manage_client_configuration,
    "api/v1/admin/employee_w4_paper_entries" => :payroll_operations,
    "api/v1/admin/employee_signed_form_uploads" => :payroll_operations,
    "api/v1/admin/w4_exempt_renewals" => :payroll_operations,
    "api/v1/admin/employee_notes" => :payroll_operations,
    "api/v1/admin/employee_readiness_overrides" => :override_employee_readiness,
    "api/v1/admin/organizations" => :manage_platform,
    "api/v1/admin/organizations/entitlements" => :manage_organization,
    "api/v1/admin/organizations/module_switches" => :manage_organization_modules,
    "api/v1/admin/organizations/portal_host" => :manage_organization_modules,
    "api/v1/admin/organizations/support_contact" => :manage_organization,
    "api/v1/admin/organizations/compliance_clearances" => :manage_platform,
    "api/v1/admin/organizations/config_defaults" => :manage_organization_modules,
    "api/v1/admin/companies/entitlements" => :manage_client_administration,
    "api/v1/admin/organizations/checklist_defaults" => :manage_organization_modules,
    "api/v1/admin/companies/checklist_items" => :manage_client_configuration,
    "api/v1/admin/fulfillment_step_defaults" => :manage_client_configuration,
    "api/v1/admin/pay_periods/custom_checklist_items" => :payroll_operations,
    "api/v1/admin/pay_periods/fulfillment_steps" => :payroll_operations,
    "api/v1/admin/pay_periods/loan_schedules" => :payroll_operations,
    "api/v1/admin/platform/catalog" => :staff_workspace,
    "api/v1/admin/employee_app_switches" => :manage_employee_app_switch,
    "api/v1/admin/users" => :manage_organization,
    "api/v1/admin/demo_access" => :manage_organization,
    "api/v1/admin/tax_staff_access_grants" => :manage_organization,
    "api/v1/admin/user_invitations" => :manage_organization,
    "api/v1/admin/company_assignments" => :manage_organization,
    "api/v1/admin/audit_logs" => :view_audit_history,
    "api/v1/admin/portal_notification_recipients" => :manage_client_administration,
    "api/v1/admin/employee_app_settings" => :manage_client_administration,
    "api/v1/admin/timekeeping_assignments" => :manage_client_administration,
    "api/v1/admin/timekeeping_kiosks" => :manage_client_administration,
    "api/v1/admin/timekeeping_practice_choices" => :manage_client_administration,
    "api/v1/admin/timekeeping_staff_time_history" => :manage_client_administration,
    # Explicit firm authorization for time-only contributors (p2.01).
    "api/v1/admin/timekeeping_time_only_grants" => :manage_organization,
    "api/v1/admin/timekeeping_policy_settings" => :manage_client_administration,
    "api/v1/admin/timekeeping_kiosk_pins" => :manage_client_administration,
    "api/v1/admin/timekeeping_statements" => :manage_client_configuration,
    "api/v1/admin/timekeeping_reviews" => :manage_client_configuration,
    "api/v1/admin/timekeeping_work_details" => :manage_client_configuration,
    "api/v1/admin/timekeeping_hours_reports" => :manage_client_configuration,
    "api/v1/admin/timekeeping_roles_access" => :manage_client_configuration,
    # Any staff member may hold a per-company time-lock grant, so
    # Timekeeping::LockAuthority and shift review access decide in the controller.
    "api/v1/admin/timekeeping_cutoffs" => :staff_workspace,
    "api/v1/admin/timekeeping_lock_grants" => :manage_time_tracking_lock,
    # Who may approve their own time is set by the people who set up who reviews it.
    "api/v1/admin/timekeeping_self_approval_grants" => :manage_client_administration,
    "api/v1/admin/timekeeping_cutoff_modes" => :manage_time_tracking_lock,
    "api/v1/admin/timekeeping_location_rules" => :manage_client_configuration,
    "api/v1/admin/timekeeping_clock_rules" => :manage_client_configuration,
    "api/v1/admin/timekeeping_native_hours_previews" => :manage_client_configuration,
    "api/v1/admin/native_time_pay_applications" => :manage_client_configuration,
    "api/v1/admin/timekeeping_schedule_boards" => :manage_client_administration,
    "api/v1/admin/timekeeping_team_views" => :manage_client_configuration,
    "api/v1/admin/timekeeping_today" => :manage_client_configuration,
    "api/v1/admin/timekeeping_leave_requests" => :manage_client_configuration,
    "api/v1/admin/timekeeping_period_locks" => :staff_workspace,
    "api/v1/admin/timekeeping_activity_history" => :manage_client_configuration,
    "api/v1/admin/timekeeping_workforce_exports" => :manage_client_configuration,
    "api/v1/admin/employee_tax_forms" => :manage_client_administration,
    "api/v1/admin/payroll_submission_periods" => :payroll_operations,
    "api/v1/admin/record_activities" => :view_record_activity,
    "api/v1/admin/payroll_history_review_items" => :view_record_activity,
    "api/v1/admin/prior_provider_histories" => :payroll_operations,
    "api/v1/admin/historical_imports" => :payroll_operations,
    "api/v1/admin/historical_reports" => :payroll_operations,
    "api/v1/admin/payroll_history" => :payroll_operations,
    "api/v1/admin/imported_pay_periods" => :payroll_operations,
    "api/v1/admin/pay_period_excluded_employees" => :payroll_operations,
    "api/v1/admin/payroll_go_live" => :payroll_operations,
    "api/v1/admin/payroll_filing_responsibilities" => :payroll_operations,
    "api/v1/admin/payroll_filing_records" => :payroll_operations,
    "api/v1/admin/agency_notices" => :payroll_operations,
    "api/v1/admin/accounting_handoff_measurements" => :payroll_operations,
    "api/v1/admin/form_941x_corrections" => :payroll_operations,
    "api/v1/admin/w2c_correction_batches" => :payroll_operations,
    "api/v1/admin/year_end" => :payroll_operations,
    "api/v1/admin/year_end_box12_classifications" => :payroll_operations,
    "api/v1/admin/payroll_liability_center" => :payroll_operations,
    "api/v1/admin/check_catch_ups" => :catch_up_checks,
    "api/v1/admin/remittance_recordings" => :payroll_operations,
    "api/v1/admin/check_register" => :payroll_operations,
    # Picking a saved payee or template, prefilling and "Add new" payee follow
    # payroll operations; managing them needs client check settings access.
    "api/v1/admin/check_payees" => :payroll_operations,
    "api/v1/admin/check_payment_templates" => :payroll_operations,
    "api/v1/admin/payroll_final_records" => :payroll_operations,
    "api/v1/admin/tax_configs" => :manage_organization,
    "api/v1/admin/annual_retirement_limits" => :payroll_operations,
    "api/v1/admin/employee_retirement_year_inputs" => :payroll_operations,
    "api/v1/admin/employee_contact_changes_to_confirm" => :payroll_operations,
    "api/v1/admin/employee_retirement_elections" => :payroll_operations,
    "api/v1/admin/invoices" => :manage_organization,
    "api/v1/admin/invoice_billing_profiles" => :manage_organization,
    "api/v1/admin/invoice_chat_sessions" => :manage_organization,
    "api/v1/admin/invoice_credit_notes" => :manage_organization,
    "api/v1/admin/invoice_payments" => :manage_organization,
    "api/v1/admin/invoice_receivables" => :manage_organization,
    "api/v1/admin/invoice_recipients" => :manage_organization,
    "api/v1/admin/invoice_recurrences" => :manage_organization,
    "api/v1/admin/invoice_send_schedules" => :manage_organization,
    "api/v1/admin/finance_books" => :manage_organization,
    "api/v1/admin/finance_api_tokens" => :manage_organization,
    "api/v1/admin/finance_overviews" => :manage_organization,
    "api/v1/admin/expenses" => :manage_organization,
    "api/v1/admin/expense_vendors" => :manage_organization,
    "api/v1/admin/expense_payments" => :manage_organization,
    "api/v1/admin/client_profitability" => :view_client_profitability,
    "api/v1/admin/activity" => :view_system_activity,
    "api/v1/admin/client_operating_profiles" => :payroll_operations,
    "api/v1/admin/employee_contact_hygiene" => :manage_client_configuration,
    "api/v1/admin/release_notes" => :manage_release_notes,
    # Payroll accounting entries (Books step 1): the people who run payroll keep its accounts and sign its entries.
    "api/v1/admin/books/accounts" => :payroll_operations,
    "api/v1/admin/books/choices" => :payroll_operations,
    "api/v1/admin/books/entries" => :payroll_operations,
    "api/v1/admin/books/exports" => :payroll_operations,
    "api/v1/admin/books/signed_entries" => :payroll_operations,
    # Certified payroll setup (CP-0.3): reading is payroll operations, changing it is client configuration.
    "api/v1/admin/certified_payroll/projects" => :manage_client_configuration,
    "api/v1/admin/certified_payroll/regimes" => :manage_client_configuration,
    "api/v1/admin/certified_payroll/wage_determinations" => :manage_client_configuration,
    "api/v1/admin/certified_payroll/wd_rates" => :manage_client_configuration,
    "api/v1/admin/certified_payroll/classifications" => :manage_client_configuration,
    "api/v1/admin/certified_payroll/deductions" => :manage_client_configuration,
    # Portal export settings (CP-2.2); turning on personal details also needs Form I-9
    # verification access (manage_i9_verification: super admins, org admins and admins only).
    "api/v1/admin/certified_payroll/portal_mappings" => :manage_client_configuration,
    # Certified hours (CP-1.1) are payroll input, like time tracking imports.
    "api/v1/admin/certified_payroll/time_entries" => :payroll_operations,
    # Weekly certified payroll reports (CP-1.5) are payroll output, built from committed payrolls.
    "api/v1/admin/certified_payroll/reports" => :payroll_operations,
    # Certifying officials (CP-1.7): naming who may sign is setup, like the other certified payroll setup screens;
    # payroll operations staff can see the list only (#index below). Signing itself also needs the designation.
    "api/v1/admin/certified_payroll/certifying_officials" => :manage_client_configuration,
    # Worker lifecycle and final-pay rehearsal (p3.11): administrators only,
    # never a time supervisor, and no pay figures outside the admin workspace.
    "api/v1/admin/employee_separation_previews" => :manage_client_administration,
    "api/v1/admin/employee_final_pay_rehearsals" => :manage_client_administration
  }.freeze

  ACTION_CAPABILITIES = {
    "api/v1/admin/employee_withholding_letters#rehire_status" => :manage_employee_status,
    "api/v1/admin/hr_offboarding_options#show" => :manage_client_configuration,
    "api/v1/admin/hr_offboarding_options#update" => :manage_client_configuration,
    "api/v1/admin/client_inbox#hr_tasks" => :payroll_operations,
    "api/v1/admin/client_inbox#run_board" => :payroll_operations,
    "api/v1/admin/employee_hr_tasks#index" => :payroll_operations,
    "api/v1/admin/employee_hr_tasks#update" => :payroll_operations,
    "api/v1/admin/company_policies#index" => :payroll_operations,
    "api/v1/admin/company_policies#show" => :payroll_operations,
    "api/v1/admin/company_policies#create" => :manage_client_configuration,
    "api/v1/admin/company_policies#update" => :manage_client_configuration,
    "api/v1/admin/company_policies#publish_version" => :manage_client_configuration,
    "api/v1/admin/employee_policies#index" => :payroll_operations,
    "api/v1/admin/employee_policies#create_acknowledgment" => :payroll_operations,
    "api/v1/admin/certified_payroll/projects#index" => :payroll_operations,
    "api/v1/admin/certified_payroll/certifying_officials#index" => :payroll_operations,
    "api/v1/admin/certified_payroll/projects#show" => :payroll_operations,
    "api/v1/admin/certified_payroll/classifications#index" => :payroll_operations,
    "api/v1/admin/certified_payroll/deductions#index" => :payroll_operations,
    "api/v1/admin/certified_payroll/wage_determinations#index" => :payroll_operations,
    "api/v1/admin/certified_payroll/wage_determinations#download_document" => :payroll_operations,
    "api/v1/admin/certified_payroll/portal_mappings#index" => :payroll_operations,
    "api/v1/admin/company_credential_types#index" => :payroll_operations,
    "api/v1/admin/company_credential_types#create" => :manage_client_configuration,
    "api/v1/admin/company_credential_types#update" => :manage_client_configuration,
    "api/v1/admin/employee_credentials#index" => :payroll_operations,
    "api/v1/admin/employee_credentials#create" => :payroll_operations,
    "api/v1/admin/employee_credentials#update" => :payroll_operations,
    "api/v1/admin/company_module_switches#show" => :payroll_operations,
    "api/v1/admin/company_module_switches#update" => :manage_organization,
    "api/v1/admin/pay_periods#retry_stuck_job" => :break_glass,
    # Scheduled loan deductions (docs/payroll/LOAN_DEDUCTION_SCHEDULES.md §6.1).
    "api/v1/admin/pay_periods/loan_schedules#create_decision" => :manage_loan_schedule_exceptions,
    "api/v1/admin/pay_periods/loan_schedules#revoke_decision" => :manage_loan_schedule_exceptions,
    "api/v1/admin/employee_loans#undo_paid_off" => :payroll_operations,
    "api/v1/admin/employee_loans#waive_scheduled_carry" => :manage_loan_schedule_exceptions,
    "api/v1/admin/pay_periods#complete_rollback_review" => :payroll_operations,
    "api/v1/admin/pay_periods#review_wage_warning" => :payroll_operations,
    "api/v1/admin/pay_periods#supplemental_withholding_method" => :payroll_operations,
    "api/v1/admin/pay_periods#save_worksheet_draft" => :payroll_operations,
    "api/v1/admin/pay_periods#add_usual_pay" => :payroll_operations,
    "api/v1/admin/pay_periods#discard_worksheet_draft" => :payroll_operations,
    "api/v1/admin/pay_periods#void" => :break_glass,
    "api/v1/admin/pay_periods#reopen_unpaid" => :break_glass,
    "api/v1/admin/pay_periods#correction_preflight" => :break_glass,
    "api/v1/admin/pay_periods#override_client_approval" => :override_client_approval,
    "api/v1/admin/pay_periods#record_client_approval" => :override_client_approval,
    "api/v1/admin/payroll_source_freshness#show" => :payroll_operations,
    "api/v1/admin/payroll_source_freshness#create_disposition" => :approve_late_time_correction,
    "api/v1/admin/payroll_source_freshness#create_delivery" => :approve_late_time_correction,
    "api/v1/admin/payroll_run_receipts#show" => :payroll_operations,
    "api/v1/admin/payroll_run_receipts#pdf" => :payroll_operations,
    "api/v1/admin/users#lookup_clerk_id" => :recover_clerk_invitation,
    "api/v1/admin/users#bind_clerk_id" => :recover_clerk_invitation,
    "api/v1/admin/users#two_step_setup" => :reset_two_step_sign_in,
    "api/v1/admin/users#reset_two_step" => :reset_two_step_sign_in,
    "api/v1/admin/users#sign_out_everywhere" => :reset_two_step_sign_in,
    "api/v1/admin/users#lookup_phone_number" => :reset_two_step_sign_in,
    "api/v1/admin/pay_periods#corrected_hours" => :payroll_operations,
    "api/v1/admin/pay_periods#connect_corrected_hours" => :payroll_operations,
    "api/v1/admin/annual_retirement_limits#create" => :manage_platform,
    "api/v1/admin/employee_legal_texts#create" => :manage_platform,
    "api/v1/admin/employee_legal_texts#update" => :manage_platform,
    "api/v1/admin/employee_legal_texts#destroy" => :manage_platform,
    "api/v1/admin/employee_legal_texts#publish" => :manage_platform,
    "api/v1/admin/annual_retirement_limits#update" => :manage_platform,
    "api/v1/admin/employee_retirement_year_inputs#create" => :manage_client_configuration,
    "api/v1/admin/employee_retirement_elections#create" => :manage_client_configuration,
    "api/v1/admin/companies#create" => :manage_organization,
    "api/v1/admin/companies#migration_rehearsal_preview" => :manage_organization,
    "api/v1/admin/companies#create_migration_rehearsal" => :manage_organization,
    "api/v1/admin/companies#retry_migration_rehearsal" => :manage_organization,
    "api/v1/admin/companies#training_replay_preview" => :manage_organization,
    "api/v1/admin/companies#create_training_replay" => :manage_organization,
    "api/v1/admin/companies#retry_training_replay" => :manage_organization,
    "api/v1/admin/companies#test_workspace_preview" => :manage_organization,
    "api/v1/admin/companies#create_test_workspace" => :manage_organization,
    "api/v1/admin/companies#retry_test_workspace" => :manage_organization,
    "api/v1/admin/companies#archive_test_workspace" => :manage_organization,
    "api/v1/admin/companies#restore_test_workspace" => :manage_organization,
    "api/v1/admin/companies#migration_promotion_preview" => :manage_organization,
    "api/v1/admin/companies#create_migration_promotion_backup" => :manage_organization,
    "api/v1/admin/companies#apply_migration_promotion" => :manage_organization,
    "api/v1/admin/time_tracking_sources#create" => :manage_organization,
    "api/v1/admin/time_tracking_sources#update" => :manage_organization,
    "api/v1/admin/time_tracking_sources#destroy" => :manage_organization,
    "api/v1/admin/time_tracking_sources#test_connection" => :manage_organization,
    "api/v1/admin/time_tracking_sources#save_delegation" => :manage_source_delegations,
    "api/v1/admin/time_tracking_sources#destroy_delegation" => :manage_source_delegations,
    "api/v1/admin/time_tracking_sources#show_aire_account_link" => :manage_own_aire_account_link,
    "api/v1/admin/time_tracking_sources#create_aire_account_link" => :manage_own_aire_account_link,
    "api/v1/admin/time_tracking_sources#destroy_aire_account_link" => :manage_own_aire_account_link,
    "api/v1/admin/pay_component_tax_rules#create" => :manage_organization,
    "api/v1/admin/pay_component_tax_rules#update" => :manage_organization,
    "api/v1/admin/pay_schedule_settings#update" => :manage_client_configuration,
    "api/v1/admin/payroll_submission_periods#firm_deadlines" => :manage_client_configuration,
    "api/v1/admin/payroll_submission_periods#approve_raises" => :manage_client_configuration,
    "api/v1/admin/payroll_submission_periods#decline_raise" => :manage_client_configuration,
    "api/v1/admin/payroll_submission_periods#set_up_raise" => :manage_client_configuration,
    "api/v1/admin/aire_payroll_calendars#refresh" => :payroll_operations,
    "api/v1/admin/aire_payroll_calendars#publish" => :manage_client_configuration,
    "api/v1/admin/aire_payroll_calendars#retry_delivery" => :manage_client_configuration,
    "api/v1/admin/aire_payroll_calendars#change_cutoff" => :manage_time_tracking_lock,
    "api/v1/admin/aire_payroll_calendars#reopen_lock" => :manage_time_tracking_lock,
    "api/v1/admin/aire_payroll_cockpits#approve_time_entry" => :manage_client_configuration,
    "api/v1/admin/aire_payroll_cockpits#approve_time_entry_overtime" => :manage_client_configuration,
    "api/v1/admin/aire_payroll_cockpits#correct_time_entry" => :manage_client_configuration,
    "api/v1/admin/aire_payroll_cockpits#pay_late_hours" => :manage_client_configuration,
    "api/v1/admin/aire_payroll_cockpits#retry_late_hours" => :manage_client_configuration,
    "api/v1/admin/aire_payroll_cockpits#cancel_late_hours" => :manage_client_configuration,
    "api/v1/admin/aire_payroll_cockpits#route_settlement_case" => :manage_client_configuration,
    "api/v1/admin/aire_payroll_cockpits#confirm_employee_mapping" => :manage_client_configuration,
    "api/v1/admin/aire_payroll_cockpits#create_manual_allocation" => :manage_historical_time_reconciliation,
    "api/v1/admin/aire_payroll_cockpits#retry_manual_allocation" => :manage_historical_time_reconciliation,
    "api/v1/admin/aire_payroll_cockpits#payment_evidence" => :manage_historical_time_reconciliation,
    "api/v1/admin/aire_payroll_cockpits#create_payment_attestation" => :manage_historical_time_reconciliation,
    "api/v1/admin/aire_payroll_cockpits#retract_payment_attestation" => :manage_historical_time_reconciliation,
    "api/v1/admin/aire_payroll_cockpits#resolve_payment_attestation" => :manage_historical_time_reconciliation,
    "api/v1/admin/aire_payroll_cockpits#retry_payment_resolution" => :manage_historical_time_reconciliation,
    "api/v1/admin/aire_payroll_cockpits#finalize" => :manage_client_configuration,
    "api/v1/admin/payroll_go_live#preview_setup" => :manage_payroll_go_live_setup,
    "api/v1/admin/payroll_go_live#apply_setup" => :manage_platform,
    "api/v1/admin/payroll_filing_responsibilities#upsert" => :manage_filing_review,
    "api/v1/admin/payroll_filing_records#create_event" => :manage_filing_review,
    "api/v1/admin/agency_notices#index" => :payroll_operations,
    "api/v1/admin/agency_notices#show" => :payroll_operations,
    "api/v1/admin/agency_notices#assignees" => :payroll_operations,
    "api/v1/admin/agency_notices#linkable_documents" => :payroll_operations,
    "api/v1/admin/agency_notices#filing_records" => :payroll_operations,
    "api/v1/admin/agency_notices#linkable_amendments" => :payroll_operations,
    "api/v1/admin/agency_notices#download_document" => :payroll_operations,
    "api/v1/admin/agency_notices#create" => :manage_filing_review,
    "api/v1/admin/agency_notices#update" => :manage_filing_review,
    "api/v1/admin/agency_notices#create_note" => :manage_filing_review,
    "api/v1/admin/agency_notices#attach_document" => :manage_filing_review,
    "api/v1/admin/agency_notices#unlink_document" => :manage_filing_review,
    "api/v1/admin/accounting_handoff_measurements#index" => :payroll_operations,
    "api/v1/admin/accounting_handoff_measurements#availability" => :payroll_operations,
    "api/v1/admin/accounting_handoff_measurements#create" => :manage_filing_review,
    "api/v1/admin/accounting_handoff_measurements#destroy" => :manage_filing_review,
    "api/v1/admin/form_941x_corrections#index" => :payroll_operations,
    "api/v1/admin/form_941x_corrections#show" => :payroll_operations,
    "api/v1/admin/form_941x_corrections#preview" => :payroll_operations,
    "api/v1/admin/form_941x_corrections#suggest_corrected" => :payroll_operations,
    "api/v1/admin/form_941x_corrections#download_document" => :payroll_operations,
    "api/v1/admin/form_941x_corrections#worksheet_pdf" => :payroll_operations,
    "api/v1/admin/form_941x_corrections#create" => :manage_filing_review,
    "api/v1/admin/form_941x_corrections#create_paired_group" => :manage_filing_review,
    "api/v1/admin/form_941x_corrections#split_into_paired_group" => :manage_filing_review,
    "api/v1/admin/form_941x_corrections#update" => :manage_filing_review,
    "api/v1/admin/form_941x_corrections#verify_baseline" => :manage_filing_review,
    "api/v1/admin/form_941x_corrections#review" => :manage_filing_review,
    "api/v1/admin/form_941x_corrections#reopen_after_rejection" => :manage_filing_review,
    "api/v1/admin/form_941x_corrections#void" => :manage_filing_review,
    "api/v1/admin/form_941x_corrections#record_disposition" => :manage_filing_review,
    "api/v1/admin/form_941x_corrections#external_original_evidence" => :manage_filing_review,
    "api/v1/admin/form_941x_corrections#statute_extension_evidence" => :manage_filing_review,
    "api/v1/admin/form_941x_corrections#mark_ready" => :manage_client_administration,
    "api/v1/admin/w2c_correction_batches#index" => :payroll_operations,
    "api/v1/admin/w2c_correction_batches#show" => :payroll_operations,
    "api/v1/admin/w2c_correction_batches#original_filing_records" => :payroll_operations,
    "api/v1/admin/w2c_correction_batches#employee_options" => :payroll_operations,
    "api/v1/admin/w2c_correction_batches#linkable_documents" => :payroll_operations,
    "api/v1/admin/w2c_correction_batches#suggestions" => :payroll_operations,
    "api/v1/admin/w2c_correction_batches#employee_baseline" => :payroll_operations,
    "api/v1/admin/w2c_correction_batches#download_evidence" => :payroll_operations,
    "api/v1/admin/w2c_correction_batches#summary_pdf" => :payroll_operations,
    "api/v1/admin/w2c_correction_batches#create" => :manage_filing_review,
    "api/v1/admin/w2c_correction_batches#update" => :manage_filing_review,
    "api/v1/admin/w2c_correction_batches#upsert_item" => :manage_filing_review,
    "api/v1/admin/w2c_correction_batches#destroy_item" => :manage_filing_review,
    "api/v1/admin/w2c_correction_batches#update_furnishing" => :manage_filing_review,
    "api/v1/admin/w2c_correction_batches#add_baseline_adjustment" => :manage_filing_review,
    "api/v1/admin/w2c_correction_batches#verify_baseline" => :manage_filing_review,
    "api/v1/admin/w2c_correction_batches#review" => :manage_filing_review,
    "api/v1/admin/w2c_correction_batches#confirm_ssa_complete" => :manage_filing_review,
    "api/v1/admin/w2c_correction_batches#attest_shared_baseline" => :manage_filing_review,
    "api/v1/admin/w2c_correction_batches#mark_ready" => :manage_client_administration,
    "api/v1/admin/w2c_correction_batches#efw2c_download" => :manage_client_administration,
    "api/v1/admin/w2c_correction_batches#record_form_8508_waiver" => :manage_filing_review,
    "api/v1/admin/w2c_correction_batches#attest_manual_ssa_review" => :manage_client_administration,
    "api/v1/admin/w2c_correction_batches#void" => :manage_filing_review,
    "api/v1/admin/w2c_correction_batches#update_drt_sibling_tracking" => :manage_filing_review,
    "api/v1/admin/w2c_correction_batches#attach_external_evidence" => :manage_filing_review,
    "api/v1/admin/payroll_history_review_items#resolve" => :review_payroll_history,
    "api/v1/admin/payroll_history_review_items#reopen" => :review_payroll_history,
    "api/v1/admin/year_end#create_acknowledgement" => :manage_filing_review,
    "api/v1/admin/year_end#create_bridge_overlap_decision" => :manage_filing_review,
    "api/v1/admin/year_end_box12_classifications#upsert" => :manage_filing_review,
    "api/v1/admin/year_end_box12_classifications#destroy" => :manage_filing_review,
    "api/v1/admin/year_end#link_one_off_payee" => :manage_filing_review,
    "api/v1/admin/year_end#create_one_off_payee_contractor" => :manage_filing_review,
    "api/v1/admin/year_end#unlink_one_off_payee" => :manage_filing_review,
    # The 1099 sign-off: the same access as the W-2 sign-off.
    "api/v1/admin/year_end#form_1099_mark_ready" => :manage_client_administration,
    "api/v1/admin/checks#release_check_number" => :break_glass,
    "api/v1/admin/checks#reverse_paycheck" => :payroll_operations,
    # p5.04: retiring a detached AIRE check needs whole-payroll void authority.
    "api/v1/admin/detached_check_corrections#reissue" => :break_glass,
    "api/v1/admin/detached_check_corrections#whole_payroll_void_proof" => :break_glass,
    "api/v1/admin/detached_check_corrections#stop_payment_renewal" => :break_glass,
    "api/v1/admin/non_employee_checks#mark_paid" => :payroll_operations,
    "api/v1/admin/payroll_items#update_payment_method" => :payroll_operations,
    # Certified payroll removals (docs/certified-payroll/CALCULATION_DESIGN.md §1.4 steps 3 and 8).
    "api/v1/admin/payroll_items#reset_certified_pay" => :payroll_operations,
    "api/v1/admin/pay_periods#discard_certified_hours" => :payroll_operations,
    "api/v1/admin/pay_periods#promoted_payment_preview" => :manage_organization,
    "api/v1/admin/pay_periods#prepare_promoted_payment" => :manage_organization,
    "api/v1/admin/pay_periods#adopt_confirmed_workweek" => :manage_client_configuration,
    "api/v1/admin/payroll_fields#create" => :manage_payroll_fields,
    "api/v1/admin/payroll_fields#update" => :manage_payroll_fields,
    "api/v1/admin/payroll_fields#destroy" => :manage_payroll_fields,
    "api/v1/admin/employee_payroll_fields#create_personal" => :payroll_operations,
    "api/v1/admin/employee_payroll_fields#create_and_assign" => :manage_payroll_fields,
    "api/v1/admin/employee_payroll_fields#pay_item" => :manage_payroll_fields,
    "api/v1/admin/payroll_reminder_configs#update" => :manage_client_configuration,
    "api/v1/admin/payroll_reminder_configs#test" => :manage_client_configuration,
    "api/v1/admin/checks#update_check_settings" => :manage_client_check_settings,
    "api/v1/admin/checks#update_next_check_number" => :manage_client_check_settings,
    "api/v1/admin/check_payees#update" => :manage_client_check_settings,
    "api/v1/admin/check_payees#deactivate" => :manage_client_check_settings,
    "api/v1/admin/check_payees#reactivate" => :manage_client_check_settings,
    "api/v1/admin/check_payment_templates#create" => :manage_client_check_settings,
    "api/v1/admin/check_payment_templates#update" => :manage_client_check_settings,
    "api/v1/admin/check_payment_templates#deactivate" => :manage_client_check_settings,
    "api/v1/admin/check_payment_templates#reactivate" => :manage_client_check_settings,
    "api/v1/admin/printer_profiles#create" => :create_printer_profiles,
    "api/v1/admin/printer_profiles#clone" => :create_printer_profiles,
    "api/v1/admin/printer_profiles#apply" => :use_printer_profiles,
    "api/v1/admin/printer_profiles#apply_to_all_companies" => :manage_printer_profile_library,
    "api/v1/admin/printer_profiles#clear_active" => :use_printer_profiles,
    "api/v1/admin/printer_profile_selections#update" => :use_printer_profiles,
    "api/v1/admin/printer_profile_selections#destroy" => :use_printer_profiles,
    "api/v1/admin/employee_change_requests#index" => :manage_client_configuration,
    "api/v1/admin/employee_change_requests#show" => :manage_client_configuration,
    "api/v1/admin/employee_change_requests#approve" => :manage_client_configuration,
    "api/v1/admin/employee_change_requests#reject" => :manage_client_configuration,
    "api/v1/admin/employee_verification_items#index" => :payroll_operations,
    "api/v1/admin/employee_verification_items#show" => :payroll_operations,
    "api/v1/admin/employee_verification_items#verify" => :manage_client_configuration,
    "api/v1/admin/employee_verification_items#return_to_client" => :manage_client_configuration,
    "api/v1/admin/employee_app_rollouts#change" => :manage_client_configuration,
    "api/v1/admin/employee_app_rollouts#bulk_invite" => :manage_client_configuration,
    "api/v1/admin/employee_app_rollouts#bulk_resend" => :manage_client_configuration,
    # Forms tracker writes email workers or change what the tracker asks for.
    "api/v1/admin/onboarding_forms#preview" => :manage_client_configuration,
    "api/v1/admin/onboarding_forms#start_batch" => :manage_client_configuration,
    "api/v1/admin/onboarding_forms#cancel_batch" => :manage_client_configuration,
    "api/v1/admin/onboarding_forms#w4_invite" => :manage_client_configuration,
    "api/v1/admin/onboarding_forms#paper_search" => :manage_client_configuration,
    "api/v1/admin/onboarding_forms#update_settings" => :manage_client_configuration,
    "api/v1/admin/employee_intake_settings#update" => :manage_client_administration,
    "api/v1/admin/reports#update_federal_deposit_schedule_determination" => :manage_filing_review,
    "api/v1/admin/reports#confirm_federal_deposit_schedule_determination" => :manage_client_administration,
    "api/v1/admin/reports#second_review_federal_deposit_schedule_determination" => :manage_client_administration,
    "api/v1/admin/reports#w2_gu_mark_ready" => :manage_client_administration,
    # Full SSNs: the same access as the W-2 sign-off.
    "api/v1/admin/reports#w2_gu_copy_1_drt" => :manage_client_administration,
    "api/v1/admin/reports#form_1099_pub1220" => :manage_client_administration,
    "api/v1/admin/reports#form_1096_totals" => :manage_client_administration,
    "api/v1/admin/reports#w2_gu_efw2" => :manage_client_administration,
    # Full TINs: the same access as the 1099 sign-off.
    "api/v1/admin/reports#form_1099_nec_payer_record" => :manage_client_administration,
    "api/v1/admin/employee_tipped_occupations#create" => :manage_client_configuration,
    "api/v1/admin/employee_tipped_occupations#update" => :manage_client_configuration,
    "api/v1/admin/employee_tipped_occupations#destroy" => :manage_client_configuration,
    "api/v1/admin/employee_tipped_occupations#bulk_set" => :manage_client_configuration,
    "api/v1/admin/timekeeping_assignments#assign_reviewer" => :manage_organization,
    "api/v1/admin/timekeeping_assignments#revoke_reviewer" => :manage_organization,
    "api/v1/admin/timekeeping_exception_attestations#create" => :manage_client_configuration,
    # The client's wording approval unlocks turning on the phone clock, so it
    # needs the same access as turning a module on.
    "api/v1/admin/timekeeping_policy_settings#wording_approval" => :manage_organization,
    "api/v1/admin/employees#review_intake_exception" => :manage_client_configuration,
    "api/v1/admin/employees#terminate" => :manage_client_configuration,
    "api/v1/admin/employees#deactivate" => :manage_employee_status,
    "api/v1/admin/employees#reactivate" => :manage_employee_status,
    "api/v1/admin/employees#transition_tax_classification" => :manage_platform,
    "api/v1/admin/employee_notes#original" => :reveal_hidden_employee_notes,
    "api/v1/admin/employee_work_profiles#create" => :manage_client_configuration,
    "api/v1/admin/employee_work_profiles#confirm" => :manage_client_configuration,
    "api/v1/admin/employee_work_profile_reviews#confirm" => :manage_client_configuration,
    "api/v1/admin/quickbooks_stub_uploads#view_page" => :manage_client_configuration,
    "api/v1/admin/quickbooks_stub_uploads#preview" => :manage_client_configuration,
    "api/v1/admin/quickbooks_stub_uploads#confirm" => :manage_client_configuration,
    "api/v1/admin/historical_imports#preview" => :manage_client_configuration,
    "api/v1/admin/historical_imports#apply" => :manage_client_configuration,
    "api/v1/admin/historical_imports#lock" => :manage_client_configuration,
    "api/v1/admin/historical_imports#verify_source_files" => :manage_client_configuration,
    "api/v1/admin/historical_imports#download_source_file" => :manage_client_configuration,
    "api/v1/admin/historical_imports#verify_cutover" => :manage_client_configuration,
    "api/v1/admin/historical_imports#update_cutover_review" => :manage_client_configuration,
    "api/v1/admin/historical_imports#approve_cutover" => :manage_client_configuration,
    "api/v1/admin/historical_imports#download_cutover_evidence" => :payroll_operations,
    "api/v1/admin/historical_imports#archive_unlinked_workers" => :manage_client_configuration,
    "api/v1/admin/historical_imports#preview_client_bootstrap" => :manage_client_configuration,
    "api/v1/admin/historical_imports#apply_client_bootstrap" => :manage_client_configuration,
    "api/v1/admin/historical_imports#update_worker" => :manage_client_configuration,
    "api/v1/admin/historical_imports#preview_ytd_bridge" => :manage_client_configuration,
    "api/v1/admin/historical_imports#apply_ytd_bridge" => :manage_client_configuration,
    "api/v1/admin/historical_paycheck_adjustments#index" => :payroll_operations,
    "api/v1/admin/historical_paycheck_adjustments#preview" => :manage_client_configuration,
    "api/v1/admin/historical_paycheck_adjustments#create" => :manage_client_configuration,
    "api/v1/admin/historical_paycheck_adjustments#reverse" => :manage_client_configuration,
    "api/v1/admin/historical_paycheck_adjustments#event" => :manage_client_configuration,
    # Placeholder email marks apply across the whole organization, so company-level
    # client_management / configuration access is never enough.
    "api/v1/admin/employee_contact_hygiene#mark_placeholder_email" => :manage_organization,
    "api/v1/admin/employee_contact_hygiene#unmark_placeholder_email" => :manage_organization,
    "api/v1/admin/client_operating_profiles#activate_lifecycle_mode" => :manage_organization,
    "api/v1/admin/tax_staff_access_grants#update_settings" => :manage_organization_modules,
    "api/v1/admin/tax_staff_access_grants#create" => :manage_tax_staff_access,
    "api/v1/admin/tax_staff_access_grants#invite" => :manage_tax_staff_access,
    "api/v1/admin/tax_staff_access_grants#update" => :manage_tax_staff_access,
    "api/v1/admin/tax_staff_access_grants#revoke" => :manage_tax_staff_access,
    "api/v1/admin/organizations/entitlements#update" => :manage_platform,
    "api/v1/admin/companies/entitlements#update" => :manage_platform,
    "api/v1/admin/activity#deploy_readiness" => :view_deploy_readiness,
    "api/v1/admin/release_notes#approve" => :approve_release_notes
  }.freeze

  def self.capability_for(controller_path:, action_name:)
    ACTION_CAPABILITIES["#{controller_path}##{action_name}"] || CONTROLLER_CAPABILITIES[controller_path]
  end

  def self.allowed?(user, capability, company: nil)
    return false unless user
    return ViewAsGrant.allowed_staff?(user) if capability == :start_view_as

    return true if CAPABILITY_ROLES.fetch(capability).include?(user.role)
    return false unless DELEGATABLE_CAPABILITIES.include?(capability) && company

    client_management_allowed?(user, company)
  end

  # Never use a memoized user, company, assignment collection or home-company
  # fallback to establish a delegated privilege. Revocation takes effect on the
  # next check, including service checks made after a request was authorized.
  def self.client_management_allowed?(user, company)
    return false unless user&.accountant? && company

    User.uncached do
      actor = User.find_by(id: user&.id)
      target = Company.includes(:organization).find_by(id: company&.id)
      next false unless actor&.accountant? && actor.payroll_access_allowed? &&
        target&.active? && target.organization&.active? && target.operating? &&
        target.test_workspace_archived_at.nil? && actor.organization_id == target.organization_id

      CompanyAssignment.active_access.exists?(user_id: actor.id, company_id: target.id, client_management: true)
    end
  end

  # Historical approvals are separate from source/calendar configuration and
  # must also respect each accountant or manager's assigned client scope.
  def self.historical_reconciliation_allowed?(user, company)
    user.present? && company.present? && allowed?(user, :manage_historical_time_reconciliation) &&
      user.payroll_access_allowed? && company.active? && company.organization.active? &&
      company.test_workspace_archived_at.nil? && user.accessible_company_ids.include?(company.id)
  end

  # Connecting an operator's own AIRE identity does not grant source setup.
  def self.own_aire_account_link_allowed?(user, company)
    user.present? && company.present? && allowed?(user, :manage_own_aire_account_link) &&
      user.payroll_access_allowed? && company.active? && company.organization.active? &&
      company.test_workspace_archived_at.nil? && user.accessible_company_ids.include?(company.id)
  end

  # Every write that creates, changes, re-addresses or resends an invitation
  # or role involving a PRIVILEGED_ROLES role: only an active super admin
  # passes. Callers pass the roles read from the locked row they write.
  def self.privileged_role_write_allowed?(actor, *roles)
    return true if roles.flatten.none? { |role| PRIVILEGED_ROLES.include?(role.to_s) }

    actor.present? && actor.active? && actor.super_admin?
  end

  def self.can_view_restricted_lifecycle_notes?(user)
    user&.organization_admin? || user&.manager?
  end

  def self.capabilities_for(user, company: nil)
    capabilities = (CAPABILITY_ROLES.keys - ROLE_ONLY_CAPABILITIES).select { |capability| allowed?(user, capability) }
    capabilities |= DELEGATABLE_CAPABILITIES if company && client_management_allowed?(user, company)
    capabilities.map(&:to_s)
  end

  def self.error_message(capability)
    CAPABILITY_ERRORS.fetch(capability)
  end
end
