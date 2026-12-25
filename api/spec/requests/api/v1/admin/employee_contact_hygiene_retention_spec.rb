# frozen_string_literal: true

require "rails_helper"

# docs/certified-payroll/BUILD_PLAN.md CP-1.8a PR B: staff's bulk clear of a
# shared placeholder email leaves the email of a worker on certified payroll
# that must still be kept (29 CFR 5.5(a)(3)) and clears the others.
# Synthetic data only.
RSpec.describe "Admin Employee Contact Hygiene with retained certified payroll", type: :request do
  let(:setup) { certified_setup! }
  let(:company) { setup.fetch(:company) }
  let(:admin) { setup.fetch(:admin) }
  let(:j2) { j2_setup!(company, admin) }
  let(:worker) { joaquin!(company) }
  let(:run) { weekly_run!(company) }
  let(:project) { j2.fetch(:project) }
  let(:shared) { "front.desk@example.test" }
  let(:path) { "/api/v1/admin/employee_contact_hygiene/clear_shared_emails" }

  before do
    open_certified_switch!(company, admin)
    # A committed certified paycheck for the worker on the J2 project, and its weekly report.
    certified_entries!(run, worker, admin, [ [ "2026-06-08", 8, project, j2.fetch(:carpenter) ] ])
    certified_calculate!(run, worker)
    certified_approve!(run, admin)
    run.update_columns(status: "committed", committed_at: Time.current)
    raw_certified_report!(company: company, project: project, actor: admin, week: run.start_date, pay_period: run)

    worker.update_columns(email: shared)
    EmployeePlaceholderEmail.create!(organization: company.organization, email: shared, marked_by: admin)
    allow_any_instance_of(ApplicationController).to receive(:current_user).and_return(admin)
    # Certified payroll runs only on demo companies today, and clearing shared
    # emails only on live clients, so the request treats this company as live:
    # the case this guard is for once certified payroll goes live.
    allow_any_instance_of(Company).to receive(:contained?).and_return(false)
  end

  def clear!
    post path, headers: { "X-Company-Id" => company.id.to_s }, params: { company_id: company.id, email: shared }
  end

  it "clears the other employees, keeps the retained worker's email, and says why" do
    other = create(:employee, company: company, email: shared)

    clear!

    expect(response).to have_http_status(:ok), response.body
    expect(response.parsed_body["data"]).to include("cleared_count" => 1, "retained_employee_ids" => [ worker.id ])
    expect(response.parsed_body["message"]).to eq(
      "Cleared #{shared} from 1 employee record at #{company.name}. 1 employee on certified payroll that must be kept " \
      "(29 CFR 5.5(a)(3)) kept #{shared}; change their email to a real address instead of clearing it."
    )
    expect([ worker.reload.email, other.reload.email ]).to eq([ shared, nil ])
  end

  it "changes nothing and audits nothing on a retry when only the retained worker still has the email" do
    other = create(:employee, company: company, email: shared)
    clear!
    expect(other.reload.email).to be_nil

    expect { clear! }.not_to change(AuditLog, :count)

    expect(response).to have_http_status(:ok), response.body
    expect(response.parsed_body["data"]).to include("cleared_count" => 0, "retained_employee_ids" => [ worker.id ])
    expect(response.parsed_body["message"]).to eq(
      "No employee records at #{company.name} were changed. 1 employee on certified payroll that must be kept " \
      "(29 CFR 5.5(a)(3)) kept #{shared}; change their email to a real address instead of clearing it."
    )
    expect(worker.reload.email).to eq(shared)
  end
end
