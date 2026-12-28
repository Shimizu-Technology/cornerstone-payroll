# frozen_string_literal: true

require "rails_helper"
require Rails.root.join("db/migrate/20261130130000_create_company_module_switches")
require Dir[Rails.root.join("db/migrate/*_add_certified_payroll_retention_lock.rb")].fetch(0)
require Dir[Rails.root.join("db/migrate/*_add_certified_payroll_retention_shared_guards.rb")].fetch(0)
require Rails.root.join("db/migrate/20261130131000_create_hr_tasks")
require Rails.root.join("db/migrate/20261130142000_create_hr_compliance_records")
require Rails.root.join("db/migrate/20261130170000_create_remittance_evidence")
require Rails.root.join("db/migrate/20261130140000_create_policies_and_credentials")
require Rails.root.join("db/migrate/20261202120000_add_w4_digital_module_switch_key")
require Rails.root.join("db/migrate/20261202140000_add_signed_form_uploads_module_switch_key")
require Rails.root.join("db/migrate/20261202140100_create_employee_signed_form_uploads")
require Rails.root.join("db/migrate/20261206220000_create_employee_signed_form_upload_scans")
require Rails.root.join("db/migrate/20261202160000_add_corrects_election_to_employee_w4_elections")
require Rails.root.join("db/migrate/20261202180000_add_w9_digital_module_switch_key")
require Rails.root.join("db/migrate/20261202180100_create_digital_w9_tables")
require Rails.root.join("db/migrate/20261203200000_add_w4_assisted_signing_module_switch_key")
require Rails.root.join("db/migrate/20261205120000_add_filing_corrections_and_notices_module_switch_key")
require Rails.root.join("db/migrate/20261205120100_validate_filing_corrections_and_notices_module_switch_key")
require Rails.root.join("db/migrate/20261205140000_add_timekeeping_phone_clock_module_switch_key")
require Rails.root.join("db/migrate/20261205140100_create_timekeeping_phone_clock_tables")
require Rails.root.join("db/migrate/20261205140200_validate_timekeeping_phone_clock_constraints")
require Rails.root.join("db/migrate/20261205140400_limit_timekeeping_shift_worked_seconds")
require Rails.root.join("db/migrate/20261205210000_create_timekeeping_breaks_and_recovery_tables")
require Rails.root.join("db/migrate/20261205211000_create_timekeeping_assignments_tables")
require Rails.root.join("db/migrate/20261205212000_create_timekeeping_kiosk_tables")
require Rails.root.join("db/migrate/20261205212100_extend_timekeeping_clock_for_kiosk")
require Rails.root.join("db/migrate/20261205213000_create_timekeeping_shift_review_tables")
require Rails.root.join("db/migrate/20261207040000_add_payroll_firm_ops_module_switch_key")
require Rails.root.join("db/migrate/20261207040050_validate_payroll_firm_ops_module_switch_key")
require Rails.root.join("db/migrate/20261207100000_create_timekeeping_kiosk_lock_events")
require Rails.root.join("db/migrate/20261207110000_create_timekeeping_kiosk_settings")
require Rails.root.join("db/migrate/20261207110100_add_pin_lookup_digest_to_kiosk_credentials")
require Rails.root.join("db/migrate/20261207110200_index_kiosk_credentials_pin_lookup")
require Rails.root.join("db/migrate/20261207120000_add_kiosk_to_timekeeping_breaks")
require Rails.root.join("db/migrate/20261207120100_index_kiosk_breaks_device")
require Rails.root.join("db/migrate/20261207120200_validate_kiosk_break_constraints")
require Rails.root.join("db/migrate/20261207120300_allow_review_exceptions")
require Rails.root.join("db/migrate/20261207120400_index_review_exceptions")
require Rails.root.join("db/migrate/20261207120500_validate_review_exception_constraints")
require Rails.root.join("db/migrate/20261207130000_allow_kiosk_session_extension")
require Rails.root.join("db/migrate/20261207130100_add_renewal_reminders_to_kiosk_devices")
require Rails.root.join("db/migrate/20261207140000_create_timekeeping_kiosk_action_intents")
require Rails.root.join("db/migrate/20261207140100_index_kiosk_intent_references")
require Rails.root.join("db/migrate/20261207140200_link_kiosk_intents_to_clock_actions")
require Rails.root.join("db/migrate/20261207140300_create_timekeeping_kiosk_leaving_reports")
require Rails.root.join("db/migrate/20261208000000_add_site_location_rules")
require Rails.root.join("db/migrate/20261208000100_add_location_blocked_recovery_source")
require Rails.root.join("db/migrate/20261208200000_create_loan_deduction_schedules")
require Rails.root.join("db/migrate/20261208200100_add_loan_deduction_schedules_module_switch_key")
require Rails.root.join("db/migrate/20261208200200_validate_loan_deduction_schedules_module_switch_key")
require Rails.root.join("db/migrate/20261209140000_add_payroll_register_import_module_switch_key")
require Rails.root.join("db/migrate/20261209140050_validate_payroll_register_import_module_switch_key")
require Rails.root.join("db/migrate/20261209153000_add_kiosk_pin_self_set_and_worker_undo")
require Rails.root.join("db/migrate/20261211020000_create_timekeeping_practice_choices")
require Rails.root.join("db/migrate/20261211030000_create_timekeeping_work_lines")
require Rails.root.join("db/migrate/20261211070000_create_timekeeping_schedule_board")
require Rails.root.join("db/migrate/20261211080000_create_timekeeping_period_locks_and_auto_closures")
require Rails.root.join("db/migrate/20261212120100_create_certified_payroll_projects_and_classifications")
require Rails.root.join("db/migrate/20261212195350_create_certified_payroll_wage_determinations_and_rates")
require Rails.root.join("db/migrate/20261213035046_create_certified_payroll_time_entries")
require Rails.root.join("db/migrate/20261214120000_create_payroll_item_certified_lines")
require Rails.root.join("db/migrate/20261224160000_create_certified_payroll_reports")
require Rails.root.join("db/migrate/20261225090000_create_certified_payroll_signatures")
require Rails.root.join("db/migrate/20261225120100_create_certified_payroll_portal_mappings")
require Rails.root.join("db/migrate/20261212174524_add_native_ids_to_payroll_crosswalk_tables")
require Rails.root.join("db/migrate/20261221030000_record_time_lock_actor_kinds")
require Rails.root.join("db/migrate/20261213034339_configure_timekeeping_break_lengths")
require Rails.root.join("db/migrate/20261213232847_create_timekeeping_cutoff_tables")
require Rails.root.join("db/migrate/20261213232849_add_timekeeping_cutoff_controls_module_switch_key")
require Rails.root.join("db/migrate/20261214180500_create_timekeeping_leave_requests")
require Rails.root.join("db/migrate/20261214212113_create_timekeeping_clock_rules_and_category_switches")
require Rails.root.join("db/migrate/20261215063000_add_timekeeping_auto_approval_and_review_batches")
require Rails.root.join("db/migrate/20261215070000_create_external_workforce_cutoff_carry")
require Rails.root.join("db/migrate/20261215090000_create_timekeeping_period_ownership_fences")
require Rails.root.join("db/migrate/20261215110000_create_timekeeping_handoff_rehearsals")
require Rails.root.join("db/migrate/20261218200000_add_timekeeping_shift_withdrawals_and_change_requests")
require Rails.root.join("db/migrate/20261220130000_add_onboarding_form_requests_and_w9_intake")
require Rails.root.join("db/migrate/20261222120000_add_w9_links_to_onboarding_form_sends")

RSpec.describe CreateCompanyModuleSwitches do
  # The p1.08 kiosk migrations after the shift review tables, newest first:
  # their keys reference the kiosk sessions, so they roll back before them.
  # AP-6's change requests reference shift corrections, so they go first.
  def later_kiosk_migrations
    [
      AddTimekeepingShiftWithdrawalsAndChangeRequests.new,
      ConfigureTimekeepingBreakLengths.new,
      AddKioskPinSelfSetAndWorkerUndo.new,
      AddLocationBlockedRecoverySource.new, AddSiteLocationRules.new,
      CreateTimekeepingKioskLeavingReports.new, LinkKioskIntentsToClockActions.new,
      KioskPlainIndexMigration.wrap(IndexKioskIntentReferences.new), CreateTimekeepingKioskActionIntents.new,
      AddRenewalRemindersToKioskDevices.new, AllowKioskSessionExtension.new,
      ValidateReviewExceptionConstraints.new, KioskPlainIndexMigration.wrap(IndexReviewExceptions.new),
      AllowReviewExceptions.new, ValidateKioskBreakConstraints.new, KioskPlainIndexMigration.wrap(IndexKioskBreaksDevice.new),
      AddKioskToTimekeepingBreaks.new
    ]
  end

  # Loan deduction schedules, newest first as db:rollback runs them: the
  # calculation lines reference the switch activation, so they roll back
  # before the switch table. Brought back up oldest first.
  def loan_schedule_migrations
    [
      ValidateLoanDeductionSchedulesModuleSwitchKey.new, AddLoanDeductionSchedulesModuleSwitchKey.new,
      CreateLoanDeductionSchedules.new
    ]
  end

  [ false, true ].each do |enforced|
    it "installs the switch policy with enforcement #{enforced} to match the notification ledger" do
      ApplicationRecord.with_connection do |connection|
        if enforced
          connection.execute("ALTER TABLE portal_notification_events ENABLE ROW LEVEL SECURITY")
          connection.execute("ALTER TABLE portal_notification_events FORCE ROW LEVEL SECURITY")
        end

        signed_uploads = CreateEmployeeSignedFormUploads.new

        signed_upload_scans = CreateEmployeeSignedFormUploadScans.new
        signed_uploads_key = AddSignedFormUploadsModuleSwitchKey.new
        w4_digital_key = AddW4DigitalModuleSwitchKey.new
        policies_and_credentials = CreatePoliciesAndCredentials.new
        remittance = CreateRemittanceEvidence.new
        compliance = CreateHrComplianceRecords.new
        hr_tasks = CreateHrTasks.new
        switches = described_class.new
        # The corrects_election_id foreign key relies on the same-worker index the uploads migration owns.
        corrects = AddCorrectsElectionToEmployeeW4Elections.new
        w9_tables = CreateDigitalW9Tables.new
        w9_digital_key = AddW9DigitalModuleSwitchKey.new
        w4_assisted_key = AddW4AssistedSigningModuleSwitchKey.new
        phone_clock_key = AddTimekeepingPhoneClockModuleSwitchKey.new
        phone_clock_tables = CreateTimekeepingPhoneClockTables.new
        validate_phone_clock_key = ValidateTimekeepingPhoneClockConstraints.new
        limit_worked_seconds = LimitTimekeepingShiftWorkedSeconds.new
        assignments_tables = CreateTimekeepingAssignmentsTables.new
        shift_review_tables = CreateTimekeepingShiftReviewTables.new
        practice_choices = CreateTimekeepingPracticeChoices.new
        work_lines = CreateTimekeepingWorkLines.new
        # p4.04's native ID columns and work line guard sit on the work lines.
        work_line_native_ids = AddNativeIdsToPayrollCrosswalkTables.new
        work_line_native_ids.suppress_messages { work_line_native_ids.down }
        # The recorded actor kinds and the period lock guard that keeps them sit on the period locks and cutoff events.
        lock_actor_kinds = RecordTimeLockActorKinds.new
        lock_actor_kinds.suppress_messages { lock_actor_kinds.down }
        breaks_recovery = CreateTimekeepingBreaksAndRecoveryTables.new
        cutoff_tables = CreateTimekeepingCutoffTables.new
        cutoff_key = AddTimekeepingCutoffControlsModuleSwitchKey.new
        # Rehearsal receipts reference the ownership fence.
        rehearsal_tables = CreateTimekeepingHandoffRehearsals.new
        rehearsal_tables.suppress_messages { rehearsal_tables.down }
        fence_tables = CreateTimekeepingPeriodOwnershipFences.new
        fence_tables.suppress_messages { fence_tables.down }
        # The cutoff carry migration comes off next and goes back before it.
        cutoff_carry = KioskPlainIndexMigration.wrap(CreateExternalWorkforceCutoffCarry.new)
        cutoff_carry.suppress_messages { cutoff_carry.down }
        # The auto-approval migration comes off next and goes back before those.
        auto_approval_batches = KioskPlainIndexMigration.wrap(AddTimekeepingAutoApprovalAndReviewBatches.new)
        auto_approval_batches.suppress_messages { auto_approval_batches.down }
        # The clock rules migration comes off next and goes back before those.
        clock_rules = CreateTimekeepingClockRulesAndCategorySwitches.new
        clock_rules.suppress_messages { clock_rules.down }
        # The leave requests migration comes off next and goes back before it.
        leave_requests = CreateTimekeepingLeaveRequests.new
        leave_requests.suppress_messages { leave_requests.down }
        # The cutoff migrations come off next and go back before those.
        cutoff_key.suppress_messages { cutoff_key.down }
        cutoff_tables.suppress_messages { cutoff_tables.down }
        CertifiedPayrollRollbackLocks.acquire!(connection, CreateCertifiedPayrollProjectsAndClassifications)
        # The certified payroll setup tables reference timekeeping sites and work categories.
        certified_payroll_setup = CreateCertifiedPayrollProjectsAndClassifications.new
        # The wage determination tables reference the layers, so they go first and come back last.
        certified_payroll_wds = CreateCertifiedPayrollWageDeterminationsAndRates.new
        # The hours entries reference the projects and classifications, so they go first and come back last.
        certified_payroll_hours = CreateCertifiedPayrollTimeEntries.new
        # The certified lines reference the hours entries and the switch rows, so they go first and come back last.
        certified_payroll_lines = CreatePayrollItemCertifiedLines.new
        # The weekly reports reference the projects, so they go before everything certified and come back last.
        certified_payroll_reports = CreateCertifiedPayrollReports.new
        # The portal mappings (projects) and the certifying officials and signatures (reports) go first and come back last.
        certified_payroll_portal_mappings = CreateCertifiedPayrollPortalMappings.new
        certified_payroll_signatures = CreateCertifiedPayrollSignatures.new
        # The retention lock (CP-1.8a) sits on all of those tables, so it goes first and comes back last.
        certified_payroll_retention = AddCertifiedPayrollRetentionLock.new
        certified_payroll_retention_shared = AddCertifiedPayrollRetentionSharedGuards.new
        connection.execute("LOCK TABLE #{CreatePayrollItemCertifiedLines::ROLLBACK_LOCK_ORDER.join(', ')} IN ACCESS EXCLUSIVE MODE")
        certified_payroll_retention_shared.suppress_messages { certified_payroll_retention_shared.down }
        certified_payroll_retention.suppress_messages { certified_payroll_retention.down }
        certified_payroll_portal_mappings.suppress_messages { certified_payroll_portal_mappings.down }
        certified_payroll_signatures.suppress_messages { certified_payroll_signatures.down }
        certified_payroll_reports.suppress_messages { certified_payroll_reports.down }
        certified_payroll_lines.suppress_messages { certified_payroll_lines.down }
        certified_payroll_hours.suppress_messages { certified_payroll_hours.down }
        certified_payroll_wds.suppress_messages { certified_payroll_wds.down }
        certified_payroll_setup.suppress_messages { certified_payroll_setup.down }
        period_locks = CreateTimekeepingPeriodLocksAndAutoClosures.new
        period_locks.suppress_messages { period_locks.down }
        schedule_board = CreateTimekeepingScheduleBoard.new
        schedule_board.suppress_messages { schedule_board.down }
        work_lines.suppress_messages { work_lines.down }
        practice_choices.suppress_messages { practice_choices.down }
        later_kiosk = later_kiosk_migrations
        loan_schedules = loan_schedule_migrations
        # CreateLoanDeductionSchedules#down uses LOCK TABLE ... NOWAIT to fail
        # fast against live payroll traffic; PostgreSQL does not cancel an
        # active autovacuum/autoanalyze worker for NOWAIT locks. Acquire the
        # same locks in canonical order with lock_timeout first so Postgres
        # cancels any background autovacuum on this test database.
        connection.execute("SET LOCAL lock_timeout = '5s'")
        connection.execute("LOCK TABLE #{CreateLoanDeductionSchedules::ROLLBACK_LOCK_ORDER.join(', ')} IN ACCESS EXCLUSIVE MODE")
        register_import_key = AddPayrollRegisterImportModuleSwitchKey.new
        validate_register_import_key = ValidatePayrollRegisterImportModuleSwitchKey.new
        validate_register_import_key.suppress_messages { validate_register_import_key.down }
        register_import_key.suppress_messages { register_import_key.down }
        loan_schedules.each { |migration| migration.suppress_messages { migration.down } }
        later_kiosk.each { |migration| migration.suppress_messages { migration.down } }
        shift_review_tables.suppress_messages { shift_review_tables.down }
        kiosk_tables = CreateTimekeepingKioskTables.new
        kiosk_clock_evidence = ExtendTimekeepingClockForKiosk.new
        kiosk_lock_events = CreateTimekeepingKioskLockEvents.new
        kiosk_settings = CreateTimekeepingKioskSettings.new
        kiosk_pin_lookup = AddPinLookupDigestToKioskCredentials.new
        kiosk_pin_lookup_index = KioskPlainIndexMigration.wrap(IndexKioskCredentialsPinLookup.new)
        firm_ops_key = AddPayrollFirmOpsModuleSwitchKey.new
        validate_firm_ops_key = ValidatePayrollFirmOpsModuleSwitchKey.new
        kiosk_pin_lookup_index.suppress_messages { kiosk_pin_lookup_index.down }
        kiosk_pin_lookup.suppress_messages { kiosk_pin_lookup.down }
        kiosk_settings.suppress_messages { kiosk_settings.down }
        kiosk_lock_events.suppress_messages { kiosk_lock_events.down }
        firm_ops_key.suppress_messages { firm_ops_key.down }
        kiosk_clock_evidence.suppress_messages { kiosk_clock_evidence.down }
        kiosk_tables.suppress_messages { kiosk_tables.down }
        assignments_tables.suppress_messages { assignments_tables.down }
        breaks_recovery.suppress_messages { breaks_recovery.down }
        phone_clock_tables.suppress_messages { phone_clock_tables.down }
        phone_clock_key.suppress_messages { phone_clock_key.down }
        filing_corrections_key = AddFilingCorrectionsAndNoticesModuleSwitchKey.new
        validate_filing_corrections_key = ValidateFilingCorrectionsAndNoticesModuleSwitchKey.new
        validate_filing_corrections_key.suppress_messages { validate_filing_corrections_key.down }
        filing_corrections_key.suppress_messages { filing_corrections_key.down }
        w4_assisted_key.suppress_messages { w4_assisted_key.down }
        # onboarding_form_requests references the W-9 invites, so it comes off first and goes back last.
        # Bulk W-9 sends reference the W-9 invites too: off first, back last.
        w9_sends = AddW9LinksToOnboardingFormSends.new
        w9_sends.suppress_messages { w9_sends.down }
        onboarding_requests = AddOnboardingFormRequestsAndW9Intake.new
        onboarding_requests.suppress_messages { onboarding_requests.down }
        w9_tables.suppress_messages { w9_tables.down }
        w9_digital_key.suppress_messages { w9_digital_key.down }
        corrects.suppress_messages { corrects.down }
        signed_upload_scans.suppress_messages { signed_upload_scans.down }
        signed_uploads.suppress_messages { signed_uploads.down }
        signed_uploads_key.suppress_messages { signed_uploads_key.down }
        w4_digital_key.suppress_messages { w4_digital_key.down }
        policies_and_credentials.suppress_messages { policies_and_credentials.down }
        compliance.suppress_messages { compliance.down }
        remittance.suppress_messages { remittance.down }
        hr_tasks.suppress_messages { hr_tasks.down }
        switches.suppress_messages do
          switches.down
          switches.up
        end
        hr_tasks.suppress_messages { hr_tasks.up }
        compliance.suppress_messages { compliance.up }
        remittance.suppress_messages { remittance.up }
        policies_and_credentials.suppress_messages { policies_and_credentials.up }
        w4_digital_key.suppress_messages { w4_digital_key.up }
        signed_uploads_key.suppress_messages { signed_uploads_key.up }
        signed_uploads.suppress_messages { signed_uploads.up }
        signed_upload_scans.suppress_messages { signed_upload_scans.up }
        corrects.suppress_messages { corrects.up }
        w9_digital_key.suppress_messages { w9_digital_key.up }
        w9_tables.suppress_messages { w9_tables.up }
        onboarding_requests.suppress_messages { onboarding_requests.up }
        w9_sends.suppress_messages { w9_sends.up }
        w4_assisted_key.suppress_messages { w4_assisted_key.up }
        connection.execute("ALTER TABLE company_module_switches VALIDATE CONSTRAINT company_module_switches_key_check")
        filing_corrections_key.suppress_messages { filing_corrections_key.up }

        # Staged NOT VALID constraint coexists with the existing validated canonical constraint until companion swap.
        staged_constraints = connection.select_rows(<<~SQL).to_h
          SELECT conname, convalidated
          FROM pg_constraint
          WHERE conrelid = 'company_module_switches'::regclass
            AND conname IN ('company_module_switches_key_check', 'company_module_switches_key_check_m45_p1')
        SQL
        expect(staged_constraints).to eq(
          "company_module_switches_key_check" => true,
          "company_module_switches_key_check_m45_p1" => false
        )

        validate_filing_corrections_key.suppress_messages { validate_filing_corrections_key.up }

        final_constraints = connection.select_rows(<<~SQL).to_h
          SELECT conname, convalidated
          FROM pg_constraint
          WHERE conrelid = 'company_module_switches'::regclass
            AND conname IN ('company_module_switches_key_check', 'company_module_switches_key_check_m45_p1')
        SQL
        expect(final_constraints).to eq("company_module_switches_key_check" => true)

        phone_clock_key.suppress_messages { phone_clock_key.up }
        phone_clock_tables.suppress_messages { phone_clock_tables.up }
        validate_phone_clock_key.suppress_messages { validate_phone_clock_key.up }
        limit_worked_seconds.suppress_messages { limit_worked_seconds.up }
        breaks_recovery.suppress_messages { breaks_recovery.up }
        assignments_tables.suppress_messages { assignments_tables.up }
        kiosk_tables.suppress_messages { kiosk_tables.up }
        kiosk_clock_evidence.suppress_messages { kiosk_clock_evidence.up }
        kiosk_lock_events.suppress_messages { kiosk_lock_events.up }
        kiosk_settings.suppress_messages { kiosk_settings.up }
        kiosk_pin_lookup.suppress_messages { kiosk_pin_lookup.up }
        kiosk_pin_lookup_index.suppress_messages { kiosk_pin_lookup_index.up }
        shift_review_tables.suppress_messages { shift_review_tables.up }
        firm_ops_key.suppress_messages { firm_ops_key.up }
        validate_firm_ops_key.suppress_messages { validate_firm_ops_key.up }
        later_kiosk.reverse_each { |migration| migration.suppress_messages { migration.up } }
        loan_schedules.reverse_each { |migration| migration.suppress_messages { migration.up } }
        register_import_key.suppress_messages { register_import_key.up }
        validate_register_import_key.suppress_messages { validate_register_import_key.up }
        practice_choices.suppress_messages { practice_choices.up }
        work_lines.suppress_messages { work_lines.up }
        work_line_native_ids.suppress_messages { work_line_native_ids.up }
        schedule_board.suppress_messages { schedule_board.up }
        period_locks.suppress_messages { period_locks.up }
        certified_payroll_setup.suppress_messages { certified_payroll_setup.up }
        certified_payroll_wds.suppress_messages { certified_payroll_wds.up }
        certified_payroll_hours.suppress_messages { certified_payroll_hours.up }
        certified_payroll_lines.suppress_messages { certified_payroll_lines.up }
        certified_payroll_reports.suppress_messages { certified_payroll_reports.up }
        certified_payroll_signatures.suppress_messages { certified_payroll_signatures.up }
        certified_payroll_portal_mappings.suppress_messages { certified_payroll_portal_mappings.up }
        certified_payroll_retention.suppress_messages { certified_payroll_retention.up }
        certified_payroll_retention_shared.suppress_messages { certified_payroll_retention_shared.up }
        expect(connection.select_value(<<~SQL)).to include("payroll.register_import", "timekeeping.phone_clock", "payroll.filing_corrections_and_notices")
          SELECT pg_get_constraintdef(oid) FROM pg_constraint
          WHERE conrelid = 'company_module_switches'::regclass AND conname = 'company_module_switches_key_check' AND convalidated
        SQL
        cutoff_tables.suppress_messages { cutoff_tables.up }
        cutoff_key.suppress_messages { cutoff_key.up }
        leave_requests.suppress_messages { leave_requests.up }
        clock_rules.suppress_messages { clock_rules.up }
        auto_approval_batches.suppress_messages { auto_approval_batches.up }
        cutoff_carry.suppress_messages { cutoff_carry.up }
        fence_tables.suppress_messages { fence_tables.up }
        rehearsal_tables.suppress_messages { rehearsal_tables.up }
        lock_actor_kinds.suppress_messages { lock_actor_kinds.up }

        expect(DatabaseIntegrity.verify!(connection)).to be(true)
        cutoff_status = RlsDatabase.table_status(connection).select { |row| CreateTimekeepingCutoffTables::TABLES.map(&:to_s).include?(row.fetch("table")) }
        expect(cutoff_status.size).to eq(CreateTimekeepingCutoffTables::TABLES.size)
        expect(cutoff_status).to all(include("policy" => true))
        carry_status = RlsDatabase.table_status(connection).select { |row| CreateExternalWorkforceCutoffCarry::RECORDS.to_s == row.fetch("table") || CreateExternalWorkforceCutoffCarry::RUNS.to_s == row.fetch("table") }
        expect(carry_status.size).to eq(2)
        expect(carry_status).to all(include("policy" => true))
        fence_status = RlsDatabase.table_status(connection).select do |row|
          [ "timekeeping_period_ownership_fences", "timekeeping_period_ownership_fence_events" ].include?(row.fetch("table"))
        end
        expect(fence_status.size).to eq(2)
        expect(fence_status).to all(include("policy" => true))
        expect(RlsDatabase.table_status(connection).find { |row| row.fetch("table") == "company_module_switches" })
          .to include("policy" => true, "enabled" => enforced, "forced" => enforced)
      ensure
        DdlStatementCache.reset!
        ClientDocument.reset_column_information
        User.reset_column_information
        CompanyModuleSwitch.reset_column_information
        EmployeeLoan.reset_column_information
        TimekeepingKioskWorkerCredential.reset_column_information
        TimekeepingKioskSession.reset_column_information
        TimekeepingKioskDevice.reset_column_information
        TimekeepingShift.reset_column_information
        TimekeepingPunch.reset_column_information
        TimekeepingBreak.reset_column_information
        TimekeepingShiftException.reset_column_information
        TimekeepingSite.reset_column_information
      end
    end
  end

  it "rejects truncation of module activation history" do
    expect do
      ApplicationRecord.transaction(requires_new: true) do
        ApplicationRecord.with_connection { |connection| connection.execute("TRUNCATE company_module_switches CASCADE") }
      end
    end.to raise_error(ActiveRecord::StatementInvalid, /Company module switch history must be retained/)
  end

  it "lets the maintenance owner roll back empty clock tables under forced RLS and refuses retained evidence" do
    ApplicationRecord.with_connection do |connection|
      tables = CreateTimekeepingPhoneClockTables::TABLES
      child_tables = CreateTimekeepingBreaksAndRecoveryTables::NEW_TABLES
      migration = CreateTimekeepingPhoneClockTables.new
      CertifiedPayrollRollbackLocks.acquire!(connection, CreateCertifiedPayrollProjectsAndClassifications)
      dependent_migrations = [
        KioskPlainIndexMigration.wrap(AddTimekeepingAutoApprovalAndReviewBatches.new),
        CreateTimekeepingClockRulesAndCategorySwitches.new,
        CreateTimekeepingLeaveRequests.new,
        AddCertifiedPayrollRetentionSharedGuards.new,
        AddCertifiedPayrollRetentionLock.new,
        CreateCertifiedPayrollPortalMappings.new,
        CreateCertifiedPayrollSignatures.new,
        CreateCertifiedPayrollReports.new,
        CreatePayrollItemCertifiedLines.new,
        CreateCertifiedPayrollTimeEntries.new,
        CreateCertifiedPayrollWageDeterminationsAndRates.new,
        CreateCertifiedPayrollProjectsAndClassifications.new,
        CreateTimekeepingPeriodLocksAndAutoClosures.new,
        CreateTimekeepingScheduleBoard.new,
        CreateTimekeepingWorkLines.new,
        CreateTimekeepingPracticeChoices.new
      ] + later_kiosk_migrations + [
        CreateTimekeepingShiftReviewTables.new,
        KioskPlainIndexMigration.wrap(IndexKioskCredentialsPinLookup.new),
        AddPinLookupDigestToKioskCredentials.new,
        CreateTimekeepingKioskSettings.new,
        CreateTimekeepingKioskLockEvents.new,
        ExtendTimekeepingClockForKiosk.new,
        CreateTimekeepingKioskTables.new,
        CreateTimekeepingAssignmentsTables.new,
        CreateTimekeepingBreaksAndRecoveryTables.new
      ]
      all_tables = tables + child_tables + CreateTimekeepingAssignmentsTables::TABLES +
        CreateTimekeepingKioskTables::TABLES + CreateTimekeepingShiftReviewTables::TABLES +
        CreateTimekeepingPeriodLocksAndAutoClosures::TABLES +
        CreateTimekeepingScheduleBoard::TABLES + CreateTimekeepingLeaveRequests::TABLES +
        CreateTimekeepingWorkLines::TABLES +
        CreateTimekeepingClockRulesAndCategorySwitches::TABLES +
        CreateTimekeepingPracticeChoices::TABLES +
        CreateCertifiedPayrollProjectsAndClassifications::TABLES.map(&:to_s) +
        CreateCertifiedPayrollWageDeterminationsAndRates::TABLES.map(&:to_s) +
        CreateCertifiedPayrollTimeEntries::TABLES.map(&:to_s) + [ CreatePayrollItemCertifiedLines::TABLE.to_s ] +
        [ CreateTimekeepingKioskLockEvents::TABLE.to_s, CreateTimekeepingKioskSettings::TABLE.to_s, AddSiteLocationRules::TABLE.to_s ] +
        AddTimekeepingAutoApprovalAndReviewBatches::TABLES
      all_tables.each do |table|
        connection.execute("ALTER TABLE #{table} ENABLE ROW LEVEL SECURITY")
        connection.execute("ALTER TABLE #{table} FORCE ROW LEVEL SECURITY")
      end

      ApplicationRecord.transaction(requires_new: true) do
        dependent_migrations.each { |dependent| dependent.suppress_messages { dependent.down } }
        expect(child_tables.none? { |table| connection.table_exists?(table) }).to be(true)
        migration.suppress_messages { migration.down }
        expect(all_tables.none? { |table| connection.table_exists?(table) }).to be(true)
        raise ActiveRecord::Rollback
      end

      employee = create(:employee)
      subject = TenantScope.with_company(employee.company_id) do
        TimekeepingClockSubject.create!(company: employee.company, employee: employee, subject_kind: "employee")
      end
      expect do
        ApplicationRecord.transaction(requires_new: true) do
          dependent_migrations.each { |dependent| dependent.suppress_messages { dependent.down } }
          migration.suppress_messages { migration.down }
        end
      end.to raise_error(ActiveRecord::IrreversibleMigration, /Timekeeping clock evidence and history must be retained/)
      expect(all_tables.all? { |table| connection.table_exists?(table) }).to be(true)
      TenantScope.with_company(employee.company_id) { expect(TimekeepingClockSubject.exists?(subject.id)).to be(true) }
    end
  end

  it "adds, validates, and rolls back timekeeping.phone_clock while preserving sibling module key history" do
    ApplicationRecord.transaction(requires_new: true) do
      ApplicationRecord.with_connection do |connection|
        phone_clock_key = AddTimekeepingPhoneClockModuleSwitchKey.new
        validate_phone_clock = ValidateTimekeepingPhoneClockConstraints.new
        filing_key = ModuleSwitch::FILING_CORRECTIONS_AND_NOTICES_KEY
        phone_clock_key.suppress_messages { phone_clock_key.down }

        demo = create(:company, demo: true, payroll_environment: "live")
        actor = create(:user, company: demo, organization: demo.organization, role: "org_admin")
        TenantScope.with_company(demo.id) do
          ModuleSwitch.turn_on!(demo, filing_key, actor: actor, expected_id: nil)
        end

        # Upgrade + validate preserves the sibling key and validates cleanly with sibling history rows present.
        phone_clock_key.suppress_messages { phone_clock_key.up }
        validate_phone_clock.suppress_messages { validate_phone_clock.up }
        after_up = connection.select_value(<<~SQL)
          SELECT pg_get_constraintdef(oid) FROM pg_constraint
          WHERE conrelid = 'company_module_switches'::regclass
            AND conname = 'company_module_switches_key_check'
        SQL
        expect(after_up).to include(filing_key, "timekeeping.phone_clock")
        expect(after_up).not_to include("NOT VALID")

        # Rollback refuses if phone clock history exists.
        TenantScope.with_company(demo.id) do
          ModuleSwitch.turn_on_for_demo!(demo, "timekeeping.phone_clock", actor: actor, expected_id: nil)
        end
        expect do
          ApplicationRecord.transaction(requires_new: true) do
            phone_clock_key.suppress_messages { phone_clock_key.down }
          end
        end.to raise_error(ActiveRecord::IrreversibleMigration, /Phone clock module history must be retained/)

        # Rollback with sibling history present (and no phone clock rows) removes only timekeeping.phone_clock.
        connection.execute("ALTER TABLE company_module_switches DISABLE TRIGGER company_module_switches_close_once")
        CompanyModuleSwitch.where(key: "timekeeping.phone_clock").delete_all
        connection.execute("ALTER TABLE company_module_switches ENABLE TRIGGER company_module_switches_close_once")

        phone_clock_key.suppress_messages { phone_clock_key.down }
        after_down = connection.select_value(<<~SQL)
          SELECT pg_get_constraintdef(oid) FROM pg_constraint
          WHERE conrelid = 'company_module_switches'::regclass
            AND conname = 'company_module_switches_key_check'
        SQL
        expect(after_down).to include(filing_key)
        expect(after_down).not_to include("timekeeping.phone_clock")
        expect(CompanyModuleSwitch.where(company_id: demo.id, key: filing_key).count).to eq(1)
      end

      raise ActiveRecord::Rollback
    end
  end

  it "fails before DDL on missing, compound, or partially parseable module key constraints without altering them" do
    ApplicationRecord.transaction(requires_new: true) do
      ApplicationRecord.with_connection do |connection|
        phone_clock_key = AddTimekeepingPhoneClockModuleSwitchKey.new
        constraint_name = AddTimekeepingPhoneClockModuleSwitchKey::CONSTRAINT

        def_sql = <<~SQL
          SELECT pg_get_constraintdef(oid) FROM pg_constraint
          WHERE conrelid = 'company_module_switches'::regclass
            AND conname = 'company_module_switches_key_check'
        SQL

        # 1. Missing constraint fails before DDL on both up and down.
        connection.remove_check_constraint(:company_module_switches, name: constraint_name)
        expect do
          ApplicationRecord.transaction(requires_new: true) do
            phone_clock_key.suppress_messages { phone_clock_key.up }
          end
        end.to raise_error(ActiveRecord::IrreversibleMigration, /Missing #{constraint_name}/)
        expect(connection.select_value(def_sql)).to be_nil

        expect do
          ApplicationRecord.transaction(requires_new: true) do
            phone_clock_key.suppress_messages { phone_clock_key.down }
          end
        end.to raise_error(ActiveRecord::IrreversibleMigration, /Missing #{constraint_name}/)

        # 2. Compound constraint (valid IN list plus extra predicate) fails before DDL and keeps existing rule intact.
        connection.add_check_constraint(
          :company_module_switches,
          "key IN ('hr.checklists', 'hr.i9_dates') AND company_id > 0",
          name: constraint_name
        )
        compound_before = connection.select_value(def_sql)
        expect do
          ApplicationRecord.transaction(requires_new: true) do
            phone_clock_key.suppress_messages { phone_clock_key.up }
          end
        end.to raise_error(ActiveRecord::IrreversibleMigration, /Unrecognized #{constraint_name}/)
        expect(connection.select_value(def_sql)).to eq(compound_before)

        # 3. Partially parseable / invalid key format fails before DDL and keeps existing rule intact.
        connection.remove_check_constraint(:company_module_switches, name: constraint_name)
        connection.add_check_constraint(
          :company_module_switches,
          "key IN ('hr.checklists', 'BAD-KEY')",
          name: constraint_name
        )
        partial_before = connection.select_value(def_sql)
        expect do
          ApplicationRecord.transaction(requires_new: true) do
            phone_clock_key.suppress_messages { phone_clock_key.up }
          end
        end.to raise_error(ActiveRecord::IrreversibleMigration, /Unrecognized #{constraint_name}/)
        expect(connection.select_value(def_sql)).to eq(partial_before)

        # 4. Non-allowlist operator (LIKE) fails before DDL and keeps existing rule intact.
        connection.remove_check_constraint(:company_module_switches, name: constraint_name)
        connection.add_check_constraint(
          :company_module_switches,
          "key LIKE 'hr.%'",
          name: constraint_name
        )
        like_before = connection.select_value(def_sql)
        expect do
          ApplicationRecord.transaction(requires_new: true) do
            phone_clock_key.suppress_messages { phone_clock_key.up }
          end
        end.to raise_error(ActiveRecord::IrreversibleMigration, /Unrecognized #{constraint_name}/)
        expect(connection.select_value(def_sql)).to eq(like_before)
      end

      raise ActiveRecord::Rollback
    end
  end

  it "adds payroll.register_import NOT VALID, validates it, and rolls back while preserving sibling keys added in any order" do
    ApplicationRecord.transaction(requires_new: true) do
      ApplicationRecord.with_connection do |connection|
        add_key = AddPayrollRegisterImportModuleSwitchKey.new
        validate_key = ValidatePayrollRegisterImportModuleSwitchKey.new
        def_sql = <<~SQL
          SELECT pg_get_constraintdef(oid) FROM pg_constraint
          WHERE conrelid = 'company_module_switches'::regclass AND conname = 'company_module_switches_key_check'
        SQL
        validate_key.suppress_messages { validate_key.down }
        add_key.suppress_messages { add_key.down }
        expect(connection.select_value(def_sql)).not_to include("payroll.register_import")

        # A sibling key from a migration merged after this one (payroll.firm_ops).
        siblings = connection.select_value(def_sql).scan(/'([a-z0-9_.]+)'/).flatten
        connection.remove_check_constraint(:company_module_switches, name: "company_module_switches_key_check")
        connection.add_check_constraint(:company_module_switches,
          "key IN (#{(siblings + [ 'payroll.firm_ops' ]).map { |key| connection.quote(key) }.join(', ')})", name: "company_module_switches_key_check")

        company = create(:company)
        actor = create(:user, company: company, role: "org_admin")
        ModuleSwitch.turn_on!(company, ModuleSwitch::FILING_CORRECTIONS_AND_NOTICES_KEY, actor: actor, expected_id: nil)

        add_key.suppress_messages { add_key.up }
        expect(connection.select_value(def_sql)).to include("payroll.register_import", "payroll.firm_ops", "timekeeping.phone_clock").and end_with("NOT VALID")
        validate_key.suppress_messages { validate_key.up }
        after_up = connection.select_value(def_sql)
        expect(after_up).to include("payroll.register_import", "payroll.firm_ops", ModuleSwitch::FILING_CORRECTIONS_AND_NOTICES_KEY)
        expect(after_up).not_to include("NOT VALID")

        activation = ModuleSwitch.turn_on!(company, ModuleSwitch::REGISTER_IMPORT_KEY, actor: actor, expected_id: nil)
        [ validate_key, add_key ].each do |migration|
          expect do
            ApplicationRecord.transaction(requires_new: true) { migration.suppress_messages { migration.down } }
          end.to raise_error(ActiveRecord::IrreversibleMigration, /Register import module history must be retained/)
        end

        connection.execute("ALTER TABLE company_module_switches DISABLE TRIGGER company_module_switches_close_once")
        CompanyModuleSwitch.where(id: activation.id).delete_all
        connection.execute("ALTER TABLE company_module_switches ENABLE TRIGGER company_module_switches_close_once")
        validate_key.suppress_messages { validate_key.down }
        add_key.suppress_messages { add_key.down }
        after_down = connection.select_value(def_sql)
        expect(after_down).to include("payroll.firm_ops", ModuleSwitch::FILING_CORRECTIONS_AND_NOTICES_KEY)
        expect(after_down).not_to include("payroll.register_import")
        expect(after_down).not_to include("NOT VALID")
        expect(CompanyModuleSwitch.where(company: company, key: ModuleSwitch::FILING_CORRECTIONS_AND_NOTICES_KEY).count).to eq(1)

        # A missing or unrecognized constraint is refused before any DDL.
        connection.remove_check_constraint(:company_module_switches, name: "company_module_switches_key_check")
        connection.add_check_constraint(:company_module_switches, "key LIKE 'hr.%'", name: "company_module_switches_key_check", validate: false)
        [ add_key, validate_key ].each do |migration|
          expect do
            ApplicationRecord.transaction(requires_new: true) { migration.suppress_messages { migration.up } }
          end.to raise_error(ActiveRecord::IrreversibleMigration, /Unrecognized company_module_switches_key_check/)
        end
        expect(connection.select_value(def_sql)).to include("~~ 'hr.%'")
      end

      raise ActiveRecord::Rollback
    end
  end

  it "refuses rolling back ValidateFilingCorrectionsAndNoticesModuleSwitchKey while history exists" do
    company = create(:company)
    actor = create(:user, company: company, role: "org_admin")
    ModuleSwitch.turn_on!(company, ModuleSwitch::FILING_CORRECTIONS_AND_NOTICES_KEY, actor: actor, expected_id: nil)

    migration = ValidateFilingCorrectionsAndNoticesModuleSwitchKey.new
    expect do
      ApplicationRecord.transaction(requires_new: true) do
        migration.suppress_messages { migration.down }
      end
    end.to raise_error(ActiveRecord::IrreversibleMigration, /must be retained/)
  end
end
