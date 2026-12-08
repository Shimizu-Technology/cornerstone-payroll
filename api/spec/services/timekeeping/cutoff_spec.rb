# frozen_string_literal: true

require "rails_helper"

# p3.06 (#879): native cutoff controls, cross-device notice acknowledgments
# and approver reminders, all dark unless a demo company turns on
# timekeeping.cutoff_controls.
RSpec.describe "Timekeeping cutoff", type: :model do
  include ActiveSupport::Testing::TimeHelpers

  let(:guam) { Time.find_zone!("Pacific/Guam") }
  let(:organization) { create(:organization) }
  let!(:company) do
    create(:company, organization: organization, name: "Cutoff Demo Kitchen", payroll_environment: "live", demo: true,
      subdomain_slug: "cutoff-demo-#{SecureRandom.hex(3)}",
      test_workspace_manifest: { "version" => 1, "purpose" => "demo", "demo_fixture_key" => "cutoff-demo" })
  end
  let!(:live_company) { create(:company, organization: organization, name: "Live Cutoff Co", payroll_environment: "live") }
  let!(:org_admin) { create(:user, role: :org_admin, organization: organization, company: company, email: "owner@cutoff-demo.example") }
  let!(:manager) { create(:user, role: :manager, organization: organization, company: company, email: "manager@cutoff-demo.example") }
  let!(:supervisor) do
    create(:user, role: :time_supervisor, organization: organization, company: company, email: "sup@cutoff-demo.example")
  end
  let!(:employee) { TenantScope.as_system(reason: "Fixture") { create(:employee, company: company, department: nil) } }
  let!(:other_employee) { TenantScope.as_system(reason: "Fixture") { create(:employee, company: company, department: nil) } }
  let(:pay_period) do
    TenantScope.with_company(company.id) do
      create(:pay_period, company: company, start_date: Date.new(2026, 12, 1), end_date: Date.new(2026, 12, 15),
        pay_date: Date.new(2026, 12, 20))
    end
  end
  let(:phone_activation) { CompanyModuleSwitch.open.find_by(company_id: company.id, key: Timekeeping::Cutoff::PARENT_KEY) }

  around do |example|
    saved = ENV.to_h.slice(DemoOutbound::ENV_KEY, "RESEND_API_KEY", "RESEND_FROM_EMAIL", "FRONTEND_URL")
    ENV[DemoOutbound::ENV_KEY] = "sup@cutoff-demo.example,owner@cutoff-demo.example"
    ENV["RESEND_API_KEY"] = "re_test_key"
    ENV["RESEND_FROM_EMAIL"] = "payroll@demo-mail.example"
    ENV["FRONTEND_URL"] = "https://payroll.example.test"
    travel_to(guam.local(2026, 12, 15, 9, 0))
    example.run
  ensure
    travel_back
    %w[RESEND_API_KEY RESEND_FROM_EMAIL FRONTEND_URL].each { |key| ENV[key] = saved[key] }
    ENV[DemoOutbound::ENV_KEY] = saved[DemoOutbound::ENV_KEY]
  end

  before do
    allow(LocalDeployment).to receive(:local?).and_return(false)
    allow(StagingOutboundPolicy).to receive(:staging?).and_return(false)
    TenantScope.with_company(company.id) do
      create(:company_pay_schedule, company: company, confirmed_by: org_admin, time_tracking_cutoff_days: 3)
      ModuleSwitch.turn_on_for_demo!(company, Timekeeping::Cutoff::PARENT_KEY, actor: org_admin, expected_id: nil)
      ModuleSwitch.turn_on_for_demo!(company, Timekeeping::Cutoff::SWITCH_KEY, actor: org_admin, expected_id: nil)
      CompanyAssignment.create!(user: supervisor, company: company, granted_by: org_admin)
    end
    pay_period
  end

  def scoped(&) = TenantScope.with_company(company.id, &)

  def control!(action, at: nil, reason: "Holiday schedule", request_id: SecureRandom.uuid, version: nil, actor: org_admin, now: Time.current)
    scoped do
      version ||= TimekeepingCutoff.find_by(pay_period_id: pay_period.id)&.notice_version || 0
      Timekeeping::CutoffControl.new(
        company: company, actor: actor, pay_period_id: pay_period.id, action: action, cutoff_at: at&.iso8601,
        reason: reason, request_id: request_id, expected_notice_version: version, now: now
      ).call
    end
  end

  def active(now: Time.current) = scoped { Timekeeping::Cutoff.active(company, now: now) }

  def review_group_with(reviewer)
    scoped do
      group = TimekeepingReviewGroup.create!(company: company, name: "Line #{SecureRandom.hex(2)}", status: "active", created_by_user: org_admin)
      TimekeepingReviewGroupReviewer.create!(company: company, review_group: group, user: reviewer, status: "active",
        assigned_by_user: org_admin, assigned_at: Time.current)
      group
    end
  end

  def completed_shift!(worker, group, work_date: Date.new(2026, 12, 10))
    scoped do
      subject = TimekeepingClockSubject.find_or_create_by!(company: company, employee: worker, subject_kind: "employee")
      in_at = guam.local(work_date.year, work_date.month, work_date.day, 8).utc
      TimekeepingWorkerAssignment.find_or_create_by!(company: company, clock_subject: subject, employee: worker, version: 1) do |row|
        row.review_group = group
        row.status = "active"
        row.assigned_by_user = org_admin
        row.assigned_at = in_at - 30.days
      end
      TimekeepingShift.create!(
        company: company, clock_subject: subject, module_switch: phone_activation, status: "completed", entry_source: "phone",
        clocked_in_at: in_at, clocked_out_at: in_at + 8.hours, clock_in_work_date: work_date, clock_out_work_date: work_date,
        workweek_started_on: work_date.beginning_of_week(:sunday), timezone: "Pacific/Guam",
        worked_seconds: 28_800, paid_break_seconds: 0, unpaid_break_seconds: 0
      )
    end
  end

  describe "dark gate" do
    it "stays off for live companies, new companies and demo companies without the switch" do
      expect(Timekeeping::Cutoff.enabled?(company)).to be(true)
      expect(Timekeeping::Cutoff.enabled?(live_company)).to be(false)
      expect(ModuleSwitch.key_allowed_for_company?(live_company, Timekeeping::Cutoff::SWITCH_KEY)).to be(false)
      expect(ModuleSwitch::DEMO_ONLY_KEYS).to include(Timekeeping::Cutoff::SWITCH_KEY)
      expect(ModuleSwitch::PARENTS.fetch(Timekeeping::Cutoff::SWITCH_KEY)).to eq(Timekeeping::Cutoff::PARENT_KEY)
      expect(DemoCompany::EnableFeatures::RESERVED_SWITCH_REASONS).to have_key(Timekeeping::Cutoff::SWITCH_KEY)

      fresh_demo = create(:company, organization: organization, payroll_environment: "live", demo: true,
        subdomain_slug: "cutoff-fresh-#{SecureRandom.hex(3)}",
        test_workspace_manifest: { "version" => 1, "purpose" => "demo", "demo_fixture_key" => "cutoff-fresh" })
      expect(Timekeeping::Cutoff.enabled?(fresh_demo)).to be(false)

      TenantScope.with_company(live_company.id) do
        expect {
          ModuleSwitch.turn_on!(live_company, Timekeeping::Cutoff::SWITCH_KEY, actor: org_admin, expected_id: nil)
        }.to raise_error(ModuleSwitch::Invalid)
      end
    end

    it "sends no reminder and shows no notice once the switch is off" do
      group = review_group_with(supervisor)
      completed_shift!(employee, group)
      scoped do
        switch = CompanyModuleSwitch.open.find_by(company_id: company.id, key: Timekeeping::Cutoff::SWITCH_KEY)
        ModuleSwitch.turn_off!(company, Timekeeping::Cutoff::SWITCH_KEY, actor: org_admin, expected_id: switch.id, reason: "Pause")
      end
      allow(Resend::Emails).to receive(:send)

      expect(Timekeeping::CutoffApprovalReminders.call_due).to eq([])
      travel_to(guam.local(2026, 12, 17, 15, 0)) do
        expect(scoped { Timekeeping::Cutoff.worker_notice(company: company, employee: employee) }).to be_nil
      end
      expect(Resend::Emails).not_to have_received(:send)
      expect(TimekeepingCutoffReminderDelivery.count).to eq(0)
    end

    it "never reads a live company even if a switch row were written for it directly" do
      TenantScope.with_company(live_company.id) do
        CompanyModuleSwitch.create!(company: live_company, key: Timekeeping::Cutoff::SWITCH_KEY, turned_on_at: Time.current,
          turned_on_by: org_admin)
      end
      expect(Timekeeping::CutoffApprovalReminders.company_ids).to eq([ company.id ])
      expect(Timekeeping::Cutoff.enabled?(live_company)).to be(false)
    end
  end

  describe "policy cutoff and the active period" do
    it "uses the pay schedule's cutoff in Guam time and skips committed periods" do
      resolved = active
      expect(resolved.pay_period).to eq(pay_period)
      expect(resolved.cutoff_at).to eq(guam.local(2026, 12, 17, 17, 0))
      expect(resolved.source).to eq("policy")
      expect(resolved.notice_version).to eq(0)

      scoped { pay_period.update_columns(status: "committed") }
      expect(active).to be_nil
    end

    it "moves on to the next period once the notice retention has passed" do
      next_period = scoped do
        create(:pay_period, company: company, start_date: Date.new(2026, 12, 16), end_date: Date.new(2026, 12, 31), pay_date: Date.new(2027, 1, 5))
      end
      expect(active(now: guam.local(2026, 12, 19, 9, 0)).pay_period).to eq(pay_period)
      expect(active(now: guam.local(2026, 12, 21, 9, 0)).pay_period).to eq(next_period)
    end
  end

  describe "lock, move and reset" do
    it "moves the cutoff inside the approved window, audited, as a new notice" do
      result = control!("change", at: guam.local(2026, 12, 18, 12, 0))
      expect(result.replayed).to be(false)
      expect(result.resolved.cutoff_at).to eq(guam.local(2026, 12, 18, 12, 0))
      expect(result.resolved.source).to eq("override")
      expect(result.resolved.notice_version).to eq(1)
      expect(result.event).to have_attributes(action: "change", previous_cutoff_at: guam.local(2026, 12, 17, 17, 0), actor_user_id: org_admin.id)
      audit = scoped { AuditLog.where(action: "timekeeping_cutoff#change").sole }
      expect(audit.metadata).to include("reason" => "Holiday schedule", "notice_version" => 1)
    end

    it "refuses times outside the approved window" do
      expect { control!("change", at: guam.local(2026, 12, 15, 20, 0)) }
        .to raise_error(Timekeeping::Cutoff::Error, /after the period ends/)
      expect { control!("change", at: guam.local(2026, 12, 19, 0, 30)) }
        .to raise_error(Timekeeping::Cutoff::Error, /two days before payday/)
      travel_to(guam.local(2026, 12, 16, 9, 0)) do
        expect { control!("change", at: guam.local(2026, 12, 16, 9, 10)) }
          .to raise_error(Timekeeping::Cutoff::Error, /15 minutes/)
      end
      expect(scoped { TimekeepingCutoffEvent.count }).to eq(0)
    end

    it "locks now only after the period ends and then refuses further changes" do
      expect { control!("lock_now") }.to raise_error(Timekeeping::Cutoff::Error, /after the period ends/)

      travel_to(guam.local(2026, 12, 16, 10, 0)) do
        result = control!("lock_now")
        expect(result.resolved.cutoff_at).to eq(guam.local(2026, 12, 16, 10, 0))
        expect(Timekeeping::Cutoff.state(result.resolved, Time.current)).to eq("locked")
      end
      travel_to(guam.local(2026, 12, 16, 10, 5)) do
        expect { control!("reset") }.to raise_error(Timekeeping::Cutoff::Error, /cutoff has passed/)
      end
    end

    it "resets back to the schedule's cutoff" do
      control!("change", at: guam.local(2026, 12, 18, 12, 0))
      expect { control!("reset", version: 0) }.to raise_error(Timekeeping::Cutoff::Error) { |error| expect(error.status).to eq(:conflict) }

      result = control!("reset")
      expect(result.resolved).to have_attributes(source: "policy", notice_version: 2, cutoff_at: guam.local(2026, 12, 17, 17, 0))
      expect { control!("reset") }.to raise_error(Timekeeping::Cutoff::Error, /already uses the schedule/)
    end

    it "replays a retried request and refuses a reused request id" do
      request_id = SecureRandom.uuid
      first = control!("change", at: guam.local(2026, 12, 18, 12, 0), request_id: request_id)
      again = control!("change", at: guam.local(2026, 12, 18, 12, 0), request_id: request_id, version: 0)
      expect(again.replayed).to be(true)
      expect(again.event.id).to eq(first.event.id)
      expect(scoped { TimekeepingCutoffEvent.count }).to eq(1)

      expect { control!("reset", request_id: request_id) }
        .to raise_error(Timekeeping::Cutoff::Error) { |error| expect(error.code).to eq("request_reused") }
    end

    it "answers who may change the cutoff before it validates the request" do
      expect { control!("bogus", actor: manager, reason: "", request_id: "nope", version: "x") }
        .to raise_error(Timekeeping::Cutoff::Error) { |error| expect([ error.code, error.status ]).to eq([ "cutoff_forbidden", :forbidden ]) }
      expect { control!("bogus", reason: "", request_id: "nope") }
        .to raise_error(Timekeeping::Cutoff::Error) { |error| expect(error.status).to eq(:unprocessable_entity) }
    end

    it "replays a duplicate that waited on the row lock instead of reporting a stale version" do
      request_id = SecureRandom.uuid
      first = control!("change", at: guam.local(2026, 12, 18, 12, 0), request_id: request_id)

      # The retry's first look (before the lock) finds nothing because the winner had not committed yet.
      looks = 0
      allow_any_instance_of(Timekeeping::CutoffControl).to receive(:replay_result).and_wrap_original do |original, *args|
        looks += 1
        looks == 1 ? nil : original.call(*args)
      end
      again = control!("change", at: guam.local(2026, 12, 18, 12, 0), request_id: request_id, version: 0)
      expect(looks).to eq(2)
      expect(again).to have_attributes(replayed: true)
      expect(again.event.id).to eq(first.event.id)
      expect(scoped { TimekeepingCutoffEvent.count }).to eq(1)
    end

    it "offers no change in the last 15 minutes before the latest allowed time, so a window never runs backwards" do
      scoped { CompanyPaySchedule.where(company_id: company.id).update_all(time_tracking_cutoff_days: 1) }
      now = guam.local(2026, 12, 18, 23, 50)
      resolved = active(now: now)
      expect(resolved.cutoff_at).to eq(guam.local(2026, 12, 19, 17, 0))

      reason = Timekeeping::CutoffControl.unavailable_reason(resolved, now: now)
      expect(reason).to match(/too close to payday/)
      expect(Timekeeping::CutoffControl.capabilities(resolved, now: now)).to include(can_change: false, can_lock_now: false, unavailable_reason: reason)
      travel_to(now) do
        expect { control!("change", at: guam.local(2026, 12, 18, 23, 59)) }
          .to raise_error(Timekeeping::Cutoff::Error) { |error| expect([ error.code, error.status ]).to eq([ "cutoff_unavailable", :conflict ]) }
      end

      earlier = guam.local(2026, 12, 18, 12, 0)
      expect(Timekeeping::CutoffControl.capabilities(active(now: earlier), now: earlier)).to include(can_change: true)
    end

    it "lets only organization admins change the cutoff" do
      expect(Timekeeping::CutoffControl.can_manage?(user: org_admin, company: company)).to be(true)
      [ manager, supervisor ].each do |actor|
        expect(Timekeeping::CutoffControl.can_manage?(user: actor, company: company)).to be(false)
        expect { control!("change", at: guam.local(2026, 12, 18, 12, 0), actor: actor) }
          .to raise_error(Timekeeping::Cutoff::Error) { |error| expect(error.status).to eq(:forbidden) }
      end
    end
  end

  describe "notices and acknowledgments" do
    let(:kiosk_time) { guam.local(2026, 12, 17, 0, 0) }

    def ack!(notice, surface:, user: nil, worker: nil, now: Time.current)
      scoped do
        Timekeeping::Cutoff.acknowledge!(company: company, notice_id: notice[:notice_id], stage: notice[:stage], surface: surface,
          user: user, employee: worker, now: now)
      end
    end

    def worker_notice(worker = employee) = scoped { Timekeeping::Cutoff.worker_notice(company: company, employee: worker) }

    it "shows no notice until the last day, then 24h, 4h and locked stages" do
      expect(worker_notice).to be_nil
      travel_to(kiosk_time) { expect(worker_notice).to include(stage: "24h", acknowledged: false) }
      travel_to(guam.local(2026, 12, 17, 14, 0)) { expect(worker_notice).to include(stage: "4h") }
      travel_to(guam.local(2026, 12, 17, 18, 0)) { expect(worker_notice).to include(stage: "locked") }
      travel_to(guam.local(2026, 12, 20, 18, 0)) { expect(worker_notice).to be_nil }
      expect(worker_notice.to_s).not_to match(/rate|wage|gross|amount/i)
    end

    it "carries a worker's acknowledgment from the kiosk to the phone for the same notice and stage" do
      travel_to(kiosk_time) do
        notice = worker_notice
        expect(ack!(notice, surface: "kiosk", worker: employee)).to include(acknowledged: true)
        expect(worker_notice).to include(notice_id: notice[:notice_id], acknowledged: true)
        expect(worker_notice(other_employee)).to include(acknowledged: false)

        expect(ack!(notice, surface: "phone", worker: employee)).to include(acknowledged: true)
        expect(scoped { TimekeepingCutoffAcknowledgement.where(employee_id: employee.id).count }).to eq(1)
      end
    end

    it "asks again for a new stage or a moved cutoff and refuses a stale acknowledgment" do
      notice = travel_to(kiosk_time) do
        worker_notice.tap { |current| ack!(current, surface: "kiosk", worker: employee) }
      end

      travel_to(guam.local(2026, 12, 17, 14, 0)) do
        expect(worker_notice).to include(stage: "4h", acknowledged: false)
        expect { ack!(notice, surface: "phone", worker: employee) }
          .to raise_error(Timekeeping::Cutoff::Error) { |error| expect(error.status).to eq(:conflict) }
      end

      travel_to(kiosk_time) do
        control!("change", at: guam.local(2026, 12, 17, 20, 0))
        moved = worker_notice
        expect(moved[:notice_id]).not_to eq(notice[:notice_id])
        expect(moved).to include(stage: "24h", acknowledged: false)
      end
    end

    it "keys a manager's acknowledgment to the user" do
      travel_to(kiosk_time) do
        resolved = active
        notice = Timekeeping::Cutoff.notice_json(resolved, now: Time.current, acknowledged: false)
        ack!(notice, surface: "supervisor", user: supervisor)
        expect(scoped { Timekeeping::Cutoff.acknowledged?(active, "24h", user: supervisor) }).to be(true)
        expect(scoped { Timekeeping::Cutoff.acknowledged?(active, "24h", user: org_admin) }).to be(false)
      end
    end

    it "refuses an acknowledgment while the feature is off" do
      travel_to(kiosk_time) do
        notice = worker_notice
        scoped do
          switch = CompanyModuleSwitch.open.find_by(company_id: company.id, key: Timekeeping::Cutoff::SWITCH_KEY)
          ModuleSwitch.turn_off!(company, Timekeeping::Cutoff::SWITCH_KEY, actor: org_admin, expected_id: switch.id, reason: "Pause")
        end
        expect { ack!(notice, surface: "kiosk", worker: employee) }.to raise_error(ModuleSwitch::Off)
      end
    end
  end

  describe "approver reminders" do
    let!(:group) { review_group_with(supervisor) }
    let(:sent) { [] }

    before do
      completed_shift!(employee, group)
      allow(Resend::Emails).to receive(:send) do |payload, **|
        sent << payload
        { "id" => "re_#{sent.size}" }
      end
    end

    def run!(now = Time.current) = Timekeeping::CutoffApprovalReminders.call_due(now: now)

    def create_worker!(first_name)
      TenantScope.as_system(reason: "Fixture") { create(:employee, company: company, department: nil, first_name: first_name) }
    end

    it "reminds approvers two days and one day before the cutoff, once each" do
      run!
      delivery = scoped { TimekeepingCutoffReminderDelivery.sole }
      expect(delivery).to have_attributes(recipient_user_id: supervisor.id, days_before: 2, status: "sent", pending_shift_count: 1, attempts: 1)
      expect(sent.size).to eq(1)
      expect(sent.first[:to]).to eq([ supervisor.email ])
      expect(sent.first[:subject]).to include("Cutoff Demo Kitchen", "Thursday, Dec 17 at 5:00 PM", "1 shift")
      expect(sent.first[:html]).to include("/supervisor")
      expect(sent.first.to_s).not_to match(/\$|rate|wage|gross|hours/i)
      expect(Resend::Emails).to have_received(:send).with(anything, options: { idempotency_key: "tk-cutoff-reminder-v1-#{delivery.id}" })

      3.times { run! }
      travel_to(guam.local(2026, 12, 15, 21, 0)) { run! }
      expect(sent.size).to eq(1)

      travel_to(guam.local(2026, 12, 16, 7, 59)) { run! }
      expect(sent.size).to eq(1)
      travel_to(guam.local(2026, 12, 16, 8, 0)) { 2.times { run! } }
      expect(sent.size).to eq(2)
      expect(scoped { TimekeepingCutoffReminderDelivery.order(:id).pluck(:days_before) }).to eq([ 2, 1 ])

      travel_to(guam.local(2026, 12, 17, 9, 0)) { run! }
      expect(sent.size).to eq(2)
    end

    it "holds the once-only rule in the database too" do
      run!
      row = scoped { TimekeepingCutoffReminderDelivery.sole }
      duplicate = row.attributes.except("id", "created_at", "updated_at").merge("status" => "pending", "sent_at" => nil)
      expect { scoped { TimekeepingCutoffReminderDelivery.create!(duplicate) } }.to raise_error(ActiveRecord::RecordNotUnique)
    end

    it "sends nothing three days out, before 8 AM, or with nothing to approve" do
      travel_to(guam.local(2026, 12, 14, 12, 0)) { run! }
      travel_to(guam.local(2026, 12, 15, 7, 0)) { run! }
      expect(sent).to be_empty

      expect(Timekeeping::CutoffPendingApprovals.needs_approval?(nil, nil)).to be(true)
      approved = Struct.new(:review_status, :overtime_authorization_status, :target_source_revision)
      expect(Timekeeping::CutoffPendingApprovals.needs_approval?(approved.new("approved", "not_applicable", 0), nil)).to be(false)
      expect(Timekeeping::CutoffPendingApprovals.needs_approval?(approved.new("approved", "pending", 0), nil)).to be(true)
      expect(Timekeeping::CutoffPendingApprovals.needs_approval?(approved.new("approved", "approved", 0), 1)).to be(true)
      expect(Timekeeping::CutoffPendingApprovals.needs_approval?(approved.new("needs_correction", "not_applicable", 0), nil)).to be(true)
    end

    it "retries a failed send with the same idempotency key and never resends a sent one" do
      calls = 0
      allow(Resend::Emails).to receive(:send) do |payload, **|
        calls += 1
        raise Net::ReadTimeout if calls == 1

        sent << payload
        { "id" => "re_ok" }
      end
      run!
      expect(scoped { TimekeepingCutoffReminderDelivery.sole }).to have_attributes(status: "failed", attempts: 1, last_error_class: "Net::ReadTimeout")
      run!
      delivery = scoped { TimekeepingCutoffReminderDelivery.sole }
      expect(delivery).to have_attributes(status: "sent", attempts: 2)
      run!
      expect(calls).to eq(2)
      expect(Resend::Emails).to have_received(:send).with(anything, options: { idempotency_key: "tk-cutoff-reminder-v1-#{delivery.id}" }).twice
    end

    it "refuses addresses outside the demo allow-list" do
      completed_shift!(other_employee, review_group_with(org_admin))
      ENV[DemoOutbound::ENV_KEY] = "sup@cutoff-demo.example"

      run!
      statuses = scoped { TimekeepingCutoffReminderDelivery.pluck(:recipient_user_id, :status).to_h }
      expect(statuses).to eq(supervisor.id => "sent", org_admin.id => "refused")
      expect(sent.map { |payload| payload[:to] }).to eq([ [ supervisor.email ] ])
    end

    it "marks a reminder for a moved cutoff skipped instead of retrying the old deadline" do
      allow(Resend::Emails).to receive(:send).and_raise(Net::ReadTimeout)
      run!
      expect(scoped { TimekeepingCutoffReminderDelivery.sole }).to have_attributes(status: "failed", cutoff_at: guam.local(2026, 12, 17, 17, 0))

      control!("change", at: guam.local(2026, 12, 18, 12, 0))
      run!
      expect(scoped { TimekeepingCutoffReminderDelivery.sole }).to have_attributes(status: "skipped", attempts: 1, sent_at: nil)
      expect(Resend::Emails).to have_received(:send).once
    end

    it "leaves a reminder retryable while mail is unavailable, then sends it" do
      allow(StagingMailTransport).to receive(:available?).and_return(false)
      run!
      expect(scoped { TimekeepingCutoffReminderDelivery.sole }).to have_attributes(status: "pending", attempts: 0, sent_at: nil)

      allow(StagingMailTransport).to receive(:available?).and_call_original
      saved = ENV.to_h.slice("RESEND_FROM_EMAIL", "MAILER_FROM_EMAIL")
      ENV["RESEND_FROM_EMAIL"] = nil
      ENV["MAILER_FROM_EMAIL"] = nil
      run!
      expect(scoped { TimekeepingCutoffReminderDelivery.sole }).to have_attributes(status: "pending", attempts: 0)
      ENV["RESEND_FROM_EMAIL"] = saved["RESEND_FROM_EMAIL"]
      ENV["MAILER_FROM_EMAIL"] = saved["MAILER_FROM_EMAIL"]
      expect(sent).to be_empty

      run!
      expect(scoped { TimekeepingCutoffReminderDelivery.sole }).to have_attributes(status: "sent", attempts: 1)
      expect(sent.size).to eq(1)
    end

    it "leaves a reminder retryable while the cutoff switch is momentarily off" do
      allow(Resend::Emails).to receive(:send).and_raise(Net::ReadTimeout)
      run!
      id = scoped { TimekeepingCutoffReminderDelivery.sole.id }

      allow(Timekeeping::Cutoff).to receive(:enabled?).and_return(false)
      scoped { expect(Timekeeping::CutoffApprovalReminders.new(company: company, now: Time.current).deliver!(id)).to be_nil }
      expect(scoped { TimekeepingCutoffReminderDelivery.sole }).to have_attributes(status: "failed", attempts: 1)
    end

    it "calls the mail provider with no transaction open and no row locked" do
      depth = 0
      transactions_seen = 0
      allow(TimekeepingCutoffReminderDelivery).to receive(:transaction).and_wrap_original do |original, *args, &block|
        depth += 1
        transactions_seen += 1
        original.call(*args, &block)
      ensure
        depth -= 1
      end
      at_send = []
      allow(Resend::Emails).to receive(:send) do |payload, **|
        at_send << depth
        sent << payload
        { "id" => "re_1" }
      end

      run!
      expect(at_send).to eq([ 0 ])
      expect(transactions_seen).to be >= 2
      expect(scoped { TimekeepingCutoffReminderDelivery.sole }).to have_attributes(status: "sent", attempts: 1)
    end

    it "reclaims a send abandoned mid-flight only after the lease, with the same idempotency key" do
      run!
      delivery = scoped { TimekeepingCutoffReminderDelivery.sole }
      scoped { delivery.update_columns(status: "pending", sent_at: nil, attempts: 1, updated_at: Time.current) }
      expect { run! }.not_to(change { sent.size })

      travel_to(Time.current + TimekeepingCutoffReminderDelivery::LEASE + 1.minute) { run! }
      expect(scoped { delivery.reload }).to have_attributes(status: "sent", attempts: 2)
      expect(Resend::Emails).to have_received(:send).with(anything, options: { idempotency_key: "tk-cutoff-reminder-v1-#{delivery.id}" }).twice
    end

    it "never asks an approver to approve their own shifts" do
      own_group = review_group_with(org_admin)
      completed_shift!(other_employee, own_group)
      scoped { EmployeeAccountLink.new(user: org_admin, company: company, employee: other_employee, status: "active").save!(validate: false) }

      run!
      expect(scoped { TimekeepingCutoffReminderDelivery.pluck(:recipient_user_id) }).to eq([ supervisor.id ])

      shifts = scoped { Timekeeping::CutoffPendingApprovals.pending_shifts(pay_period) }
      expect(shifts.size).to eq(2)
      view = ->(viewer) { scoped { Timekeeping::CutoffManagerView.payload(company: company, viewer: viewer) }.fetch(:cutoff) }
      expect(view.call(org_admin)).to include(pending_approval_count: 1, pending_approval_scope: "company")
      expect(view.call(supervisor)).to include(pending_approval_count: 1, pending_approval_scope: "review_groups")
    end

    it "loads historical assignments once however many shifts it counts" do
      3.times { |i| completed_shift!(create_worker!("Pending#{i}"), group) }
      queries = []
      callback = ->(*, payload) { queries << payload[:sql] if payload[:sql].match?(/FROM "timekeeping_worker_assignments"/) }
      ActiveSupport::Notifications.subscribed(callback, "sql.active_record") do
        expect(scoped { Timekeeping::CutoffPendingApprovals.pending_shifts(pay_period) }.size).to eq(4)
      end
      expect(queries.size).to eq(1)
    end

    it "gives a moved cutoff its own reminders" do
      run!
      control!("change", at: guam.local(2026, 12, 18, 12, 0))
      run!
      expect(sent.size).to eq(1)

      travel_to(guam.local(2026, 12, 16, 9, 0)) { run! }
      expect(scoped { TimekeepingCutoffReminderDelivery.order(:id).pluck(:days_before, :cutoff_at) })
        .to eq([ [ 2, guam.local(2026, 12, 17, 17, 0) ], [ 2, guam.local(2026, 12, 18, 12, 0) ] ])
      expect(sent.size).to eq(2)
    end
  end
end
