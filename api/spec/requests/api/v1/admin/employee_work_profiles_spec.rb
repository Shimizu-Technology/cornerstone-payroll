# frozen_string_literal: true

require "rails_helper"

RSpec.describe "Api::V1::Admin::EmployeeWorkProfiles", type: :request do
  let(:company) { create(:company) }
  let(:employee) { create(:employee, :salary, company: company, department: nil, hire_date: Date.new(2026, 1, 1)) }
  let(:manager) { create(:user, company: company, organization: company.organization, role: :manager) }
  let(:accountant) { create(:user, company: company, organization: company.organization, role: :accountant) }
  let(:current_user) { manager }

  before do
    allow_any_instance_of(Api::V1::Admin::EmployeeWorkProfilesController)
      .to receive(:current_company_id).and_return(company.id)
    allow_any_instance_of(Api::V1::Admin::EmployeeWorkProfilesController)
      .to receive(:current_user).and_return(current_user)
  end

  describe "POST /api/v1/admin/employees/:employee_id/work_profiles" do
    let(:params) do
      {
        work_profile: {
          effective_on: "2026-01-01",
          pay_basis: "salary",
          overtime_status: "exempt",
          exemption_category: "administrative",
          exemption_reason: "Employer confirmed the applicable duties and salary basis tests.",
          standard_weekly_hours: 40,
          timekeeping_mode: "schedule_with_exceptions",
          source: "operator_confirmed",
          notes: "Confirmed from the employer's written policy.",
          daily_schedule: {
            sunday: 0, monday: 8, tuesday: 8, wednesday: 8,
            thursday: 8, friday: 8, saturday: 0
          }
        }
      }
    end

    it "creates an effective-dated profile for a manager" do
      expect {
        post "/api/v1/admin/employees/#{employee.id}/work_profiles", params: params
      }.to change(EmployeeWorkProfile, :count).by(1)

      expect(response).to have_http_status(:created)
      expect(response.parsed_body.dig("data", "confirmed_by_name")).to eq(manager.name)
      expect(response.parsed_body.dig("data", "notes")).to eq("Confirmed from the employer's written policy.")
    end

    it "requires and returns the covered-hours basis for nonexempt salary" do
      nonexempt_params = params.deep_dup
      nonexempt_params[:work_profile].merge!(
        overtime_status: "nonexempt",
        exemption_category: nil,
        exemption_reason: nil,
        salary_covers_weekly_hours: 40,
        salary_coverage_reason: "Employer confirmed the salary covers 40 straight-time hours."
      )

      post "/api/v1/admin/employees/#{employee.id}/work_profiles", params: nonexempt_params

      expect(response).to have_http_status(:created)
      expect(response.parsed_body.dig("data", "salary_covers_weekly_hours").to_f).to eq(40.0)
      expect(response.parsed_body.dig("data", "salary_coverage_reason")).to match(/40 straight-time hours/)
    end

    it "rejects nonexempt salary when the compensation basis was not confirmed" do
      nonexempt_params = params.deep_dup
      nonexempt_params[:work_profile].merge!(
        overtime_status: "nonexempt",
        exemption_category: nil,
        exemption_reason: nil
      )

      post "/api/v1/admin/employees/#{employee.id}/work_profiles", params: nonexempt_params

      expect(response).to have_http_status(:unprocessable_content)
      expect(response.parsed_body.dig("details", "salary_covers_weekly_hours").join(" ")).to match(/must be confirmed/i)
    end

    context "when signed in as an accountant" do
      let(:current_user) { accountant }

      it "does not permit changing salary work rules" do
        expect {
          post "/api/v1/admin/employees/#{employee.id}/work_profiles", params: params
        }.not_to change(EmployeeWorkProfile, :count)

        expect(response).to have_http_status(:forbidden)
      end
    end
  end

  describe "GET /api/v1/admin/employees/:employee_id/work_profiles" do
    before do
      create(
        :employee_work_profile,
        employee: employee,
        confirmed_by: manager,
        notes: "Restricted employer confirmation detail"
      )
    end

    it "returns restricted setup notes to managers" do
      get "/api/v1/admin/employees/#{employee.id}/work_profiles"

      expect(response).to have_http_status(:ok)
      expect(response.parsed_body.dig("data", 0, "notes")).to eq("Restricted employer confirmation detail")
    end

    context "when signed in as an accountant" do
      let(:current_user) { accountant }

      it "redacts restricted setup notes" do
        get "/api/v1/admin/employees/#{employee.id}/work_profiles"

        expect(response).to have_http_status(:ok)
        expect(response.parsed_body.dig("data", 0)).not_to have_key("notes")
      end
    end
  end

  describe "POST /api/v1/admin/employees/:employee_id/work_profiles/:id/confirm" do
    let(:org_admin) { create(:user, company: company, organization: company.organization, role: :org_admin) }
    let!(:copy) do
      create(:employee_work_profile, employee: employee, overtime_status: "needs_review", exemption_category: nil, exemption_reason: nil,
        confirmation_status: "needs_confirmation", confirmed_by: nil, confirmed_at: nil, source: "production_migration")
    end
    let(:decision) do
      { overtime_status: "exempt", exemption_category: "administrative",
        exemption_reason: "Owner confirmed the administrative duties and salary tests." }
    end

    def confirm_in_place!(employee_id: employee.id, expected: copy.id, work_profile: decision)
      post "/api/v1/admin/employees/#{employee_id}/work_profiles/#{copy.id}/confirm",
        params: { work_profile: work_profile, expected_current_profile_id: expected }, as: :json
    end

    it "confirms the profile in place for a manager and audits before and after" do
      confirm_in_place!

      expect(response).to have_http_status(:ok)
      expect(response.parsed_body.dig("data", "id")).to eq(copy.id)
      expect(copy.reload).to have_attributes(effective_on: Date.new(2026, 1, 1), confirmation_status: "confirmed",
        overtime_status: "exempt", exemption_category: "administrative", confirmed_by_id: manager.id)
      audit = AuditLog.find_by!(action: "employee_work_profiles#confirm", record_id: copy.id)
      expect(audit.metadata).to include("confirmed_in_place" => true, "effective_on" => "2026-01-01")
      expect(audit.metadata["changed_fields"]).to include("confirmation_status", "overtime_status", "exemption_category")
      expect(audit.metadata.dig("before", "overtime_status")).to eq("needs_review")
      expect(audit.metadata.dig("after", "exemption_category")).to eq("administrative")
    end

    it "keeps note text out of the audit, recording only that notes changed" do
      copy.update_columns(notes: "Restricted lifecycle note before")

      confirm_in_place!(work_profile: decision.merge(notes: "Restricted lifecycle note after"))

      expect(response).to have_http_status(:ok)
      audit = AuditLog.find_by!(action: "employee_work_profiles#confirm", record_id: copy.id)
      expect(audit.metadata.to_json).not_to include("Restricted lifecycle note")
      expect(audit.metadata).to include("notes_changed" => true)
      expect(audit.metadata["changed_fields"]).to include("notes")
      expect(audit.metadata["before"].keys + audit.metadata["after"].keys).not_to include("notes")
    end

    it "takes the payroll commit lock order (organization, then company) before the worker and the usage read" do
      sql = []
      counter = ->(*, payload) { sql << payload[:sql] unless payload[:name] == "SCHEMA" }
      ActiveSupport::Notifications.subscribed(counter, "sql.active_record") { confirm_in_place! }

      expect(response).to have_http_status(:ok)
      order = [
        sql.index { |q| q.match?(/FROM "organizations".*FOR SHARE/m) },
        sql.index { |q| q.match?(/FROM "companies".*FOR SHARE/m) },
        sql.index { |q| q.match?(/FROM "employees".*FOR UPDATE/m) },
        sql.index { |q| q.include?(%(FROM "payroll_items")) }
      ]
      expect(order).to all(be_an(Integer))
      expect(order).to eq(order.sort)
    end

    it "keeps the needs-review and exemption-category rules" do
      confirm_in_place!(work_profile: { overtime_status: "needs_review" })
      expect(response).to have_http_status(:unprocessable_content)

      confirm_in_place!(work_profile: decision.merge(exemption_category: "manager"))
      expect(response).to have_http_status(:unprocessable_content)
      expect(response.parsed_body["error"]).to match(/listed exemption category/)
      expect(copy.reload.confirmation_status).to eq("needs_confirmation")
    end

    it "answers a stale current profile with 409" do
      confirm_in_place!(expected: copy.id + 1000)

      expect(response).to have_http_status(:conflict)
      expect(response.parsed_body["code"]).to eq("stale_work_profile")
      expect(copy.reload.confirmation_status).to eq("needs_confirmation")
    end

    it "answers a worker from another company with 404" do
      outsider = create(:employee, company: create(:company, organization: company.organization), department: nil)

      confirm_in_place!(employee_id: outsider.id)

      expect(response).to have_http_status(:not_found)
      expect(copy.reload.confirmation_status).to eq("needs_confirmation")
    end

    %w[manager viewer].each do |level|
      context "when signed in as a client #{level == 'manager' ? 'admin' : level}" do
        let(:current_user) { create(:user, :with_client_assignment, company: company, role: "client", client_access_level: level) }

        it "is forbidden" do
          confirm_in_place!

          expect(response).to have_http_status(:forbidden)
          expect(copy.reload.confirmation_status).to eq("needs_confirmation")
        end
      end
    end

    context "when signed in as an accountant without client management" do
      let(:current_user) { accountant }

      it "is forbidden" do
        confirm_in_place!

        expect(response).to have_http_status(:forbidden)
      end
    end
  end
end
