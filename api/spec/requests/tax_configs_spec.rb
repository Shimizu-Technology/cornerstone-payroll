# frozen_string_literal: true

require "rails_helper"

RSpec.describe "Tax Configs Admin API", type: :request do
  let!(:company) { create(:company, name: "Tax Config Staff HQ") }
  let!(:admin_user) do
    User.create!(
      company: company,
      email: "tax-admin@example.com",
      name: "Tax Admin",
      role: "admin",
      active: true
    )
  end
  let!(:accountant_user) do
    User.create!(
      company: company,
      email: "tax-accountant@example.com",
      name: "Tax Accountant",
      role: "accountant",
      active: true
    )
  end

  before do
    allow_any_instance_of(Api::V1::Admin::TaxConfigsController).to receive(:current_user).and_return(admin_user)
    allow_any_instance_of(Api::V1::Admin::TaxConfigsController).to receive(:current_user_id).and_return(admin_user.id)
  end

  describe "POST /api/v1/admin/tax_configs/:id/verify" do
    let!(:config) { create(:annual_tax_config, tax_year: 2027, verification_status: "draft") }

    it "rejects accountants even with source evidence" do
      allow_any_instance_of(Api::V1::Admin::TaxConfigsController).to receive(:current_user).and_return(accountant_user)
      post "/api/v1/admin/tax_configs/#{config.id}/verify", params: { source_note: "Synthetic source" }
      expect(response).to have_http_status(:forbidden)
      expect(config.reload.verification_status).to eq("draft")
    end

    it "requires a source note" do
      post "/api/v1/admin/tax_configs/#{config.id}/verify", params: { source_note: " " }
      expect(response).to have_http_status(:unprocessable_entity)
      expect(response.parsed_body["error"]).to include("source note")
    end

    it "verifies an organization admin's reviewed 2026 draft and audits the source" do
      prior_config = create(:annual_tax_config, tax_year: 2026, verification_status: "draft")
      admin_user.update!(role: "org_admin")
      FilingStatusConfig::FILING_STATUSES.each do |status|
        filing = create(:filing_status_config, annual_tax_config: prior_config, filing_status: status)
        create(:tax_bracket, filing_status_config: filing, bracket_order: 1, max_income: nil)
      end
      prior_config.invalidate_verification!
      post "/api/v1/admin/tax_configs/#{prior_config.id}/verify", params: { source_note: "Synthetic January rehearsal: https://www.ssa.gov/oact/COLA/cbb.html", reviewed_digest: prior_config.reload.review_digest }
      expect(response).to have_http_status(:ok)
      expect(prior_config.reload.verified_by).to eq(admin_user.id.to_s)
      expect(prior_config.audit_logs.last.new_value).to include("Synthetic January rehearsal")
    end

    it "returns a usable error and leaves a reviewed 2027 draft unverified" do
      FilingStatusConfig::FILING_STATUSES.each do |status|
        filing = create(:filing_status_config, annual_tax_config: config, filing_status: status)
        create(:tax_bracket, filing_status_config: filing, bracket_order: 1, max_income: nil)
      end

      expect {
        post "/api/v1/admin/tax_configs/#{config.id}/verify",
          params: { source_note: "Reviewed standard schedules", reviewed_digest: config.review_digest }
      }.not_to change { config.audit_logs.count }
      expect(response).to have_http_status(:unprocessable_entity)
      expect(response.parsed_body.fetch("error")).to include("final Worksheet 1A manifest before verification")
      expect(config.reload).not_to be_verified
    end

    it "returns the unsupported-year error and leaves a reviewed 2028 draft unverified" do
      later = create(:annual_tax_config, tax_year: 2028, verification_status: "draft")
      FilingStatusConfig::FILING_STATUSES.each do |status|
        filing = create(:filing_status_config, annual_tax_config: later, filing_status: status)
        create(:tax_bracket, filing_status_config: filing, bracket_order: 1, max_income: nil)
      end

      expect {
        post "/api/v1/admin/tax_configs/#{later.id}/verify",
          params: { source_note: "Reviewed standard schedules", reviewed_digest: later.reload.review_digest }
      }.not_to change { later.audit_logs.count }
      expect(response).to have_http_status(:unprocessable_entity)
      expect(response.parsed_body.fetch("error")).to include("2028 withholding can't be verified yet", "Contact Shimizu Technology")
      expect(later.reload).not_to be_verified
    end

    it "does not accept verification through the ordinary update endpoint" do
      patch "/api/v1/admin/tax_configs/#{config.id}", params: { verification_status: "verified", verified_by: admin_user.id }
      expect(response).to have_http_status(:ok)
      expect(config.reload).not_to be_verified
    end

    it "returns prior-year values for admin comparison" do
      previous = create(:annual_tax_config, tax_year: 2026)
      get "/api/v1/admin/tax_configs/#{config.id}"
      expect(response.parsed_body.dig("previous_year", "id")).to eq(previous.id)
      expect(response.parsed_body.dig("tax_config", "verification_status")).to eq("draft")
      expect(response.parsed_body.dig("tax_config", "verification_hold_message")).to be_nil
      expect(response.parsed_body.dig("previous_year", "verification_hold_message")).to be_nil
    end

    it "returns the unsupported-year hold message for 2028" do
      later = create(:annual_tax_config, tax_year: 2028, verification_status: "draft")
      get "/api/v1/admin/tax_configs/#{later.id}"
      expect(response.parsed_body.dig("tax_config", "verification_status")).to eq("draft")
      expect(response.parsed_body.dig("tax_config", "verification_hold_message")).to eq(AnnualTaxConfig.unverified_message(2028))
      expect(response.parsed_body.dig("tax_config", "verification_hold_message")).to include("2028 withholding can't be verified yet")
    end
  end

  describe "verification from two administrator sessions" do
    %w[fica withholding].each do |change|
      it "rejects a stale review after another admin changes #{change}, then permits a fresh review" do
        config = create(:annual_tax_config, tax_year: 2026, verification_status: "draft", ss_wage_base: 184_500)
        FilingStatusConfig::FILING_STATUSES.each do |status|
          filing = create(:filing_status_config, annual_tax_config: config, filing_status: status)
          create(:tax_bracket, filing_status_config: filing, bracket_order: 1, max_income: nil)
        end
        config.update_columns(verification_status: "draft", verified_by: nil, verified_at: nil)
        get "/api/v1/admin/tax_configs/#{config.id}"
        reviewed_digest = response.parsed_body.dig("tax_config", "review_digest")

        other_admin = create(:user, company: company, role: "admin")
        allow_any_instance_of(Api::V1::Admin::TaxConfigsController).to receive(:current_user).and_return(other_admin)
        allow_any_instance_of(Api::V1::Admin::TaxConfigsController).to receive(:current_user_id).and_return(other_admin.id)
        if change == "fica"
          patch "/api/v1/admin/tax_configs/#{config.id}", params: { ss_rate: 0.07 }
        else
          patch "/api/v1/admin/tax_configs/#{config.id}/brackets/single",
            params: { brackets: [ { bracket_order: 1, min_income: 0, max_income: nil, rate: 0.22 } ] }, as: :json
        end
        expect(response).to have_http_status(:ok)

        allow_any_instance_of(Api::V1::Admin::TaxConfigsController).to receive(:current_user).and_return(admin_user)
        allow_any_instance_of(Api::V1::Admin::TaxConfigsController).to receive(:current_user_id).and_return(admin_user.id)
        post "/api/v1/admin/tax_configs/#{config.id}/verify",
          params: { source_note: "Synthetic review from the first session", reviewed_digest: reviewed_digest }
        expect(response).to have_http_status(:conflict)
        expect(response.parsed_body["error"]).to include("changed after")
        expect(config.reload).not_to be_verified
        expect(AnnualTaxConfig.current(2026)).to be_nil

        get "/api/v1/admin/tax_configs/#{config.id}"
        fresh_digest = response.parsed_body.dig("tax_config", "review_digest")
        expect(fresh_digest).not_to eq(reviewed_digest)
        post "/api/v1/admin/tax_configs/#{config.id}/verify",
          params: { source_note: "Synthetic review of current values", reviewed_digest: fresh_digest }
        expect(response).to have_http_status(:ok)
        expect(config.reload.verified_by).to eq(admin_user.id.to_s)
      end
    end
  end

  describe "POST /api/v1/admin/tax_configs/:id/replace_withholding" do
    let!(:config) { create(:annual_tax_config, tax_year: 2027, verification_status: "draft") }
    let(:tables) do
      FilingStatusConfig::FILING_STATUSES.map do |status|
        { filing_status: status, standard_deduction: 100,
          brackets: [ { min_income: 0, max_income: nil, rate: 0.10, base_tax: 0, excess_threshold: 0 } ],
          step2_brackets: [ { min_income: 0, max_income: nil, rate: 0.12, base_tax: 0, excess_threshold: 0 } ] }
      end
    end

    it "saves complete tables as draft without verification" do
      post "/api/v1/admin/tax_configs/#{config.id}/replace_withholding", params: { filing_statuses: tables }, as: :json
      expect(response).to have_http_status(:ok)
      expect(config.reload).not_to be_verified
      expect(config.tax_brackets.count).to eq(3)
      expect(config.config_for("single").step2_tax_brackets.first.bracket_order).to eq(1001)
      row = response.parsed_body.dig("tax_config", "filing_statuses", 0, "step2_brackets", 0)
      expect(row).to include("bracket_order" => 1, "base_tax" => 0.0, "excess_threshold" => 0.0, "rate" => 0.12)
    end

    it "rejects standard-only updates without saving any filing status" do
      tables.last.delete(:step2_brackets)
      post "/api/v1/admin/tax_configs/#{config.id}/replace_withholding", params: { filing_statuses: tables }, as: :json
      expect(response).to have_http_status(:unprocessable_entity)
      expect(config.filing_status_configs.count).to eq(0)
    end

    it "rolls back the entire replacement for invalid brackets" do
      tables.last[:brackets] = [ { min_income: 100, max_income: 50, rate: 0.10 } ]
      post "/api/v1/admin/tax_configs/#{config.id}/replace_withholding", params: { filing_statuses: tables }, as: :json
      expect(response).to have_http_status(:unprocessable_entity)
      expect(config.filing_status_configs.count).to eq(0)
    end

    it "does not permit accountants to replace tables" do
      allow_any_instance_of(Api::V1::Admin::TaxConfigsController).to receive(:current_user).and_return(accountant_user)
      post "/api/v1/admin/tax_configs/#{config.id}/replace_withholding", params: { filing_statuses: tables }, as: :json
      expect(response).to have_http_status(:forbidden)
    end

    it "keeps imported draft rules and their review digest locked across all editor endpoints" do
      path = "/api/v1/admin/tax_configs/#{config.id}"
      post "#{path}/replace_withholding", params: { filing_statuses: tables }, as: :json
      expect(response).to have_http_status(:ok)
      config.update!(withholding_source: { "manifest_sha256" => "a" * 64, "dataset_sha256" => "b" * 64 })
      original_digest = config.review_digest
      original_audits = config.audit_logs.count

      [
        [ :patch, path, { ss_wage_base: 200_000 } ],
        [ :patch, "#{path}/filing_status/single", { standard_deduction: 123 } ],
        [ :patch, "#{path}/brackets/single", { brackets: [ { bracket_order: 1, min_income: 0, rate: 0.20 } ] } ],
        [ :post, "#{path}/replace_withholding", { filing_statuses: tables } ],
        [ :delete, path, {} ]
      ].each do |method, url, payload|
        public_send(method, url, params: payload, as: :json)
        expect(response).to have_http_status(:unprocessable_entity)
        expect(response.parsed_body.fetch("error")).to include("reviewed manifest import")
      end

      expect(config.reload.review_digest).to eq(original_digest)
      expect(config.audit_logs.count).to eq(original_audits)
    end
  end

  describe "GET /api/v1/admin/tax_configs" do
    it "returns all tax configs" do
      create(:annual_tax_config, tax_year: 2500)
      create(:annual_tax_config, tax_year: 2501)

      get "/api/v1/admin/tax_configs"

      expect(response).to have_http_status(:ok)
      json = JSON.parse(response.body)
      expect(json["tax_configs"].length).to be >= 2
    end

    it "orders by tax_year descending" do
      create(:annual_tax_config, tax_year: 2600)
      create(:annual_tax_config, tax_year: 2602)
      create(:annual_tax_config, tax_year: 2601)

      get "/api/v1/admin/tax_configs"

      json = JSON.parse(response.body)
      years = json["tax_configs"].map { |c| c["tax_year"] }
      # Check that these specific years are in descending order within the results
      test_years = years.select { |y| y >= 2600 }
      expect(test_years).to eq([ 2602, 2601, 2600 ])
    end
  end

  describe "GET /api/v1/admin/tax_configs/:id" do
    it "returns tax config with brackets" do
      config = create(:annual_tax_config, tax_year: 2700)
      fsc = create(:filing_status_config, annual_tax_config: config, filing_status: "single")
      create(:tax_bracket, filing_status_config: fsc, bracket_order: 1)

      get "/api/v1/admin/tax_configs/#{config.id}"

      expect(response).to have_http_status(:ok)
      json = JSON.parse(response.body)
      expect(json["tax_config"]["tax_year"]).to eq(2700)
      expect(json["tax_config"]["filing_statuses"].first["brackets"]).to be_present
    end
  end

  describe "POST /api/v1/admin/tax_configs" do
    it "creates a new tax config" do
      post "/api/v1/admin/tax_configs",
           params: {
             tax_year: 2800,
             ss_wage_base: 175_000,
             ss_rate: 0.062,
             medicare_rate: 0.0145,
             additional_medicare_rate: 0.009,
             additional_medicare_threshold: 200_000
           }

      expect(response).to have_http_status(:created)
      json = JSON.parse(response.body)
      expect(json["tax_config"]["tax_year"]).to eq(2800)
    end

    it "creates config by copying from previous year" do
      source = create(:annual_tax_config, tax_year: 2850, ss_wage_base: 184_500)
      fsc = create(:filing_status_config, annual_tax_config: source, filing_status: "single")
      create(:tax_bracket, filing_status_config: fsc, bracket_order: 1, rate: 0.10)

      post "/api/v1/admin/tax_configs",
           params: { tax_year: 2851, copy_from_year: 2850 }

      expect(response).to have_http_status(:created)
      json = JSON.parse(response.body)
      expect(json["tax_config"]["ss_wage_base"]).to eq(184_500)
      expect(json["tax_config"]["filing_statuses"].first["brackets"].first["rate"]).to eq(0.1)
    end

    it "logs creation in audit log" do
      expect {
        post "/api/v1/admin/tax_configs",
             params: {
               tax_year: 2900,
               ss_wage_base: 180_000,
               ss_rate: 0.062,
               medicare_rate: 0.0145,
               additional_medicare_rate: 0.009,
               additional_medicare_threshold: 200_000
             }
      }.to change(TaxConfigAuditLog, :count).by(1)
    end

    it "forbids accountants from creating tax configs" do
      allow_any_instance_of(Api::V1::Admin::TaxConfigsController).to receive(:current_user).and_return(accountant_user)

      post "/api/v1/admin/tax_configs",
           params: {
             tax_year: 2810,
             ss_wage_base: 175_000,
             ss_rate: 0.062,
             medicare_rate: 0.0145,
             additional_medicare_rate: 0.009,
             additional_medicare_threshold: 200_000
           }

      expect(response).to have_http_status(:forbidden)
      expect(response.parsed_body["error"]).to eq("Admin access required")
    end
  end

  describe "PATCH /api/v1/admin/tax_configs/:id" do
    it "updates the tax config" do
      config = create(:annual_tax_config, tax_year: 2950, ss_wage_base: 160_200)

      patch "/api/v1/admin/tax_configs/#{config.id}",
            params: { ss_wage_base: 168_600 }

      expect(response).to have_http_status(:ok)
      expect(config.reload.ss_wage_base.to_i).to eq(168_600)
    end

    it "logs changes in audit log" do
      config = create(:annual_tax_config, tax_year: 2951, ss_wage_base: 160_200)

      expect {
        patch "/api/v1/admin/tax_configs/#{config.id}",
              params: { ss_wage_base: 168_600 }
      }.to change(TaxConfigAuditLog, :count).by(1)

      log = TaxConfigAuditLog.last
      expect(log.field_name).to eq("ss_wage_base")
      expect(log.old_value).to include("160200")
      expect(log.new_value).to include("168600")
    end
  end

  describe "GET /api/v1/admin/tax_configs" do
    it "reports the same usability as the pay-date selector, independent of activation" do
      usable = create(:annual_tax_config, tax_year: 2026, is_active: false)
      held = create(:annual_tax_config, tax_year: 2027, is_active: true)
      get "/api/v1/admin/tax_configs"

      expect(response).to have_http_status(:ok)
      configs = response.parsed_body.fetch("tax_configs").index_by { |row| row.fetch("tax_year") }
      expect(AnnualTaxConfig.current(2026)).to eq(usable)
      expect(configs.fetch(2026)).to include("usable_for_payroll" => true, "payroll_hold_reason" => nil)
      expect(AnnualTaxConfig.current(2027)).to be_nil
      expect(configs.fetch(2027)).to include("id" => held.id, "usable_for_payroll" => false,
        "payroll_hold_reason" => "Import the final IRS withholding tables for 2027.")
    end

    [ [ "client", "viewer" ], [ "portal_employee", "manager" ] ].each do |role, access|
      it "refuses a #{role} access to the list or delete" do
        user = create(:user, :with_client_assignment, company: company, role: role, client_access_level: access)
        allow_any_instance_of(Api::V1::Admin::TaxConfigsController).to receive(:current_user).and_return(user)
        config = create(:annual_tax_config)
        get "/api/v1/admin/tax_configs"
        expect(response).to have_http_status(:forbidden)
        expect(response.parsed_body).not_to have_key("tax_configs")
        delete "/api/v1/admin/tax_configs/#{config.id}"
        expect(response).to have_http_status(:forbidden)
        expect(AnnualTaxConfig.exists?(config.id)).to be true
      end
    end

    it "refuses a different firm's company context" do
      headers = { "X-Company-Id" => create(:company).id.to_s }
      config = create(:annual_tax_config)
      get "/api/v1/admin/tax_configs", headers: headers
      expect(response).to have_http_status(:forbidden)
      delete "/api/v1/admin/tax_configs/#{config.id}", headers: headers
      expect(response).to have_http_status(:forbidden)
      expect(AnnualTaxConfig.exists?(config.id)).to be true
    end
  end

  describe "DELETE /api/v1/admin/tax_configs/:id" do
    it "deletes inactive tax config" do
      config = create(:annual_tax_config, is_active: false)

      delete "/api/v1/admin/tax_configs/#{config.id}"

      expect(response).to have_http_status(:ok)
      expect(AnnualTaxConfig.find_by(id: config.id)).to be_nil
    end

    it "prevents deletion of active tax config" do
      config = create(:annual_tax_config, is_active: true)

      delete "/api/v1/admin/tax_configs/#{config.id}"

      expect(response).to have_http_status(:unprocessable_entity)
      expect(AnnualTaxConfig.find_by(id: config.id)).to be_present
    end

    it "refuses to delete an inactive tax year that another company's payroll used" do
      config = create(:annual_tax_config, tax_year: 2025, is_active: false)
      used_at = create(:company)
      worker = create(:employee, company: used_at, department: create(:department, company: used_at))
      period = create(:pay_period, company: used_at)
      create(:payroll_item, company: used_at, employee: worker, pay_period: period, annual_tax_config_id: config.id)

      delete "/api/v1/admin/tax_configs/#{config.id}"

      expect(response).to have_http_status(:unprocessable_entity)
      expect(response.parsed_body.fetch("error")).to eq("Payroll already used the 2025 tax tables.")
      expect(AnnualTaxConfig.exists?(config.id)).to be true
    end
  end

  describe "POST /api/v1/admin/tax_configs/:id/activate" do
    it "activates the config" do
      config = create(:annual_tax_config, is_active: false)

      post "/api/v1/admin/tax_configs/#{config.id}/activate"

      expect(response).to have_http_status(:ok)
      expect(config.reload.is_active).to be true
    end

    it "deactivates other configs" do
      old_active = create(:annual_tax_config, tax_year: 3000, is_active: true)
      new_config = create(:annual_tax_config, tax_year: 3001, is_active: false)

      post "/api/v1/admin/tax_configs/#{new_config.id}/activate"

      expect(old_active.reload.is_active).to be false
    end

    it "logs activation and deactivation" do
      old_active = create(:annual_tax_config, tax_year: 3100, is_active: true)
      new_config = create(:annual_tax_config, tax_year: 3101, is_active: false)

      expect {
        post "/api/v1/admin/tax_configs/#{new_config.id}/activate"
      }.to change(TaxConfigAuditLog, :count).by(2)
    end
  end

  describe "GET /api/v1/admin/tax_configs/:id/audit_logs" do
    it "returns audit logs for the config" do
      config = create(:annual_tax_config)
      TaxConfigAuditLog.log_created(config)
      TaxConfigAuditLog.log_updated(config, field_name: "ss_wage_base", old_value: 160_200, new_value: 168_600)

      get "/api/v1/admin/tax_configs/#{config.id}/audit_logs"

      expect(response).to have_http_status(:ok)
      json = JSON.parse(response.body)
      expect(json["audit_logs"].length).to eq(2)
    end
  end

  describe "PATCH /api/v1/admin/tax_configs/:id/filing_status/:filing_status" do
    it "updates filing status standard deduction" do
      config = create(:annual_tax_config)
      fsc = create(:filing_status_config, annual_tax_config: config, filing_status: "single", standard_deduction: 14_600)

      patch "/api/v1/admin/tax_configs/#{config.id}/filing_status/single",
            params: { standard_deduction: 15_000 }

      expect(response).to have_http_status(:ok)
      expect(fsc.reload.standard_deduction.to_i).to eq(15_000)
    end
  end

  describe "PATCH /api/v1/admin/tax_configs/:id/brackets/:filing_status" do
    it "updates tax brackets" do
      config = create(:annual_tax_config)
      fsc = create(:filing_status_config, annual_tax_config: config, filing_status: "single")
      bracket = create(:tax_bracket, filing_status_config: fsc, bracket_order: 1, rate: 0.10, min_income: 0, max_income: 11_600)

      patch "/api/v1/admin/tax_configs/#{config.id}/brackets/single",
            params: {
              brackets: [
                { bracket_order: 1, rate: 0.10, min_income: 0, max_income: 12_000 }
              ]
            }

      expect(response).to have_http_status(:ok)
      expect(bracket.reload.max_income.to_i).to eq(12_000)
    end
  end
end
