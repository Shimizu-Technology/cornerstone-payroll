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

  def approve!(request_id, **params)
    patch "/api/v1/admin/employee_change_requests/#{request_id}/approve", params: params, as: :json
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
end
