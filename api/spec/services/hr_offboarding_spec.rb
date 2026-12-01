# frozen_string_literal: true

require "rails_helper"

RSpec.describe HrOffboarding do
  include ActiveJob::TestHelper

  let(:company) { create(:company) }
  let(:actor) { create(:user, company: company) }
  let(:employee) { create(:employee, company: company, email: "example.worker@example.test") }
  let(:activation) { ModuleSwitch.turn_on!(company, "hr.checklists", actor: actor, expected_id: nil) }

  def terminate(on: PayrollBusinessClock.today)
    EmployeeStatusTransitionService.terminate!(employee: employee, actor: actor, attributes: { effective_date: on })
  end

  def seed(event, switch = activation)
    SeedHrTasksJob.perform_now(company.id, switch.id, "status_event", event.id)
  end

  def tasks(event)
    EmployeeHrTask.where(employee: employee, source_type: "status_event", source_id: event.id)
  end

  it "does not enqueue work or change the existing termination path while off" do
    assert_no_enqueued_jobs(only: SeedHrTasksJob) { terminate }
    expect(employee.reload.status).to eq("terminated")
    expect(EmployeeHrTask.where(employee: employee)).to be_empty
  end

  it "records completed app retirement and reminder cleanup and only applicable optional tasks" do
    activation
    portal = create(:user, :with_client_assignment, company: company, role: "client", email: employee.email)
    app_user = create(:user, company: company, role: "portal_employee")
    active = EmployeeAccountLink.create!(employee: employee, company: company, user: app_user, status: "active")
    property = CompanyHrTaskOption.create!(company: company, task_key: "property_return", items: [ "Example badge", "Demo laptop" ])
    CompanyHrTaskOption.create!(company: company, task_key: "support_order_notice", owner_party: "cornerstone")
    deduction_type = DeductionType.create!(company: company, name: "Example order", category: "post_tax", sub_category: "child_support", active: true)
    EmployeeDeduction.create!(employee: employee, deduction_type: deduction_type, amount: 10, active: true)

    event = nil
    assert_enqueued_jobs 1, only: SeedHrTasksJob do
      event = terminate
    end
    assert_enqueued_with(job: SeedHrTasksJob, args: [ company.id, activation.id, "status_event", event.id ])
    seed(event)
    by_key = tasks(event).index_by(&:task_key)

    expect(by_key.keys).to contain_exactly("employee_app_access", "credential_cleanup", "client_portal_access",
      "property_return", "support_order_notice", "personal_contact_on_file")
    expect(by_key.fetch("employee_app_access").status).to eq("done")
    expect(by_key.fetch("credential_cleanup").status).to eq("done")
    expect(by_key.fetch("support_order_notice").owner_party).to eq("cornerstone")
    property_task = by_key.fetch("property_return")
    expect(property_task.instructions.lines.map(&:strip)).to eq([ "• Example badge", "• Demo laptop" ])
    expect(property_task.lock_version).to eq(0)
    expect(by_key.values.map(&:module_switch_id).uniq).to eq([ activation.id ])
    expect(active.reload).to be_former
    expect(portal.reload).to be_active
    expect(described_class.credential_reminders_allowed?(employee.reload)).to be(false)

    HrTaskWriter.complete!(task: property_task, actor: actor, note: "Property returned")
    property.update!(items: [ "Changed fixture" ])
    expect { seed(event) }.not_to change(EmployeeHrTaskEvent, :count)
    expect(property_task.reload).to have_attributes(instructions: "• Example badge\n• Demo laptop", status: "done", lock_version: 1)
  end

  it "records completed app access after termination revokes an unused invite" do
    activation
    invite = EmployeeAccountLink.create!(employee: employee, company: company, status: "invited", invite_expires_at: 1.day.from_now)
    event = terminate
    seed(event)

    expect(invite.reload).to be_revoked
    expect(tasks(event).find_by!(task_key: "employee_app_access").status).to eq("done")
  end

  %w[active invited].each do |status|
    it "leaves app access open while a pre-termination #{status} link still needs retirement" do
      activation
      user = create(:user, company: company, role: "portal_employee") if status == "active"
      EmployeeAccountLink.create!(company: company, employee: employee, user: user, status: status, created_at: 1.hour.ago)

      # Exercise replay of a recorded termination whose link retirement has not run.
      event = EmployeeStatusEvent.create!(employee: employee, company: company, actor: actor,
        event_type: "terminated", previous_status: "active", resulting_status: "terminated",
        effective_date: PayrollBusinessClock.today, source: "operator")
      seed(event)

      expect(tasks(event).find_by!(task_key: "employee_app_access")).to be_open
    end
  end

  it "omits inactive deductions and unspecified property, and creates a new set on a second separation" do
    activation
    deduction_type = DeductionType.create!(company: company, name: "Inactive example order",
      category: "post_tax", sub_category: "garnishment", active: true)
    EmployeeDeduction.create!(employee: employee, deduction_type: deduction_type, amount: 10, active: false)
    first = terminate(on: PayrollBusinessClock.today - 2)
    seed(first)
    rehire = EmployeeStatusTransitionService.reactivate!(employee: employee, actor: actor,
      attributes: { effective_date: PayrollBusinessClock.today - 1 })
    seed(rehire)
    second = terminate
    seed(second)

    [ first, second ].each do |event|
      expect(tasks(event).pluck(:task_key)).to contain_exactly("employee_app_access", "credential_cleanup", "personal_contact_on_file")
    end
    expect(tasks(rehire).pluck(:task_key)).to eq([ "onboarding_paperwork" ])
  end
end
