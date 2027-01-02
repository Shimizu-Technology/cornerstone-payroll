# frozen_string_literal: true

require "rails_helper"

# p3.06 (#879): native cutoff controls, cross-device notice acknowledgments
# and approver reminders, all dark unless the phone clock is on and the time
# cutoff mode is not off.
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
    ENV[DemoOutbound::ENV_KEY] = "sup@cutoff-demo.example,owner@cutoff-demo.example,teamlead@cutoff-demo.example"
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
    set_time_cutoff_mode!(company, "remind")
    pay_period
  end

  def scoped(&) = TenantScope.with_company(company.id, &)

  def control!(action, at: nil, reason: "Holiday schedule", request_id: SecureRandom.uuid, version: nil, actor: org_admin, now: Time.current,
               audience: :staff)
    scoped do
      version ||= TimekeepingCutoff.find_by(pay_period_id: pay_period.id)&.notice_version || 0
      Timekeeping::CutoffControl.new(
        company: company, actor: actor, pay_period_id: pay_period.id, action: action, cutoff_at: at&.iso8601,
        reason: reason, request_id: request_id, expected_notice_version: version, now: now, audience: audience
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

  # Moves a shift to another work date the way a reviewer's correction does.
  # overnight: from 10 PM on `to` until 6 AM the next day.
  def move_shift!(shift, group, to:, revision: 1, overnight: false)
    scoped do
      in_at = guam.local(to.year, to.month, to.day, overnight ? 22 : 9).utc
      out_date = overnight ? to + 1 : to
      previous = TimekeepingShiftCorrection.where(shift: shift).order(:revision_number).last
      TimekeepingShiftCorrection.create!(
        company: company, clock_subject: shift.clock_subject, employee: shift.clock_subject.employee, shift: shift,
        module_switch: phone_activation, review_group: group, actor_user: supervisor, revision_number: revision,
        supersedes_correction: previous,
        corrected_clocked_in_at: in_at, corrected_clocked_out_at: in_at + 8.hours,
        corrected_clock_in_work_date: to, corrected_clock_out_work_date: out_date,
        corrected_workweek_started_on: to.beginning_of_week(:sunday), timezone: "Pacific/Guam",
        corrected_paid_break_seconds: 0, corrected_unpaid_break_seconds: 0, corrected_worked_seconds: 28_800,
        reason: "Worked a different day", action_key: "cutoff-move-#{shift.id}-#{revision}", request_fingerprint: SecureRandom.hex(32),
        recorded_at: Time.current
      )
    end
  end

  # Approves the way a reviewer does: the decision records the evidence it covered.
  def approve!(shift, group)
    scoped do
      snapshot = Timekeeping::ShiftReview.new.material_snapshot_for_shift(company: company, shift: shift, now: Time.current)
      TimekeepingShiftReviewDecision.create!(
        company: company, clock_subject: shift.clock_subject, employee_id: shift.clock_subject.employee_id, shift: shift,
        module_switch: phone_activation, review_group: group, actor_user: supervisor, decision_number: 1, target_source_revision: 0,
        review_status: "approved", overtime_authorization_status: "not_applicable", compensable_worked_seconds: shift.worked_seconds,
        reason: "Approved", action_key: "cutoff-#{shift.id}-#{SecureRandom.hex(4)}", request_fingerprint: SecureRandom.hex(32),
        decided_at: Time.current, metadata: { "material_evidence_fingerprint" => snapshot[:material_evidence_fingerprint] }
      )
    end
  end

  describe "dark gate" do
    it "stays off for live companies, new companies and demo companies without a cutoff mode" do
      expect(Timekeeping::Cutoff.enabled?(company)).to be(true)
      expect(Timekeeping::Cutoff.enabled?(live_company)).to be(false)
      # Real companies opt in per company; without both switches they stay off.
      expect(ModuleSwitch.key_allowed_for_company?(live_company, Timekeeping::Cutoff::SWITCH_KEY)).to be(true)
      expect(ModuleSwitch::DEMO_ONLY_KEYS).not_to include(Timekeeping::Cutoff::SWITCH_KEY)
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

    it "follows the cutoff mode, not the cutoff_controls switch, which keeps its own gate" do
      scoped do
        switch = CompanyModuleSwitch.open.find_by(company_id: company.id, key: Timekeeping::Cutoff::SWITCH_KEY)
        ModuleSwitch.turn_off!(company, Timekeeping::Cutoff::SWITCH_KEY, actor: org_admin, expected_id: switch.id, reason: "Pause")
      end
      expect(Timekeeping::Cutoff.enabled?(company)).to be(true)
      expect(Timekeeping::Cutoff.controls_enabled?(company)).to be(false)
      expect { scoped { Timekeeping::Cutoff.with_enabled_company(company) { |locked| locked } } }.not_to raise_error
      expect { scoped { Timekeeping::Cutoff.with_controls_enabled_company(company) { |locked| locked } } }.to raise_error(ModuleSwitch::Off)
      expect(Timekeeping::CutoffApprovalReminders.company_ids).to eq([ company.id ])

      set_time_cutoff_mode!(company, "lock")
      expect(Timekeeping::Cutoff.enabled?(company)).to be(true)
      expect(Timekeeping::CutoffApprovalReminders.company_ids).to eq([ company.id ])

      set_time_cutoff_mode!(company, "off")
      expect(Timekeeping::Cutoff.enabled?(company)).to be(false)
      expect(Timekeeping::CutoffApprovalReminders.company_ids).to eq([])
      expect { scoped { Timekeeping::Cutoff.with_enabled_company(company) { |locked| locked } } }.to raise_error(ModuleSwitch::Off)
    end

    it "sends no reminder and shows no notice once the mode is off" do
      group = review_group_with(supervisor)
      completed_shift!(employee, group)
      set_time_cutoff_mode!(company, "off")
      allow(Resend::Emails).to receive(:send)

      expect(Timekeeping::CutoffApprovalReminders.call_due).to eq([])
      travel_to(guam.local(2026, 12, 17, 15, 0)) do
        expect(scoped { Timekeeping::Cutoff.worker_notice(company: company, employee: employee) }).to be_nil
      end
      expect(Resend::Emails).not_to have_received(:send)
      expect(TimekeepingCutoffReminderDelivery.count).to eq(0)
    end

    it "never reads a live company whose phone clock is off, whatever its cutoff mode and switch rows say" do
      set_time_cutoff_mode!(live_company, "remind")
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

    it "shows client managers who and why only for their own team's cutoff changes, and Cornerstone for the firm's" do
      org_admin.update!(name: "Rina Firmstaff")
      team = create(:user, role: :client, client_access_level: "manager", organization: organization, company: company,
        name: "Tomas Teamlead", email: "teamlead@cutoff-demo.example")
      scoped do
        CompanyAssignment.create!(user: team, company: company, granted_by: org_admin)
        create(:timekeeping_lock_grant, company: company, user: team, granted_by_user: org_admin)
      end
      firm = control!("change", at: guam.local(2026, 12, 18, 12, 0), reason: "Firm holiday schedule").event
      own = control!("change", at: guam.local(2026, 12, 18, 9, 0), reason: "Our team asked for more time", actor: team, audience: :client).event
      history = lambda do |audience|
        scoped do
          resolved = Timekeeping::Cutoff.active(company)
          Timekeeping::CutoffManagerView.history_json(resolved, resolved.time_zone, audience: audience)
        end
      end

      client = history.call(:client)
      expect(client.map { |row| row[:actor_kind] }).to eq(%w[your_team cornerstone])
      expect(client[0]).to include(actor_name: "Tomas Teamlead", reason: "Our team asked for more time")
      expect(client[1]).not_to include(:actor_name, :reason, :id)
      expect(client.to_s).not_to include("Rina Firmstaff", "Firm holiday schedule")
      # Any audience other than staff gets the same, never more.
      expect(history.call(:supervisor)).to eq(client)

      expect([ firm.actor_kind, own.actor_kind ]).to eq(%w[cornerstone your_team])

      # Recorded when made: later role or assignment changes move neither label.
      scoped { CompanyAssignment.where(user: team, company: company).delete_all }
      team.update_columns(company_id: live_company.id)
      org_admin.update_columns(role: User.roles[:client], client_access_level: "manager")
      expect(history.call(:client)).to eq(client)

      staff = history.call(:staff)
      expect(staff.map { |row| row[:actor_name] }).to eq([ "Tomas Teamlead", "Rina Firmstaff" ])
      expect(staff.map { |row| row[:id] }).to eq([ own.id, firm.id ])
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

    it "shows no notice until two days out, then 48h, 24h, 4h and locked stages" do
      expect(worker_notice).to be_nil
      travel_to(guam.local(2026, 12, 15, 17, 0)) { expect(worker_notice).to include(stage: "48h", acknowledged: false) }
      travel_to(guam.local(2026, 12, 16, 16, 59)) { expect(worker_notice).to include(stage: "48h") }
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
        set_time_cutoff_mode!(company, "off")
        expect { ack!(notice, surface: "kiosk", worker: employee) }.to raise_error(ModuleSwitch::Off)
      end
    end
  end

  describe "a worker's own shifts waiting for approval" do
    def waiting(worker = employee) = scoped { Timekeeping::Cutoff.worker_waiting_for_approval(company: company, employee: worker) }

    it "counts only their own finished shifts in the period, at any time before or after the notice starts" do
      group = review_group_with(supervisor)
      approved = completed_shift!(employee, group)
      completed_shift!(employee, group, work_date: Date.new(2026, 12, 11))
      completed_shift!(employee, group, work_date: Date.new(2026, 11, 30))
      completed_shift!(other_employee, group)

      expect(scoped { Timekeeping::Cutoff.worker_notice(company: company, employee: employee) }).to be_nil
      expect(waiting).to eq(count: 2, cutoff_at: "2026-12-17T17:00:00+10:00", cutoff_passed: false, time_zone: "Pacific/Guam",
        period: { start_date: "2026-12-01", end_date: "2026-12-15" })
      expect(waiting(other_employee)).to include(count: 1)

      approve!(approved, group)
      expect(waiting).to include(count: 1)
      travel_to(guam.local(2026, 12, 17, 18, 0)) { expect(waiting).to include(count: 1, cutoff_passed: true) }

      set_time_cutoff_mode!(company, "off")
      expect(waiting).to be_nil
    end

    it "keeps counting an open period after its notice ends, and stops once it is committed" do
      completed_shift!(employee, review_group_with(supervisor))
      [ guam.local(2026, 12, 20, 18), guam.local(2026, 12, 28, 9), guam.local(2027, 1, 20, 9) ].each do |time|
        travel_to(time) do
          expect(active).to be_nil
          expect(scoped { Timekeeping::Cutoff.worker_notice(company: company, employee: employee) }).to be_nil
          expect(waiting).to include(count: 1, cutoff_passed: true, period: { start_date: "2026-12-01", end_date: "2026-12-15" })
          expect(waiting(other_employee)).to include(count: 0)
        end
      end
      scoped { pay_period.update_columns(status: "committed") }
      travel_to(guam.local(2026, 12, 20, 18)) { expect(waiting).to be_nil }
    end

    it "never counts archived payroll history or committed runs, and is nil when nothing else is open" do
      group = review_group_with(supervisor)
      completed_shift!(employee, group, work_date: Date.new(2026, 11, 20))
      completed_shift!(employee, group)
      archived = scoped { create(:pay_period, company: company, start_date: Date.new(2026, 11, 16), end_date: Date.new(2026, 11, 30), pay_date: Date.new(2026, 12, 5)) }
      travel_to(guam.local(2026, 12, 6, 9)) { expect(waiting).to include(period: include(start_date: "2026-11-16")) }

      scoped do
        batch = create(:historical_import_batch, company: company)
        archived.update_columns(status: "retired_history", retired_to_historical_import_batch_id: batch.id)
      end
      travel_to(guam.local(2026, 12, 16, 9)) { expect(waiting).to include(count: 1, period: include(start_date: "2026-12-01")) }

      scoped { pay_period.update_columns(status: "committed") }
      # Shortly after payday and long after: neither selector brings a closed run back.
      [ guam.local(2026, 12, 6, 9), guam.local(2026, 12, 16, 9), guam.local(2027, 1, 20, 9) ].each do |time|
        travel_to(time) do
          expect(waiting).to be_nil
          expect(active).to be_nil
          expect(scoped { Timekeeping::Cutoff.open_periods(company) }).to all(be_empty)
        end
      end
    end

    it "finds an old overdue period behind more than six newer ones with nothing waiting" do
      group = review_group_with(supervisor)
      completed_shift!(employee, group)
      scoped do
        8.times do |index|
          start = Date.new(2026, 12, 16) + (index * 7)
          create(:pay_period, company: company, start_date: start, end_date: start + 6, pay_date: start + 11)
        end
      end
      approve!(completed_shift!(employee, group, work_date: Date.new(2026, 12, 18)), group)
      travel_to(guam.local(2027, 3, 15, 9)) do
        expect(waiting).to include(count: 1, cutoff_passed: true, period: { start_date: "2026-12-01", end_date: "2026-12-15" })
        expect(waiting(other_employee)).to include(count: 0)
      end
    end

    it "reads the pay schedules of open periods in one query" do
      scoped do
        schedule = CompanyPaySchedule.find_by!(company_id: company.id)
        create(:pay_period, company: company, start_date: Date.new(2026, 12, 16), end_date: Date.new(2026, 12, 31), pay_date: Date.new(2027, 1, 5))
        PayPeriod.where(company_id: company.id).update_all(company_pay_schedule_id: schedule.id)
      end
      queries = 0
      count = ->(*, payload) { queries += 1 if payload[:sql].match?(/FROM "company_pay_schedules"/) }
      ActiveSupport::Notifications.subscribed(count, "sql.active_record") { expect(waiting).to include(count: 0) }
      expect(queries).to eq(1)
    end

    it "counts the first open period with shifts waiting, so an approved one never hides a later one" do
      group = review_group_with(supervisor)
      first = completed_shift!(employee, group)
      scoped { create(:pay_period, company: company, start_date: Date.new(2026, 12, 16), end_date: Date.new(2026, 12, 31), pay_date: Date.new(2027, 1, 5)) }
      completed_shift!(employee, group, work_date: Date.new(2026, 12, 18))
      travel_to(guam.local(2026, 12, 21, 9)) do
        expect(waiting).to include(count: 1, period: include(start_date: "2026-12-01"))
        approve!(first, group)
        expect(waiting).to include(count: 1, cutoff_passed: false, period: include(start_date: "2026-12-16"))
      end
    end
    it "is nil for a worker from another company, without reading their shifts" do
      foreign = TenantScope.as_system(reason: "Fixture") { create(:employee, company: live_company, department: nil) }
      completed_shift!(employee, review_group_with(supervisor))
      shift_reads = 0
      count = ->(*, payload) { shift_reads += 1 if payload[:sql].match?(/FROM "timekeeping_(shifts|clock_subjects)"/) }
      ActiveSupport::Notifications.subscribed(count, "sql.active_record") do
        expect(waiting(foreign)).to be_nil
        travel_to(guam.local(2026, 12, 16, 9)) { expect(scoped { Timekeeping::Cutoff.worker_notice(company: company, employee: foreign) }).to be_nil }
      end
      expect(shift_reads).to eq(0)
      travel_to(guam.local(2026, 12, 16, 9)) { expect(scoped { Timekeeping::Cutoff.worker_notice(company: company, employee: employee) }).to be_present }
    end

    it "counts a shift a correction moved into an overdue period, however long ago it was clocked" do
      group = review_group_with(supervisor)
      scoped { create(:pay_period, company: company, start_date: Date.new(2026, 11, 16), end_date: Date.new(2026, 11, 30), pay_date: Date.new(2026, 12, 5)) }
      moved = completed_shift!(employee, group, work_date: Date.new(2026, 9, 1))
      expect(waiting).to include(count: 0, period: include(start_date: "2026-12-01"))

      move_shift!(moved, group, to: Date.new(2026, 11, 20))
      expect(waiting).to include(count: 1, cutoff_passed: true, period: { start_date: "2026-11-16", end_date: "2026-11-30" })

      move_shift!(moved, group, to: Date.new(2026, 12, 3), revision: 2)
      expect(waiting).to include(count: 1, cutoff_passed: false, period: { start_date: "2026-12-01", end_date: "2026-12-15" })
    end

    it "counts an overnight shift a correction moved to start the night before a period that begins on Sunday" do
      group = review_group_with(supervisor)
      sunday = Date.new(2026, 11, 15)
      expect(sunday).to be_sunday
      scoped { create(:pay_period, company: company, start_date: sunday, end_date: Date.new(2026, 11, 28), pay_date: Date.new(2026, 12, 3)) }
      moved = completed_shift!(employee, group, work_date: Date.new(2026, 9, 1))
      move_shift!(moved, group, to: sunday - 1, overnight: true)
      # Its workweek starts a full week before the period does.
      expect(scoped { moved.corrections.last.corrected_workweek_started_on }).to eq(sunday - 7)

      expect(waiting).to include(count: 1, cutoff_passed: true, period: { start_date: "2026-11-15", end_date: "2026-11-28" })
    end

    it "stops counting a shift a correction moved out of every open period, from the first revision or a later one" do
      group = review_group_with(supervisor)
      out_now = completed_shift!(employee, group)
      later = completed_shift!(employee, group, work_date: Date.new(2026, 12, 11))
      expect(waiting).to include(count: 2, period: include(start_date: "2026-12-01"))

      move_shift!(out_now, group, to: Date.new(2026, 9, 1))
      expect(waiting).to include(count: 1)

      move_shift!(later, group, to: Date.new(2026, 12, 12))
      expect(waiting).to include(count: 1)
      move_shift!(later, group, to: Date.new(2026, 9, 2), revision: 2)
      expect(waiting).to include(count: 0, period: include(start_date: "2026-12-01"))
    end

    it "reads only shifts near open periods, past an old draft and a long committed gap" do
      group = review_group_with(supervisor)
      scoped do
        create(:pay_period, company: company, start_date: Date.new(2025, 6, 1), end_date: Date.new(2025, 6, 14), pay_date: Date.new(2025, 6, 19))
        create(:pay_period, company: company, start_date: Date.new(2026, 1, 4), end_date: Date.new(2026, 1, 17), pay_date: Date.new(2026, 1, 22))
        12.times do |index|
          start = Date.new(2026, 2, 1) + (index * 21)
          create(:pay_period, company: company, start_date: start, end_date: start + 13, pay_date: start + 18).update_columns(status: "committed")
        end
      end
      completed_shift!(employee, group, work_date: Date.new(2025, 6, 10))
      completed_shift!(employee, group, work_date: Date.new(2026, 1, 10))
      24.times { |index| completed_shift!(employee, group, work_date: Date.new(2026, 2, 3) + (index * 12)) }

      rows = 0
      count = ->(*, payload) { rows += payload[:record_count] if payload[:class_name] == "TimekeepingShift" }
      ActiveSupport::Notifications.subscribed(count, "instantiation.active_record") do
        # The draft from June 2025 is past the lookback; shift review still lists its shift as waiting.
        expect(waiting).to include(count: 1, cutoff_passed: true, period: { start_date: "2026-01-04", end_date: "2026-01-17" })
      end
      # Only the January shift: never the 24 in committed periods or the one before the lookback.
      expect(rows).to eq(1)
    end

    it "reads the same number of queries however many closed runs and worked overdue periods there are" do
      group = review_group_with(supervisor)
      scoped { pay_period.update_columns(status: "committed") }
      add_runs = lambda do |weeks, status|
        scoped do
          weeks.each do |week|
            start = Date.new(2027, 1, 3) + (week * 7)
            period = create(:pay_period, company: company, start_date: start, end_date: start + 6, pay_date: start + 11)
            if status == "committed"
              period.update_columns(status: "committed")
            else
              completed_shift!(employee, group, work_date: start + 2)
            end
          end
        end
      end
      reads = lambda do
        queries = 0
        count = ->(*, payload) { queries += 1 unless payload[:name] == "SCHEMA" || payload[:sql].match?(/\A\s*(BEGIN|COMMIT|SAVEPOINT|RELEASE|ROLLBACK|SET|RESET|SELECT set_config)/i) }
        result = nil
        travel_to(guam.local(2027, 9, 1, 9)) do
          ActiveSupport::Notifications.subscribed(count, "sql.active_record") { result = waiting }
        end
        [ result, queries ]
      end

      expect(reads.call.first).to be_nil
      add_runs.call(0..1, "committed")
      add_runs.call(2..3, "open")
      small, small_queries = reads.call
      expect(small).to include(count: 1, cutoff_passed: true, period: include(start_date: "2027-01-24"))

      add_runs.call(4..19, "committed")
      add_runs.call(20..24, "open")
      large, large_queries = reads.call
      expect(large).to include(count: 1, cutoff_passed: true, period: include(start_date: "2027-06-20"))
      expect(large_queries).to eq(small_queries)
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
      expect(sent.first[:html]).to include("before the time cutoff on")
      # /supervisor opens on Today; the email goes straight to the shifts waiting.
      expect(sent.first[:html]).to include(%(href="https://payroll.example.test/supervisor/shifts?status=needs_review"))
      expect(sent.first[:html]).not_to include("locks")
      expect(sent.first.to_s).not_to match(/\$|rate|wage|gross|hours/i)
      expect(Resend::Emails).to have_received(:send).with(anything, options: { idempotency_key: a_string_matching(/\Atk-cutoff-reminder-v1-#{delivery.id}-\h{16}\z/) })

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

    it "reminds once more four hours before, whatever the hour, and never two kinds at once" do
      # Moved to 11 AM on Dec 16: four hours before is 7 AM, earlier than the daily send hour.
      control!("change", at: guam.local(2026, 12, 16, 11, 0))
      travel_to(guam.local(2026, 12, 16, 6, 59)) { run! }
      expect(sent).to be_empty
      travel_to(guam.local(2026, 12, 16, 7, 0)) { 2.times { run! } }
      travel_to(guam.local(2026, 12, 16, 10, 30)) { run! }
      expect(sent.size).to eq(1)
      expect(scoped { TimekeepingCutoffReminderDelivery.sole }).to have_attributes(reminder_kind: "four_hour", days_before: 0, status: "sent")
      travel_to(guam.local(2026, 12, 16, 11, 0)) { run! }
      expect(sent.size).to eq(1)
    end

    it "sends only the four-hour reminder when the day-before one is due in the same window" do
      control!("change", at: guam.local(2026, 12, 16, 1, 0))
      travel_to(guam.local(2026, 12, 15, 22, 0)) { run! }
      expect(scoped { TimekeepingCutoffReminderDelivery.pluck(:reminder_kind, :days_before) }).to eq([ [ "four_hour", 0 ] ])
    end

    it "skips a day reminder still unsent when the four-hour one takes over, and sends one email" do
      control!("change", at: guam.local(2026, 12, 16, 1, 0))
      allow(StagingMailTransport).to receive(:available?).and_return(false)
      # Still retried while the four-hour window is ahead.
      travel_to(guam.local(2026, 12, 15, 20, 30)) { 2.times { run! } }
      expect(scoped { TimekeepingCutoffReminderDelivery.sole }).to have_attributes(reminder_kind: "day", status: "pending")

      allow(StagingMailTransport).to receive(:available?).and_call_original
      travel_to(guam.local(2026, 12, 15, 21, 0)) { 2.times { run! } }
      expect(scoped { TimekeepingCutoffReminderDelivery.order(:id).pluck(:reminder_kind, :status) }).to eq([ %w[day skipped], %w[four_hour sent] ])
      expect(sent.size).to eq(1)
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
      # Denied is settled as unpaid, so there is no overtime left to answer.
      expect(Timekeeping::CutoffPendingApprovals.needs_approval?(approved.new("denied", "pending", 0), nil)).to be(false)
      expect(Timekeeping::CutoffPendingApprovals.needs_approval?(approved.new("approved", "approved", 0), 1)).to be(true)
      expect(Timekeeping::CutoffPendingApprovals.needs_approval?(approved.new("needs_correction", "not_applicable", 0), nil)).to be(true)
      # A batch undo (p3.09) returns a shift to waiting with a "pending" decision.
      expect(Timekeeping::CutoffPendingApprovals.needs_approval?(approved.new("pending", "not_applicable", 0), nil)).to be(true)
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
      expect(Resend::Emails).to have_received(:send).with(anything, options: { idempotency_key: a_string_matching(/\Atk-cutoff-reminder-v1-#{delivery.id}-\h{16}\z/) }).twice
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

    it "skips a retry once the approver no longer reviews any group with shifts waiting" do
      allow(Resend::Emails).to receive(:send).and_raise(Net::ReadTimeout)
      run!
      expect(scoped { TimekeepingCutoffReminderDelivery.sole }).to have_attributes(status: "failed", attempts: 1)

      scoped do
        TimekeepingReviewGroupReviewer.where(user: supervisor).update_all(status: "revoked", revoked_at: Time.current, revoked_by_user_id: org_admin.id)
      end
      allow(Resend::Emails).to receive(:send) do |payload, **|
        sent << payload
        { "id" => "re_late" }
      end
      run!
      expect(scoped { TimekeepingCutoffReminderDelivery.sole }).to have_attributes(status: "skipped", attempts: 1, sent_at: nil)
      expect(sent).to be_empty
    end

    it "skips a retry when everything in the approver's groups was approved since the claim" do
      allow(Resend::Emails).to receive(:send).and_raise(Net::ReadTimeout)
      run!
      expect(scoped { TimekeepingCutoffReminderDelivery.sole }).to have_attributes(status: "failed", pending_shift_count: 1)

      approve!(scoped { TimekeepingShift.sole }, group)
      allow(Resend::Emails).to receive(:send) do |payload, **|
        sent << payload
        { "id" => "re_late" }
      end
      run!
      expect(scoped { TimekeepingCutoffReminderDelivery.sole }).to have_attributes(status: "skipped", attempts: 1, sent_at: nil)
      expect(sent).to be_empty
    end

    it "retries under the same idempotency key with the same email, even when the count has dropped since" do
      second = completed_shift!(other_employee, group)
      attempts = []
      allow(Resend::Emails).to receive(:send) do |payload, **options|
        attempts << [ payload, options ]
        raise Net::ReadTimeout if attempts.size == 1

        { "id" => "re_late" }
      end
      run!
      expect(scoped { TimekeepingCutoffReminderDelivery.sole }).to have_attributes(status: "failed", pending_shift_count: 2)

      # One of the two shifts is approved before the retry. The provider refuses a reused key with different
      # content, so the retry sends the first attempt's email unchanged.
      approve!(second, group)
      run!
      expect(scoped { TimekeepingCutoffReminderDelivery.sole }).to have_attributes(status: "sent", attempts: 2, pending_shift_count: 2)
      expect(attempts.size).to eq(2)
      expect(attempts.last).to eq(attempts.first)
      delivery_id = scoped { TimekeepingCutoffReminderDelivery.sole.id }
      keys = attempts.map { |_payload, options| options.dig(:options, :idempotency_key) }
      expect(keys.uniq.size).to eq(1)
      expect(keys.first).to match(/\Atk-cutoff-reminder-v1-#{delivery_id}-\h{16}\z/)
      expect(attempts.first.first[:subject]).to include("2 shifts waiting")
    end

    it "gives a retry a new idempotency key when the email changed, instead of reusing one the provider has seen" do
      attempts = []
      allow(Resend::Emails).to receive(:send) do |payload, **options|
        attempts << [ payload, options.dig(:options, :idempotency_key) ]
        raise Net::ReadTimeout if attempts.size == 1

        { "id" => "re_late" }
      end
      run!
      expect(scoped { TimekeepingCutoffReminderDelivery.sole }).to have_attributes(status: "failed", attempts: 1)

      # A rename between attempts changes the email's content.
      company.update_columns(name: "Renamed Cutoff Kitchen")
      run!
      expect(scoped { TimekeepingCutoffReminderDelivery.sole }).to have_attributes(status: "sent", attempts: 2)
      (first_payload, first_key), (second_payload, second_key) = attempts
      expect(first_payload[:subject]).to include("Cutoff Demo Kitchen")
      expect(second_payload[:subject]).to include("Renamed Cutoff Kitchen")
      expect(second_key).not_to eq(first_key)
      expect(second_key).to start_with("tk-cutoff-reminder-v1-#{scoped { TimekeepingCutoffReminderDelivery.sole.id }}-")
    end

    it "sends the count still waiting when no attempt has been made yet" do
      second = completed_shift!(other_employee, group)
      allow(StagingMailTransport).to receive(:available?).and_return(false)
      run!
      expect(scoped { TimekeepingCutoffReminderDelivery.sole }).to have_attributes(status: "pending", attempts: 0, pending_shift_count: 2)

      approve!(second, group)
      allow(StagingMailTransport).to receive(:available?).and_call_original
      run!
      expect(scoped { TimekeepingCutoffReminderDelivery.sole }).to have_attributes(status: "sent", attempts: 1, pending_shift_count: 1)
      expect(sent.sole[:subject]).to include("1 shift waiting")
    end

    it "does not email an approver who was removed while the waiting shifts were being evaluated" do
      allow(Resend::Emails).to receive(:send).and_raise(Net::ReadTimeout)
      run!
      expect(scoped { TimekeepingCutoffReminderDelivery.sole }).to have_attributes(status: "failed", attempts: 1)

      allow(Resend::Emails).to receive(:send) do |payload, **|
        sent << payload
        { "id" => "re_late" }
      end
      # The second evaluation in this run is the retry's recheck. The reviewer is revoked right after it.
      evaluations = 0
      allow(Timekeeping::CutoffPendingApprovals).to receive(:pending_shifts).and_wrap_original do |original, *args, **kwargs|
        result = original.call(*args, **kwargs)
        evaluations += 1
        if evaluations == 2
          scoped do
            TimekeepingReviewGroupReviewer.where(user: supervisor).update_all(status: "revoked", revoked_at: Time.current, revoked_by_user_id: org_admin.id)
          end
        end
        result
      end
      run!
      expect(evaluations).to eq(2)
      expect(scoped { TimekeepingCutoffReminderDelivery.sole }).to have_attributes(status: "skipped", sent_at: nil)
      expect(sent).to be_empty
    end

    it "reminds for a later period even while an earlier open period is the one on display, and retries it" do
      approve!(scoped { TimekeepingShift.sole }, group)
      later = scoped do
        create(:pay_period, company: company, start_date: Date.new(2026, 12, 16), end_date: Date.new(2026, 12, 31), pay_date: Date.new(2027, 1, 5))
          .tap { |period| period.update_columns(pay_date: Date.new(2026, 12, 20)) }
      end
      completed_shift!(employee, group, work_date: Date.new(2026, 12, 20))
      # The earlier period (nothing waiting in it) is still the one the notice shows.
      expect(active.pay_period.id).to eq(pay_period.id)

      allow(Resend::Emails).to receive(:send).and_raise(Net::ReadTimeout)
      run!
      expect(scoped { TimekeepingCutoffReminderDelivery.sole }).to have_attributes(
        pay_period_id: later.id, recipient_user_id: supervisor.id, status: "failed", pending_shift_count: 1
      )

      allow(Resend::Emails).to receive(:send) do |payload, **|
        sent << payload
        { "id" => "re_later" }
      end
      run!
      expect(scoped { TimekeepingCutoffReminderDelivery.sole }).to have_attributes(pay_period_id: later.id, status: "sent", attempts: 2)
      expect(sent.size).to eq(1)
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
      expect(Resend::Emails).to have_received(:send).with(anything, options: { idempotency_key: a_string_matching(/\Atk-cutoff-reminder-v1-#{delivery.id}-\h{16}\z/) }).twice
    end

    it "links a staff approver to the company's shift review" do
      staff_group = review_group_with(org_admin)
      completed_shift!(other_employee, staff_group)
      run!
      to_staff = sent.find { |payload| payload[:to] == [ org_admin.email ] }
      expect(to_staff[:html]).to include(%(href="https://payroll.example.test/companies/#{company.id}/timekeeping-review"))
      expect(to_staff[:html]).not_to include("/supervisor")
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
  describe "pending approvals match shift review" do
    let!(:group) { review_group_with(supervisor) }

    def pending_count = scoped { Timekeeping::CutoffPendingApprovals.pending_shifts(pay_period).size }

    def correct_work_date!(shift, to:)
      scoped do
        in_at = guam.local(to.year, to.month, to.day, 9).utc
        TimekeepingShiftCorrection.create!(
          company: company, clock_subject: shift.clock_subject, employee: shift.clock_subject.employee, shift: shift,
          module_switch: phone_activation, review_group: group, actor_user: supervisor, revision_number: 1,
          corrected_clocked_in_at: in_at, corrected_clocked_out_at: in_at + 8.hours,
          corrected_clock_in_work_date: to, corrected_clock_out_work_date: to,
          corrected_workweek_started_on: to.beginning_of_week(:sunday), timezone: "Pacific/Guam",
          corrected_paid_break_seconds: 0, corrected_unpaid_break_seconds: 0, corrected_worked_seconds: 28_800,
          reason: "Worked a different day", action_key: "cutoff-fix-#{shift.id}", request_fingerprint: "c" * 64, recorded_at: Time.current
        )
      end
    end

    it "keeps an approval current after the worker undid a clock-out and a break and then clocked out again" do
      shift = completed_shift!(employee, group)
      scoped do
        in_at = shift.clocked_in_at
        undone_at = in_at + 7.hours
        TimekeepingPunch.create!(
          company: company, clock_subject: shift.clock_subject, employee: employee, shift: shift, module_switch: phone_activation,
          actor_user: org_admin, punch_type: "clock_out", capture_channel: "manual_recovery", occurred_at: in_at + 7.hours,
          work_date: shift.clock_in_work_date, workweek_started_on: shift.workweek_started_on, timezone: "Pacific/Guam",
          client_action_key: "cutoff-undone-out", undone_at: undone_at + 1.minute, undone_action_key: "cutoff-undo-out"
        )
        TimekeepingBreak.create!(
          company: company, clock_subject: shift.clock_subject, employee: employee, shift: shift, module_switch: phone_activation,
          actor_user: org_admin, break_type: "paid_rest", capture_channel: "manual_recovery", status: "undone",
          started_at: in_at + 3.hours, ended_at: in_at + 3.hours, start_work_date: shift.clock_in_work_date,
          end_work_date: shift.clock_in_work_date, workweek_started_on: shift.workweek_started_on, timezone: "Pacific/Guam",
          duration_seconds: 0, paid: false, qualifying_unpaid_meal: false, start_action_key: "cutoff-undone-brk",
          undone_at: in_at + 3.hours + 1.minute, undone_action_key: "cutoff-undo-brk"
        )
        TimekeepingPunch.create!(
          company: company, clock_subject: shift.clock_subject, employee: employee, shift: shift, module_switch: phone_activation,
          actor_user: org_admin, punch_type: "clock_out", capture_channel: "manual_recovery", occurred_at: shift.clocked_out_at,
          work_date: shift.clock_in_work_date, workweek_started_on: shift.workweek_started_on, timezone: "Pacific/Guam",
          client_action_key: "cutoff-final-out"
        )
      end

      approve!(shift, group)
      expect(pending_count).to eq(0)
    end

    it "counts an approval again once a later shift pushes the workweek into overtime" do
      week = (7..11).map { |day| completed_shift!(employee, group, work_date: Date.new(2026, 12, day)) }
      week.each { |shift| approve!(shift, group) }
      expect(pending_count).to eq(0)

      # Saturday takes the week to 48 hours. Monday to Friday keep their decisions and corrections, but the
      # evidence those decisions covered changed, so shift review asks for them again and so does the cutoff.
      completed_shift!(employee, group, work_date: Date.new(2026, 12, 12))
      expect(pending_count).to eq(6)
      expect(scoped { Timekeeping::CutoffPendingApprovals.by_review_group(pay_period) }).to eq(group.id => 6)
      expect(scoped { Timekeeping::CutoffManagerView.payload(company: company, viewer: org_admin) }.dig(:cutoff, :pending_approval_count)).to eq(6)
    end

    it "reminds the approver about an approval that overtime made stale" do
      allow(Resend::Emails).to receive(:send) { { "id" => "re_1" } }
      week = (7..11).map { |day| completed_shift!(employee, group, work_date: Date.new(2026, 12, day)) }
      week.each { |shift| approve!(shift, group) }
      Timekeeping::CutoffApprovalReminders.call_due
      expect(scoped { TimekeepingCutoffReminderDelivery.count }).to eq(0)

      completed_shift!(employee, group, work_date: Date.new(2026, 12, 12))
      Timekeeping::CutoffApprovalReminders.call_due
      expect(scoped { TimekeepingCutoffReminderDelivery.sole }).to have_attributes(recipient_user_id: supervisor.id, pending_shift_count: 6)
    end

    it "reads the period by corrected work date, as shift review does" do
      moved_in = completed_shift!(employee, group, work_date: Date.new(2026, 11, 30))
      moved_out = completed_shift!(other_employee, group, work_date: Date.new(2026, 12, 10))
      expect(pending_count).to eq(1)

      correct_work_date!(moved_in, to: Date.new(2026, 12, 10))
      correct_work_date!(moved_out, to: Date.new(2026, 12, 20))
      expect(pending_count).to eq(1)
      expect(scoped { Timekeeping::CutoffPendingApprovals.pending_shifts(pay_period) }.map(&:employee_id)).to eq([ employee.id ])
    end
  end
  describe "judging the clock after the locks" do
    def error_code
      yield
      nil
    rescue Timekeeping::Cutoff::Error => e
      e.code
    end

    # The request waits for the cutoff row's lock; by the time it has it, ten minutes have gone by.
    def lock_wait!(to:)
      allow_any_instance_of(TimekeepingCutoff).to receive(:lock!).and_wrap_original do |original, *args|
        travel_to(to)
        original.call(*args)
      end
    end

    def control_without_clock(action, request_id: SecureRandom.uuid, at: nil)
      scoped do
        Timekeeping::CutoffControl.new(
          company: company, actor: org_admin, pay_period_id: pay_period.id, action: action, cutoff_at: at&.iso8601,
          reason: "Holiday schedule", request_id: request_id, expected_notice_version: 0
        ).call
      end
    end

    it "refuses lock now when the wait for the row lock took the cutoff inside the last 15 minutes" do
      travel_to(guam.local(2026, 12, 17, 16, 40))
      lock_wait!(to: guam.local(2026, 12, 17, 16, 50))

      expect(error_code { control_without_clock("lock_now") }).to eq("cutoff_unavailable")
      expect(scoped { TimekeepingCutoffEvent.count }).to eq(0)
    end

    it "judges a requested time against the clock after the wait, not before it" do
      travel_to(guam.local(2026, 12, 16, 9, 0))
      lock_wait!(to: guam.local(2026, 12, 16, 9, 10))

      # Twenty minutes ahead when it was sent, ten by the time it can be written.
      expect(error_code { control_without_clock("change", at: guam.local(2026, 12, 16, 9, 20)) }).to eq("cutoff_too_soon")
      expect(scoped { TimekeepingCutoffEvent.count }).to eq(0)
    end

    it "stamps lock now with the time of the write" do
      travel_to(guam.local(2026, 12, 16, 9, 0))
      lock_wait!(to: guam.local(2026, 12, 16, 9, 5))

      result = control_without_clock("lock_now")
      expect(result.event.cutoff_at).to eq(guam.local(2026, 12, 16, 9, 5))
    end

    it "still replays a successful request after its write window has closed" do
      request_id = SecureRandom.uuid
      first = control_without_clock("change", request_id: request_id, at: guam.local(2026, 12, 18, 12, 0))
      expect(first.replayed).to be(false)

      travel_to(guam.local(2026, 12, 18, 11, 55))
      again = control_without_clock("change", request_id: request_id, at: guam.local(2026, 12, 18, 12, 0))
      expect(again).to have_attributes(replayed: true)
      expect(again.event.id).to eq(first.event.id)
    end

    it "refuses a 4h acknowledgment that waited across the cutoff, instead of recording the stale stage" do
      travel_to(guam.local(2026, 12, 17, 16, 59))
      resolved = active
      expect(Timekeeping::Cutoff.stage(resolved, Time.current)).to eq("4h")

      across = ->(_company) { travel_to(guam.local(2026, 12, 17, 17, 1)) }
      expect do
        scoped do
          Timekeeping::Cutoff.acknowledge!(
            company: company, notice_id: resolved.notice_id, stage: "4h", surface: "kiosk", employee: employee, verify_actor: across
          )
        end
      end.to raise_error(Timekeeping::Cutoff::Error) { |error| expect(error.code).to eq("notice_changed") }
      expect(scoped { TimekeepingCutoffAcknowledgement.count }).to eq(0)
    end

    it "stamps an acknowledgment with the time it was written" do
      travel_to(guam.local(2026, 12, 17, 16, 59))
      resolved = active
      across = ->(_company) { travel_to(guam.local(2026, 12, 17, 17, 0) - 30.seconds) }
      scoped do
        Timekeeping::Cutoff.acknowledge!(
          company: company, notice_id: resolved.notice_id, stage: "4h", surface: "kiosk", employee: employee, verify_actor: across
        )
      end
      expect(scoped { TimekeepingCutoffAcknowledgement.sole.acknowledged_at }).to eq(guam.local(2026, 12, 17, 16, 59, 30))
    end
  end
end
