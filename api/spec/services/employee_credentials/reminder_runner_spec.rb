# frozen_string_literal: true

require "rails_helper"

RSpec.describe EmployeeCredentials::ReminderRunner, :portal_notifications do
  include ActiveSupport::Testing::TimeHelpers

  let(:company) { create(:company, name: "Example Dining LLC") }
  let(:other_company) { create(:company, name: "Unrelated Example LLC") }
  let(:staff) { create(:user, company: company, role: "org_admin", email: "staff-alerts@example.test") }
  let(:client_manager) { create(:user, :with_client_assignment, company: company, role: "client", email: "manager@example.test") }
  let(:client_viewer) do
    create(:user, :with_client_assignment, company: company, role: "client",
      client_access_level: "viewer", email: "viewer@example.test")
  end
  let(:employee) { create(:employee, company: company, first_name: "PrivateFirst", last_name: "PrivateLast") }

  before do
    PortalNotificationRecipient.create!(company: company, user: staff)
    client_manager
    client_viewer
    ModuleSwitch.turn_on!(company, "hr.checklists", actor: staff, expected_id: nil)
    create_type(name: "Baseline Setup Certificate", reminder_days: [ 30, 7, 0 ])
    ModuleSwitch.turn_on!(company, "hr.credentials", actor: staff, expected_id: nil)
  end

  def create_type(name:, reminder_days: [ 30, 7, 0 ])
    EmployeeCredentials::Manager.create_type!(
      company: company, actor: staff, attrs: { name: name, reminder_days: reminder_days }
    )
  end

  it "fires on a weekend expiry date without employee names, respects client_view, and skips delivery if switched off before dispatch" do
    # 2026-12-05 is a Saturday.
    saturday = Date.new(2026, 12, 5)
    expect(saturday).to be_saturday
    type_a = create_type(name: "DPHSS Ordinary Health Certificate", reminder_days: [ 30, 7, 0 ])
    type_b = create_type(name: "Food Safety Manager Certificate", reminder_days: [ 30, 7, 0 ])

    cred_a = EmployeeCredentials::Manager.record!(
      employee: employee, actor: staff,
      attrs: { company_credential_type_id: type_a.id, issued_on: Date.new(2025, 12, 5), expires_on: saturday }
    )
    cred_b = EmployeeCredentials::Manager.record!(
      employee: employee, actor: staff,
      attrs: { company_credential_type_id: type_b.id, issued_on: Date.new(2025, 12, 12), expires_on: saturday + 7 }
    )

    sent = []
    allow(PortalNotifications::Transport).to receive(:deliver) do |payload, **_opts|
      sent << payload
      { "id" => "msg_#{sent.size}" }
    end

    # With client_view OFF: only staff gets a reminder; NO client event created.
    with_portal_email do
      run_time = Time.use_zone(PayrollBusinessClock::TIME_ZONE) { Time.zone.local(2026, 12, 5, 3, 45) }
      result = described_class.run_for_company!(company.id, today: saturday, now: run_time)
      expect(result).to include(tasks_seeded: 2, due_count: 2, notified: true)
      expect(EmployeeHrTask.where(company: company, task_key: "credential_renewal", source_id: [ cred_a.id, cred_b.id ]).count).to eq(2)
      expect(PortalNotificationEvent.where(company: company, event_type: "credential_expiry_reminder_staff").count).to eq(1)
      expect(PortalNotificationEvent.where(company: company, event_type: "credential_expiry_reminder_client").count).to eq(0)

      # Dispatch at 07:05 Guam time -> delivers one staff digest with ZERO employee names.
      dispatch_time = Time.use_zone(PayrollBusinessClock::TIME_ZONE) { Time.zone.local(2026, 12, 5, 7, 5) }
      PortalNotifications::Dispatcher.run!(now: dispatch_time, company_id: company.id)
      expect(sent.size).to eq(1)
      expect(sent.first[:to]).to eq(staff.email)
      expect(sent.first[:subject]).not_to include("PrivateFirst", "PrivateLast")
      expect(sent.first[:text]).not_to include("PrivateFirst", "PrivateLast")
      expect(sent.first[:html]).not_to include("PrivateFirst", "PrivateLast")
    end

    # Now enable client_view and test expired-with-no-renewal + switch off before delivery.
    ModuleSwitch.turn_on!(company, "hr.checklists.client_view", actor: staff, expected_id: nil,
      checks: { "staff_script" => "Passed" })

    sent.clear
    with_portal_email do
      sunday = saturday + 1
      run_time = Time.use_zone(PayrollBusinessClock::TIME_ZONE) { Time.zone.local(2026, 12, 6, 3, 45) }
      result = described_class.run_for_company!(company.id, today: sunday, now: run_time)
      expect(result[:notified]).to be(true)
      # Client event targets client_manager ONLY (never client_viewer).
      client_event = PortalNotificationEvent.find_by!(company: company, event_type: "credential_expiry_reminder_client")
      expect(client_event.deliveries.pluck(:user_id)).to eq([ client_manager.id ])

      # Turn OFF hr.credentials BEFORE dispatch -> NOTHING is handed off to the provider!
      cred_switch = CompanyModuleSwitch.open.find_by!(company: company, key: "hr.credentials")
      ModuleSwitch.turn_off!(company, "hr.credentials", actor: staff, expected_id: cred_switch.id, reason: "Pause before digest")

      dispatch_time = Time.use_zone(PayrollBusinessClock::TIME_ZONE) { Time.zone.local(2026, 12, 6, 7, 5) }
      PortalNotifications::Dispatcher.run!(now: dispatch_time, company_id: company.id)
      expect(sent).to be_empty
      expect(client_event.deliveries.reload.pluck(:status, :skip_reason)).to eq([ [ "skipped", "module_switched_off" ] ])
    end
  end

  it "stops reminders when renewed before expiry or when employee is terminated, and does not spam expired credentials daily" do
    today = Date.new(2026, 12, 10)
    travel_to(Time.use_zone(PayrollBusinessClock::TIME_ZONE) { Time.zone.local(2026, 12, 10, 8, 0) }) do
      type = create_type(name: "DPHSS Health Certificate", reminder_days: [ 30, 7, 0 ])
      cred = EmployeeCredentials::Manager.record!(
        employee: employee, actor: staff,
        attrs: { company_credential_type_id: type.id, issued_on: Date.new(2025, 12, 1), expires_on: today - 2 }
      )

      with_portal_email do
        # First run notifies once for expired credential.
        expect(described_class.run_for_company!(company.id, today: today)[:notified]).to be(true)
        # Next day does NOT spam again for the same already-notified expired credential.
        expect(described_class.run_for_company!(company.id, today: today + 1)[:notified]).to be(false)
      end

      # Renewing stops reminders for prior row; new row expiring far away doesn't notify.
      renewed = EmployeeCredentials::Manager.record!(
        employee: employee, actor: staff,
        attrs: { company_credential_type_id: type.id, issued_on: today, expires_on: today + 365, replaces_credential_id: cred.id }
      )
      expect(described_class.run_for_company!(company.id, today: today + 2)[:due_count]).to eq(0)

      # Terminated employee stops reminders even on an exact reminder day.
      other_emp = create(:employee, company: company, first_name: "Morgan", last_name: "Lee")
      EmployeeCredentials::Manager.record!(
        employee: other_emp, actor: staff,
        attrs: { company_credential_type_id: type.id, issued_on: today - 358, expires_on: today + 7 }
      )
      EmployeeStatusTransitionService.terminate!(
        employee: other_emp, actor: staff,
        attributes: { effective_date: today - 1, reason_category: "voluntary" }
      )
      expect(described_class.run_for_company!(company.id, today: today)[:due_count]).to eq(0)
      expect(renewed.reload).to be_active
    end
  end

  it "isolates reminders across companies via SendCredentialExpiryRemindersJob" do
    today = Date.new(2026, 12, 10)
    type = create_type(name: "DPHSS Health Certificate", reminder_days: [ 7 ])
    EmployeeCredentials::Manager.record!(
      employee: employee, actor: staff,
      attrs: { company_credential_type_id: type.id, issued_on: today - 358, expires_on: today + 7 }
    )

    travel_to(Time.use_zone(PayrollBusinessClock::TIME_ZONE) { Time.zone.local(2026, 12, 10, 3, 45) }) do
      with_portal_email do
        SendCredentialExpiryRemindersJob.perform_now
      end
    end

    expect(PortalNotificationEvent.where(company: company, event_type: "credential_expiry_reminder_staff").count).to eq(1)
    expect(PortalNotificationEvent.where(company: other_company).count).to eq(0)
  end

  it "pins client reminders to both hr.credentials and hr.checklists.client_view activations across revocation and off/on cycles" do
    today = Date.new(2026, 12, 10)
    cv_v1 = ModuleSwitch.turn_on!(company, "hr.checklists.client_view", actor: staff, expected_id: nil,
      checks: { "staff_script" => "Passed" })
    type = create_type(name: "DPHSS Health Certificate", reminder_days: [ 7 ])
    EmployeeCredentials::Manager.record!(
      employee: employee, actor: staff,
      attrs: { company_credential_type_id: type.id, issued_on: today - 358, expires_on: today + 7 }
    )

    sent = []
    allow(PortalNotifications::Transport).to receive(:deliver) do |payload, **_opts|
      sent << payload
      { "id" => "msg_#{sent.size}" }
    end

    # Case 1: client-view-only revocation with a pending delivery -> staff sends, client skipped as module_switched_off.
    with_portal_email do
      run_time = Time.use_zone(PayrollBusinessClock::TIME_ZONE) { Time.zone.local(2026, 12, 10, 3, 45) }
      described_class.run_for_company!(company.id, today: today, now: run_time)
      client_event = PortalNotificationEvent.find_by!(company: company, event_type: "credential_expiry_reminder_client")
      expect(client_event.metadata["client_view_module_switch_id"]).to eq(cv_v1.id)

      ModuleSwitch.turn_off!(company, "hr.checklists.client_view", actor: staff, expected_id: cv_v1.id, reason: "Pause client view")

      dispatch_time = Time.use_zone(PayrollBusinessClock::TIME_ZONE) { Time.zone.local(2026, 12, 10, 7, 5) }
      PortalNotifications::Dispatcher.run!(now: dispatch_time, company_id: company.id)
      expect(sent.map { |p| p[:to] }).to eq([ staff.email ])
      expect(client_event.deliveries.reload.pluck(:status, :skip_reason)).to eq([ [ "skipped", "module_switched_off" ] ])
    end

    # Case 2: client-view off/on with a pending delivery -> old activation is closed, so NO send under new activation!
    sent.clear
    cv_v2 = ModuleSwitch.turn_on!(company, "hr.checklists.client_view", actor: staff, expected_id: cv_v1.id,
      checks: { "staff_script" => "Re-enabled" })
    next_day = today + 1
    EmployeeCredentials::Manager.record!(
      employee: create(:employee, company: company, first_name: "Second", last_name: "Worker"), actor: staff,
      attrs: { company_credential_type_id: type.id, issued_on: next_day - 358, expires_on: next_day + 7 }
    )

    with_portal_email do
      run_time = Time.use_zone(PayrollBusinessClock::TIME_ZONE) { Time.zone.local(2026, 12, 11, 3, 45) }
      described_class.run_for_company!(company.id, today: next_day, now: run_time)
      pending_client_event = PortalNotificationEvent
        .where(company: company, event_type: "credential_expiry_reminder_client")
        .order(:id).last
      expect(pending_client_event.metadata["client_view_module_switch_id"]).to eq(cv_v2.id)

      # Toggle client_view OFF and immediately back ON before dispatch -> new activation cv_v3 != cv_v2.
      ModuleSwitch.turn_off!(company, "hr.checklists.client_view", actor: staff, expected_id: cv_v2.id, reason: "Reset")
      cv_v3 = ModuleSwitch.turn_on!(company, "hr.checklists.client_view", actor: staff, expected_id: cv_v2.id,
        checks: { "staff_script" => "Restarted" })
      expect(cv_v3.id).not_to eq(cv_v2.id)

      dispatch_time = Time.use_zone(PayrollBusinessClock::TIME_ZONE) { Time.zone.local(2026, 12, 11, 7, 5) }
      PortalNotifications::Dispatcher.run!(now: dispatch_time, company_id: company.id)
      expect(sent.map { |p| p[:to] }).to eq([ staff.email ])
      expect(pending_client_event.deliveries.reload.pluck(:status, :skip_reason)).to eq([ [ "skipped", "module_switched_off" ] ])
    end
  end

  it "tracks overdue reminder suppression per audience and per delivery state so a skipped first digest does not permanently suppress" do
    today = Date.new(2026, 12, 15)
    type = create_type(name: "DPHSS Health Certificate", reminder_days: [ 30, 7, 0 ])
    EmployeeCredentials::Manager.record!(
      employee: employee, actor: staff,
      attrs: { company_credential_type_id: type.id, issued_on: Date.new(2025, 12, 1), expires_on: today - 3 }
    )

    sent = []
    allow(PortalNotifications::Transport).to receive(:deliver) do |payload, **_opts|
      sent << payload
      { "id" => "msg_#{sent.size}" }
    end

    # Day 1: email delivery is OFF -> staff digest is recorded with skipped delivery -> must NOT permanently suppress!
    day1_run = Time.use_zone(PayrollBusinessClock::TIME_ZONE) { Time.zone.local(2026, 12, 15, 3, 45) }
    described_class.run_for_company!(company.id, today: today, now: day1_run)
    day1_event = PortalNotificationEvent.find_by!(company: company, event_type: "credential_expiry_reminder_staff")
    expect(day1_event.deliveries.pluck(:status)).to eq([ "skipped" ])

    # Day 2: email delivery enabled, client_view still OFF -> staff IS notified now and sent!
    with_portal_email do
      day2 = today + 1
      day2_run = Time.use_zone(PayrollBusinessClock::TIME_ZONE) { Time.zone.local(2026, 12, 16, 3, 45) }
      expect(described_class.run_for_company!(company.id, today: day2, now: day2_run)[:notified]).to be(true)
      day2_dispatch = Time.use_zone(PayrollBusinessClock::TIME_ZONE) { Time.zone.local(2026, 12, 16, 7, 5) }
      PortalNotifications::Dispatcher.run!(now: day2_dispatch, company_id: company.id)
      expect(sent.map { |p| p[:to] }).to eq([ staff.email ])
    end

    # Day 3: turn ON client_view -> staff is already sent (suppressed), client has NOT been notified yet -> client gets its one overdue digest!
    sent.clear
    ModuleSwitch.turn_on!(company, "hr.checklists.client_view", actor: staff, expected_id: nil,
      checks: { "staff_script" => "Passed" })
    with_portal_email do
      day3 = today + 2
      day3_run = Time.use_zone(PayrollBusinessClock::TIME_ZONE) { Time.zone.local(2026, 12, 17, 3, 45) }
      expect(described_class.run_for_company!(company.id, today: day3, now: day3_run)[:notified]).to be(true)
      day3_dispatch = Time.use_zone(PayrollBusinessClock::TIME_ZONE) { Time.zone.local(2026, 12, 17, 7, 5) }
      PortalNotifications::Dispatcher.run!(now: day3_dispatch, company_id: company.id)
      expect(sent.map { |p| p[:to] }).to eq([ client_manager.email ])

      # Day 4: both audiences now have sent deliveries -> neither is spammed again.
      day4 = today + 3
      day4_run = Time.use_zone(PayrollBusinessClock::TIME_ZONE) { Time.zone.local(2026, 12, 18, 3, 45) }
      expect(described_class.run_for_company!(company.id, today: day4, now: day4_run)[:notified]).to be(false)
    end
  end
end
