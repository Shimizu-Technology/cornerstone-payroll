# frozen_string_literal: true

require "rails_helper"

RSpec.describe "Timekeeping kiosk RLS isolation", :rls, type: :model do
  include EnforcedRlsHelpers
  include ActiveSupport::Testing::TimeHelpers

  let(:connection) { ActiveRecord::Base.connection }
  let!(:company_a) do
    create(:company,
      name: "Kiosk RLS Demo A",
      payroll_environment: "live",
      demo: true,
      subdomain_slug: "kiosk-rls-demo-a-#{SecureRandom.hex(3)}",
      test_workspace_manifest: { "version" => 1, "purpose" => "demo", "demo_fixture_key" => "kiosk-rls-a" })
  end
  let!(:company_b) do
    create(:company,
      name: "Kiosk RLS Demo B",
      payroll_environment: "live",
      demo: true,
      subdomain_slug: "kiosk-rls-demo-b-#{SecureRandom.hex(3)}",
      test_workspace_manifest: { "version" => 1, "purpose" => "demo", "demo_fixture_key" => "kiosk-rls-b" })
  end
  let!(:admin_a) { create(:user, role: :org_admin, organization: company_a.organization, company: company_a) }
  let!(:employee_a) do
    TenantScope.as_system(reason: "Fixture") { create(:employee, company: company_a) }
  end

  before do
    allow(RlsContextGuard).to receive(:mode).and_return("raise")
    allow(EmployeeAppSwitch::Enforcement).to receive(:database_state)
      .and_return({ phase: "enforced", enforced: true, kill_switch_bypass: false, enforced_tables: 1, protected_tables: 1 })
    EmployeeAppSwitch::Enforcement.reset_cache!
    enforce_as_runtime_role!
  end

  it "registers every kiosk table as direct-protected in RlsTables" do
    %w[
      timekeeping_kiosk_devices
      timekeeping_kiosk_worker_credentials
      timekeeping_kiosk_sessions
      timekeeping_kiosk_lock_events
      timekeeping_kiosk_settings
      timekeeping_kiosk_action_intents
      timekeeping_kiosk_action_intent_reviews
      timekeeping_kiosk_leaving_reports
      timekeeping_kiosk_legacy_pins
    ].each do |table|
      expect(RlsTables::RLS_PROTECTED_TABLES).to include(table)
      expect(RlsTables::RLS_PARENT_PROTECTED_TABLES).not_to have_key(table)
    end
  end

  it "isolates kiosk devices, credentials, and sessions by company_id and enforces lifecycle immutability under RLS" do
    kiosk = Timekeeping::Kiosk.new
    records = TenantScope.with_company(company_a.id) do
      ModuleSwitch.turn_on_for_demo!(
        company_a,
        Timekeeping::Kiosk::SWITCH_KEY,
        actor: admin_a,
        expected_id: nil
      )
      KioskSpecHelpers.use_worker_code_and_pin!(company_a, actor: admin_a)

      assignments = Timekeeping::Assignments.new
      auth = ->(_locked) { admin_a }
      site_id = assignments.create_site!(company: company_a, params: { name: "Main Clinic" }, authorize: auth)[:id]
      assignments.assign_worker!(
        company: company_a,
        employee_id: employee_a.id,
        params: { site_ids: [ site_id ], primary_site_id: site_id },
        authorize: auth
      )

      created = kiosk.create_device!(company: company_a, site_id: site_id, name: "Lobby", authorize: auth)
      device_id = created[:device][:id].to_i
      paired = kiosk.pair_device!(company_id: company_a.id, device_id: device_id, pairing_code: created[:pairing_code])
      kiosk.configure_worker_credential!(
        company: company_a,
        employee_id: employee_a.id,
        worker_code: "RLS101",
        pin: "4321",
        authorize: auth
      )
      ses = kiosk.start_worker_session!(
        company_id: company_a.id,
        device_id: device_id,
        device_token: paired["device_token"],
        worker_code: "RLS101",
        pin: "4321"
      )
      kiosk.clock_in!(
        company_id: company_a.id,
        device_id: device_id,
        device_token: paired["device_token"],
        session_token: ses["session_token"],
        action_key: "rls-kiosk-in-1"
      )

      device = TimekeepingKioskDevice.sole
      cred = TimekeepingKioskWorkerCredential.sole
      session = TimekeepingKioskSession.sole

      # Lifecycle triggers prevent deletion under enforced RLS.
      [ device, cred, session ].each do |record|
        expect do
          ActiveRecord::Base.transaction(requires_new: true) { record.delete }
        end.to raise_error(ActiveRecord::StatementInvalid, /cannot be deleted/)
      end

      { device_id: device.id, cred_id: cred.id, session_id: session.id }
    end

    # Cross-tenant company_b sees zero records from company_a.
    TenantScope.with_company(company_b.id) do
      expect(TimekeepingKioskDevice.where(id: records[:device_id])).to be_empty
      expect(TimekeepingKioskWorkerCredential.where(id: records[:cred_id])).to be_empty
      expect(TimekeepingKioskSession.where(id: records[:session_id])).to be_empty
    end

    # Missing tenant scope raises MissingContextError.
    expect { TimekeepingKioskDevice.limit(1).load }.to raise_error(TenantScope::MissingContextError, /timekeeping_kiosk_devices/)
    expect { TimekeepingKioskWorkerCredential.limit(1).load }.to raise_error(TenantScope::MissingContextError, /timekeeping_kiosk_worker_credentials/)
    expect { TimekeepingKioskSession.limit(1).load }.to raise_error(TenantScope::MissingContextError, /timekeeping_kiosk_sessions/)
  end

  it "isolates kiosk lock events by company and refuses updates and deletes under RLS" do
    auth = ->(_locked) { admin_a }
    kiosk = Timekeeping::Kiosk.new
    event_id, device_id = TenantScope.with_company(company_a.id) do
      ModuleSwitch.turn_on_for_demo!(company_a, Timekeeping::Kiosk::SWITCH_KEY, actor: admin_a, expected_id: nil)
      KioskSpecHelpers.use_worker_code_and_pin!(company_a, actor: admin_a)
      site_id = Timekeeping::Assignments.new.create_site!(company: company_a, params: { name: "Lobby Site" }, authorize: auth)[:id]
      created = kiosk.create_device!(company: company_a, site_id: site_id, name: "Lobby", authorize: auth)
      device_id = created[:device][:id].to_i
      paired = kiosk.pair_device!(company_id: company_a.id, device_id: device_id, pairing_code: created[:pairing_code])
      expect do
        kiosk.start_worker_session!(company_id: company_a.id, device_id: device_id, device_token: paired["device_token"],
          worker_code: "4040", pin: "1111")
      end.to raise_error(Timekeeping::Kiosk::UnauthorizedError)

      event = TimekeepingKioskLockEvent.sole
      expect(event).to have_attributes(kind: "failure", scope: "device", kiosk_device_id: device_id)
      expect do
        ActiveRecord::Base.transaction(requires_new: true) do
          TimekeepingKioskLockEvent.where(id: event.id).update_all(occurred_at: 1.day.ago)
        end
      end.to raise_error(ActiveRecord::StatementInvalid, /append-only/)
      expect do
        ActiveRecord::Base.transaction(requires_new: true) { TimekeepingKioskLockEvent.where(id: event.id).delete_all }
      end.to raise_error(ActiveRecord::StatementInvalid, /append-only/)
      [ event.id, device_id ]
    end

    TenantScope.with_company(company_b.id) do
      expect(TimekeepingKioskLockEvent.where(id: event_id)).to be_empty
      expect(TimekeepingKioskLockEvent.where(id: event_id).update_all(occurred_at: 1.day.ago)).to eq(0)
      expect(TimekeepingKioskLockEvent.where(id: event_id).delete_all).to eq(0)
      # A row naming another company is refused by the policy's WITH CHECK.
      expect do
        ActiveRecord::Base.transaction(requires_new: true) do
          TimekeepingKioskLockEvent.create!(company_id: company_a.id, kiosk_device_id: device_id, kind: "failure",
            scope: "device", occurred_at: Time.current)
        end
      end.to raise_error(ActiveRecord::StatementInvalid, /row-level security/)
    end

    expect { TimekeepingKioskLockEvent.limit(1).load }.to raise_error(TenantScope::MissingContextError, /timekeeping_kiosk_lock_events/)
  end

  it "isolates carried-over AIRE PIN rows by company for reads, deletes and inserts under RLS" do
    # Synthetic values only: a bcrypt-shaped string and a random hex lookup.
    row_attributes = lambda do |company, employee|
      { company_id: company.id, employee_id: employee.id, source: "aire_services", source_user_id: SecureRandom.random_number(10**6).to_s,
        pin_digest: "$2a$04$#{'a' * 53}", lookup_hash: SecureRandom.hex(32), expires_at: 30.days.from_now, imported_by_user_id: admin_a.id }
    end
    row_id = TenantScope.with_company(company_a.id) do
      TimekeepingKioskLegacyPin.create!(row_attributes.call(company_a, employee_a)).id
    end

    TenantScope.with_company(company_b.id) do
      expect(TimekeepingKioskLegacyPin.where(id: row_id)).to be_empty
      expect(TimekeepingKioskLegacyPin.count).to eq(0)
      expect(TimekeepingKioskLegacyPin.where(id: row_id).delete_all).to eq(0)
      expect(TimekeepingKioskLegacyPin.where(id: row_id).update_all(expires_at: 1.day.ago)).to eq(0)
      expect do
        ActiveRecord::Base.transaction(requires_new: true) do
          TimekeepingKioskLegacyPin.insert_all!([ row_attributes.call(company_a, employee_a).merge(created_at: Time.current, updated_at: Time.current) ])
        end
      end.to raise_error(ActiveRecord::StatementInvalid, /row-level security/)
    end
    TenantScope.with_company(company_a.id) do
      expect(TimekeepingKioskLegacyPin.where(id: row_id).count).to eq(1)
    end

    expect { TimekeepingKioskLegacyPin.limit(1).load }.to raise_error(TenantScope::MissingContextError, /timekeeping_kiosk_legacy_pins/)
  end

  it "isolates kiosk settings by company, keeps their company and refuses deletes under RLS" do
    setting_id = TenantScope.with_company(company_a.id) do
      ModuleSwitch.turn_on_for_demo!(company_a, Timekeeping::Kiosk::SWITCH_KEY, actor: admin_a, expected_id: nil)
      KioskSpecHelpers.use_worker_code_and_pin!(company_a, actor: admin_a)
      setting = TimekeepingKioskSetting.sole
      expect(setting).to have_attributes(company_id: company_a.id, identification_mode: "worker_code_and_pin")
      expect do
        ActiveRecord::Base.transaction(requires_new: true) { TimekeepingKioskSetting.where(id: setting.id).delete_all }
      end.to raise_error(ActiveRecord::StatementInvalid, /cannot be deleted/)
      expect do
        ActiveRecord::Base.transaction(requires_new: true) { setting.update_columns(created_at: 1.day.ago) }
      end.to raise_error(ActiveRecord::StatementInvalid, /identity is immutable/)
      setting.id
    end

    TenantScope.with_company(company_b.id) do
      expect(TimekeepingKioskSetting.where(id: setting_id)).to be_empty
      expect(TimekeepingKioskSetting.where(id: setting_id).update_all(identification_mode: "pin_only")).to eq(0)
      expect do
        ActiveRecord::Base.transaction(requires_new: true) do
          TimekeepingKioskSetting.create!(company_id: company_a.id, identification_mode: "pin_only")
        end
      end.to raise_error(ActiveRecord::StatementInvalid, /row-level security/)
    end
    TenantScope.with_company(company_a.id) do
      expect(TimekeepingKioskSetting.find(setting_id).identification_mode).to eq("worker_code_and_pin")
    end

    expect { TimekeepingKioskSetting.limit(1).load }.to raise_error(TenantScope::MissingContextError, /timekeeping_kiosk_settings/)
  end

  # p1.08 B4a: extend and renew stay inside the device's company, and the
  # renewal reminder job reaches every company's tablets only by finding them
  # as system and writing each under its own scope [R4-SF2].
  it "keeps session extension and renewal reminders inside each company, and the reminder job reaches both" do
    kiosk = Timekeeping::Kiosk.new
    paired = [ [ company_a, admin_a ], [ company_b, create(:user, role: :org_admin, organization: company_b.organization, company: company_b) ] ]
      .to_h do |company, admin|
        TenantScope.with_company(company.id) do
          auth = ->(_locked) { admin }
          ModuleSwitch.turn_on_for_demo!(company, Timekeeping::Kiosk::SWITCH_KEY, actor: admin, expected_id: nil)
          site_id = Timekeeping::Assignments.new.create_site!(company: company, params: { name: "Clinic" }, authorize: auth)[:id]
          created = kiosk.create_device!(company: company, site_id: site_id, name: "Lobby #{company.id}", authorize: auth)
          device_id = created[:device][:id].to_i
          kiosk.pair_device!(company_id: company.id, device_id: device_id, pairing_code: created[:pairing_code])
          [ company.id, device_id ]
        end
      end

    TenantScope.with_company(company_b.id) do
      expect(TimekeepingKioskDevice.where(id: paired[company_a.id]).update_all(renewal_7d_reminded_at: Time.current)).to eq(0)
      expect(TimekeepingKioskSession.where(kiosk_device_id: paired[company_a.id]).update_all(expires_at: 10.minutes.from_now)).to eq(0)
      expect do
        kiosk.renew_device!(company: company_b, device_id: paired[company_a.id], authorize: ->(_locked) { admin_a })
      end.to raise_error(Timekeeping::Kiosk::NotFoundError)
    end
    expect { TimekeepingKioskDevice.where(renewal_7d_reminded_at: nil).limit(1).load }
      .to raise_error(TenantScope::MissingContextError, /timekeeping_kiosk_devices/)

    travel_to((Timekeeping::Kiosk::DEFAULT_DEVICE_TTL_DAYS - 7).days.from_now + 1.minute) do
      expect(TenantScope.current).to be_nil
      TimekeepingKioskRenewalReminderJob.perform_now
    end
    paired.each do |company_id, device_id|
      TenantScope.with_company(company_id) do
        expect(TimekeepingKioskDevice.find(device_id).renewal_7d_reminded_at).to be_present
        expect(PortalNotificationEvent.where(company_id: company_id, event_type: "timekeeping_kiosk_renewal_due").count).to eq(1)
      end
    end
  end

  # p1.08 B4b: intents, Mark handled reviews and leaving reports stay inside
  # their company under the runtime role, and the sweep reaches every
  # company's intents only by finding them as system and writing each under
  # its own scope [R4-SF2].
  it "isolates delivery records by company, and the intent sweep reaches each company under its own scope" do
    kiosk = Timekeeping::Kiosk.new
    auth = ->(_locked) { admin_a }
    ids = TenantScope.with_company(company_a.id) do
      ModuleSwitch.turn_on_for_demo!(company_a, Timekeeping::Kiosk::SWITCH_KEY, actor: admin_a, expected_id: nil)
      assignments = Timekeeping::Assignments.new
      site_id = assignments.create_site!(company: company_a, params: { name: "Delivery Clinic" }, authorize: auth)[:id]
      assignments.assign_worker!(company: company_a, employee_id: employee_a.id,
        params: { site_ids: [ site_id ], primary_site_id: site_id }, authorize: auth)
      created = kiosk.create_device!(company: company_a, site_id: site_id, name: "Lobby", authorize: auth)
      device_id = created[:device][:id].to_i
      paired = kiosk.pair_device!(company_id: company_a.id, device_id: device_id, pairing_code: created[:pairing_code])
      pin = kiosk.assign_worker_pin!(company: company_a, employee_id: employee_a.id, authorize: auth)[:pin]
      ses = kiosk.start_worker_session!(company_id: company_a.id, device_id: device_id, device_token: paired["device_token"], pin: pin)
      %w[lost-1 lost-2].each do |key|
        kiosk.record_action_intent!(company_id: company_a.id, device_id: device_id, device_token: paired["device_token"],
          session_token: ses["session_token"], action_key: key, kind: "clock_in", elapsed_ms: 0)
      end
      intent = TimekeepingKioskActionIntent.find_by!(action_key: "lost-1")
      expect do
        ActiveRecord::Base.transaction(requires_new: true) { intent.delete }
      end.to raise_error(ActiveRecord::StatementInvalid, /cannot be deleted/)
      { intent_id: intent.id, device_id: device_id, session_id: TimekeepingKioskSession.sole.id }
    end

    travel_to(26.minutes.from_now) do
      expect(TenantScope.current).to be_nil
      TimekeepingKioskIntentSweepJob.perform_now
    end

    TenantScope.with_company(company_a.id) do
      expect(TimekeepingKioskActionIntent.pluck(:outcome)).to all(eq("unresolved"))
      kiosk.handle_unsaved_action!(company: company_a, intent_id: ids[:intent_id], note: "Added", authorize: auth)
      review = TimekeepingKioskActionIntentReview.sole
      expect do
        ActiveRecord::Base.transaction(requires_new: true) { review.update_columns(note: "Changed") }
      end.to raise_error(ActiveRecord::StatementInvalid, /append-only/)
    end

    TenantScope.with_company(company_b.id) do
      expect(TimekeepingKioskActionIntent.where(id: ids[:intent_id])).to be_empty
      expect(TimekeepingKioskActionIntentReview.all).to be_empty
      expect(TimekeepingKioskLeavingReport.all).to be_empty
      expect(Timekeeping::KioskDelivery.unsaved_scope(company_id: company_a.id, state: "open", now: Time.current)).to be_empty
      expect do
        ActiveRecord::Base.transaction(requires_new: true) do
          # Past the model's own checks (the parents are invisible here), so the policy decides.
          TimekeepingKioskActionIntent.new(company_id: company_a.id, kiosk_device_id: ids[:device_id],
            kiosk_session_id: ids[:session_id], clock_subject_id: 1, employee_id: employee_a.id, action_key: "forged",
            action_kind: "clock_in", created_by: "commit", received_at: Time.current, commit_due_at: Time.current,
            timing_trusted: false, grant_expires_at: Time.current).save!(validate: false)
        end
      end.to raise_error(ActiveRecord::StatementInvalid, /row-level security/)
      expect do
        ActiveRecord::Base.transaction(requires_new: true) do
          TimekeepingKioskActionIntentReview.new(company_id: company_a.id, intent_id: ids[:intent_id], actor_user_id: admin_a.id)
            .save!(validate: false)
        end
      end.to raise_error(ActiveRecord::StatementInvalid, /row-level security/)
      expect do
        ActiveRecord::Base.transaction(requires_new: true) do
          # WITH CHECK: company B's scope can't insert a report stamped company A.
          TimekeepingKioskLeavingReport.new(company_id: company_a.id, kiosk_device_id: ids[:device_id],
            kiosk_session_id: ids[:session_id], clock_subject_id: 1, employee_id: employee_a.id, intent_id: ids[:intent_id],
            action_key: "forged-leave", reported_at: Time.current).save!(validate: false)
        end
      end.to raise_error(ActiveRecord::StatementInvalid, /row-level security/)
    end

    expect { TimekeepingKioskActionIntent.limit(1).load }
      .to raise_error(TenantScope::MissingContextError, /timekeeping_kiosk_action_intents/)
    expect { TimekeepingKioskActionIntentReview.limit(1).load }
      .to raise_error(TenantScope::MissingContextError, /timekeeping_kiosk_action_intent_reviews/)
    expect { TimekeepingKioskLeavingReport.limit(1).load }
      .to raise_error(TenantScope::MissingContextError, /timekeeping_kiosk_leaving_reports/)
  end
end
