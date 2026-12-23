# frozen_string_literal: true

require "rails_helper"

# docs/certified-payroll/BUILD_PLAN.md CP-1.4b: the one-time Copeland Act
# classification screen. Dark like the rest of certified payroll setup.
RSpec.describe "Certified payroll deduction classification", type: :request do
  include EmployeeLinkHelpers
  include ActiveSupport::Testing::TimeHelpers

  let(:key) { ModuleSwitch::CERTIFIED_PAYROLL_KEY }
  let(:organization) { create(:organization) }
  let(:company) { create_live_demo_company(organization: organization) }
  let(:real_company) { create(:company, organization: organization) }
  let(:admin) { create(:user, company: company, organization: organization, role: "super_admin", clerk_id: "user_cpd_admin") }
  let(:accountant) do
    create(:user, company: company, organization: organization, role: "accountant", clerk_id: "user_cpd_acct").tap do |user|
      create(:company_assignment, company: company, user: user, granted_by: admin)
    end
  end
  let(:base) { "/api/v1/admin/certified_payroll" }
  let(:worker) { create(:employee, company: company, first_name: "Ana", last_name: "Reyes") }
  let!(:garnishment) { DeductionType.create!(company: company, name: "Wage garnishment", category: "post_tax", sub_category: "garnishment") }
  let!(:tools) { DeductionType.create!(company: company, name: "Tool purchase", category: "post_tax", sub_category: "other") }
  let!(:medical) { DeductionType.create!(company: company, name: "Medical", category: "post_tax", sub_category: "insurance") }
  let!(:match) { DeductionType.create!(company: company, name: "Employer match", category: "employer_contribution", sub_category: "retirement") }
  let!(:medical_deduction) { EmployeeDeduction.create!(employee: worker, deduction_type: medical, amount: 30) }

  def headers(user, target: company)
    bearer(user.clerk_id, fva: [ 1, 1 ], two_factor_enabled: true).merge("X-Company-Id" => target.id.to_s)
  end

  def open_switch!(target = company)
    CompanyModuleSwitch.create!(company: target, key: key, turned_on_at: Time.current, turned_on_by: admin)
  end

  it "answers 403 module_off while the switch is off, and for a real company, and changes nothing" do
    [ [ :get, "#{base}/deductions", nil ], [ :patch, "#{base}/deductions/#{tools.id}", { copeland_category: "restricted" } ],
      [ :patch, "#{base}/deduction_authorizations/#{medical_deduction.id}", { written_authorization_on_file_on: "2026-06-01" } ] ]
      .each do |verb, path, body|
        send(verb, path, params: body, headers: headers(admin), as: :json)
        expect(response).to have_http_status(:forbidden)
        expect(response.parsed_body).to include("code" => "module_off")
      end
    CompanyModuleSwitch.create!(company: real_company, key: key, turned_on_at: Time.current, turned_on_by: admin)
    real_admin = create(:user, company: real_company, organization: organization, role: "super_admin", clerk_id: "user_cpd_real")
    get "#{base}/deductions", headers: headers(real_admin, target: real_company)
    expect(response).to have_http_status(:forbidden)
    expect(tools.reload.copeland_category).to eq("unclassified")
    expect(AuditLog.where("action LIKE 'certified_payroll_deduction%'").count).to eq(0)
  end

  describe "with the switch open" do
    before { open_switch! }

    it "lists every employee deduction type unclassified, with a suggestion, and leaves employer contributions out" do
      get "#{base}/deductions", headers: headers(admin)
      expect(response).to have_http_status(:ok)
      rows = response.parsed_body.fetch("deduction_types").index_by { |row| row["name"] }
      expect(rows.keys).to eq([ "Medical", "Tool purchase", "Wage garnishment" ])
      expect(rows.values.map { |row| row["copeland_category"] }.uniq).to eq([ "unclassified" ])
      expect(rows.dig("Wage garnishment", "suggestion", "category")).to eq("statutory")
      expect(rows.dig("Tool purchase", "suggestion", "category")).to eq("restricted")
      expect(rows.dig("Medical", "suggestion")).to include("category" => "permitted_3_5", "written_authorization_required" => true)
      expect(rows.dig("Medical", "employee_deductions")).to eq([
        { "id" => medical_deduction.id, "employee_name" => "Ana Reyes", "active" => true, "written_authorization_on_file_on" => nil }
      ])
      expect(response.parsed_body).to include("can_manage" => true)
    end

    it "saves a class with an audit row, and refuses a DOL-approved class without a reference" do
      patch "#{base}/deductions/#{medical.id}", params: { copeland_category: "permitted_3_5", written_authorization_required: true },
        headers: headers(admin), as: :json
      expect(response).to have_http_status(:ok)
      expect(medical.reload).to have_attributes(copeland_category: "permitted_3_5", written_authorization_required: true)
      log = AuditLog.where(action: "certified_payroll_deduction_type#classify", record_id: medical.id).sole
      expect(log.metadata["after_values"]).to include("copeland_category" => "permitted_3_5")

      patch "#{base}/deductions/#{tools.id}", params: { copeland_category: "dol_approved_3_6" }, headers: headers(admin), as: :json
      expect(response).to have_http_status(:unprocessable_entity)
      expect(tools.reload.copeland_category).to eq("unclassified")
    end

    it "refuses an expiry that isn't a real date and keeps the saved one (CodeRabbit)" do
      tools.update!(copeland_category: "restricted", dol_approval_reference: "WHD-3.6-0002", dol_approval_expires_on: Date.new(2026, 6, 30))
      patch "#{base}/deductions/#{tools.id}", params: { copeland_category: "restricted", dol_approval_reference: "WHD-3.6-0002",
        dol_approval_expires_on: "2026-02-30" }, headers: headers(admin), as: :json
      expect(response).to have_http_status(:unprocessable_entity)
      expect(response.parsed_body.dig("details", "dol_approval_expires_on")).to include("isn't a valid date (use YYYY-MM-DD)")
      expect(tools.reload.dol_approval_expires_on).to eq(Date.new(2026, 6, 30))
    end

    it "records a worker's written authorization date, never in the future" do
      travel_to(Time.find_zone("Pacific/Guam").parse("2026-06-10 10:00")) do
        patch "#{base}/deduction_authorizations/#{medical_deduction.id}", params: { written_authorization_on_file_on: "2026-06-11" },
          headers: headers(admin), as: :json
        expect(response).to have_http_status(:unprocessable_entity)
        expect(response.parsed_body["error"]).to eq("The authorization date can't be in the future.")

        patch "#{base}/deduction_authorizations/#{medical_deduction.id}", params: { written_authorization_on_file_on: "2026-06-01" },
          headers: headers(admin), as: :json
        expect(response).to have_http_status(:ok)
      end
      expect(medical_deduction.reload.written_authorization_on_file_on).to eq(Date.new(2026, 6, 1))
      expect(AuditLog.where(action: "certified_payroll_deduction_authorization#update").sole.subject_name).to eq("Ana Reyes: Medical")
    end

    it "lets payroll operations read but not change classes" do
      get "#{base}/deductions", headers: headers(accountant)
      expect(response).to have_http_status(:ok)
      patch "#{base}/deductions/#{tools.id}", params: { copeland_category: "restricted" }, headers: headers(accountant), as: :json
      expect(response).to have_http_status(:forbidden)
      expect(tools.reload.copeland_category).to eq("unclassified")
    end
  end
end
