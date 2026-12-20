# frozen_string_literal: true

require "rails_helper"

RSpec.describe HrTaskSources do
  include ActiveSupport::Testing::TimeHelpers
  include ActiveJob::TestHelper

  let(:company) { create(:company) }
  let(:actor) { create(:user, company: company) }
  let(:key) { "hr.checklists" }

  def activate(previous_id = nil, **options)
    ModuleSwitch.turn_on!(company, key, actor: actor, expected_id: previous_id, **options)
  end

  def close(switch)
    ModuleSwitch.turn_off!(company, key, actor: actor, expected_id: switch.id, reason: "Pause")
  end

  def run_seed(switch, source, type = "employee_created")
    SeedHrTasksJob.perform_now(company.id, switch.id, type, source.id)
  end

  it "queues a new hire after commit and leaves the original done row on repeated delivery" do
    switch = activate
    worker = nil
    assert_enqueued_jobs 1, only: SeedHrTasksJob do
      worker = create(:employee, company: company)
    end
    assert_enqueued_with(job: SeedHrTasksJob, args: [ company.id, switch.id, "employee_created", worker.id ])
    run_seed(switch, worker)
    task = EmployeeHrTask.find_by!(employee: worker)
    HrTaskWriter.complete!(task: task, actor: actor, note: "Fixture reviewed")
    expect { run_seed(switch, worker) }.not_to change(EmployeeHrTaskEvent, :count)
    expect(task.reload).to have_attributes(status: "done", module_switch_id: switch.id)
    expect(EmployeeDocumentRequirement.where(employee: worker)).to be_empty
  end

  it "counts a contractor added for a W-9 request from Engage, not from the day the row was made" do
    travel_to(Time.utc(2026, 11, 30, 1)) do
      attrs = { company: company, employment_type: "contractor", contractor_type: "individual" }
      early = create(:employee, **attrs)
      travel 1.minute
      a = activate
      travel 1.minute
      early.update_columns(w9_engaged_at: Time.current)
      gap = create(:employee, **attrs)
      expect(described_class.in_window?(early.reload, a)).to be(true)
      travel 1.minute
      close(a)
      travel 1.minute
      gap.update_columns(w9_engaged_at: Time.current)

      expect(described_class.in_window?(gap.reload, a.reload)).to be(false)
      expect(described_class.missed_while_on(company.id)).to eq(1)
      travel 1.minute
      b = activate(a.id)
      expect(described_class.missing_sources(company.id, described_class.cutoff(b)..Time.current)["employee_created"]).to be_empty
      travel 1.minute
      gap.update_columns(w9_engaged_at: Time.current)
      travel 1.minute
      RepairHrTasksJob.perform_now
      expect(EmployeeHrTask.where(company: company).pluck(:employee_id)).to eq([ gap.id ])
      expect { RepairHrTasksJob.perform_now }.not_to change(EmployeeHrTask, :count)
      expect(described_class.preview(company.id, PayrollBusinessClock.today)).to eq(employees: 1, sources: 1)
    end
  end

  it "recovers only the current activation and never seeds a hire from the off gap by default" do
    travel_to(Time.utc(2026, 11, 30, 1)) do
      before = create(:employee, company: company, created_at: 1.minute.ago)
      a = activate
      travel 1.minute
      seeded = create(:employee, company: company)
      unseeded = create(:employee, company: company)
      run_seed(a, seeded)
      travel 1.minute
      close(a)
      travel 1.minute
      gap = create(:employee, company: company)
      travel 1.minute
      b = activate(a.id)
      travel 1.minute
      current = create(:employee, company: company)

      expect(described_class.missed_while_on(company.id)).to eq(1)
      expect { run_seed(a, unseeded) }.not_to change(EmployeeHrTask, :count)
      travel 1.minute
      RepairHrTasksJob.perform_now
      expect(EmployeeHrTask.where(company: company).pluck(:employee_id, :module_switch_id))
        .to contain_exactly([ seeded.id, a.id ], [ current.id, b.id ])

      close(b)
      travel 1.minute
      c = activate(b.id, catch_up_from: PayrollBusinessClock.today)
      expect { RepairHrTasksJob.perform_now(company.id, b.id) }.not_to change(EmployeeHrTask, :count)
      RepairHrTasksJob.perform_now(company.id, c.id)
      expect(EmployeeHrTask.where(module_switch_id: c.id).pluck(:employee_id)).to contain_exactly(before.id, unseeded.id, gap.id)
      expect(described_class.missed_while_on(company.id)).to eq(0)
    end
  end

  it "seeds rehire once, skips return from inactive, and separates colliding source IDs" do
    switch = activate
    worker = create(:employee, company: company)
    attributes = { employee: worker, company: company, actor: actor, event_type: "reactivated",
                   resulting_status: "active", effective_date: PayrollBusinessClock.today, source: "operator" }
    inactive = EmployeeStatusEvent.create!(**attributes, previous_status: "inactive", id: worker.id + 10)
    rehire = EmployeeStatusEvent.create!(**attributes, previous_status: "terminated", id: worker.id)
    run_seed(switch, worker)
    run_seed(switch, inactive, "status_event")
    2.times { run_seed(switch, rehire, "status_event") }
    expect(EmployeeHrTask.where(employee: worker).pluck(:source_type, :source_id))
      .to contain_exactly([ "employee_created", worker.id ], [ "status_event", worker.id ])
  end

  it "pins family jobs and repairs only the active family window unless staff opt into catch-up" do
    travel_to(Time.utc(2026, 11, 30, 1)) do
      parent = activate
      key = "hr.i9_dates"
      first = ModuleSwitch.turn_on!(company, key, actor: actor, expected_id: nil)
      travel 1.minute
      old = create(:employee, company: company)
      assert_enqueued_with(job: SeedHrTasksJob, args: [ company.id, parent.id, "employee_created", old.id, { key => first.id } ])
      travel 1.minute
      ModuleSwitch.turn_off!(company, key, actor: actor, expected_id: first.id, reason: "Pause")
      travel 1.minute
      gap = create(:employee, company: company)
      travel 1.minute
      second = ModuleSwitch.turn_on!(company, key, actor: actor, expected_id: first.id)
      current = create(:employee, company: company)
      SeedHrTasksJob.perform_now(company.id, parent.id, "employee_created", old.id, { key => first.id })
      RepairHrTasksJob.perform_now
      expect(EmployeeI9Record.where(company: company).pluck(:employee_id)).to eq([ current.id ])
      expect(described_class.missed_while_on(company.id, key: key)).to eq(1)

      travel 1.minute
      ModuleSwitch.turn_off!(company, key, actor: actor, expected_id: second.id, reason: "Pause")
      date = PayrollBusinessClock.today
      expect(described_class.preview(company.id, date, key: key)).to eq(employees: 2, sources: 2)
      third = ModuleSwitch.turn_on!(company, key, actor: actor, expected_id: second.id, catch_up_from: date.to_s)
      assert_enqueued_with(job: RepairHrTasksJob, args: [ company.id, third.id ])
      RepairHrTasksJob.perform_now(company.id, third.id)
      expect(EmployeeI9Record.where(company: company).pluck(:employee_id)).to match_array([ old.id, gap.id, current.id ])
      expect(EmployeeHrTask.where(employee: [ old, gap ], task_key: "i9_section_2").pluck(:module_switch_id)).to eq([ third.id, third.id ])
    end
  end

  it "repairs hire and rehire compliance work without repairing termination or inactive events" do
    activate
    i9 = ModuleSwitch.turn_on!(company, "hr.i9_dates", actor: actor, expected_id: nil)
    csed = ModuleSwitch.turn_on!(company, "hr.new_hire_report", actor: actor, expected_id: nil, checks: { "submitter" => "Client" })
    today = PayrollBusinessClock.today
    worker = create(:employee, company: company, hire_date: today - 10.days)
    attributes = { company: company, employee: worker, source: "operator" }
    EmployeeStatusEvent.create!(**attributes, event_type: "deactivated", previous_status: "active",
      resulting_status: "inactive", effective_date: today - 4.days)
    EmployeeStatusEvent.create!(**attributes, event_type: "reactivated", previous_status: "inactive",
      resulting_status: "active", effective_date: today - 3.days)
    EmployeeStatusEvent.create!(**attributes, event_type: "terminated", previous_status: "active",
      resulting_status: "terminated", effective_date: today - 2.days)
    rehire = EmployeeStatusEvent.create!(**attributes, event_type: "reactivated", previous_status: "terminated",
      resulting_status: "active", effective_date: today - 1.day)

    [ i9, csed ].each do |activation|
      expect(HrComplianceTasks.missing_sources(company.id, activation.key).fetch("status_event")).to contain_exactly(rehire)
    end

    RepairHrTasksJob.perform_now
    expect(EmployeeI9Record.where(employee: worker).pluck(:employment_event_id)).to contain_exactly(nil, rehire.id)
    expect(EmployeeHrTask.where(employee: worker, source_type: "status_event", task_key: HrComplianceTasks::TASK_KEYS)
      .pluck(:source_id, :task_key)).to contain_exactly(
        [ rehire.id, "i9_section_1" ], [ rehire.id, "i9_section_2" ], [ rehire.id, "csed_new_hire_report" ]
      )
  end

  it "skips enqueueing and scanning practice copies that carry a copied switch" do
    practice = create(:company, organization: company.organization, payroll_environment: "migration_rehearsal",
      test_workspace_purpose: "sandbox", migration_source_company: company, migration_rehearsal_status: "ready")
    switch = CompanyModuleSwitch.create!(company: practice, key: key, turned_on_at: Time.current, turned_on_by: actor)
    assert_no_enqueued_jobs(only: SeedHrTasksJob) { create(:employee, company: practice) }

    expect(HrTaskSources).not_to receive(:missing_sources).with(practice.id, anything)
    RepairHrTasksJob.perform_now
    RepairHrTasksJob.perform_now(practice.id, switch.id)
  end

  it "includes sources stamped exactly at the preview and repair cutoff" do
    freeze_time do
      activate
      employee = create(:employee, company: company)
      expect(described_class.preview(company.id, PayrollBusinessClock.today)).to eq(employees: 1, sources: 1)
      RepairHrTasksJob.perform_now
      expect(EmployeeHrTask.where(employee: employee)).to exist
    end
  end

  it "does not fail a legitimate hire if its job cannot enqueue" do
    activate
    allow(SeedHrTasksJob).to receive(:perform_later).and_raise(ActiveJob::EnqueueError)
    expect(create(:employee, company: company)).to be_persisted
  end

  it "pins policy task seeding to the hr.policies activation and source cutoff across same-Guam-day on/off/on, delayed jobs, and repair" do
    # Use a fixed Guam morning so all events occur on the same Guam calendar day.
    guam_morning = Time.use_zone(PayrollBusinessClock::TIME_ZONE) { Time.zone.local(2026, 11, 30, 9, 0) }
    travel_to(guam_morning) do
      checklists = activate
      p1 = ModuleSwitch.turn_on!(company, "hr.policies", actor: actor, expected_id: nil)
      _policy, version = CompanyPolicies::Manager.create_with_initial_version!(
        company: company,
        actor: actor,
        policy_attrs: { title: "Workplace Standards" },
        version_attrs: { version_label: "v1", effective_on: Date.new(2026, 11, 1), summary: "Rules", master_copy_location: "Binder" }
      )

      travel 1.minute
      # Hire while P1 is ON -> SeedHrTasksJob captures P1 (delayed; do not run yet).
      p1_hire = create(:employee, company: company)
      assert_enqueued_with(job: SeedHrTasksJob, args: [ company.id, checklists.id, "employee_created", p1_hire.id, p1.id ])

      travel 1.minute
      ModuleSwitch.turn_off!(company, "hr.policies", actor: actor, expected_id: p1.id, reason: "Pause policies")

      travel 1.minute
      # Off-gap hire while hr.checklists is ON and hr.policies is OFF -> SeedHrTasksJob has NO policies_switch_id.
      off_gap_hire = create(:employee, company: company)
      assert_enqueued_with(job: SeedHrTasksJob, args: [ company.id, checklists.id, "employee_created", off_gap_hire.id ])

      travel 1.minute
      # Re-enable hr.policies on the SAME Guam day (new activation P2, no catch_up_from).
      p2 = ModuleSwitch.turn_on!(company, "hr.policies", actor: actor, expected_id: p1.id)

      # Run both delayed jobs now that P2 is active.
      perform_enqueued_jobs(only: SeedHrTasksJob)

      # Neither the delayed P1 hire nor the off-gap hire receives policy_ack under P2!
      expect(EmployeeHrTask.where(company: company, employee: p1_hire, task_key: "policy_ack")).to be_empty
      expect(EmployeeHrTask.where(company: company, employee: off_gap_hire, task_key: "policy_ack")).to be_empty
      expect(EmployeeHrTask.where(company: company, employee: off_gap_hire, task_key: "onboarding_paperwork")).to exist

      # Repair also respects P2's cutoff even on the same Guam day (including an off-gap hire that had no anchor yet).
      travel 1.minute
      second_off_gap = create(:employee, company: company, created_at: p2.turned_on_at - 30.seconds)
      RepairHrTasksJob.perform_now
      expect(EmployeeHrTask.where(company: company, employee: second_off_gap, task_key: "onboarding_paperwork")).to exist
      expect(EmployeeHrTask.where(company: company, employee: second_off_gap, task_key: "policy_ack")).to be_empty

      # A new hire AFTER P2 turned on DOES receive policy_ack pinned to P2.
      travel 1.minute
      p2_hire = nil
      perform_enqueued_jobs(only: SeedHrTasksJob) do
        p2_hire = create(:employee, company: company)
      end
      p2_task = EmployeeHrTask.find_by!(company: company, employee: p2_hire, task_key: "policy_ack", source_id: version.id)
      expect(p2_task.module_switch_id).to eq(p2.id)
    end
  end
end
