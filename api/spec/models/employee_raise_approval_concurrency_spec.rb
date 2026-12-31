# frozen_string_literal: true

require "rails_helper"
require "timeout"

RSpec.describe EmployeeChangeRequest, :postgres_concurrency do
  self.use_transactional_tests = false

  it "applies a waiting raise to each job once when two staff approvals race" do
    company = create(:company)
    organization = company.organization
    staff = create(:user, company: company, organization: organization, role: "admin")
    client = create(:user, company: company, organization: organization, role: "client")
    department = create(:department, company: company)
    employee = create(:employee, :hourly, company: company, department: department, pay_rate: 15)
    main = employee.employee_wage_rates.create!(label: "Hourly rate", rate: 15, is_primary: true)
    employee.employee_wage_rates.create!(label: "Joint", rate: 15)
    today = PayrollBusinessClock.today
    request = create(:employee_change_request, company: company, employee: employee, requested_by: client,
      requested_effective_on: today, original_values: { pay_rate: 15, wage_rates: [ { id: main.id, rate: 15, is_primary: true } ] },
      proposed_changes: { pay_rate: 18, wage_rates: [ { id: main.id, rate: 18 } ] })
    plan = EmployeeChangeRequestApprovalCheck.new(request).raise_plan
    waiting = Queue.new
    start = Queue.new
    approvals = Array.new(2) do
      Thread.new do
        ApplicationRecord.with_connection do
          contender = EmployeeChangeRequest.find(request.id)
          waiting << true
          start.pop
          contender.apply!(actor: staff, seen_warnings: [], raise_plan_revision: plan.revision)
          :approved
        rescue ActiveRecord::RecordInvalid => error
          error.record.errors.full_messages.join(", ")
        end
      end
    end
    outcomes = Timeout.timeout(10) do
      2.times { waiting.pop }
      2.times { start << true }
      approvals.map(&:value)
    end

    expect(outcomes).to contain_exactly(:approved, a_string_including("must be pending"))
    expect(request.reload).to be_approved
    expect(employee.employee_wage_rate_versions.where(source: "client_approved").pluck(:rate)).to eq([ 18, 18 ])
    expect(employee.employee_compensation_changes.where(source: "client_approved").count).to eq(1)
  ensure
    approvals&.each { |thread| thread.kill if thread.alive? }
    approvals&.each(&:join)
    if company
      PortalNotificationDelivery.where(company_id: company.id).delete_all
      PortalNotificationRecipient.where(company_id: company.id).delete_all
      PortalNotificationEvent.where(company_id: company.id).delete_all
      EmployeeChangeRequest.where(company_id: company.id).delete_all
      with_audit_log_owner_escape_hatch { AuditLog.where(company_id: company.id).delete_all }
      if employee
        EmployeeCompensationChangeService.purge_compensation_setup!([ employee.id ])
        EmployeeW4Election.where(employee_id: employee.id).delete_all
        employee.reload.destroy!
      end
      company.destroy!
      FinanceBook.where(organization_id: organization.id).delete_all
      Organization.where(id: organization.id).delete_all
    end
  end
end
