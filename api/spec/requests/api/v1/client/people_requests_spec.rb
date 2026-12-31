# frozen_string_literal: true

require "rails_helper"

# Piece 2b: in approval-first mode a client manager asks for a raise, says
# someone left, or asks to bring someone back; staff approve it through the
# compensation or status service. Fictional people only.
RSpec.describe "Client people requests (raise, someone left, bring back)", type: :request do
  include ActiveSupport::Testing::TimeHelpers
  include EmployeeLifecyclePr4Helpers

  TODAY = Date.new(2026, 12, 28)
  DATES = { past: Date.new(2026, 12, 18), today: TODAY, future: Date.new(2027, 1, 5) }.freeze
  PAYROLL_STATES = %w[none draft calculated approved finished].freeze
  KINDS = %w[raise termination rehire].freeze

  around { |example| travel_to(Time.zone.parse("2026-12-28 12:00:00 +10:00")) { example.run } }

  let!(:organization) { create(:organization, name: "Tasa Practice") }
  let!(:company) { create(:company, organization: organization, name: "Coral Lantern Kitchen") }
  let!(:other_company) { create(:company, organization: organization, name: "Reef Lantern Cafe") }
  let!(:department) { create(:department, company: company, name: "Kitchen") }
  let!(:manager) { client_user("Emma Harbor", "emma.harbor@example.test") }
  let!(:second_manager) { client_user("Sam Reyes", "sam.reyes@example.test") }
  let!(:viewer) { client_user("Vic Viewer", "vic.viewer@example.test", access: "viewer") }
  let!(:other_manager) { client_user("Olive Other", "olive.other@example.test", in_company: other_company) }
  let!(:staff) do
    create(:user, company: company, organization: organization, role: "manager", name: "Pat Staff", email: "pat.staff@example.test")
      .tap { |user| CompanyAssignment.create!(user: user, company: company) }
  end
  let!(:employee) do
    create(:employee, :hourly, company: company, department: department, first_name: "Mia", last_name: "Cruz",
      pay_rate: 15, hire_date: Date.new(2026, 1, 5))
  end

  before do
    @acting_user = manager
    @acting_company = company
    allow_any_instance_of(ApplicationController).to receive(:auth_disabled?).and_return(true)
    allow_any_instance_of(Api::V1::Client::BaseController).to receive(:current_user) { @acting_user }
    allow_any_instance_of(Api::V1::Client::BaseController).to receive(:current_user_id) { @acting_user.id }
    allow_any_instance_of(Api::V1::Client::BaseController).to receive(:current_company_id) { @acting_company.id }
    allow_any_instance_of(Api::V1::Client::BaseController).to receive(:current_company) { @acting_company }
    allow_any_instance_of(Api::V1::Admin::BaseController).to receive(:current_user) { staff }
    allow_any_instance_of(Api::V1::Admin::BaseController).to receive(:current_user_id) { staff.id }
    allow_any_instance_of(Api::V1::Admin::BaseController).to receive(:current_company_id) { company.id }
    allow_any_instance_of(Api::V1::Admin::BaseController).to receive(:current_company) { company }
  end

  def client_user(name, email, access: "manager", in_company: company)
    create(:user, company: in_company, organization: organization, role: "client", client_access_level: access,
      name: name, email: email).tap { |user| CompanyAssignment.create!(user: user, company: in_company) }
  end

  def ask!(kind, date: TODAY, as: manager, target: employee, **extra)
    @acting_user = as
    body = { employee_id: target.id, kind: kind, requested_effective_on: date.iso8601 }
    body[:pay_rate] = "18.00" if kind == "raise"
    post "/api/v1/client/employee_change_requests", params: body.merge(extra), as: :json
  end

  # As the review page does: read the warnings for the date being approved,
  # then approve having seen them. Pass seen_warnings: to send others.
  def approve!(request_id, seen_warnings: :shown, **params)
    if seen_warnings == :shown
      get "/api/v1/admin/employee_change_requests/#{request_id}", params: params.slice(:effective_on)
      review = response.parsed_body["data"] if response.parsed_body.is_a?(Hash)
      seen_warnings = Array(review&.fetch("approval_warnings", nil)).pluck("key")
      params[:raise_plan_revision] ||= review&.dig("raise_plan", "revision")
    end
    patch "/api/v1/admin/employee_change_requests/#{request_id}/approve", params: params.merge(seen_warnings: seen_warnings), as: :json
  end

  def leave!(worker, on:)
    EmployeeStatusTransitionService.terminate!(employee: worker, actor: staff,
      attributes: { effective_date: on, reason_category: "voluntary" })
    worker.reload
  end

  def payroll!(state, with_item: true)
    return if state == "none"

    status = state == "finished" ? "committed" : state
    period = create(:pay_period, company: company, start_date: Date.new(2026, 12, 15), end_date: TODAY,
      pay_date: Date.new(2027, 1, 2), status: status, committed_at: (Time.current if status == "committed"))
    create(:payroll_item, company: company, pay_period: period, employee: employee, pay_rate: 15) if with_item
    period
  end

  def waiting_address_request!
    worker_login = create(:user, company: company, role: "portal_employee", email: "mia.cruz@example.test")
    link = EmployeeAccountLink.create!(user: worker_login, company: company, employee: employee, status: "active")
    create(:employee_change_request, company: company, employee: employee, requested_by: worker_login,
      requested_by_link: link, proposed_changes: { address_line1: "200 Reef Rd" },
      original_values: { address_line1: employee.address_line1 })
  end

  def inbox_row(request_id)
    ClientInboxQuery.new(user: staff, params: { kind: "employee_change" }).page.fetch(:data)
      .map(&:with_indifferent_access).find { |row| row[:id] == request_id }
  end

  def pay_on(date)
    worker = Employee.find(employee.id)
    worker.default_payroll_rate_on(date).to_d
  end

  describe "who can ask (kind x role x company mode x own record x waiting request)" do
    KINDS.each do |kind|
      context "for #{kind}" do
        before { leave!(employee, on: Date.new(2026, 12, 1)) if kind == "rehire" }

        it "lets a manager of an approval-first company ask, and says who has it next" do
          ask!(kind)
          expect(response).to have_http_status(:created), response.body
          request = EmployeeChangeRequest.find(response.parsed_body.dig("data", "id"))
          expect(request).to have_attributes(status: "pending", requested_by_id: manager.id, requested_effective_on: TODAY,
            request_kind: kind == "raise" ? "update" : kind)
          expect(response.parsed_body.fetch("message")).to include("Tasa Practice now has", "nothing else you need to do")
          expect(AuditLog.where(action: "employee_change_requests#create", record_id: request.id)).to exist
        end

        {
          viewer: [ :forbidden, "client_view_only" ],
          other_company_manager: [ :not_found, nil ],
          worker_login: [ :forbidden, nil ]
        }.each do |role, (status, code)|
          it "refuses #{role} (#{status})" do
            actor = case role
            when :viewer then viewer
            when :other_company_manager then other_manager
            else create(:user, company: company, role: "portal_employee", email: "worker.#{kind}@example.test")
            end
            @acting_company = other_company if role == :other_company_manager
            expect { ask!(kind, as: actor) }.not_to change(EmployeeChangeRequest, :count)
            expect(response).to have_http_status(status), response.body
            expect(response.parsed_body["code"]).to eq(code) if code
          end
        end

        it "refuses a client-managed company, which keeps its own buttons" do
          unlock_lifecycle_mode!
          create_client_managed_profile!(company)
          expect { ask!(kind) }.not_to change(EmployeeChangeRequest, :count)
          expect(response).to have_http_status(:conflict)
          expect(response.parsed_body).to include("code" => "client_managed")
        end

        it "refuses when the company's mode changed while the form was open" do
          unlock_lifecycle_mode!
          create_client_managed_profile!(company)
          ask!(kind, expected_lifecycle_mode: "approval_first")
          expect(response).to have_http_status(:conflict)
          expect(response.parsed_body).to include("code" => "lifecycle_mode_changed")
        end

        it "refuses a manager's own record" do
          own = create(:employee, :hourly, company: company, department: department, first_name: "Emma", last_name: "Harbor",
            hire_date: Date.new(2026, 1, 5))
          leave!(own, on: Date.new(2026, 12, 1)) if kind == "rehire"
          expect { ask!(kind, target: own) }.not_to change(EmployeeChangeRequest, :count)
          expect(response).to have_http_status(:forbidden)
          expect(response.parsed_body).to include("code" => "own_record")
        end

        it "shows another manager's waiting request to every manager, without its details" do
          ask!(kind, as: second_manager, note: "Private note about #{kind}")
          expect(response).to have_http_status(:created)

          expect { ask!(kind) }.not_to change(EmployeeChangeRequest, :count)
          expect(response).to have_http_status(:conflict)
          body = response.parsed_body
          expect(body).to include("code" => "request_waiting")
          expect(body.fetch("error")).to include("Sam Reyes", "Mia Cruz")
          expect(body.fetch("waiting_request")).to include("requested_by_name" => "Sam Reyes", "from_employee_app" => false)
          expect(body.to_json).not_to include("Private note", "18.0")

          get "/api/v1/client/employees/#{employee.id}"
          waiting = response.parsed_body.dig("data", "people_requests", "waiting_request")
          expect(waiting).to include("requested_by_name" => "Sam Reyes", "kind" => kind)
          expect(waiting.keys).to contain_exactly("id", "kind", "from_employee_app", "requested_by_name", "created_at",
            "requested_effective_on")
        end
      end
    end

    it "says when the worker's own address request from the employee app holds the place" do
      waiting_address_request!
      ask!("raise")
      expect(response).to have_http_status(:conflict)
      expect(response.parsed_body.fetch("error")).to include("Mia's own address change from the employee app")
      expect(response.parsed_body.fetch("waiting_request")).to include("kind" => "address", "from_employee_app" => true,
        "requested_by_name" => "Mia")
    end

    it "tells view-only people nothing about asking and gives managers the buttons' context" do
      get "/api/v1/client/employees/#{employee.id}"
      expect(response.parsed_body.dig("data", "people_requests")).to include("available" => true, "own_record" => false,
        "today" => "2026-12-28", "employee_lifecycle_mode" => "approval_first", "waiting_request" => nil)

      @acting_user = viewer
      get "/api/v1/client/employees/#{employee.id}"
      expect(response.parsed_body.fetch("data")).not_to have_key("people_requests")
    end

    it "checks each form's own rules in plain words" do
      ask!("raise", pay_rate: "abc")
      expect(response.parsed_body).to include("error" => "Enter the new pay as a number, like 16.50.")
      ask!("raise", pay_rate: "15")
      expect(response.parsed_body.fetch("error")).to eq("That's what Mia is paid now.")
      ask!("termination", date: Date.new(2025, 12, 1))
      expect(response.parsed_body.fetch("error")).to include("on or after Mia's start date")
      ask!("termination", reason_category: "bad")
      expect(response.parsed_body.fetch("error")).to include("Choose a reason")
      ask!("rehire")
      expect(response.parsed_body.fetch("error")).to eq("Mia Cruz is still working here.")
      leave!(employee, on: Date.new(2026, 12, 1))
      ask!("rehire", date: Date.new(2026, 12, 1))
      expect(response.parsed_body.fetch("error")).to include("Choose a day after Mia's last day, Dec 1, 2026")
      expect(EmployeeChangeRequest.count).to eq(0)
    end
  end

  describe "raises across jobs" do
    let!(:main_rate) { employee.employee_wage_rates.create!(label: "Hourly rate", rate: 15, is_primary: true) }
    let!(:joint) { employee.employee_wage_rates.create!(label: "Joint", rate: 15) }
    let!(:vacation) { employee.employee_wage_rates.create!(label: "Vacation", rate: 15) }

    def pending_raise!(date = TODAY)
      ask!("raise", date: date)
      expect(response).to have_http_status(:created), response.body
      response.parsed_body.dig("data", "id")
    end

    def job_plan(id)
      get "/api/v1/admin/employee_change_requests/#{id}"
      expect(response).to have_http_status(:ok), response.body
      response.parsed_body.dig("data", "raise_plan")
    end

    def calculate_with_jobs!(*jobs, period: nil)
      ensure_verified_test_tax_years(2026)
      period ||= create(:pay_period, company: company, start_date: TODAY - 13, end_date: TODAY, pay_date: TODAY + 3)
      post "/api/v1/admin/pay_periods/#{period.id}/run_payroll", params: {
        employee_ids: [ employee.id ], hours: { employee.id.to_s => { wage_rates: jobs } }
      }, as: :json
      expect(response).to have_http_status(:ok), response.body
      expect(response.parsed_body.dig("results", "errors")).to be_empty
      period.payroll_items.find_by!(employee: employee)
    end

    it "raises a same-rate job that starts after today" do
      start = TODAY + 1
      held = create(:pay_period, company: company, start_date: TODAY - 13, end_date: TODAY,
        pay_date: start, status: "approved")
      create(:payroll_item, employee: employee, company: company, pay_period: held, pay_rate: 15)
      counter = employee.employee_wage_rates.create!(label: "Counter", rate: 15)
      period = create(:pay_period, company: company, start_date: start, end_date: start + 1, pay_date: start + 2)
      id = pending_raise!(start)
      approve!(id)
      expect(response).to have_http_status(:ok), response.body
      expect(calculate_with_jobs!({ employee_wage_rate_id: counter.id, regular_hours: 8 }, period: period).gross_pay).to eq(144)
    end

    it "raises an ended job for the draft that still pays it" do
      period = create(:pay_period, company: company, start_date: TODAY - 20, end_date: TODAY - 7, pay_date: TODAY)
      EmployeeCompensationChangeService.new(employee: employee, actor: staff, source: "staff", effective_on: TODAY - 6,
        wage_rate_edits: [ { id: joint.id, remove: true } ]).call!
      id = pending_raise!(period.start_date)
      approve!(id)
      expect(response).to have_http_status(:ok), response.body
      expect(calculate_with_jobs!({ employee_wage_rate_id: joint.id, regular_hours: 8 }, period: period).gross_pay).to eq(144)
      expect(employee.reload.wage_rates_on(TODAY).map(&:id)).not_to include(joint.id)
    end

    it "raises a job that reopened at the same rate and pays it at the new rate" do
      EmployeeCompensationChangeService.new(employee: employee, actor: staff, source: "staff", effective_on: TODAY - 7,
        wage_rate_edits: [ { id: joint.id, remove: true } ]).call!
      EmployeeCompensationChangeService.new(employee: employee, actor: staff, source: "staff", effective_on: TODAY - 1,
        wage_rate_edits: [ { id: joint.id, active: true } ]).call!

      id = pending_raise!(TODAY - 4)
      expect(job_plan(id).fetch("jobs")).to include(a_hash_including("id" => joint.id, "moves" => true, "refusal" => nil,
        "note" => "This job is back from Dec 27, 2026. Its raise starts that day."))
      approve!(id)
      expect(response).to have_http_status(:ok), response.body
      expect(calculate_with_jobs!({ employee_wage_rate_id: joint.id, regular_hours: 8 }).gross_pay).to eq(144)
    end

    it "shows a refusal before an approval could remove earlier imported job pay" do
      imported_on = TODAY - 4
      EmployeeCompensationChangeService.new(employee: employee, actor: staff, source: "backfill", effective_on: imported_on,
        wage_rate_edits: [ { label: "Imported job", rate: 15 } ]).call!
      earlier_dates = [ employee.hire_date, imported_on - 1 ]
      earlier_rates = -> { earlier_dates.map { |date| employee.wage_rates_on(date).find { |rate| rate.label == "Imported job" }&.rate } }
      employee.reload
      expect(earlier_rates.call).to eq([ 15, 15 ])

      id = pending_raise!(imported_on)
      refusal = "Starting on Dec 24, 2026 would remove earlier imported pay for Imported job. Choose a later Raise starts date or leave this job's rate as it is."
      expect(job_plan(id).fetch("jobs")).to include(a_hash_including("label" => "Imported job", "moves" => true, "refusal" => refusal))
      approve!(id)
      expect(response).to have_http_status(:unprocessable_content), response.body
      expect(response.parsed_body.fetch("error")).to include(refusal)

      approve!(id, raise_job_ids: [ joint.id, vacation.id ])
      expect(response).to have_http_status(:ok), response.body
      employee.reload
      expect(earlier_rates.call).to eq([ 15, 15 ])
      expect(employee.wage_rates_on(TODAY).find { |rate| rate.label == "Imported job" }.rate).to eq(15)
    end

    it "raises an imported job on the first day of the person's pay history" do
      start = employee.hire_date
      EmployeeCompensationChangeService.new(employee: employee, actor: staff, source: "backfill", effective_on: start,
        wage_rate_edits: [ { label: "Imported job", rate: 15 } ]).call!

      id = pending_raise!(start)
      expect(job_plan(id).fetch("jobs")).to include(a_hash_including("label" => "Imported job", "moves" => true, "refusal" => nil))
      approve!(id)
      expect(response).to have_http_status(:ok), response.body
      expect(employee.reload.wage_rates_on(start).find { |rate| rate.label == "Imported job" }.rate).to eq(18)
    end

    it "pays hours on Joint at the approved rate when all three jobs started at the same rate" do
      approve!(pending_raise!)
      expect(response).to have_http_status(:ok), response.body

      item = calculate_with_jobs!({ employee_wage_rate_id: joint.id, regular_hours: 8 })
      expect(item.gross_pay).to eq(144)
      expect(employee.reload.wage_rates_on(TODAY).map(&:rate)).to eq([ 18, 18, 18 ])
    end

    it "pays overtime at the new job rate and the different job at its old rate in the same payroll" do
      delivery = employee.employee_wage_rates.create!(label: "Delivery", rate: 20)
      id = pending_raise!
      plan = job_plan(id)
      expect(plan.fetch("jobs").map { |job| job.values_at("label", "moves") }).to eq([ [ "Delivery", false ], [ "Joint", true ], [ "Vacation", true ] ])
      approve!(id)
      expect(response).to have_http_status(:ok), response.body

      item = calculate_with_jobs!({ employee_wage_rate_id: joint.id, regular_hours: 8, overtime_hours: 2 },
        { employee_wage_rate_id: delivery.id, regular_hours: 3 })
      expect(item.gross_pay).to eq(258)
      expect(item.wage_rate_hours.map { |row| row.values_at("label", "rate") }).to include([ "Joint", 18 ], [ "Delivery", 20 ])
    end

    it "works out the jobs on an older waiting request and accepts a different selection" do
      delivery = employee.employee_wage_rates.create!(label: "Delivery", rate: 20)
      id = pending_raise!
      expect(EmployeeChangeRequest.find(id).proposed_changes.fetch("wage_rates").pluck("id")).to eq([ main_rate.id ])
      approve!(id, raise_job_ids: [ vacation.id, delivery.id ])
      expect(response).to have_http_status(:ok), response.body
      approved = response.parsed_body.fetch("data")
      expect(approved.fetch("message")).to include("Vacation $15.00 → $18.00", "Delivery $20.00 → $18.00")
      expect(approved.fetch("applied_raise_jobs").pluck("label")).to contain_exactly("Hourly rate", "Vacation", "Delivery")
      audit = AuditLog.find_by!(action: "employee_change_requests#approve", record_id: id)
      expect(audit.metadata.fetch("wage_rates")).to eq(approved.fetch("applied_raise_jobs"))
      get "/api/v1/admin/employee_change_requests/#{id}"
      expect(response.parsed_body.dig("data", "applied_raise_jobs")).to eq(approved.fetch("applied_raise_jobs"))
      expect(employee.reload.wage_rates_on(TODAY).to_h { |rate| [ rate.label, rate.rate ] })
        .to eq("Hourly rate" => 18, "Joint" => 15, "Vacation" => 18, "Delivery" => 18)
    end

    it "starts the raise on the day a same-rate job was added after the requested start" do
      EmployeeCompensationChangeService.new(employee: employee, actor: staff, source: "staff", effective_on: TODAY,
        wage_rate_edits: [ { label: "Counter", rate: 15 } ]).call!
      id = pending_raise!(DATES[:past])
      expect(job_plan(id).fetch("jobs").find { |job| job["label"] == "Counter" })
        .to include("moves" => true, "selectable" => true, "note" => "This job was added on Dec 28, 2026. Its raise starts that day.")
      approve!(id)
      expect(response).to have_http_status(:ok), response.body
      expect(employee.reload.wage_rates_on(TODAY).to_h { |rate| [ rate.label, rate.rate ] })
        .to eq("Hourly rate" => 18, "Joint" => 18, "Vacation" => 18, "Counter" => 18)
    end

    it "leaves a job unchecked if it matched the main rate only today" do
      EmployeeCompensationChangeService.new(employee: employee, actor: staff, source: "staff", effective_on: DATES[:past] - 1,
        wage_rate_edits: [ { id: joint.id, rate: 14 } ]).call!
      EmployeeCompensationChangeService.new(employee: employee, actor: staff, source: "staff", effective_on: TODAY,
        wage_rate_edits: [ { id: joint.id, rate: 15 } ]).call!

      id = pending_raise!(DATES[:past])
      expect(job_plan(id).fetch("jobs").find { |job| job["id"] == joint.id })
        .to include("moves" => false, "selectable" => true, "from_cents" => 1400, "current_cents" => 1500)
      approve!(id)
      expect(response).to have_http_status(:ok), response.body
      expect(employee.reload.wage_rates_on(TODAY).to_h { |rate| [ rate.label, rate.rate ] })
        .to eq("Hourly rate" => 18, "Joint" => 15, "Vacation" => 18)
    end

    it "rolls back every rate if the written plan would still pay the old amount on a moved job" do
      id = pending_raise!
      allow(EmployeeCompensationChangeService).to receive(:new).and_wrap_original do |writer, **args|
        if args[:source] == "client_approved"
          args[:wage_rate_edits] = args.fetch(:wage_rate_edits).reject { |edit| edit[:id] == joint.id }
        end
        writer.call(**args)
      end

      approve!(id)
      expect(response).to have_http_status(:conflict), response.body
      expect(response.parsed_body.fetch("error")).to include("Payroll wouldn't pay the new rate for Joint")
      expect(EmployeeChangeRequest.find(id)).to be_pending
      expect(employee.reload.wage_rates_on(TODAY).map(&:rate)).to eq([ 15, 15, 15 ])
    end

    [ DATES[:future], TODAY - 2 ].each do |change_on|
      it "names the job and refuses all the edits for a conflicting change on #{change_on}" do
        EmployeeCompensationChangeService.new(employee: employee, actor: staff, source: "staff", effective_on: change_on,
          wage_rate_edits: [ { id: joint.id, label: "Joint counter" } ]).call!
        id = pending_raise!(DATES[:past])
        expect(job_plan(id).fetch("jobs").find { |job| job["id"] == joint.id }).to include("moves" => true)
        approve!(id)
        expect(response).to have_http_status(:unprocessable_entity), response.body
        expect(response.parsed_body["error"]).to include("Joint", "already has a pay change")
        expect(EmployeeChangeRequest.find(id)).to be_pending
        expect(employee.reload.wage_rates_on(TODAY).map(&:rate)).to eq([ 15, 15, 15 ])
        approve!(id, raise_job_ids: [ vacation.id ])
        expect(response).to have_http_status(:ok), response.body
      end
    end

    it "returns the new list without applying when a job is added or its pay changes after review" do
      id = pending_raise!
      reviewed = job_plan(id)
      delivery = employee.employee_wage_rates.create!(label: "Delivery", rate: 20)
      EmployeeCompensationChangeService.new(employee: employee, actor: staff, source: "staff", effective_on: TODAY - 1,
        wage_rate_edits: [ { id: joint.id, rate: 16 } ]).call!
      approve!(id, seen_warnings: [], raise_plan_revision: reviewed.fetch("revision"), raise_job_ids: [ joint.id, vacation.id ])
      expect(response).to have_http_status(:conflict), response.body
      expect(response.parsed_body.fetch("code")).to eq("raise_plan_changed")
      updated = response.parsed_body.fetch("raise_plan")
      expect(updated.fetch("jobs")).to include(a_hash_including("id" => joint.id, "from_cents" => 1600, "moves" => false),
        a_hash_including("id" => delivery.id, "from_cents" => 2000, "moves" => false))
      expect(EmployeeChangeRequest.find(id)).to be_pending
      expect(Employee.find(employee.id).default_payroll_rate_on(TODAY)).to eq(15)
      approve!(id, seen_warnings: [], raise_plan_revision: updated.fetch("revision"), raise_job_ids: [ vacation.id ])
      expect(response).to have_http_status(:ok), response.body
    end

    %w[approved finished].each do |state|
      it "protects the #{state} payroll and all job rates" do
        period = payroll!(state)
        id = pending_raise!
        approve!(id)
        expect(response).to have_http_status(:unprocessable_entity), response.body
        expect(response.parsed_body.fetch("code")).to eq("compensation_locked_period")
        expect(period.payroll_items.sole.pay_rate).to eq(15)
        expect(employee.reload.wage_rates_on(TODAY).map(&:rate)).to eq([ 15, 15, 15 ])
      end
    end

    it "keeps job names and amounts out of the client's request even after approval" do
      employee.employee_wage_rates.create!(label: "Private job", rate: 42)
      id = pending_raise!
      approve!(id)
      expect(response).to have_http_status(:ok), response.body
      @acting_user = viewer
      get "/api/v1/client/employee_change_requests/#{id}"
      expect(response).to have_http_status(:ok), response.body
      expect(response.parsed_body.fetch("data")).not_to have_key("raise_plan")
      expect(response.parsed_body.dig("data", "proposed_changes")).to eq({})
      expect(response.parsed_body.dig("data", "original_values")).to eq({})
      expect(response.parsed_body.dig("data", "direct_changes_applied")).to eq({})
      expect(response.body).not_to include("Private job")
    end

    it "shows managers only the raised jobs on the employee page and keeps pay private for viewers" do
      EmployeeCompensationChangeService.new(employee: employee, actor: staff, source: "staff", effective_on: DATES[:future],
        wage_rate_edits: [ { label: "Future counter", rate: 15 } ]).call!
      id = pending_raise!
      approve!(id)
      expect(response).to have_http_status(:ok), response.body
      expect(response.parsed_body.dig("data", "applied_raise_jobs").pluck("label")).to include("Future counter")

      get "/api/v1/client/employees/#{employee.id}"
      expect(response).to have_http_status(:ok), response.body
      visible_ids = response.parsed_body.dig("data", "wage_rates").pluck("id")
      expect(visible_ids).to contain_exactly(main_rate.id, joint.id, vacation.id)

      get "/api/v1/client/employee_change_requests/#{id}"
      expect(response).to have_http_status(:ok), response.body
      manager_jobs = response.parsed_body.dig("data", "direct_changes_applied", "wage_rates")
      expect(manager_jobs.pluck("id")).to match_array(visible_ids)

      @acting_user = viewer
      get "/api/v1/client/employee_change_requests/#{id}"
      expect(response).to have_http_status(:ok), response.body
      expect(response.parsed_body.dig("data", "direct_changes_applied")).to eq({})
    end

    it "does not expose a job plan or allow approval across company or role boundaries" do
      id = pending_raise!
      admin = Api::V1::Admin::BaseController
      path = "/api/v1/admin/employee_change_requests/#{id}"
      worker_login = create(:user, company: company, role: "portal_employee", email: "raise-worker@example.test")
      [ viewer, worker_login ].each do |actor|
        allow_any_instance_of(admin).to receive(:current_user).and_return(actor)
        allow_any_instance_of(admin).to receive(:current_user_id).and_return(actor.id)
        get path
        expect(response).to have_http_status(:forbidden)
        patch "#{path}/approve", params: { raise_job_ids: [ joint.id ] }, as: :json
        expect(response).to have_http_status(:forbidden)
      end

      CompanyAssignment.create!(user: staff, company: other_company)
      allow_any_instance_of(admin).to receive(:current_user).and_return(staff)
      allow_any_instance_of(admin).to receive(:current_user_id).and_return(staff.id)
      allow_any_instance_of(admin).to receive(:current_company_id).and_return(other_company.id)
      allow_any_instance_of(admin).to receive(:current_company).and_return(other_company)
      get path
      expect(response).to have_http_status(:not_found)
      patch "#{path}/approve", params: { raise_job_ids: [ joint.id ] }, as: :json
      expect(response).to have_http_status(:not_found)
      expect(EmployeeChangeRequest.find(id)).to be_pending
    end
  end

  describe "staff approval (kind x payroll state x date)" do
    # What staff get for each combination: :done, or the refusal code. Leaving
    # and returning can't be finished before their date; a raise can't start
    # inside a payroll that is already approved or finished.
    def expected(kind, state, date_key)
      return "not_yet" if kind != "raise" && date_key == :future
      return "compensation_locked_period" if kind == "raise" && %w[approved finished].include?(state) && date_key != :future

      :done
    end

    KINDS.each do |kind|
      PAYROLL_STATES.each do |state|
        DATES.each do |date_key, date|
          outcome = nil
          it "#{kind} with #{state} payroll, #{date_key} date" do
            outcome = expected(kind, state, date_key)
            leave!(employee, on: Date.new(2026, 12, 1)) if kind == "rehire"
            period = payroll!(state, with_item: kind != "rehire")
            ask!(kind, date: date, reason_category: (kind == "termination" ? "voluntary" : nil))
            expect(response).to have_http_status(:created), response.body
            request_id = response.parsed_body.dig("data", "id")

            get "/api/v1/admin/employee_change_requests/#{request_id}"
            detail = response.parsed_body.fetch("data")
            expect(detail).to include("requested_effective_on" => date.iso8601, "people_request_kind" => kind)
            expect(detail.fetch("finish_on")).to eq(outcome == "not_yet" ? date.iso8601 : nil)
            warning_codes = detail.fetch("approval_warnings").map { |warning| warning.fetch("code") }
            if outcome == "compensation_locked_period"
              expect(warning_codes).to include("finished_covers_part")
            end
            if kind == "raise" && state == "calculated" && date_key != :future
              expect(warning_codes).to include("calculated_needs_recalc")
            end

            item_before = period&.payroll_items&.first&.attributes&.slice("pay_rate", "gross_pay", "net_pay")
            approve!(request_id)
            request = EmployeeChangeRequest.find(request_id)
            worker = Employee.find(employee.id)

            if outcome == :done
              expect(response).to have_http_status(:ok), response.body
              expect(request).to be_approved
              expect(request.reviewed_by_id).to eq(staff.id)
              case kind
              when "raise"
                expect(pay_on(date)).to eq(18)
                expect(pay_on(date - 1)).to eq(15)
              when "termination"
                expect(worker).to have_attributes(status: "terminated", termination_date: date)
                event = worker.employee_status_events.order(:id).last
                expect(event).to have_attributes(event_type: "terminated", effective_date: date, source: "operator",
                  actor_id: staff.id, reason_category: "voluntary")
                expect(event.internal_notes).to include("Asked by Emma Harbor")
              when "rehire"
                expect(worker).to have_attributes(status: "active", termination_date: nil)
                expect(worker.employee_status_events.order(:id).last).to have_attributes(event_type: "reactivated", effective_date: date)
              end
            else
              expect(response).to have_http_status(:unprocessable_entity), response.body
              body = response.parsed_body
              expect(body).to include("code" => outcome)
              expect(body.fetch("error")).to start_with("Nothing was changed.")
              expect(body.fetch("error")).to include("You can finish this on Jan 5") if outcome == "not_yet"
              if outcome == "compensation_locked_period"
                label = state == "finished" ? "finished" : "approved"
                expect(body.fetch("error")).to include("Dec 15–28, 2026 payroll is #{label}", "keeps the old pay",
                  "Approve it from Dec 29, 2026")
              end
              expect(request).to be_pending
              expect(pay_on(TODAY)).to eq(15)
              expect(worker.status).to eq(kind == "rehire" ? "terminated" : "active")
            end
            if %w[approved finished].include?(state) && item_before
              expect(period.payroll_items.first.reload.attributes.slice("pay_rate", "gross_pay", "net_pay")).to eq(item_before)
            end
          end
        end
      end
    end
  end

  describe "edge cases staff are told about" do
    it "approves a raise inside a finished payroll only from the next day, leaving that payroll alone" do
      period = payroll!("finished")
      paid = period.payroll_items.first
      ask!("raise", date: DATES[:past])
      request_id = response.parsed_body.dig("data", "id")

      approve!(request_id)
      expect(response.parsed_body.fetch("error")).to include("pay any back pay for Dec 18–28, 2026 as a separate line")

      approve!(request_id, effective_on: "2026-12-29")
      expect(response).to have_http_status(:ok), response.body
      expect(response.parsed_body.dig("data", "message")).to eq("Mia Cruz's raise is saved.")
      expect(pay_on(Date.new(2026, 12, 29))).to eq(18)
      expect(pay_on(DATES[:past])).to eq(15)
      expect(paid.reload.pay_rate).to eq(15)
    end

    it "refuses a leaving while an approved payroll starts after the last day, naming the payroll" do
      create(:pay_period, company: company, start_date: Date.new(2026, 12, 20), end_date: Date.new(2027, 1, 2),
        pay_date: Date.new(2027, 1, 7), status: "approved").tap do |run|
        create(:payroll_item, company: company, pay_period: run, employee: employee)
      end
      ask!("termination", date: DATES[:past])
      request_id = response.parsed_body.dig("data", "id")
      get "/api/v1/admin/employee_change_requests/#{request_id}"
      expect(response.parsed_body.dig("data", "approval_warnings").map { |w| w["code"] }).to include("approved_after_last_day")

      approve!(request_id)
      expect(response).to have_http_status(:unprocessable_entity)
      expect(response.parsed_body).to include("code" => "approved_run_blocked")
      expect(response.parsed_body.fetch("error")).to eq(
        "Nothing was changed. The Dec 20, 2026 – Jan 2, 2027 payroll is approved and Mia Cruz is on it. " \
        "Unapprove that payroll first, then approve this request."
      )
      expect(Employee.find(employee.id).status).to eq("active")
      expect(EmployeeStatusEvent.where(employee_id: employee.id)).to be_empty
    end

    it "warns that approving a raise replaces the draft the client is looking at" do
      period = payroll!("calculated")
      PayrollReviewPackage.create!(company: company, pay_period: period, revision: 1, schema_version: "v1",
        calculation_checksum: SecureRandom.hex(32), generated_at: 1.day.ago, status: "pending", published_at: 1.day.ago)
      ask!("raise", date: DATES[:past])
      request_id = response.parsed_body.dig("data", "id")
      get "/api/v1/admin/employee_change_requests/#{request_id}"
      messages = response.parsed_body.dig("data", "approval_warnings").to_h { |w| [ w["code"], w["message"] ] }
      expect(messages.fetch("client_draft_replaced")).to eq("Coral Lantern Kitchen is looking at the draft for the Dec 15–28, 2026 " \
        "payroll. Approving this raise replaces that draft: calculate again and send them the new one.")
      expect(messages.fetch("calculated_needs_recalc")).to include("needs calculating again")

      approve!(request_id)
      expect(response).to have_http_status(:ok), response.body
      expect(period.payroll_review_packages.current).to be_empty
      expect(PayrollCompensationImpact.recalculation_required?(period.payroll_items.first.reload)).to be(true)
    end

    it "keeps a future leaving pending in staff's Inbox until its day, then finishes it" do
      ask!("termination", date: DATES[:future])
      request_id = response.parsed_body.dig("data", "id")
      approve!(request_id)
      expect(response.parsed_body).to include("code" => "not_yet", "finish_on" => "2027-01-05")

      expect(EmployeeChangeRequest.find(request_id)).to be_pending
      expect(inbox_row(request_id)).to include(title: "Mia Cruz left: last day Jan 5, 2027", waiting: true)

      travel_to(Time.zone.parse("2027-01-05 09:00:00 +10:00"))
      approve!(request_id)
      expect(response).to have_http_status(:ok), response.body
      expect(Employee.find(employee.id)).to have_attributes(status: "terminated", termination_date: Date.new(2027, 1, 5))
      expect(inbox_row(request_id)).to include(waiting: false)
    end

    it "tells staff in plain words when someone already decided the request" do
      ask!("termination", date: DATES[:past])
      request_id = response.parsed_body.dig("data", "id")
      approve!(request_id)
      expect(response).to have_http_status(:ok)
      approve!(request_id)
      expect(response.parsed_body.fetch("error")).to eq("Nothing was changed. Someone already decided this request. Refresh to see it.")
      expect(EmployeeStatusEvent.where(employee_id: employee.id, event_type: "terminated").count).to eq(1)
    end

    it "refuses staff approving a raise for their own record" do
      own = create(:employee, :hourly, company: company, department: department, first_name: "Pat", last_name: "Staff",
        email: "pat.staff@example.test", hire_date: Date.new(2026, 1, 5))
      ask!("raise", target: own)
      approve!(response.parsed_body.dig("data", "id"))
      expect(response).to have_http_status(:unprocessable_entity)
      expect(response.parsed_body.fetch("error")).to include("Someone else must review")
      expect(Employee.find(own.id).default_payroll_rate_on(TODAY)).to eq(15)
    end
  end

  describe "the history" do
    it "shows who asked, who approved and the dates, with no pay amount for view-only people" do
      ask!("raise", date: DATES[:past], note: "Raise to 18 for the new shift")
      request_id = response.parsed_body.dig("data", "id")
      approve!(request_id)
      expect(response).to have_http_status(:ok)

      [ second_manager, viewer ].each do |reader|
        @acting_user = reader
        get "/api/v1/client/employee_change_requests"
        row = response.parsed_body.fetch("data").find { |entry| entry["id"] == request_id }
        expect(row).to include("requested_by_name" => "Emma Harbor", "reviewed_by_name" => "Pat Staff",
          "status" => "approved", "requested_effective_on" => "2026-12-18", "people_request_kind" => "raise")
        expect(row.fetch("reviewed_at")).to be_present

        get "/api/v1/client/employee_change_requests/#{request_id}"
        detail = response.parsed_body.fetch("data")
        if reader == viewer
          expect(detail.to_json).not_to include("18.0", "Raise to 18")
          expect(detail.fetch("proposed_changes")).to eq({})
        else
          expect(detail.dig("proposed_changes", "pay_rate")).to eq(18.0)
        end
      end
    end

    it "names each request in staff's Inbox with the worker and the date" do
      ask!("raise", date: DATES[:future])
      expect(inbox_row(response.parsed_body.dig("data", "id"))).to include(title: "Raise for Mia Cruz from Jan 5, 2027")
      other = create(:employee, :hourly, company: company, department: department, first_name: "Leo", last_name: "Tan",
        hire_date: Date.new(2026, 1, 5))
      leave!(other, on: Date.new(2026, 12, 1))
      ask!("rehire", target: other)
      expect(inbox_row(response.parsed_body.dig("data", "id"))).to include(title: "Bring back Leo Tan on Dec 28, 2026")
    end
  end
  # Pay and access review 1 on #1597. Each spec fails without its fix.
  describe "review 1 fixes" do
    def approve_error
      response.parsed_body.fetch("error")
    end

    def change_pay_type!(pay_rate:, **basis)
      EmployeeCompensationChangeService.new(employee: Employee.find(employee.id), actor: staff, source: "staff",
        reason: "Spec pay type change", effective_on: TODAY.iso8601, pay_rate: pay_rate, basis: basis).call!
    end

    def rates_on(date)
      Employee.find(employee.id).wage_rates_on(date).to_h { |rate| [ rate.label, rate.rate.to_d ] }
    end

    describe "1. a waiting raise is refused when things changed since the client asked" do
      def ask_raise!
        ask!("raise", date: DATES[:past])
        expect(response).to have_http_status(:created), response.body
        response.parsed_body.dig("data", "id")
      end

      def expect_refused!(request_id, *words)
        approve!(request_id)
        expect(response).to have_http_status(:conflict), response.body
        expect(response.parsed_body).to include("code" => "raise_no_longer_applies")
        expect(approve_error).to start_with("Nothing was changed. Mia Cruz")
        expect(approve_error).to include(*words)
        expect(EmployeeChangeRequest.find(request_id)).to be_pending
        expect(EmployeeCompensationChange.where(employee_id: employee.id, source: "client_approved")).to be_empty
        expect(EmployeeWageRateVersion.where(employee_id: employee.id, source: "client_approved")).to be_empty
      end

      it "captures how they were paid without showing it as a change" do
        request = EmployeeChangeRequest.find(ask_raise!)
        expect(request.original_values.fetch("pay_basis")).to include("employment_type" => "hourly")
        expect(request.proposed_changes.keys).to contain_exactly("pay_rate")
      end

      it "when they were marked as left" do
        id = ask_raise!
        leave!(employee, on: TODAY)
        expect_refused!(id, "is marked as left", "Refuse this request with a note")
      end

      it "when they were marked inactive" do
        id = ask_raise!
        EmployeeStatusTransitionService.deactivate!(employee: Employee.find(employee.id), actor: staff,
          attributes: { effective_date: TODAY })
        expect_refused!(id, "is marked inactive", "Refuse this request with a note")
      end

      it "when they went from hourly to salary" do
        id = ask_raise!
        change_pay_type!(pay_rate: 40_000, employment_type: "salary", salary_type: "annual")
        expect_refused!(id, "changed from hourly to a yearly salary", "ask them to send a new one")
      end

      it "when they went from employee to contractor" do
        id = ask_raise!
        # The service refuses W-2 to 1099 in place, so this stands in for a
        # record changed some other way (an import or a data fix).
        EmployeeCompensationChange.where(employee_id: employee.id)
          .update_all(employment_type: "contractor", contractor_pay_type: "hourly")
        employee.update_columns(employment_type: "contractor", contractor_pay_type: "hourly")
        expect_refused!(id, "changed from hourly to contractor, paid by the hour")
      end

      it "when a contractor went from hourly to a flat fee" do
        contractor = create(:employee, company: company, department: department, first_name: "Kai", last_name: "Contract",
          hire_date: Date.new(2026, 1, 5), employment_type: "contractor", contractor_pay_type: "hourly", pay_rate: 30)
        ask!("raise", date: DATES[:past], target: contractor, pay_rate: "35")
        expect(response).to have_http_status(:created), response.body
        id = response.parsed_body.dig("data", "id")
        EmployeeCompensationChangeService.new(employee: Employee.find(contractor.id), actor: staff, source: "staff",
          reason: "Spec pay type change", effective_on: TODAY.iso8601, pay_rate: 500,
          basis: { contractor_pay_type: "flat_fee" }).call!
        approve!(id)
        expect(response).to have_http_status(:conflict), response.body
        expect(response.parsed_body).to include("code" => "raise_no_longer_applies")
        expect(approve_error).to include("Kai Contract's pay changed from contractor, paid by the hour to contractor, paid a flat fee")
      end

      it "when their pay is now set each payday" do
        id = ask_raise!
        change_pay_type!(pay_rate: 1_000, employment_type: "salary", salary_type: "variable")
        expect_refused!(id, "pay is now set each payday", "payday form")
      end
    end

    describe "2. bringing back and leaving, for people who can and can't" do
      it "brings back someone marked inactive, end to end" do
        EmployeeStatusTransitionService.deactivate!(employee: employee, actor: staff, attributes: { effective_date: Date.new(2026, 12, 1) })
        ask!("rehire", date: DATES[:past])
        expect(response).to have_http_status(:created), response.body
        approve!(response.parsed_body.dig("data", "id"))
        expect(response).to have_http_status(:ok), response.body
        expect(Employee.find(employee.id).status).to eq("active")
        expect(EmployeeStatusEvent.where(employee_id: employee.id).order(:id).last).to have_attributes(
          event_type: "reactivated", previous_status: "inactive", effective_date: DATES[:past])
      end

      it "refuses a leaving or return for a contractor still waiting on a W-9" do
        intake = create(:employee, company: company, department: department, first_name: "Wren", last_name: "Intake",
          hire_date: Date.new(2026, 1, 5), employment_type: "contractor", status: "inactive", pay_rate: 0, w9_intake_pending: true)
        %w[termination rehire].each do |kind|
          expect { ask!(kind, target: intake) }.not_to change(EmployeeChangeRequest, :count)
          expect(response).to have_http_status(:unprocessable_entity), response.body
          expect(response.parsed_body).to include("code" => "not_started")
          expect(response.parsed_body.fetch("error")).to include("Wren Intake is still waiting on a W-9")
        end
      end

      it "refuses a leaving or return for a turned-down new hire, and offers neither" do
        hire = create(:employee, :hourly, company: company, department: department, first_name: "Noa", last_name: "Waiting",
          hire_date: Date.new(2026, 12, 1), status: "inactive", portal_pending_approval: true)
        %w[termination rehire].each do |kind|
          expect { ask!(kind, target: hire) }.not_to change(EmployeeChangeRequest, :count)
          expect(response.parsed_body).to include("code" => "not_started")
          expect(response.parsed_body.fetch("error")).to include("Noa Waiting hasn't started")
        end
        get "/api/v1/client/employees/#{hire.id}"
        expect(response.parsed_body.dig("data", "people_requests", "not_started")).to be(true)
      end

      it "says the person hasn't started, never 'already active', when that changes before approval" do
        EmployeeStatusTransitionService.deactivate!(employee: employee, actor: staff, attributes: { effective_date: Date.new(2026, 12, 1) })
        ask!("rehire", date: DATES[:past])
        request_id = response.parsed_body.dig("data", "id")
        employee.update_columns(portal_pending_approval: true)
        approve!(request_id)
        expect(response).to have_http_status(:conflict), response.body
        expect(response.parsed_body).to include("code" => "lifecycle_changed")
        expect(approve_error).to include("Mia Cruz hasn't started")
        expect(approve_error).not_to include("already active")
        expect(EmployeeChangeRequest.find(request_id)).to be_pending
      end
    end

    it "3. switches a company that is due to become client-managed before writing anything" do
      expect(ClientOperatingProfiles::LifecycleModeActivationService).to receive(:ensure_attempted!).with(company)
        .and_return(double(activated?: true))
      expect { ask!("raise") }.not_to change(EmployeeChangeRequest, :count)
      expect(response).to have_http_status(:conflict)
      expect(response.parsed_body).to include("code" => "lifecycle_mode_changed", "employee_lifecycle_mode" => "client_managed")
    end

    it "4. names the start date staff typed, and the client's history shows the date applied" do
      payroll!("finished")
      ask!("raise", date: DATES[:past])
      request_id = response.parsed_body.dig("data", "id")

      approve!(request_id, effective_on: "2026-12-20")
      expect(approve_error).to include("this raise can't start Dec 20, 2026", "back pay for Dec 20–28, 2026", "(change Raise starts)")
      expect(approve_error).not_to include("Dec 18")

      approve!(request_id, effective_on: "2026-12-29")
      expect(response).to have_http_status(:ok), response.body
      get "/api/v1/client/employee_change_requests/#{request_id}"
      expect(response.parsed_body.fetch("data")).to include("requested_effective_on" => "2026-12-18",
        "applied_effective_on" => "2026-12-29")
    end

    it "5. approves a backdated raise when another rate was added after it starts, changing only the main rate" do
      employee.employee_wage_rates.create!(label: "Regular", rate: 15, is_primary: true)
      # A rate added while Dec 6–19 was approved starts Dec 20; then that payroll was unapproved.
      held = create(:pay_period, company: company, start_date: Date.new(2026, 12, 6), end_date: Date.new(2026, 12, 19),
        pay_date: Date.new(2026, 12, 24), status: "approved")
      create(:payroll_item, company: company, pay_period: held, employee: employee, pay_rate: 15)
      Employee.find(employee.id).employee_wage_rates.create!(label: "Weekend", rate: 20)
      held.update_columns(status: "calculated")
      expect(rates_on(DATES[:past])).to eq("Regular" => 15)

      ask!("raise", date: DATES[:past])
      request_id = response.parsed_body.dig("data", "id")
      approve!(request_id)
      expect(response).to have_http_status(:ok), response.body
      expect(rates_on(DATES[:past])).to eq("Regular" => 18)
      expect(rates_on(TODAY)).to eq("Regular" => 18, "Weekend" => 20)
      expect(EmployeeChangeRequest.find(request_id).proposed_changes.fetch("wage_rates").map { |rate| rate["label"] }).to eq([ "Regular" ])

      # The form explains how staff review the other job rates.
      get "/api/v1/client/employees/#{employee.id}"
      expect(response.parsed_body.dig("data", "people_requests", "main_rate")).to eq("label" => "Regular", "other_rates" => 1)
    end

    describe "7. staff words" do
      it "says to review or cancel a pay change that's already scheduled" do
        EmployeeCompensationChangeService.new(employee: Employee.find(employee.id), actor: staff, source: "staff",
          reason: "Scheduled raise", effective_on: "2027-01-10", pay_rate: 16).call!
        ask!("raise", date: DATES[:past])
        id = response.parsed_body.dig("data", "id")
        get "/api/v1/admin/employee_change_requests/#{id}"
        expect(response.parsed_body.dig("data", "raise_plan", "main", "refusal"))
          .to include("already has a pay change scheduled for Jan 10, 2027")
        approve!(id)
        expect(response).to have_http_status(:unprocessable_entity)
        expect(approve_error).to eq("Nothing was changed. Mia Cruz already has a pay change scheduled for Jan 10, 2027. " \
          "Review or cancel that one on their pay history first, then approve this request. A later Raise starts date won't help.")
      end

      it "gives the mid-period note for hourly and for salaried people" do
        create(:pay_period, company: company, start_date: Date.new(2026, 12, 15), end_date: TODAY, pay_date: Date.new(2027, 1, 2))
        ask!("raise", date: Date.new(2026, 12, 20))
        get "/api/v1/admin/employee_change_requests/#{response.parsed_body.dig('data', 'id')}"
        hourly = response.parsed_body.dig("data", "approval_warnings").find { |w| w["code"] == "mid_period" }.fetch("message")
        expect(hourly).to include("pays every hour at the new rate", "split those hours")

        salaried = create(:employee, :salary, company: company, department: department, first_name: "Ana", last_name: "Reyes",
          hire_date: Date.new(2026, 1, 5), salary_type: "annual")
        ask!("raise", date: Date.new(2026, 12, 20), target: salaried, pay_rate: "60000")
        expect(response).to have_http_status(:created), response.body
        get "/api/v1/admin/employee_change_requests/#{response.parsed_body.dig('data', 'id')}"
        note = response.parsed_body.dig("data", "approval_warnings").find { |w| w["code"] == "mid_period" }.fetch("message")
        expect(note).to include("pays the whole period at the new pay", "change Raise starts to Dec 29, 2026",
          "add the raise for Dec 20–28, 2026 as a separate line")
        expect(note).not_to include("hours")
      end
    end

    describe "8. the same warnings as the staff dialogs" do
      def warnings_for(request_id)
        get "/api/v1/admin/employee_change_requests/#{request_id}"
        response.parsed_body.dig("data", "approval_warnings").to_h { |w| [ w["code"], w["message"] ] }
      end

      it "lists draft payrolls that already hold a paycheck when someone leaves" do
        payroll!("draft")
        later = create(:pay_period, company: company, start_date: Date.new(2026, 12, 29), end_date: Date.new(2027, 1, 11),
          pay_date: Date.new(2027, 1, 16))
        create(:payroll_item, company: company, pay_period: later, employee: employee)
        ask!("termination", date: DATES[:past])
        warnings = warnings_for(response.parsed_body.dig("data", "id"))
        expect(warnings.fetch("draft_covers_last_day")).to include("Dec 15–28, 2026 payroll is a draft with a paycheck for Mia Cruz")
        expect(warnings.fetch("draft_after_last_day")).to include("Dec 29, 2026 – Jan 11, 2027 payroll is a draft", "take them off it")
      end

      it "warns about every payroll from the return date on, not just the one containing it" do
        leave!(employee, on: Date.new(2026, 12, 1))
        create(:pay_period, company: company, start_date: Date.new(2026, 12, 15), end_date: TODAY,
          pay_date: Date.new(2027, 1, 2), status: "calculated")
        ask!("rehire", date: Date.new(2026, 12, 10))
        warnings = warnings_for(response.parsed_body.dig("data", "id"))
        expect(warnings.fetch("calculated_needs_recalc")).to include("Dec 15–28, 2026 payroll is calculated and is after " \
          "Mia Cruz's return on Dec 10, 2026", "add them to it")
      end

      it "says an IRS lock-in letter still applies on a return" do
        leave!(employee, on: Date.new(2026, 12, 1))
        allow(ModuleSwitch).to receive(:on?).and_call_original
        allow(ModuleSwitch).to receive(:on?).with(anything, W4LockInGuard::KEY).and_return(true)
        allow_any_instance_of(W4WithholdingLetterTimeline).to receive(:active_on)
          .with(DATES[:past], prospective_rehire: true).and_return(double("letter"))
        ask!("rehire", date: DATES[:past])
        expect(warnings_for(response.parsed_body.dig("data", "id")).fetch("irs_lock_in")).to eq(
          "The IRS set Mia Cruz's withholding with a lock-in letter. That still applies when they come back on Dec 18, 2026.")
      end
    end

    it "9. a staff reviewer whose name alone matches the person can't approve their request" do
      namesake = create(:employee, :hourly, company: company, department: department, first_name: "Pat", last_name: "Staff",
        email: "another.pat@example.test", hire_date: Date.new(2026, 1, 5))
      ask!("raise", target: namesake)
      approve!(response.parsed_body.dig("data", "id"))
      expect(response).to have_http_status(:unprocessable_entity)
      expect(approve_error).to include("Someone else must review")
      expect(Employee.find(namesake.id).default_payroll_rate_on(TODAY)).to eq(15)
    end

    it "10. a view-only person sees no pay on any request, including one they made as a manager" do
      old = create(:employee_change_request, company: company, employee: employee, requested_by: viewer,
        proposed_changes: { pay_rate: 21.0, department_id: department.id }, original_values: { pay_rate: 15.0 },
        request_notes: "Bump Mia to 21", status: :approved, reviewed_by: staff, reviewed_at: 1.day.ago)
      @acting_user = viewer
      get "/api/v1/client/employee_change_requests/#{old.id}"
      expect(response).to have_http_status(:ok), response.body
      detail = response.parsed_body.fetch("data")
      expect(detail.fetch("proposed_changes")).not_to have_key("pay_rate")
      expect(detail.fetch("original_values")).not_to have_key("pay_rate")
      expect(detail["request_notes"]).to be_nil
      expect(detail.to_json).not_to include("21.0", "Bump Mia")
      expect(detail.dig("proposed_changes", "department_id")).to eq(department.id)
    end
  end

  describe "notes on a leaving or return" do
    %w[termination rehire].each do |kind|
      it "hides both notes on a #{kind} from a view-only person, in the list and the detail; a manager still sees them" do
        leave!(employee, on: Date.new(2026, 12, 1)) if kind == "rehire"
        ask!(kind, note: "Private #{kind} reason for Mia")
        expect(response).to have_http_status(:created), response.body
        request_id = response.parsed_body.dig("data", "id")
        EmployeeChangeRequest.find(request_id).update_columns(review_notes: "Staff #{kind} note for Mia")

        [ viewer, second_manager ].each do |reader|
          @acting_user = reader
          get "/api/v1/client/employee_change_requests"
          expect(response).to have_http_status(:ok), response.body
          row = response.parsed_body.fetch("data").find { |entry| entry["id"] == request_id }
          get "/api/v1/client/employee_change_requests/#{request_id}"
          expect(response).to have_http_status(:ok), response.body
          detail = response.parsed_body.fetch("data")

          [ row, detail ].each do |payload|
            expect(payload).to include("people_request_kind" => kind, "requested_by_name" => "Emma Harbor")
            if reader == viewer
              expect(payload.values_at("request_notes", "review_notes")).to eq([ nil, nil ])
              expect(payload.to_json).not_to include("Private #{kind} reason", "Staff #{kind} note")
            else
              expect(payload.values_at("request_notes", "review_notes"))
                .to eq([ "Private #{kind} reason for Mia", "Staff #{kind} note for Mia" ])
            end
          end
        end
      end
    end
  end

  describe "review 2 fixes" do
    def approve_error
      response.parsed_body.fetch("error")
    end

    def request_id
      response.parsed_body.dig("data", "id")
    end

    # Adds or changes a wage rate the way staff do, through the staff API.
    def staff_rate!(effective_on: TODAY, **rate)
      get "/api/v1/admin/employee_wage_rates", params: { employee_id: employee.id }
      revision = response.parsed_body.fetch("compensation_revision")
      post "/api/v1/admin/employee_wage_rates", params: { employee_wage_rate: rate.merge(employee_id: employee.id,
        effective_on: effective_on.iso8601, reason: "Spec staff rate", compensation_revision: revision) }, as: :json
      expect(response).to have_http_status(:created), response.body
    end

    def rates_on(date)
      Employee.find(employee.id).wage_rates_on(date).to_h { |rate| [ rate.label, rate.rate.to_d ] }
    end

    describe "A1. an approved hourly raise is the rate payroll really pays" do
      {
        "no wage rates, starting today" => { rates: [], date: TODAY },
        "one main rate, starting today" => { rates: [ [ "Regular", 15, true ] ], date: TODAY },
        "a main rate and an extra rate" => { rates: [ [ "Regular", 15, true ], [ "Weekend", 20, false ] ], date: TODAY },
        "a main rate, backdated" => { rates: [ [ "Regular", 15, true ] ], date: DATES[:past] },
        "a main rate, future-dated" => { rates: [ [ "Regular", 15, true ] ], date: DATES[:future] },
        "no wage rates, future-dated" => { rates: [], date: DATES[:future] }
      }.each do |label, setup|
        it "with #{label}" do
          setup[:rates].each { |name, rate, main| employee.employee_wage_rates.create!(label: name, rate: rate, is_primary: main) }
          ask!("raise", date: setup[:date])
          expect(response).to have_http_status(:created), response.body
          approve!(request_id)
          expect(response).to have_http_status(:ok), response.body

          expect(pay_on(setup[:date])).to eq(18)
          expect(pay_on(setup[:date] + 7)).to eq(18)
          expect(pay_on(setup[:date] - 1)).to eq(15) if setup[:date] > TODAY
          expect(rates_on(setup[:date])["Weekend"]).to eq(20) if setup[:rates].any? { |name, *| name == "Weekend" }
        end
      end

      def expect_main_rate_refused!(id)
        approve!(id)
        expect(response).to have_http_status(:conflict), response.body
        expect(response.parsed_body).to include("code" => "raise_no_longer_applies")
        expect(approve_error).to eq("Nothing was changed. Mia Cruz's main pay rate was added or changed after the client asked " \
          "for this raise, so approving it might not change what payroll pays them. Refuse this request with a note and ask the client to send a new one.")
        expect(EmployeeChangeRequest.find(id)).to be_pending
        expect(pay_on(TODAY)).to eq(15)
      end

      it "is refused when staff added a main rate after a client asked for someone with no wage rates" do
        ask!("raise")
        id = request_id
        staff_rate!(label: "Regular", rate: 15, is_primary: true)
        expect_main_rate_refused!(id)
      end

      it "is refused when the rate asked about wasn't marked main and staff then added a different main rate" do
        employee.employee_wage_rates.create!(label: "Kitchen", rate: 15, is_primary: false)
        ask!("raise")
        id = request_id
        expect(EmployeeChangeRequest.find(id).original_values.dig("wage_rates", 0, "label")).to eq("Kitchen")
        staff_rate!(label: "Regular", rate: 15, is_primary: true)
        expect_main_rate_refused!(id)
        expect(rates_on(TODAY)).to eq("Regular" => 15, "Kitchen" => 15)
      end

      it "is refused for an older request with nothing captured once the person has a main rate" do
        old = create(:employee_change_request, company: company, employee: employee, requested_by: manager,
          requested_effective_on: TODAY, proposed_changes: { pay_rate: 18.0 }, original_values: { pay_rate: 15.0 })
        employee.employee_wage_rates.create!(label: "Regular", rate: 15, is_primary: true)
        expect_main_rate_refused!(old.id)
      end

      it "is refused, pointing to Raise starts, when another rate was the main one on a backdated start date" do
        shift = employee.employee_wage_rates.create!(label: "Shift", rate: 15, is_primary: true)
        regular = employee.employee_wage_rates.create!(label: "Regular", rate: 15, is_primary: false)
        # Regular became the main rate on Dec 20, before the client asked.
        EmployeeCompensationChangeService.new(employee: Employee.find(employee.id), actor: staff, source: "staff",
          reason: "Spec", effective_on: "2026-12-20",
          wage_rate_edits: [ { id: shift.id, is_primary: false }, { id: regular.id, is_primary: true } ]).call!
        ask!("raise", date: DATES[:past])
        id = request_id
        expect(EmployeeChangeRequest.find(id).original_values.dig("wage_rates", 0, "label")).to eq("Regular")

        approve!(id)
        expect(response).to have_http_status(:conflict), response.body
        expect(approve_error).to eq("Nothing was changed. On Dec 18, 2026, Mia Cruz's main pay rate was a different one from " \
          "the rate the client asked to raise, so payroll wouldn't pay the raise from that day. " \
          "Choose a later date in Raise starts, or refuse this request with a note.")
        approve!(id, effective_on: "2026-12-21")
        expect(response).to have_http_status(:ok), response.body
        expect(pay_on(Date.new(2026, 12, 21))).to eq(18)
        expect(pay_on(Date.new(2026, 12, 20))).to eq(15)
      end

      # Payroll would pay the raise only until that date, then drop it.
      def expect_scheduled_main_rate_refused!(id)
        approve!(id)
        expect(response).to have_http_status(:conflict), response.body
        expect(approve_error).to eq("Nothing was changed. Mia Cruz's main pay rate is already set to change on Jan 5, 2027, " \
          "so payroll would stop paying this raise that day. Review or cancel that change on their pay history first, " \
          "then approve this request, or refuse it with a note.")
        expect(EmployeeChangeRequest.find(id)).to be_pending
        expect(pay_on(TODAY)).to eq(15)
      end

      { "today" => TODAY, "backdated" => DATES[:past], "the day before" => Date.new(2027, 1, 4),
        "the same day" => DATES[:future], "later still" => Date.new(2027, 1, 10) }.each do |label, date|
        it "is refused (raise #{label}) when someone with no wage rates has a main rate starting Jan 5" do
          staff_rate!(label: "Regular", rate: 16, is_primary: true, effective_on: DATES[:future])
          ask!("raise", date: date)
          expect_scheduled_main_rate_refused!(request_id)
        end
      end

      it "is refused when a rate not marked main is due to be replaced by a main one" do
        employee.employee_wage_rates.create!(label: "Kitchen", rate: 15, is_primary: false)
        staff_rate!(label: "Regular", rate: 16, is_primary: true, effective_on: DATES[:future])
        ask!("raise")
        expect_scheduled_main_rate_refused!(request_id)
      end

      it "names the day a main rate ends, not the day the next one starts" do
        regular = employee.employee_wage_rates.create!(label: "Regular", rate: 15, is_primary: true)
        EmployeeCompensationChangeService.new(employee: Employee.find(employee.id), actor: staff, source: "staff",
          reason: "Spec", effective_on: "2027-01-05", wage_rate_edits: [ { id: regular.id, remove: true } ]).call!
        staff_rate!(label: "Lead", rate: 16, is_primary: true, effective_on: Date.new(2027, 1, 10))
        ask!("raise", date: Date.new(2027, 1, 7))
        expect_scheduled_main_rate_refused!(request_id)
      end

      { "no wage rates" => nil, "a main rate" => true }.each do |label, main|
        it "is refused, and saves nothing, when staff type a start before the pay history of someone with #{label}" do
          employee.employee_wage_rates.create!(label: "Regular", rate: 15, is_primary: true) if main
          first = EmployeeCompensationChange.where(employee_id: employee.id).minimum(:effective_on)
          ask!("raise")
          id = request_id
          approve!(id, effective_on: (first - 5).iso8601)
          expect(response).to have_http_status(:conflict), response.body
          day = first.strftime("%b %-d, %Y")
          expect(approve_error).to eq("Nothing was changed. Payroll would pay Mia Cruz the old amount again from #{day}, " \
            "because their pay history has its own entry that day. Choose #{day} or later in Raise starts, or refuse this request with a note.")
          expect(EmployeeChangeRequest.find(id)).to be_pending
          expect(pay_on(first)).to eq(15)
          expect(pay_on(first - 5)).to eq(15)

          approve!(id, effective_on: first.iso8601)
          expect(response).to have_http_status(:ok), response.body
          expect(pay_on(first)).to eq(18)
          expect(pay_on(TODAY)).to eq(18)
        end
      end

      it "is refused when a pay change made in the client's own portal is due later" do
        EmployeeCompensationChangeService.new(employee: Employee.find(employee.id), actor: manager, source: "client_portal",
          reason: "Spec", effective_on: "2027-01-05", pay_rate: 16).call!
        ask!("raise")
        id = request_id
        approve!(id)
        expect(response).to have_http_status(:conflict), response.body
        expect(approve_error).to include("Mia Cruz's pay is already set to change on Jan 5, 2027")
        expect(EmployeeChangeRequest.find(id)).to be_pending
        expect(pay_on(TODAY)).to eq(15)
      end

      it "still goes through when only an extra rate is due to start later" do
        employee.employee_wage_rates.create!(label: "Regular", rate: 15, is_primary: true)
        staff_rate!(label: "Weekend", rate: 20, effective_on: DATES[:future])
        ask!("raise")
        approve!(request_id)
        expect(response).to have_http_status(:ok), response.body
        expect(pay_on(TODAY)).to eq(18)
        expect(pay_on(DATES[:future])).to eq(18)
      end

      it "goes through, keeping the new name, when staff only renamed the main rate" do
        regular = employee.employee_wage_rates.create!(label: "Regular", rate: 15, is_primary: true)
        ask!("raise")
        id = request_id
        EmployeeCompensationChangeService.new(employee: Employee.find(employee.id), actor: staff, source: "staff",
          reason: "Spec", effective_on: "2026-12-10", wage_rate_edits: [ { id: regular.id, label: "Base" } ]).call!
        approve!(id)
        expect(response).to have_http_status(:ok), response.body
        expect(rates_on(TODAY)).to eq("Base" => 18)
        expect(pay_on(TODAY)).to eq(18)
      end

      it "goes through when staff marked the person's only rate as the main one" do
        kitchen = employee.employee_wage_rates.create!(label: "Kitchen", rate: 15, is_primary: false)
        ask!("raise")
        id = request_id
        EmployeeCompensationChangeService.new(employee: Employee.find(employee.id), actor: staff, source: "staff",
          reason: "Spec", effective_on: "2026-12-10", wage_rate_edits: [ { id: kitchen.id, is_primary: true } ]).call!
        approve!(id)
        expect(response).to have_http_status(:ok), response.body
        expect(pay_on(TODAY)).to eq(18)
      end
    end

    describe "B1. another rate staff added doesn't block a backdated raise" do
      it "approves it, changing only the main rate, when staff added the other rate through their own screen" do
        employee.employee_wage_rates.create!(label: "Regular", rate: 15, is_primary: true)
        ask!("raise", date: DATES[:past])
        id = request_id
        staff_rate!(label: "Weekend", rate: 20)
        expect(EmployeeWageRateVersion.where(employee_id: employee.id, source: "staff", effective_on: TODAY)).to exist

        approve!(id)
        expect(response).to have_http_status(:ok), response.body
        expect(rates_on(DATES[:past])).to eq("Regular" => 18)
        expect(rates_on(TODAY)).to eq("Regular" => 18, "Weekend" => 20)
        expect(pay_on(DATES[:past])).to eq(18)
      end

      it "still refuses it when the main rate itself changed after the raise starts" do
        employee.employee_wage_rates.create!(label: "Regular", rate: 15, is_primary: true)
        regular = employee.employee_wage_rates.find_by!(label: "Regular")
        ask!("raise", date: DATES[:past])
        id = request_id
        EmployeeCompensationChangeService.new(employee: Employee.find(employee.id), actor: staff, source: "staff",
          reason: "Spec", effective_on: Date.new(2026, 12, 22).iso8601, wage_rate_edits: [ { id: regular.id, rate: 15.5 } ]).call!
        approve!(id)
        expect(response).to have_http_status(:conflict), response.body
        expect(response.parsed_body).to include("code" => "raise_no_longer_applies")
        expect(approve_error).to include("main pay rate was added or changed after the client asked")
        expect(EmployeeChangeRequest.find(id)).to be_pending
      end

      it "leaves staff's own pay screens counting every rate, as before" do
        employee.employee_wage_rates.create!(label: "Regular", rate: 15, is_primary: true)
        regular = employee.employee_wage_rates.find_by!(label: "Regular")
        staff_rate!(label: "Weekend", rate: 20)
        expect do
          EmployeeCompensationChangeService.new(employee: Employee.find(employee.id), actor: staff, source: "staff",
            reason: "Spec", effective_on: DATES[:past].iso8601, reject_scheduled_conflict: true,
            wage_rate_edits: [ { id: regular.id, rate: 16 } ]).call!
        end.to raise_error(EmployeeCompensationChangeService::ConflictError)
      end
    end

    it "A2. the staff refusal's audit record carries no start date" do
      ask!("raise", date: DATES[:past])
      id = request_id
      patch "/api/v1/admin/employee_change_requests/#{id}/reject", params: { review_notes: "Not this year" }, as: :json
      expect(response).to have_http_status(:ok), response.body
      log = AuditLog.where(action: "employee_change_requests#reject", record_id: id).sole
      expect(log.metadata.except("record_changes")).to eq("employee_id" => employee.id)
      expect(log.metadata.to_json).not_to include(DATES[:past].iso8601, "Not this year")
    end

    it "A3. neither detail page returns how the person was paid when the client asked" do
      ask!("raise")
      id = request_id
      expect(EmployeeChangeRequest.find(id).original_values).to have_key("pay_basis")
      get "/api/v1/admin/employee_change_requests/#{id}"
      expect(response.parsed_body.dig("data", "original_values")).not_to have_key("pay_basis")
      get "/api/v1/client/employee_change_requests/#{id}"
      expect(response.parsed_body.dig("data", "original_values")).not_to have_key("pay_basis")
      expect(response.body).not_to include("pay_basis")
    end

    describe "A4. words" do
      it "names a salary per pay period" do
        ask!("raise")
        id = request_id
        EmployeeCompensationChangeService.new(employee: Employee.find(employee.id), actor: staff, source: "staff",
          reason: "Spec", effective_on: TODAY.iso8601, pay_rate: 1200,
          basis: { employment_type: "salary", salary_type: "per_period" }).call!
        approve!(id)
        expect(response).to have_http_status(:conflict), response.body
        expect(approve_error).to include("changed from hourly to a salary per pay period")
      end

      it "points to Raise starts when a payroll is locked on the date" do
        ask!("raise")
        request = EmployeeChangeRequest.find(request_id)
        allow(EmployeeCompensationChangeService).to receive(:locked_through).and_return(nil)
        expect(EmployeeChangeRequestApprovalCheck.locked_raise_message(request, date: TODAY))
          .to eq("Payroll is already approved or finished on Dec 28, 2026. Choose a later date in Raise starts.")
      end
    end

    describe "B4. staff approve only having seen the warnings for the date they approve" do
      def warnings(id, **params)
        get "/api/v1/admin/employee_change_requests/#{id}", params: params
        response.parsed_body.fetch("data")
      end

      it "gives the warnings for the Raise starts date staff typed, and says which date they're for" do
        payroll!("calculated")
        ask!("raise", date: Date.new(2026, 12, 15))
        id = request_id
        asked = warnings(id)
        expect(asked.fetch("approval_warnings_for")).to eq("2026-12-15")
        expect(asked.fetch("approval_warnings").map { |w| w["code"] }).not_to include("mid_period")

        typed = warnings(id, effective_on: "2026-12-20")
        expect(typed.fetch("approval_warnings_for")).to eq("2026-12-20")
        expect(typed.fetch("approval_warnings").map { |w| w["code"] }).to include("mid_period")
      end

      it "refuses an approval for a typed date whose warning staff didn't see, then approves once they have" do
        payroll!("calculated")
        ask!("raise", date: Date.new(2026, 12, 15))
        id = request_id
        seen = warnings(id).fetch("approval_warnings").map { |w| w["key"] }

        approve!(id, effective_on: "2026-12-20", seen_warnings: seen)
        expect(response).to have_http_status(:conflict), response.body
        body = response.parsed_body
        expect(body).to include("code" => "warnings_changed", "approval_warnings_for" => "2026-12-20")
        expect(body.fetch("error")).to start_with("Nothing was changed. Something changed since you opened this request.")
        expect(body.fetch("approval_warnings").map { |w| w["code"] }).to include("mid_period")
        expect(EmployeeChangeRequest.find(id)).to be_pending
        expect(pay_on(TODAY)).to eq(15)

        approve!(id, effective_on: "2026-12-20", seen_warnings: body.fetch("approval_warnings").map { |w| w["key"] })
        expect(response).to have_http_status(:ok), response.body
        expect(pay_on(Date.new(2026, 12, 20))).to eq(18)
      end

      it "doesn't ask again when only the wording changed, such as a corrected name" do
        payroll!("calculated")
        ask!("raise", date: Date.new(2026, 12, 20))
        id = request_id
        before = warnings(id).fetch("approval_warnings")
        expect(before.map { |w| w["key"] }.uniq.size).to eq(before.size)
        company.update!(name: "Coral Lantern Kitchens")
        Employee.where(id: employee.id).update_all(last_name: "Cruz-Reyes")
        approve!(id, seen_warnings: before.map { |w| w["key"] })
        expect(response).to have_http_status(:ok), response.body
      end

      it "refuses a leaving when a payroll was calculated after staff opened it" do
        ask!("termination", date: DATES[:past])
        id = request_id
        seen = warnings(id).fetch("approval_warnings").map { |w| w["key"] }
        expect(seen).to be_empty
        payroll!("calculated")

        approve!(id, seen_warnings: seen)
        expect(response).to have_http_status(:conflict), response.body
        expect(response.parsed_body).to include("code" => "warnings_changed", "approval_warnings_for" => "2026-12-18")
        expect(Employee.find(employee.id).status).to eq("active")
      end

      it "refuses a return the same way, with no warnings sent at all" do
        leave!(employee, on: Date.new(2026, 12, 1))
        create(:pay_period, company: company, start_date: Date.new(2026, 12, 15), end_date: TODAY,
          pay_date: Date.new(2027, 1, 2), status: "calculated")
        ask!("rehire", date: DATES[:past])
        approve!(request_id, seen_warnings: nil)
        expect(response).to have_http_status(:conflict), response.body
        expect(Employee.find(employee.id).status).to eq("terminated")
      end
    end

    it "B5. staff see the date an approved raise really started" do
      payroll!("finished")
      ask!("raise", date: DATES[:past])
      id = request_id
      approve!(id, effective_on: "2026-12-29")
      expect(response).to have_http_status(:ok), response.body
      get "/api/v1/admin/employee_change_requests/#{id}"
      expect(response.parsed_body.fetch("data")).to include("requested_effective_on" => "2026-12-18",
        "applied_effective_on" => "2026-12-29")
    end
  end
end
