# frozen_string_literal: true

# What the activity log may say about each kind of record. It is an allow-list:
#
# - FIELDS and TAX_FIELDS: these fields keep their before and after values.
#   Any other field of theirs that changes is named without its value ("Social
#   Security number changed"), and is never read.
# - CALCULATED: results, not decisions. An entry counts them.
# - NOT_TRACKED: nothing is kept, for the reason given.
#
# spec/models/audit_tracked_models_spec.rb fails when a model is on none of
# these lists, or when a private or encrypted field is on the first two. Never
# list a tax ID, bank or routing number, birth date, password, PIN, token,
# file content, medical or HR detail, message, free-text note or exact
# location.
class AuditTrackedModels
  FIELDS = {
    "AccountingHandoffMeasurement" => %w[minutes_spent].freeze,
    "AgencyNotice" => %w[
      agency title tax_year quarter notice_date received_on response_due_on assigned_to_id status disposition
      resolved_at
    ].freeze,
    "AgencyNoticeDocument" => %w[role].freeze,
    "CertifiedPayrollCertifyingOfficial" => %w[user_id title revoked_at].freeze,
    "CertifiedPayrollClassification" => %w[code name status archived_at].freeze,
    "CertifiedPayrollPortalMapping" => %w[project_id portal_type max_rows_per_file include_pii].freeze,
    "CertifiedPayrollProject" => %w[
      code name status timekeeping_site_id contractor_role cwhssa_applicable weighted_ot_floor_mode
      excess_cash_fringe_ot_treatment ccpwr_offsets_fringe submission_channel requires_no_work_reports starts_on
      subcontract_completed_on prime_contract_completed_on archived_at retention_locked_until
    ].freeze,
    "CertifiedPayrollProjectRegime" => %w[project_id paid_holidays_per_year_required effective_on ends_on].freeze,
    "CertifiedPayrollReport" => %w[
      project_id week_starting_on week_ending_on no_work_performed final_report status retention_locked_until
    ].freeze,
    "CertifiedPayrollSignature" => %w[signing_method box5_fringe_benefits box5_confirmed].freeze,
    "CertifiedPayrollTimeEntry" => %w[work_date started_at project_id classification_id hours_worked].freeze,
    "CertifiedPayrollWageDetermination" => %w[project_id wd_source_type construction_type effective_on ends_on].freeze,
    "CertifiedPayrollWdRate" => %w[
      classification_id basic_hourly_rate fringe_hourly_rate is_conformance conformance_sf1444_status
      conformance_retroactive_from
    ].freeze,
    # Not its name: an account can be named after a person.
    "BooksAccount" => %w[number account_type retired_at].freeze,
    "BooksExportBatchEntry" => %w[journal_number import_status import_status_updated_at].freeze,
    "BooksExportSetting" => %w[edition].freeze,
    "CheckCatchUp" => %w[original_date assumed_date reversed_at].freeze,
    "CheckNonClearingProof" => %w[
      operation_kind original_amount_cents proof_kind pending_presentment_disposition confirmed_on
      stop_payment_expires_on
    ].freeze,
    "CheckPayee" => %w[name default_check_type active deactivated_at].freeze,
    "CheckPaymentTemplate" => %w[check_payee_id name check_type payment_period_type memo_pattern active deactivated_at].freeze,
    "CheckPrintRun" => %w[check_stock_type confirmed_at printer_profile_id status].freeze,
    "CheckSignoffSheet" => %w[generated_at].freeze,
    "ClientDocument" => %w[
      category file_name file_size shared_by_staff title visible_to_client scan_status archived_at reviewed_at
      uploaded_for_message evidence_retained
    ].freeze,
    "ClientOperatingProfile" => %w[
      client_portal_enabled confirmed_at effective_on employee_portal_enabled ends_on hours_source offering
      legacy_pinned
    ].freeze,
    "ClientPortalMessage" => %w[kind].freeze,
    "ClientPortalThread" => %w[resolved_at status subject].freeze,
    "ClientProfitabilitySetting" => %w[cost_basis default_cost_pending default_spread_overhead].freeze,
    "Company" => (AuditRecordSnapshot::SAFE_FIELDS.fetch("Company") - %w[legal_name status] + %w[
      active pay_frequency check_stock_type check_offset_x check_offset_y next_check_number auto_create_fit_check
      client_payroll_approval_required w2_delivery primary_hours_source simple_payroll_register_enabled
      historical_payroll_enabled employee_intake_expires_at active_printer_profile_id bank_name regular_pay_lookback
      regular_pay_threshold payday_rule_baseline payday_rule_baseline_until ssa_address_line1 ssa_address_line2
      subdomain_slug
    ]).freeze,
    "CompanyAssignment" => %w[client_management expires_at user_id workspace_access_level].freeze,
    "CompanyChecklistItemOverride" => %w[
      item_key source label category enabled proof_required due_offset_days_from_payday default_assignee_id
    ].freeze,
    "CompanyCredentialType" => %w[name category owner_party status archived_at].freeze,
    "CompanyEntitlement" => %w[effective_on ends_on payer_type enforcement_mode].freeze,
    "CompanyFulfillmentStepDefault" => %w[step_key enabled default_assignee_id due_offset_days_from_payday proof_required].freeze,
    "CompanyHelpContact" => %w[name role phone email text_ok].freeze,
    "CompanyHrTaskOption" => %w[owner_party].freeze,
    "CompanyJobRole" => %w[name occupation_code active].freeze,
    "CompanyModuleSwitch" => %w[key turned_on_at catch_up_from turned_off_at].freeze,
    "CompanyPaySchedule" => %w[
      client_approval_due_days_before_payday client_files_due_days_before_payday confirmation_status confirmed_at
      effective_on ends_on frequency pay_date_offset_days pay_date_rule payroll_cutoff_at_minutes
      payroll_cutoff_days_before period_anchor_date period_rule period_start_weekday source time_tracking_cutoff_days
      time_tracking_cutoff_rule timezone payday_exception_ends_on semimonthly_weekday semimonthly_first_ordinal
      semimonthly_second_ordinal
    ].freeze,
    "CompanyPolicy" => %w[title owner_party ack_due_days status archived_at].freeze,
    "CompanyPolicyVersion" => %w[version_label effective_on published_at requires_reacknowledgment].freeze,
    "CompanyWorkweek" => %w[
      confirmation_status confirmed_at daily_overtime_threshold_hours effective_on ends_on source starts_at_minutes
      starts_on_weekday timezone weekly_overtime_threshold_hours
    ].freeze,
    "DailyTimeRecord" => %w[actual_worked_hours holiday_hours pto_hours scheduled_hours source work_date].freeze,
    "DeductionType" => %w[
      active category default_amount generates_check is_percentage name payee_name reporting_group
      written_authorization_required dol_approval_expires_on
    ].freeze,
    "DeliveryConsent" => %w[user_id kind method withdrawn_at withdrawal_confirmation_status].freeze,
    "DeliveryPreference" => %w[user_id kind choice].freeze,
    "DemoAccessSetting" => %w[only_listed_addresses].freeze,
    "DemoEmailApproval" => %w[email source].freeze,
    "DemoOrganizationEmailApproval" => %w[email source].freeze,
    "Department" => %w[active name].freeze,
    "DirectDepositPaymentConfirmation" => %w[settled_on user_id].freeze,
    "Employee" => (AuditRecordSnapshot::SAFE_FIELDS.fetch("Employee") + %w[
      w4_dependent_credit w4_effective_on w4_form_version w4_signed_on w4_step2_multiple_jobs w4_step4a_other_income
      w4_step4b_deductions portal_pending_approval document_readiness_required readiness_gate_enforced
      intake_payroll_eligible_from intake_payroll_confirmed_at ssa_address_line1 ssa_address_line2 w9_intake_pending
      w9_intake_closed_at configuration_review_status
    ]).freeze,
    "EmployeeAccountLink" => %w[
      user_id status activated_at former_at revoked_at invite_code_issued_by_staff sign_up_email_for_notices
      last_invited_at activation_notice_status
    ].freeze,
    "EmployeeAppActivation" => %w[activated_at part revoked_at].freeze,
    "EmployeeAppEarlyAccessWindow" => %w[ended_at expires_on].freeze,
    "EmployeeChangeRequest" => %w[own_record request_kind reviewed_at status requested_effective_on].freeze,
    "EmployeeCompensationChange" => %w[
      pay_rate employment_type salary_type pay_frequency contractor_pay_type effective_on ends_on source
      historical_correction
    ].freeze,
    "EmployeeContactChangeToConfirm" => %w[confirmed_at change_kind].freeze,
    "EmployeeCredential" => %w[company_credential_type_id issued_on expires_on state].freeze,
    "EmployeeDeduction" => %w[active amount deduction_type_id is_percentage written_authorization_on_file_on].freeze,
    "EmployeeDocument" => %w[tax_year status corrected withdrawn_at money_changed correction_label ytd_changed tax_form].freeze,
    "EmployeeDocumentRequirement" => %w[due_on label received_at required_for_payroll requirement_type reviewed_at status].freeze,
    "EmployeeEmergencyContact" => %w[].freeze,
    "EmployeeFormSearch" => %w[form_kind outcome recorded_by_staff].freeze,
    "EmployeeHrTask" => %w[lifecycle_kind task_key owner_party due_on status completed_on].freeze,
    "EmployeeI9Record" => %w[
      employment_span_start first_work_day expected_short_employment form_choice section1_completed_on
      section2_completed_on reverification_due_on reverified_on supplement_b_completed_on
    ].freeze,
    "EmployeeLoan" => %w[
      balance_as_of balance_source current_balance deduction_type_id first_deduction_date name opening_balance
      original_amount paid_off_date payment_amount principal_amount_known start_date status stopped_at tracking_mode
      deduction_schedule
    ].freeze,
    "EmployeeLoanScheduleEntry" => %w[entry_type amount due_month slot_pay_date].freeze,
    "EmployeeNote" => %w[].freeze,
    "EmployeePayrollField" => %w[active amount end_date payroll_field_definition_id percentage start_date].freeze,
    "EmployeePlaceholderEmail" => %w[email].freeze,
    "EmployeeReadinessOverride" => %w[expires_on default_w4_acknowledged granted_at revoked_at].freeze,
    "EmployeeRetirementElection" => %w[
      catch_up_enabled effective_on eligible employer_match_annual_cap employer_match_deferral_cap_rate
      employer_match_destination employer_match_mode employer_match_period_cap employer_match_rate
      employer_match_ytd_before_system employer_roth_available limitation_year_type participating
      plan_annual_employee_limit plan_type regular_plan_deferral_limit related_plan_review_required roth_amount
      roth_available roth_contribution_type roth_rate source traditional_amount traditional_contribution_type
      traditional_rate true_up_policy
    ].freeze,
    "EmployeeRetirementYearInput" => %w[
      eligible_compensation_before_system employer_additions_before_system external_roth_deferrals
      external_traditional_deferrals non_roth_after_tax_before_system opening_balances_verified prior_year_fica_wages
      prior_year_wage_status tax_year
    ].freeze,
    "EmployeeSignedFormUpload" => %w[form_kind received_on form_year scan_status linked_to_legacy_source].freeze,
    "EmployeeStatusEvent" => %w[effective_date event_type last_worked_on previous_status resulting_status source].freeze,
    "EmployeeTinMatchResult" => %w[tin_type result source checked_on].freeze,
    "EmployeeTippedOccupation" => %w[effective_from effective_to occupation_code source].freeze,
    "EmployeeVerificationItem" => %w[event_kind status affects_pay effective_on fixed_by_staff returned_at].freeze,
    "EmployeeW4Election" => %w[
      additional_withholding allowances effective_on filing_status source w4_dependent_credit w4_signed_on
      w4_step2_multiple_jobs w4_step4a_other_income w4_step4b_deductions received_on receipt_method
      withholding_exempt exempt_tax_year nonresident_alien
    ].freeze,
    "EmployeeW4Invite" => %w[status expires_at completed_at revoked_at delivery_status].freeze,
    "EmployeeW4Signature" => %w[user_id form_year ssn_matched_record received_on signing_mode].freeze,
    "EmployeeW9Invite" => %w[status expires_at completed_at revoked_at delivery_status bounce_type].freeze,
    "EmployeeW9ReviewRequest" => %w[status reviewed_at applied_at tin_follow_up_due_on].freeze,
    "EmployeeW9Submission" => %w[source upload_form_kind received_on auth_method].freeze,
    "EmployeeWageRate" => %w[active is_primary label rate].freeze,
    "EmployeeWageRateVersion" => %w[label rate is_primary active effective_on ends_on source historical_correction].freeze,
    "EmployeeWithholdingLetter" => %w[
      agency letter_type letter_date received_on begin_on effective_on filing_status outcome
    ].freeze,
    "EmployeeWorkProfile" => %w[
      confirmation_status confirmed_at effective_on ends_on mixed_rate_pay_basis overtime_status pay_basis
      salary_covers_weekly_hours source standard_weekly_hours timekeeping_mode
    ].freeze,
    "EmployeeYearFicaSourceReview" => %w[external_medicare_wage_bound external_ss_wage_bound tax_year through_pay_date].freeze,
    "Expense" => %w[category due_on expense_on payment_included_at_creation total_amount voided_at].freeze,
    "ExpenseArtifact" => %w[scan_status].freeze,
    "ExpensePayment" => %w[amount paid_on payment_method reversed_at].freeze,
    "ExpenseVendor" => %w[active email name].freeze,
    "ExternalWorkforceEvidenceHold" => %w[scope_kind covers_from covers_through released_at].freeze,
    "ExternalWorkforceIdentityMapping" => %w[worker_status disposition disposition_source decided_at login_link_status].freeze,
    "FederalDepositScheduleDetermination" => %w[
      tax_year basis form_944_line9 employer_started_on schedule next_day_trigger_on prior_year_trigger_on
      prior_year_no_trigger reviewed_at
    ].freeze,
    "FederalDepositScheduleSecondReview" => %w[reviewed_at].freeze,
    "FilingSubmitter" => %w[name address_line1 address_line2 city state zip contact_name contact_phone contact_email].freeze,
    "FinanceApiToken" => %w[expires_at name revoked_at].freeze,
    "FinanceBook" => %w[active is_default kind legal_name name].freeze,
    "Form1099FilingReadiness" => %w[marked_ready_at tax_year total_compensation].freeze,
    "Form500Filing" => %w[confirmation_number payment_amount payment_date receipt_attached status].freeze,
    "Form941xCorrection" => %w[
      tax_year quarter process_type status irs_disposition discovery_date expected_filing_date
      overreporting_recovery_kind prior_claim_for_same_overpayment irs_adjustment_impermissible_notice
      overpayment_paid_on lookback_eligible_payment_total underpayment_paid_on three_year_expires_on
      two_year_payment_expires_on refund_statute_expires_on assessment_statute_expires_on
      has_statute_consent_agreement consent_executed_on consent_assessment_expires_on consent_refund_expires_on
      statute_extension_recoverable_cap includes_us_fit_withholding irc_3509_applicable manual_cpa_review_required
      total_tax_correction schedule_b_mode reviewed_at
    ].freeze,
    "GeneralTransmittal" => %w[preparer_name recipient_name source_kind status title transmittal_date].freeze,
    "GeneralTransmittalArtifact" => %w[].freeze,
    "GeneralTransmittalItem" => %w[amount check_number included item_type payable_to title].freeze,
    "HistoricalClientBootstrap" => %w[applied_at status].freeze,
    "HistoricalImportBatch" => %w[applied_at locked_at status].freeze,
    "HistoricalImportCutoverReview" => %w[approved_at status].freeze,
    "HistoricalPaycheckAdjustment" => %w[
      adjusted_gross after_tax_deductions effective_pay_date employee_taxes employer_contributions employer_taxes
      federal_income_tax filing_quarter filing_year gross_pay hours_total kind medicare_tax net_pay pretax_deductions
      social_security_tax total_payroll_cost
    ].freeze,
    "HistoricalWorker" => %w[hire_date mapping_status match_method source_status].freeze,
    "Invoice" => %w[
      archived archived_at discount_type discount_value due_date invoice_date invoice_number issued_at legacy_status
      paid_at recurrence_on sent_at service_period_end service_period_start status total_amount voided_at
      due_date_manual service_period_manual tax_practice_origin
    ].freeze,
    "InvoiceArtifact" => %w[kind].freeze,
    "InvoiceBillingProfile" => %w[
      active email invoice_prefix is_default legal_name name phone website numbering_style next_invoice_number
      show_service_period show_item_column show_how_to_pay
    ].freeze,
    "InvoiceCreditNote" => %w[credit_number issue_date status total_amount voided_at].freeze,
    "InvoiceDelivery" => %w[channel delivered_at].freeze,
    "InvoiceLineItem" => %w[amount quantity rate service_date line_kind item_name reimbursement_review_required].freeze,
    "InvoicePayment" => %w[amount payment_method received_on reversed_at system_generated].freeze,
    "InvoiceRecipient" => %w[active default_rate email invoice_prefix name template_type tax_practice_origin].freeze,
    "InvoiceRecurrence" => %w[active due_after_days ends_on interval_unit next_on start_on].freeze,
    "InvoiceSendSchedule" => %w[send_at sent_at status].freeze,
    "LoanTransaction" => %w[amount balance_after balance_before source transaction_date transaction_type].freeze,
    "NativeTimePayApplication" => %w[applied_at].freeze,
    "NativeTimePayAuthorization" => %w[starts_on ends_on revoked_at].freeze,
    "NewHireReportSubmission" => %w[submitted_on channel].freeze,
    "NewHireReportSubmissionItem" => %w[first_work_day first_compensated_on result].freeze,
    "NonEmployeeCheck" => %w[
      amount auto_generated_type check_number check_type confirmation_number due_date paid_at payable_to
      payee_employee_id payment_date payment_method payment_period_type tax_month tax_quarter tax_year voided
      voided_at issued_outside_app
    ].freeze,
    "NonEmployeeCheckLineItem" => %w[amount].freeze,
    "NonEmployeeCheckSupersession" => %w[user_id].freeze,
    "OnboardingFormRequest" => %w[form_kind channel due_on status closed_at next_reminder_on].freeze,
    "OnboardingFormSetting" => %w[redo_all_since w4_link_delivery].freeze,
    "Organization" => %w[client_limit name status tax_staff_shared_login_enabled demo support_phone support_email].freeze,
    "OrganizationComplianceClearance" => %w[kind granted_at revoked_at].freeze,
    "OrganizationConfigDefault" => %w[effective_on ends_on].freeze,
    "OrganizationEntitlement" => %w[effective_on ends_on enforcement_mode seasonal_seats_active_until].freeze,
    "OrganizationFulfillmentStepDefault" => %w[].freeze,
    "OrganizationModuleSwitch" => %w[key turned_on_at turned_off_at].freeze,
    "PayComponentTaxRule" => %w[
      active additional_medicare_treatment approved_at component_kind display_name effective_from effective_to
      fit_treatment medicare_treatment reimbursement_treatment retirement_treatment social_security_treatment
      swica_treatment
    ].freeze,
    "PayPeriod" => (AuditRecordSnapshot::SAFE_FIELDS.fetch("PayPeriod") - %w[pay_frequency notes pay_date_shift_reason void_reason] + %w[
      cycle voided_at unapproved_at supplemental_withholding_method client_approval_retained primary_hours_source
    ]).freeze,
    "PayPeriodCustomChecklistItem" => %w[label category assignee_id due_on proof_required status completed_at].freeze,
    "PayPeriodExcludedEmployee" => %w[].freeze,
    "PayPeriodFulfillmentStep" => %w[step_key status assigned_to_id due_on proof_required started_at completed_at].freeze,
    "PayPeriodLoanScheduleDecision" => %w[decision revoked_at].freeze,
    "PayPeriodVerificationAcknowledgement" => %w[acknowledged_at].freeze,
    "PayrollBridgeOverlapDecision" => %w[tax_year disposition].freeze,
    "PayrollEntryResolution" => %w[].freeze,
    "PayrollFieldDefinition" => %w[
      active amount_type category default_amount default_percentage kind name payee_name reporting_group
      show_in_payroll_grid tax_treatment
    ].freeze,
    "PayrollFilingRecord" => %w[
      confirmation_number filing_type quarter resolved_at status submitted_at tax_year agency filing_kind
    ].freeze,
    "PayrollFilingResponsibility" => %w[
      filing_type imported_payroll_inclusion prior_provider_through quarter responsible_party reviewed_at
      source_cutoff_date tax_year
    ].freeze,
    "PayrollGoLiveReview" => %w[approved_at effective_on status].freeze,
    "PayrollHistoryReviewItem" => %w[tax_year subject_type status resolved_at].freeze,
    "PayrollImportRecord" => %w[status].freeze,
    "PayrollIntakeRow" => %w[
      disposition excluded loan_deduction match_method overtime_hours regular_hours reported_tips status
      tips_paid_out week1_hours week1_tips week2_hours week2_tips
    ].freeze,
    "PayrollIntakeSession" => %w[applied_at reviewed_at source_type status].freeze,
    "PayrollItem" => (AuditRecordSnapshot::SAFE_FIELDS.fetch("PayrollItem") - %w[check_memo] + %w[
      payment_delivery_method scheduled_hours cash_tips_reported voided voided_at insurance_payment
    ]).freeze,
    "PayrollItemFieldEntry" => %w[
      active amount category employee_paid employer_paid kind label payroll_field_definition_id reporting_group
      source tax_treatment
    ].freeze,
    "PayrollLateCorrectionDelivery" => %w[].freeze,
    "PayrollLateCorrectionDisposition" => %w[paying_path deliver_by approved_at].freeze,
    "PayrollLiabilityObligationDueDate" => %w[authority due_date].freeze,
    "PayrollParallelRunReview" => %w[
      cornerstone_deductions cornerstone_gross_pay cornerstone_net_pay cornerstone_taxes result source_deductions
      source_gross_pay source_net_pay source_taxes
    ].freeze,
    "PayrollReminderConfig" => %w[days_before_due enabled send_overdue_alerts].freeze,
    "PayrollStandingChange" => %w[kind active label required allow_none].freeze,
    "PayrollSubmission" => %w[submitted_at no_changes acknowledged_at].freeze,
    "PayrollSubmissionDocument" => %w[role].freeze,
    "PayrollSubmissionDraft" => %w[].freeze,
    "PayrollSubmissionImport" => %w[applied_at].freeze,
    "PayrollSubmissionPeriod" => %w[start_date end_date pay_date source status files_due_on approval_due_on].freeze,
    "PolicyAcknowledgment" => %w[method acknowledged_on].freeze,
    "PortalFileRequest" => %w[title category due_on status resolved_at].freeze,
    "PortalMessageAttachment" => %w[].freeze,
    "PortalNotificationPreference" => %w[user_id category delivery_mode].freeze,
    "PortalNotificationRecipient" => %w[user_id email team_role].freeze,
    "PrinterProfile" => %w[archived_at check_offset_x check_offset_y check_stock_type is_default name].freeze,
    "PriorProviderHistoryDraft" => %w[step tax_year].freeze,
    "PriorProviderHistoryOnboarding" => %w[
      activated_at reversed_at status takeover_on tax_year requires_admin_activation takeover_quarter_filing_party
      takeover_quarter_deposit_custody
    ].freeze,
    "QuarterlyCompliancePacket" => %w[
      assigned_to_id internal_target_date official_due_date quarter reviewed_at status year
    ].freeze,
    "QuarterlyComplianceTask" => %w[
      assigned_to_id due_date filed_at filing_confirmation_number internal_target_date paid_at payment_amount
      payment_confirmation_number proof_attached reviewed_at status task_type
    ].freeze,
    "ReleaseNote" => %w[
      title where_label who_it_affects audience category released_on status published_at approved_at major
      archived_at
    ].freeze,
    "ReleaseNoteScreenshot" => %w[].freeze,
    "RemittanceSettlement" => %w[
      authority payer payer_name amount settled_on method evidence_kind verified_on verification_source withdrawn_at
      returned_at
    ].freeze,
    "RemittanceSettlementApplication" => %w[amount state released_at].freeze,
    "TaxStaffAccessGrant" => %w[user_id tax_role status granted_at revoked_at].freeze,
    "TimeTrackingCategoryMapping" => %w[historical_attribution history_through_on import_enabled].freeze,
    "TimeTrackingClassificationReconciliation" => %w[
      check_number gross_wage_difference payment_effective_on payroll_overtime_hours payroll_regular_hours
      source_overtime_hours source_regular_hours status
    ].freeze,
    "TimeTrackingCorrectionDisposition" => %w[overtime_hours regular_hours source_kind total_hours].freeze,
    "TimeTrackingEarningChoice" => %w[].freeze,
    "TimeTrackingEmployeeMapping" => %w[].freeze,
    "TimeTrackingFinancialCorrectionLink" => %w[].freeze,
    "TimeTrackingImport" => %w[
      applied_at end_date fetch_end_date fetch_start_date source_processing_status start_date status
    ].freeze,
    "TimeTrackingLateHoursRun" => %w[applied_at resolved_at state].freeze,
    "TimeTrackingManualAllocation" => %w[original_work_date overtime_hours regular_hours status].freeze,
    "TimeTrackingSource" => %w[active cutoff_enforcement_starts_on historical_reconciliation_required name].freeze,
    "Timecard" => %w[ocr_status period_end period_start reviewed_at scan_status].freeze,
    "TimekeepingBreak" => %w[
      break_type status started_at ended_at start_work_date end_work_date duration_seconds fully_relieved paid
      qualifying_unpaid_meal undone_at minimum_unpaid_meal_seconds meal_relief_source
    ].freeze,
    "TimekeepingBreakType" => %w[name kind paid expected_minutes minimum_unpaid_minutes status archived_at].freeze,
    "TimekeepingClockRule" => %w[
      early_clock_in_minutes schedule_required daily_alert_minutes weekly_alert_minutes auto_approve_ordinary_shifts
      auto_approve_max_minutes auto_approve_clock_out_grace_minutes
    ].freeze,
    "TimekeepingCutoff" => %w[cutoff_source override_cutoff_at].freeze,
    "TimekeepingHistoryReconciliationItem" => %w[kind status disposition].freeze,
    "TimekeepingHoursReportExport" => %w[export_kind period_start period_end period_source].freeze,
    "TimekeepingKioskDevice" => %w[site_id name status expires_at revoked_at pause_requires_manager].freeze,
    "TimekeepingKioskSetting" => %w[identification_mode pin_length break_types pairing_duration_days].freeze,
    "TimekeepingKioskWorkerCredential" => %w[
      status configured_at disabled_at pin_self_set_pending legacy_pin_carried_over pin_digits
    ].freeze,
    "TimekeepingLeaveRequest" => %w[start_date end_date starts_at ends_at status decided_at cancelled_at].freeze,
    "TimekeepingLocationPolicy" => %w[enforcement unavailable_action accuracy_allowance_meters].freeze,
    "TimekeepingLockGrant" => %w[user_id grantee_kind granted_at expires_at revoked_at].freeze,
    "TimekeepingPeriodLock" => %w[starts_on ends_on status locked_at unlocked_at locked_by_kind unlocked_by_kind].freeze,
    "TimekeepingPeriodOwnershipFence" => %w[native_effective_on state activated_at].freeze,
    "TimekeepingPolicySetting" => %w[
      long_break_pay_policy long_meal_threshold_minutes long_rest_threshold_minutes stale_shift_hours
      stale_shift_post_schedule_hours unscheduled_long_shift_hours late_delivery_review_seconds
      meal_pay_reporting_mode rest_break_minutes time_cutoff_mode meal_relief_question
    ].freeze,
    "TimekeepingPunch" => %w[punch_type work_date undone_at].freeze,
    "TimekeepingReviewBatch" => %w[review_status status undone_at].freeze,
    "TimekeepingReviewGroup" => %w[name code status archived_at].freeze,
    "TimekeepingReviewGroupReviewer" => %w[review_group_id user_id status revoked_at].freeze,
    "TimekeepingSchedule" => %w[
      name start_time_minutes end_time_minutes crosses_midnight early_clock_in_minutes status archived_at
    ].freeze,
    "TimekeepingSchedulePreset" => %w[
      name start_time_minutes end_time_minutes crosses_midnight early_clock_in_minutes status archived_at
    ].freeze,
    "TimekeepingScheduledShift" => %w[preset_id work_date starts_at ends_at early_clock_in_minutes status cleared_at].freeze,
    "TimekeepingSelfApprovalGrant" => %w[user_id granted_at revoked_at].freeze,
    "TimekeepingShift" => %w[
      status clocked_in_at clocked_out_at clock_in_work_date clock_out_work_date worked_seconds entry_source
      paid_break_seconds unpaid_break_seconds undone_at withdrawn_at
    ].freeze,
    "TimekeepingShiftAutoClosure" => %w[
      prior_status threshold_seconds closed_at worked_seconds required_details_missing period_locked
    ].freeze,
    "TimekeepingShiftChangeRequest" => %w[
      kind status requested_clocked_in_at requested_clocked_out_at requested_unpaid_break_seconds decided_at
    ].freeze,
    "TimekeepingShiftCorrection" => %w[
      review_group_id corrected_clocked_in_at corrected_clocked_out_at corrected_clock_in_work_date
      corrected_clock_out_work_date corrected_paid_break_seconds corrected_unpaid_break_seconds
      corrected_worked_seconds
    ].freeze,
    "TimekeepingShiftException" => %w[
      exception_type authority_kind work_date worker_consented employer_consented extraordinary_emergency
    ].freeze,
    "TimekeepingShiftReviewDecision" => %w[
      review_group_id review_status overtime_authorization_status compensable_worked_seconds decided_at
      decision_source
    ].freeze,
    "TimekeepingSite" => %w[name code status archived_at geofence_radius_meters].freeze,
    "TimekeepingTimeAuthorityBoundary" => %w[subject_kind user_id effective_on status].freeze,
    "TimekeepingTimeOnlyEntry" => %w[user_id work_date minutes submitted_at].freeze,
    "TimekeepingTimeOnlyGrant" => %w[user_id status granted_at revoked_at].freeze,
    "TimekeepingWorkCategory" => %w[name code status archived_at].freeze,
    "TimekeepingWorkCategorySwitch" => %w[from_work_category_name to_work_category_name work_date].freeze,
    "TimekeepingWorkChoiceRecord" => %w[punch_type site_id work_category_id schedule_id review_group_id work_date].freeze,
    "TimekeepingWorkDetailSetting" => %w[required_from task_required].freeze,
    "TimekeepingWorkLine" => %w[minutes work_date internal_client period_type period_start].freeze,
    "TimekeepingWorkLog" => %w[kind work_date total_minutes review_status reviewed_at].freeze,
    "TimekeepingWorkLogRevision" => %w[author_kind total_minutes].freeze,
    "TimekeepingWorkerAssignment" => %w[schedule_id review_group_id status flexible_hours].freeze,
    "TimekeepingWorkerAssignmentCategory" => %w[work_category_id].freeze,
    "TimekeepingWorkerAssignmentSite" => %w[site_id is_primary].freeze,
    "Transmittal" => %w[check_number_first check_number_last preparer_name transmittal_date].freeze,
    "User" => %w[
      active client_access_level email invitation_status name platform_owner role deactivated_at view_as_allowed
      explicit_company_assignments
    ].freeze,
    "UserPrinterProfileSelection" => %w[check_stock_type printer_profile_id user_id].freeze,
    "W2FilingReadiness" => %w[marked_ready_at status year].freeze,
    "W2cCorrectionBatch" => %w[
      tax_year status ssa_original_complete_verified ssa_submission_channel manual_ssa_review_required reviewed_at
    ].freeze,
    "W2cCorrectionItem" => %w[before_values after_values touches_federal_fica touches_guam_withholding furnishing_method].freeze,
    "WageDeliveryAttestation" => %w[delivered_on basis].freeze,
    "WorkHourClientLink" => %w[active disposition].freeze,
    "WorkHourStaffLink" => %w[active disposition].freeze,
    "WorkerStatementRequest" => %w[source status resolved_at].freeze,
    "YearEndAcknowledgement" => %w[acknowledged_at tax_year].freeze,
    "YearEndBox12Classification" => %w[
      tax_year cash_tips_reported qualified_overtime_compensation classification_method reviewed_at
    ].freeze
  }.freeze

  # Tax Practice records. Only the Tax log describes them. Its entries can never
  # be taken back, so a value is kept only for how the work is going and how the
  # office is set up. Money, anything about a taxpayer or their return, and any
  # name or text are named as changed, never kept; when in doubt, leave it out.
  TAX_FIELDS = {
    "PracticeClientOperationAssignment" => %w[
      cadence_type cadence_interval cadence_anchor active_from active_until is_active auto_generate
    ].freeze,
    "PracticeDailyTask" => %w[task_date priority status due_on assigned_to_id completed_at].freeze,
    "PracticeOperationCycle" => %w[category period_start period_end due_on status generation_mode].freeze,
    "PracticeOperationTask" => %w[due_on assigned_to_id status started_at completed_at evidence_required].freeze,
    "PracticeOperationTemplate" => %w[category recurrence_type recurrence_interval auto_generate is_active].freeze,
    "PracticeOperationTemplateTask" => %w[
      due_offset_value due_offset_unit default_assignee_id evidence_required is_active
    ].freeze,
    "PracticeServiceTask" => %w[is_active].freeze,
    "PracticeServiceType" => %w[is_active].freeze,
    "TaxClient" => %w[archived_at].freeze,
    "TaxClientAccountLink" => %w[status revoked_at last_invited_at].freeze,
    "TaxClientContact" => %w[].freeze,
    "TaxClientServiceType" => %w[].freeze,
    "TaxComplianceTemplate" => %w[consent_kind status default_expiry_days].freeze,
    "TaxDependent" => %w[].freeze,
    "TaxDocumentRequest" => %w[needed_by status ask_round received_at received_via cancelled_at].freeze,
    "TaxIntakeSubmission" => %w[status submitted_at reviewed_at].freeze,
    "TaxPortalShareRequest" => %w[status closed_at].freeze,
    "TaxPracticeSetting" => %w[
      default_tax_year notify_on_transmittal_sent notify_on_transmittal_acknowledged hosting_region_policy
      default_consent_expiry_days return_retention_years archive_retention_years consent_retention_years
      audit_log_retention_years intake_unconverted_retention_days intake_rejected_retention_days
      public_intake_abandon_hours infected_file_policy self_approval_policy
    ].freeze,
    "TaxReturn" => %w[
      priority due_on tax_workflow_stage_id assigned_to_id signature_status filed_at received_at completed_at
      portal_visible documents_enabled
    ].freeze,
    "TaxReturnConsent" => %w[granted_at expires_at revoked_at paper_on_file].freeze,
    "TaxReturnDocument" => %w[client_visible scan_status upload_source].freeze,
    "TaxReturnIncomeSource" => %w[].freeze,
    "TaxReturnPayment" => %w[].freeze,
    "TaxTransmittal" => %w[status transmittal_date sent_at acknowledged_at].freeze,
    "TaxWorkflowStage" => %w[
      notify_client is_active requires_review_before_entry requires_signature_before_entry requests_signature_on_entry is_terminal portal_action_kind
    ].freeze
  }.freeze

  CALCULATED = %w[
    HistoricalYtdBridge PayrollItemDeduction PayrollItemEarning PayrollLiabilityCheckAllocation PayrollLiabilityEntry
    PayrollLiabilityPosting PayrollReviewPackage PayrollRunReceipt PayrollSourceSeal PayrollTimeAllocation
  ].freeze

  # Tracked models with no client or firm column of their own belong to
  # whoever this record belongs to.
  OWNED_THROUGH = {
    "InvoiceLineItem" => :invoice, "PortalNotificationPreference" => :user, "QuarterlyComplianceTask" => :quarterly_compliance_packet
  }.freeze

  # Models whose other columns are results: worth counting, not naming.
  WITH_RESULTS = %w[PayrollItem].freeze

  NOT_TRACKED = {
    "It is itself a log." => %w[
      AuditLog TaxAuditLog TaxConfigAuditLog WebsiteAuditLog
    ],
    "Each row is the kept history of a change made elsewhere, with who, when and why, and is never edited." => %w[
      AdminOverride AgencyNoticeEvent AireHistoryOperation AireHistoryReview AirePayrollCutoffOverride
      BooksAccountChoice BooksExportBatch BooksJournalNumber BooksSignedEntry BooksSignedEntryEvent CheckEvent
      CheckReconciliationEvent DemoShapeConversion EmployeeConfigurationReviewResolution
      EmployeeDocumentRequirementEvent EmployeeHrTaskEvent EmployeeTaxIdHistory HistoricalPaycheckAdjustmentEvent
      InvoiceEvent NonEmployeeCheckEdit PayPeriodCorrectionEvent PayPeriodFulfillmentStepEvent PayrollFilingEvent
      PayrollSubmissionStatusEvent TaxReturnWorkflowEvent TimekeepingCutoffEvent TimekeepingFinalPayRehearsalEvent
      TimekeepingKioskActionIntentReview TimekeepingKioskLockEvent TimekeepingLeaveRequestEvent
      TimekeepingPeriodOwnershipFenceEvent TimekeepingRecoveryEvent
    ],
    "The app works it out from records that are tracked." => %w[
      CheckCatchUpPreview CompanyYtdTotal DepartmentYtdTotal EmployeeYtdTotal HistoricalEmployeeYtdBalance
      HistoricalPaycheckFicaBasisProof InvoiceNumberSequence PayrollBridgeOverlapHead PayrollItemCertifiedLine
      PayrollItemFicaBasisProof PayrollItemLegacyDisposition PayrollItemLoanScheduleLine TimekeepingClockSubject
      TimekeepingShiftAttendance TimekeepingWorkAttribution
    ],
    "Messages, queues, sign-in sessions and hand-offs between systems. People don't edit them, and what they caused has its own entry." => %w[
      AirePayrollAcknowledgement AirePayrollCalendarPeriod AirePayrollCalendarPublication
      AirePayrollEntryAcknowledgement AirePayrollEvent AireVerifiedHistoryRolloutReceipt CableConnectionTicket
      CheckPrintGeneration EmailProviderEvent EmployeeAppClerkRevocation EmployeeAppInviteGroup
      EmployeeAppInviteGroupResult EmployeeDocumentNotice EmployeeEmailChangeNotice EmployeeSignedFormUploadScan
      FinanceApiRequest HistoricalClientBootstrapDispatch LegacyTaxIdMapping OnboardingFormBatch OnboardingFormSend
      OperationalQueueProbe PayrollReminderLog PortalNotificationDelivery PortalNotificationEvent PortalUploadCleanup
      ReleaseNoteScreenshotCleanup StagingQuarantine::Record StorageBackupRun TaxPortalInviteBatch
      TaxPracticeNotification TaxReturnBulkRun TimeTrackingCorrectionReceipt TimekeepingClockAction
      TimekeepingCutoffReminderDelivery TimekeepingKioskActionIntent TimekeepingKioskLeavingReport
      TimekeepingKioskSession TimekeepingPracticeChoice TimekeepingPracticeChoiceSync UserSession WorkerStatementLink
    ],
    "Notes that someone opened or saw something. No payroll record changes." => %w[
      PayrollSubmissionPeriodReadReceipt PortalDocumentReadReceipt PortalThreadReadReceipt ReleaseNoteRead
      TimekeepingCutoffAcknowledgement UserDailyActivity
    ],
    "Unfinished typing, saved as the person goes. The finished record is tracked when they save it." => %w[
      EmployeeW4AssistedSession EmployeeW4Draft InvoiceChatMessage InvoiceChatSession PayPeriodWorksheetDraft
    ],
    "Copied as is from a file or another system, thousands of rows at a time. The import has its own entry, and matching or correcting a row is tracked." => %w[
      ExternalWorkforceConversionItem ExternalWorkforceConversionLink ExternalWorkforceConversionRun
      ExternalWorkforceCutoffCarryRecord ExternalWorkforceCutoffCarryRun ExternalWorkforcePayrollObligation
      ExternalWorkforceSnapshot ExternalWorkforceSnapshotRecord ExternalWorkforceStatementImport
      ExternalWorkforceStatementRecord HistoricalImportSourceFile HistoricalPayPeriod HistoricalPaycheck
      HistoricalTaxWageReport PayrollIntakeDocument PunchEntry TimeTrackingDelegation TimeTrackingEntryAllocation
      TimeTrackingLegacyIdentityBinding TimeTrackingLockRolloutSelection TimekeepingHistoryEntryRevision
      TimekeepingHistoryExport TimekeepingHistoryImport TimekeepingHistoryPracticeReference TimekeepingKioskLegacyPin
      TrainingReplayBenchmark WorkHourImport WorkHourRow
    ],
    "Law, tax and form text the app ships with, or tax settings kept with old and new values in their own log (TaxConfigAuditLog)." => %w[
      AnnualRetirementLimit AnnualTaxConfig CertifiedPayrollRuleSet CheckSupersessionRolloutApproval
      DeliveryDisclosure EmployeeLegalText EmployeeTermsVersion FilingStatusConfig GuamCcpwrSchedule
      InformationReturnThreshold TaxBracket TaxTable W4CeremonyVersion W9CeremonyVersion
    ],
    "The website builder writes its own log (WebsiteAuditLog)." => %w[
      TenantDomain TenantSite TenantSiteMediaAsset TenantSitePage TenantSiteRelease WebsiteFormSubmission
    ],
    "A practice run or a support view, with its own entry when it starts and ends. No payroll record changes." => %w[
      TimekeepingFinalPayRehearsal TimekeepingHandoffRehearsal TimekeepingHandoffRehearsalItem ViewAsGrant
      PracticeSession
    ]
  }.freeze

  # Bookkeeping columns: ids, keys, counters, copies and system messages. A
  # change to one says nothing about the record, so it isn't even named.
  BOOKKEEPING = /
    \A(?:id|slug|position|sort_order|manifest|warnings|findings|metadata|payload|evidence|summary|totals|color)\z |
    _(?:id|ids|at|key|keys|uuid|digest|fingerprint|checksum|sha256|snapshot|token|count|version|generation|payload|metadata|errors?|hash|warnings)\z |
    \A(?:raw|preview|normalized|legacy|created|updated|profile_email|consecutive|failed|last_active|processed)_ |
    byte_size|content_type|ip_address|user_agent|attempts|revision|failure|idempotency|scan_status|access_events
  /x
  # Private fields whose names would otherwise count as bookkeeping.
  ALWAYS_NAMED = %w[ssn_encrypted bank_account_number_encrypted bank_routing_number_encrypted pin_lookup_digest].freeze
  # Whole forms saved in one column: worth saying they changed.
  NAMED_WHOLE = { "PriorProviderHistoryDraft" => %w[payload] }.freeze
  NAME_FIELDS = %w[name title label display_name payable_to file_name legal_name].freeze

  class << self
    def fields(model) = FIELDS[model] || TAX_FIELDS[model]
    def tax?(model) = TAX_FIELDS.key?(model)

    # A Tax record, or an invoice for a taxpayer and what hangs on one, which
    # Invoice Center keeps from Payroll staff: only the Tax log may say it changed.
    def for_tax?(record)
      return true if tax?(record.class.name)

      invoice = record.class.reflect_on_association(:invoice) ? record.invoice : record
      case invoice
      when Invoice then invoice.tax_practice_restricted?
      when InvoiceRecipient then invoice.tax_practice_origin?
      else false
      end
    end

    def calculated?(model) = CALCULATED.include?(model)
    def results?(model) = WITH_RESULTS.include?(model)

    # The columns of a tracked model that are named, without a value, when
    # they change.
    def hideable(model_class)
      @hideable ||= {}
      @hideable[model_class.name] ||= if results?(model_class.name) then model_class.column_names.select { |name| AuditPrivateText.name?(name) } - fields(model_class.name)
      else
        hidden(model_class, model_class.column_names)
      end
    end

    def hidden(model_class, names)
      always = ALWAYS_NAMED + NAMED_WHOLE.fetch(model_class.name, [])
      names - fields(model_class.name) - names.select { |name| name.match?(BOOKKEEPING) && always.exclude?(name) }
    end

    # What this one record is called, from its own kept fields only: no query.
    def record_name(record)
      kept = fields(record.class.name).select { |name| record.has_attribute?(name) }
      return if tax?(record.class.name)
      return [ record.first_name, record.last_name ].compact_blank.join(" ").presence if kept.include?("first_name")

      name = NAME_FIELDS.find { |field| kept.include?(field) && record.public_send(field).present? }
      record.public_send(name).to_s if name
    end
  end
end
