# frozen_string_literal: true

require "rails_helper"

RSpec.describe "HR compliance isolation", :rls do
  include EnforcedRlsHelpers

  let(:connection) { ApplicationRecord.connection }

  def fixture
    company = create(:company)
    actor = create(:user, company: company)
    ModuleSwitch.turn_on!(company, "hr.checklists", actor: actor, expected_id: nil)
    i9 = ModuleSwitch.turn_on!(company, "hr.i9_dates", actor: actor, expected_id: nil)
    csed = ModuleSwitch.turn_on!(company, "hr.new_hire_report", actor: actor, expected_id: nil, checks: { "submitter" => "Client" })
    employee = create(:employee, company: company)
    span = HrEmploymentSpan.new(employee)
    PaperI9Tracking.seed(span, i9)
    task = NewHireReportTracking.seed(span, csed)
    NewHireReportTracking.submit!(task, {
      first_work_day: "2025-12-01", first_compensated_on: "2025-12-01", channel: "electronic",
      submitted_on: "2025-12-02", reference: "Example receipt", submitted_by_name: "Example Sender"
    }, actor, staff: true)
    [ company, task ]
  end

  it "isolates all three tables as the runtime role and rejects cross-tenant foreign keys" do
    allow(RlsContextGuard).to receive(:mode).and_return("raise")
    company, other_task = TenantScope.as_system(reason: "Create synthetic compliance isolation fixtures") do
      own, = fixture
      _, task = fixture
      [ own, task ]
    end
    enforce_as_runtime_role!

    TenantScope.with_company(company.id) do
      models = [ EmployeeI9Record, NewHireReportSubmission, NewHireReportSubmissionItem ]
      models.each do |model|
        expect(model.pluck(:company_id)).to eq([ company.id ])
        expect(model.where.not(company_id: company.id).update_all(updated_at: Time.current)).to eq(0)
      end
      expect do
        ApplicationRecord.transaction(requires_new: true) do
          NewHireReportSubmissionItem.insert_all!([ { company_id: company.id, employee_hr_task_id: other_task.id,
            first_work_day: Date.new(2025, 1, 1), first_compensated_on: Date.new(2025, 1, 1) } ])
        end
      end.to raise_error(ActiveRecord::InvalidForeignKey, /fk_csed_item_task/)
    end

    expect { EmployeeI9Record.count }.to raise_error(TenantScope::MissingContextError)
  end
end
