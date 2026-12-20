# frozen_string_literal: true

require "rails_helper"
require Rails.root.join("db/migrate/20261205212000_create_timekeeping_kiosk_tables")
require Rails.root.join("db/migrate/20261205212100_extend_timekeeping_clock_for_kiosk")
require Rails.root.join("db/migrate/20261205212200_bind_kiosk_work_choice_site_to_session")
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
require Rails.root.join("db/migrate/20261209153000_add_kiosk_pin_self_set_and_worker_undo")
require Rails.root.join("db/migrate/20261211001000_add_pairing_duration_days_to_timekeeping_kiosk_settings")
require Rails.root.join("db/migrate/20261213034339_configure_timekeeping_break_lengths")
require Rails.root.join("db/migrate/20261218180000_allow_kiosk_work_category_switches")
require Rails.root.join("db/migrate/20261218190000_allow_manager_kiosk_lock_all")
require Rails.root.join("db/migrate/20261218200000_add_timekeeping_shift_withdrawals_and_change_requests")

RSpec.describe "Timekeeping kiosk rollback" do
  let(:organization) { create(:organization) }
  let(:company) do
    create(:company,
      organization: organization,
      name: "Kiosk Rollback Demo",
      payroll_environment: "live",
      demo: true,
      subdomain_slug: "kiosk-rollback-#{SecureRandom.hex(3)}",
      test_workspace_manifest: { "version" => 1, "purpose" => "demo", "demo_fixture_key" => "kiosk-rollback" })
  end
  let(:admin) { create(:user, role: :super_admin, organization: organization, company: company) }
  # Newest first, the order a rollback runs them.
  let(:migrations) do
    [
      AddTimekeepingShiftWithdrawalsAndChangeRequests.new,
      AllowManagerKioskLockAll.new, KioskPlainIndexMigration.wrap(AllowKioskWorkCategorySwitches.new),
      ConfigureTimekeepingBreakLengths.new,
      AddPairingDurationDaysToTimekeepingKioskSettings.new,
      AddKioskPinSelfSetAndWorkerUndo.new,
      CreateTimekeepingKioskLeavingReports.new, LinkKioskIntentsToClockActions.new,
      KioskPlainIndexMigration.wrap(IndexKioskIntentReferences.new), CreateTimekeepingKioskActionIntents.new,
      AddRenewalRemindersToKioskDevices.new, AllowKioskSessionExtension.new,
      ValidateReviewExceptionConstraints.new, KioskPlainIndexMigration.wrap(IndexReviewExceptions.new),
      AllowReviewExceptions.new, ValidateKioskBreakConstraints.new, KioskPlainIndexMigration.wrap(IndexKioskBreaksDevice.new),
      AddKioskToTimekeepingBreaks.new,
      KioskPlainIndexMigration.wrap(IndexKioskCredentialsPinLookup.new), AddPinLookupDigestToKioskCredentials.new,
      CreateTimekeepingKioskSettings.new, CreateTimekeepingKioskLockEvents.new, BindKioskWorkChoiceSiteToSession.new,
      ExtendTimekeepingClockForKiosk.new, CreateTimekeepingKioskTables.new
    ]
  end
  let(:through_extend_clock) { migrations.first(migrations.index { |migration| migration.is_a?(ExtendTimekeepingClockForKiosk) } + 1) }
  # Validation migrations have nothing to undo, and the break device index,
  # the intent reference indexes and the intent-to-action key hold no rows,
  # so their downs have no destructive step to guard. Break lengths
  # restore the earlier checks independently of the kiosk history guard.
  # Kiosk work switches and manager Lock all (AP-2) refuse on their own rows
  # instead (their migration specs and proofs), and otherwise drop only empty
  # nullable columns and widened checks. AP-6 withdrawals and change
  # requests refuse on their own rows too; it rolls back first because it
  # reinstalls the phone clock guards with the withdrawal branch.
  let(:guarded_through_extend_clock) do
    unguarded = [
      AddTimekeepingShiftWithdrawalsAndChangeRequests, AllowManagerKioskLockAll, AllowKioskWorkCategorySwitches,
      ConfigureTimekeepingBreakLengths, ValidateReviewExceptionConstraints, ValidateKioskBreakConstraints, IndexKioskBreaksDevice,
      IndexKioskIntentReferences, LinkKioskIntentsToClockActions
    ]
    through_extend_clock.reject { |migration| unguarded.any? { |klass| migration.is_a?(klass) } }
  end

  after do
    TimekeepingKioskDevice.reset_column_information
    TimekeepingKioskSetting.reset_column_information
    TimekeepingKioskWorkerCredential.reset_column_information
    TimekeepingShift.reset_column_information
    TimekeepingPunch.reset_column_information
    TimekeepingBreak.reset_column_information
    TimekeepingShiftException.reset_column_information
    TimekeepingKioskSession.reset_column_information
  end

  def roll_back_kiosk_schema!
    ApplicationRecord.transaction(requires_new: true) do
      migrations.each { |migration| migration.suppress_messages { migration.down } }
      raise ActiveRecord::Rollback
    end
  end

  def kiosk_schema_intact?(connection)
    connection.column_exists?(:timekeeping_kiosk_settings, :pairing_duration_days) &&
      connection.column_exists?(:timekeeping_kiosk_worker_credentials, :pin_self_set_pending) &&
      connection.column_exists?(:timekeeping_shifts, :undone_at) &&
      connection.table_exists?(:timekeeping_kiosk_leaving_reports) &&
      connection.foreign_key_exists?(:timekeeping_kiosk_action_intents, name: :fk_tk_kiosk_intents_clock_action) &&
      connection.index_name_exists?(:timekeeping_clock_actions, "idx_timekeeping_clock_actions_tenant_key") &&
      connection.index_name_exists?(:timekeeping_kiosk_sessions, "idx_tk_kiosk_sessions_commit_grant_digest") &&
      connection.table_exists?(:timekeeping_kiosk_action_intent_reviews) &&
      connection.column_exists?(:timekeeping_kiosk_sessions, :commit_grant_revoked_reason) &&
      connection.column_exists?(:timekeeping_kiosk_devices, :renewal_1d_reminded_at) &&
      connection.check_constraints(:timekeeping_kiosk_sessions).any? { |check| check.name == "tk_kiosk_sessions_expiry_window_check" } &&
      connection.index_name_exists?(:timekeeping_shift_exceptions, "idx_timekeeping_shift_exceptions_long_break_unique") &&
      connection.column_exists?(:timekeeping_shift_exceptions, :kiosk_session_id) &&
      connection.index_name_exists?(:timekeeping_breaks, "idx_timekeeping_breaks_kiosk_device") &&
      connection.column_exists?(:timekeeping_breaks, :end_capture_channel) &&
      connection.index_name_exists?(:timekeeping_kiosk_worker_credentials, "idx_tk_kiosk_creds_pin_lookup") &&
      connection.column_exists?(:timekeeping_kiosk_worker_credentials, :pin_lookup_key_version) &&
      connection.table_exists?(:timekeeping_kiosk_settings) &&
      connection.table_exists?(:timekeeping_kiosk_lock_events) &&
      connection.column_exists?(:timekeeping_kiosk_devices, :pause_requires_manager) &&
      connection.foreign_key_exists?(:timekeeping_work_choice_records, name: :fk_tk_work_choice_records_kiosk_session_site) &&
      connection.column_exists?(:timekeeping_punches, :kiosk_device_id) &&
      connection.table_exists?(:timekeeping_kiosk_devices)
  end

  it "rolls back every kiosk step on an empty database" do
    ApplicationRecord.with_connection do |connection|
      ApplicationRecord.transaction(requires_new: true) do
        migrations.each { |migration| migration.suppress_messages { migration.down } }
        expect(connection.table_exists?(:timekeeping_kiosk_action_intents)).to be(false)
        expect(connection.table_exists?(:timekeeping_kiosk_leaving_reports)).to be(false)
        expect(connection.index_name_exists?(:timekeeping_clock_actions, "idx_timekeeping_clock_actions_tenant_key")).to be(false)
        expect(connection.table_exists?(:timekeeping_kiosk_settings)).to be(false)
        expect(connection.table_exists?(:timekeeping_kiosk_lock_events)).to be(false)
        expect(connection.table_exists?(:timekeeping_kiosk_devices)).to be(false)
        expect(connection.column_exists?(:timekeeping_punches, :kiosk_device_id)).to be(false)
        expect(connection.column_exists?(:timekeeping_breaks, :kiosk_device_id)).to be(false)
        expect(connection.column_exists?(:timekeeping_shift_exceptions, :kiosk_device_id)).to be(false)
        expect(connection.index_name_exists?(:timekeeping_shift_exceptions, "idx_timekeeping_shift_exceptions_meal_waiver_unique"))
          .to be(true)
        raise ActiveRecord::Rollback
      end
      expect(kiosk_schema_intact?(connection)).to be(true)
    end
  end

  # Spec 8.0 [R3-SF3]: each later rollback runs the guard after earlier ones
  # removed tables and columns, so it must skip them instead of raising
  # PG::UndefinedTable or PG::UndefinedColumn.
  it "runs every kiosk migration down and back up on an empty database" do
    ApplicationRecord.with_connection do |connection|
      ApplicationRecord.transaction(requires_new: true) do
        migrations.each do |migration|
          migration.suppress_messages { migration.down }
          expect { TimekeepingKioskGuards.refuse_retained_kiosk_state!(connection) }.not_to raise_error
        end
        migrations.reverse_each { |migration| migration.suppress_messages { migration.up } }
        expect(kiosk_schema_intact?(connection)).to be(true)
        expect(DatabaseIntegrity.verify!(connection)).to be(true)
        raise ActiveRecord::Rollback
      end
      expect(kiosk_schema_intact?(connection)).to be(true)
    end
  end

  it "rolls 20261205212100 down and up again after the settings and lock events rollbacks removed their tables" do
    ApplicationRecord.with_connection do |connection|
      ApplicationRecord.transaction(requires_new: true) do
        through_extend_clock.each { |migration| migration.suppress_messages { migration.down } }
        expect(connection.column_exists?(:timekeeping_punches, :kiosk_device_id)).to be(false)
        expect(connection.table_exists?(:timekeeping_kiosk_settings)).to be(false)
        through_extend_clock.reverse_each { |migration| migration.suppress_messages { migration.up } }
        expect(kiosk_schema_intact?(connection)).to be(true)
        raise ActiveRecord::Rollback
      end
    end
  end

  it "refuses the first destructive step while an unpunched kiosk is retained, leaving every kiosk column and key" do
    auth = ->(_locked) { admin }
    TenantScope.with_company(company.id) do
      ModuleSwitch.turn_on_for_demo!(company, Timekeeping::Kiosk::SWITCH_KEY, actor: admin, expected_id: nil)
      site_id = Timekeeping::Assignments.new.create_site!(company: company, params: { name: "Clinic" }, authorize: auth)[:id]
      Timekeeping::Kiosk.new.create_device!(company: company, site_id: site_id, name: "Desk", authorize: auth)
    end

    ApplicationRecord.with_connection do |connection|
      # Every guarded step refuses on its own, wherever a rollback starts.
      guarded_through_extend_clock.each do |migration|
        expect do
          ApplicationRecord.transaction(requires_new: true) { migration.suppress_messages { migration.down } }
        end.to raise_error(ActiveRecord::IrreversibleMigration, /kiosk history must be retained/), migration.class.name
        expect(kiosk_schema_intact?(connection)).to be(true)
      end
      expect { roll_back_kiosk_schema! }.to raise_error(ActiveRecord::IrreversibleMigration)
      expect(kiosk_schema_intact?(connection)).to be(true)
      TenantScope.with_company(company.id) do
        expect(TimekeepingKioskDevice.where(company_id: company.id).count).to eq(1)
      end
    end
  end
end
