# frozen_string_literal: true

require "rails_helper"

RSpec.describe "Api::V1::Admin::EmployeeWorkProfileReviews", type: :request do
  let(:company) { create(:company) }
  let(:manager) { create(:user, company: company, organization: company.organization, role: :manager, name: "Mara Manager") }
  let(:accountant) { create(:user, company: company, organization: company.organization, role: :accountant, name: "Abe Accountant") }
  let(:current_user) { manager }

  let!(:hourly) do
    create(:employee, company: company, department: nil, first_name: "Hana", last_name: "Hourly",
      employment_type: "hourly", pay_rate: 18.5, hire_date: Date.new(2026, 3, 2))
  end
  let!(:salaried) do
    create(:employee, :salary, company: company, department: nil, first_name: "Sam", last_name: "Salary",
      hire_date: Date.new(2026, 1, 5))
  end
  let!(:confirmed) do
    create(:employee, company: company, department: nil, first_name: "Cora", last_name: "Confirmed",
      employment_type: "hourly", hire_date: Date.new(2025, 6, 1))
  end
  let!(:inactive) do
    create(:employee, company: company, department: nil, first_name: "Ina", last_name: "Inactive", status: "inactive")
  end

  before do
    create(:employee_work_profile, employee: confirmed, confirmed_by: manager)
    allow_any_instance_of(Api::V1::Admin::EmployeeWorkProfileReviewsController)
      .to receive(:current_company_id).and_return(company.id)
    allow_any_instance_of(Api::V1::Admin::EmployeeWorkProfileReviewsController)
      .to receive(:current_user).and_return(current_user)
  end

  def hourly_fields(overrides = {})
    {
      effective_on: "2026-03-02", pay_basis: "hourly", overtime_status: "nonexempt",
      timekeeping_mode: "manual", source: "operator_confirmed"
    }.merge(overrides)
  end

  def exempt_salary_fields(overrides = {})
    {
      effective_on: "2026-01-05", pay_basis: "salary", overtime_status: "exempt",
      exemption_category: "administrative",
      exemption_reason: "Owner confirmed the administrative duties and salary tests.",
      standard_weekly_hours: 40, timekeeping_mode: "schedule_with_exceptions", source: "operator_confirmed",
      daily_schedule: { sunday: 0, monday: 8, tuesday: 8, wednesday: 8, thursday: 8, friday: 8, saturday: 0 }
    }.merge(overrides)
  end

  def confirm!(rows)
    post "/api/v1/admin/employee_work_profile_reviews/confirm", params: { rows: rows }, as: :json
  end

  describe "GET /api/v1/admin/employee_work_profile_reviews" do
    it "lists active workers with their status and a suggestion for anyone not confirmed" do
      get "/api/v1/admin/employee_work_profile_reviews"

      expect(response).to have_http_status(:ok)
      data = response.parsed_body["data"]
      rows = data["rows"].index_by { |row| row["employee_id"] }
      expect(rows.keys).to contain_exactly(hourly.id, salaried.id, confirmed.id)
      expect(data["counts"]).to eq("suggested" => 2, "confirmed" => 1)
      expect(data["can_confirm"]).to be(true)

      hourly_row = rows.fetch(hourly.id)
      expect(hourly_row["status"]).to eq("suggested")
      expect(hourly_row["current_profile"]).to be_nil
      expect(hourly_row["pay_rate"].to_d).to eq(18.5.to_d)
      expect(hourly_row["suggestion"]).to include(
        "effective_on" => "2026-03-02", "pay_basis" => "hourly", "overtime_status" => "nonexempt",
        "timekeeping_mode" => "manual"
      )

      salary_suggestion = rows.fetch(salaried.id)["suggestion"]
      expect(salary_suggestion).to include(
        "pay_basis" => "salary", "overtime_status" => "needs_review",
        "timekeeping_mode" => "schedule_with_exceptions", "effective_on" => "2026-01-05"
      )
      expect(salary_suggestion["standard_weekly_hours"]).to eq(40)
      expect(salary_suggestion["daily_schedule"]["monday"]).to eq(8)

      confirmed_row = rows.fetch(confirmed.id)
      expect(confirmed_row["status"]).to eq("confirmed")
      expect(confirmed_row["suggestion"]).to be_nil
      expect(confirmed_row["current_profile"]["confirmed_by_name"]).to eq("Mara Manager")
    end

    it "saves nothing while listing" do
      expect { get "/api/v1/admin/employee_work_profile_reviews" }.not_to change(EmployeeWorkProfile, :count)
    end

    it "marks a confirmed profile whose overtime status still needs review as needing confirmation" do
      create(:employee_work_profile, employee: salaried, overtime_status: "needs_review", exemption_category: nil,
        exemption_reason: nil, effective_on: Date.new(2026, 1, 5))

      get "/api/v1/admin/employee_work_profile_reviews"

      row = response.parsed_body.dig("data", "rows").find { |r| r["employee_id"] == salaried.id }
      expect(row["status"]).to eq("needs_confirmation")
      expect(row["status_reason"]).to match(/overtime status still needs review/i)
      expect(row["earliest_effective_on"]).to eq("2026-01-06")
      expect(row["suggestion"]).to include("effective_on" => "2026-01-06", "overtime_status" => "needs_review")
    end

    context "when signed in as an accountant without client management" do
      let(:current_user) { accountant }

      it "can read the list but is told it cannot confirm" do
        get "/api/v1/admin/employee_work_profile_reviews"

        expect(response).to have_http_status(:ok)
        expect(response.parsed_body.dig("data", "can_confirm")).to be(false)
      end
    end
  end

  describe "POST /api/v1/admin/employee_work_profile_reviews/confirm" do
    it "confirms every row in one go and audits each profile like the single endpoint" do
      expect {
        confirm!([
          { employee_id: hourly.id, work_profile: hourly_fields },
          { employee_id: salaried.id, work_profile: exempt_salary_fields }
        ])
      }.to change(EmployeeWorkProfile, :count).by(2)

      expect(response).to have_http_status(:ok)
      confirmed_ids = response.parsed_body.dig("data", "confirmed").map { |row| row["employee_id"] }
      expect(confirmed_ids).to contain_exactly(hourly.id, salaried.id)

      [ hourly, salaried ].each do |employee|
        profile = employee.employee_work_profiles.find_by!(ends_on: nil)
        expect(profile).to have_attributes(confirmation_status: "confirmed", confirmed_by_id: manager.id, source: "operator_confirmed")
      end
      expect(salaried.employee_work_profiles.first.exemption_category).to eq("administrative")

      audits = AuditLog.where(action: "employee_work_profiles#create").order(:id)
      expect(audits.size).to eq(2)
      expect(audits.map(&:record_id).map(&:to_i)).to match_array(EmployeeWorkProfile.where(employee: [ hourly, salaried ]).ids)
      expect(audits.map(&:subject_name)).to contain_exactly("Hana Hourly", "Sam Salary")
      audits.each do |audit|
        expect(audit.record_type).to eq("employee_work_profiles")
        expect(audit.company_id).to eq(company.id)
        expect(audit.metadata["bulk_confirmation"]).to be(true)
        expect(audit.metadata["changed_fields"]).to include("work_profile.overtime_status", "work_profile.effective_on")
      end
      expect(AuditLog.where(action: "employee_work_profile_reviews#confirm")).to be_empty
    end

    it "closes a current unconfirmed profile the same way the single endpoint does" do
      old = create(:employee_work_profile, employee: salaried, overtime_status: "needs_review", exemption_category: nil,
        exemption_reason: nil, effective_on: Date.new(2026, 1, 5))

      confirm!([ { employee_id: salaried.id, work_profile: exempt_salary_fields(effective_on: "2026-01-06") } ])

      expect(response).to have_http_status(:ok)
      expect(old.reload.ends_on).to eq(Date.new(2026, 1, 5))
      expect(salaried.employee_work_profiles.find_by!(ends_on: nil).overtime_status).to eq("exempt")
    end

    it "saves nothing when one row fails, and returns that row's error" do
      expect {
        confirm!([
          { employee_id: hourly.id, work_profile: hourly_fields },
          { employee_id: salaried.id, work_profile: exempt_salary_fields(exemption_reason: "short") }
        ])
      }.not_to change(EmployeeWorkProfile, :count)

      expect(response).to have_http_status(:unprocessable_content)
      body = response.parsed_body
      expect(body["error"]).to match(/nothing was saved/i)
      expect(body["row_errors"].size).to eq(1)
      expect(body["row_errors"].first["employee_id"]).to eq(salaried.id)
      expect(body["row_errors"].first.dig("details", "exemption_reason")).to be_present
      expect(AuditLog.where(action: "employee_work_profiles#create")).to be_empty
    end

    it "keeps the single path's exemption rules: an hourly worker cannot be exempt" do
      confirm!([ { employee_id: hourly.id, work_profile: hourly_fields(overtime_status: "exempt", exemption_category: "administrative", exemption_reason: "Reviewed by the owner in December.") } ])

      expect(response).to have_http_status(:unprocessable_content)
      expect(response.parsed_body.dig("row_errors", 0, "details", "overtime_status").join).to match(/cannot be exempt/)
    end

    it "keeps the single path's date rule and reports every failing row" do
      confirm!([
        { employee_id: confirmed.id, work_profile: hourly_fields(effective_on: "2025-06-01") },
        { employee_id: hourly.id, work_profile: hourly_fields(pay_basis: "salary") },
        { employee_id: inactive.id, work_profile: hourly_fields }
      ])

      expect(response).to have_http_status(:unprocessable_content)
      errors = response.parsed_body["row_errors"].index_by { |row| row["employee_id"] }
      expect(errors.keys).to contain_exactly(confirmed.id, hourly.id, inactive.id)
      expect(errors[confirmed.id]["error"]).to match(/must begin after the current profile/)
      expect(errors[hourly.id]["details"]["pay_basis"].join).to match(/must match/)
      expect(errors[inactive.id]["error"]).to match(/no longer active/)
    end

    it "rejects a worker listed twice and an empty request" do
      confirm!([ { employee_id: hourly.id, work_profile: hourly_fields }, { employee_id: hourly.id, work_profile: hourly_fields } ])
      expect(response).to have_http_status(:unprocessable_content)
      expect(response.parsed_body["row_errors"].map { |row| row["error"] }.uniq).to eq([ "This worker is listed more than once." ])

      confirm!([])
      expect(response).to have_http_status(:unprocessable_content)
      expect(EmployeeWorkProfile.where(employee: hourly)).to be_empty
    end

    it "does not confirm a worker from another company" do
      outsider = create(:employee, company: create(:company, organization: company.organization), department: nil)

      confirm!([ { employee_id: outsider.id, work_profile: hourly_fields } ])

      expect(response).to have_http_status(:unprocessable_content)
      expect(EmployeeWorkProfile.where(employee: outsider)).to be_empty
    end

    context "when signed in as an accountant without client management" do
      let(:current_user) { accountant }

      it "is forbidden and saves nothing" do
        expect {
          confirm!([ { employee_id: hourly.id, work_profile: hourly_fields } ])
        }.not_to change(EmployeeWorkProfile, :count)

        expect(response).to have_http_status(:forbidden)
      end
    end

    context "when signed in as a client manager (accountant with client management for this company)" do
      let(:current_user) { accountant }

      let(:org_admin) { create(:user, company: company, organization: company.organization, role: :org_admin) }

      before { CompanyAssignment.create!(user: accountant, company: company, granted_by: org_admin, client_management: true) }

      it "can see it may confirm, and confirms" do
        get "/api/v1/admin/employee_work_profile_reviews"
        expect(response.parsed_body.dig("data", "can_confirm")).to be(true)

        confirm!([ { employee_id: hourly.id, work_profile: hourly_fields } ])

        expect(response).to have_http_status(:ok)
        expect(hourly.employee_work_profiles.find_by!(ends_on: nil).confirmed_by_id).to eq(accountant.id)
        expect(AuditLog.where(action: "employee_work_profiles#create").count).to eq(1)
      end
    end
  end
end
