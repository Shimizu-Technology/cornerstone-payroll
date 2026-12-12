# frozen_string_literal: true

require "rails_helper"

# docs/certified-payroll/BUILD_PLAN.md CP-0.3: the staff API for projects,
# layered regimes and classifications. Dark: every endpoint answers 403
# module_off until the demo-only payroll.certified_payroll switch is open.
RSpec.describe "Certified payroll setup", type: :request do
  include EmployeeLinkHelpers

  let(:key) { ModuleSwitch::CERTIFIED_PAYROLL_KEY }
  let(:organization) { create(:organization) }
  let(:company) { create_live_demo_company(organization: organization) }
  let(:other_company) { create_live_demo_company(organization: organization, name: "Second Demo", fixture_key: "second-demo") }
  let(:real_company) { create(:company, organization: organization) }
  let(:admin) { create(:user, company: company, organization: organization, role: "super_admin", clerk_id: "user_cp_admin") }
  let(:manager) do
    create(:user, company: company, organization: organization, role: "manager", clerk_id: "user_cp_manager").tap do |user|
      create(:company_assignment, company: company, user: user, granted_by: admin)
    end
  end
  let(:accountant) do
    create(:user, company: company, organization: organization, role: "accountant", clerk_id: "user_cp_acct").tap do |user|
      create(:company_assignment, company: company, user: user, granted_by: admin)
    end
  end
  let(:client_user) do
    DemoEmailApproval.create!(company: company, email: "carla.client@demo-clock.example", source: "admin_added", created_by: admin)
    create(:user, role: :client, client_access_level: "manager", organization: organization, company: company,
      email: "carla.client@demo-clock.example", clerk_id: "user_cp_client")
  end
  let(:base) { "/api/v1/admin/certified_payroll" }

  def headers(user, target: company)
    bearer(user.clerk_id, fva: [ 1, 1 ], two_factor_enabled: true).merge("X-Company-Id" => target.id.to_s)
  end

  def open_switch!(target = company)
    CompanyModuleSwitch.create!(company: target, key: key, turned_on_at: Time.current, turned_on_by: admin)
  end

  def project_body(**overrides)
    { code: "GU20260002", name: "NDAA Building", contractor_role: "prime" }.merge(overrides)
  end

  def create_project!(**overrides)
    post "#{base}/projects", params: project_body(**overrides), headers: headers(admin), as: :json
    expect(response).to have_http_status(:created), -> { response.body }
    response.parsed_body.fetch("project")
  end

  describe "while the switch is off" do
    let!(:project) { CertifiedPayrollProject.create!(company: company, code: "OLD", name: "Old", contractor_role: "prime", created_by: admin) }
    let!(:regime) { CertifiedPayrollProjectRegime.create!(company: company, project: project, regime_key: "federal_dbra", effective_on: Date.new(2026, 1, 1), created_by: admin) }
    let!(:classification) { CertifiedPayrollClassification.create!(company: company, code: "C", name: "C", created_by: admin) }

    let(:every_endpoint) do
      [
        [ :get, "#{base}/projects" ], [ :get, "#{base}/projects/#{project.id}" ],
        [ :post, "#{base}/projects", project_body(code: "NEW") ], [ :patch, "#{base}/projects/#{project.id}", { name: "Renamed" } ],
        [ :post, "#{base}/projects/#{project.id}/regimes", { regime_key: "govguam_ch55", effective_on: "2026-02-01" } ],
        [ :patch, "#{base}/projects/#{project.id}/regimes/#{regime.id}", { ends_on: "2026-12-31" } ],
        [ :delete, "#{base}/projects/#{project.id}/regimes/#{regime.id}" ],
        [ :get, "#{base}/classifications" ], [ :post, "#{base}/classifications", { code: "N", name: "N" } ],
        [ :patch, "#{base}/classifications/#{classification.id}", { name: "Renamed" } ]
      ]
    end

    def expect_every_endpoint_off(target)
      every_endpoint.each do |verb, path, body|
        send(verb, path, params: body, headers: headers(admin, target: target), as: :json)
        expect(response).to have_http_status(:forbidden), -> { "#{verb} #{path}: #{response.status} #{response.body}" }
        expect(response.parsed_body).to include("code" => "module_off", "error" => "Certified payroll is turned off for this company.")
      end
    end

    it "answers 403 module_off on every endpoint for a demo company and changes nothing" do
      expect { expect_every_endpoint_off(company) }.not_to change { [ CertifiedPayrollProject.count, CertifiedPayrollProjectRegime.count,
        CertifiedPayrollClassification.count, AuditLog.where("action LIKE 'certified_payroll%'").count ] }
      expect(project.reload.name).to eq("Old")
    end

    it "stays off after the switch is turned off" do
      activation = open_switch!
      ModuleSwitch.turn_off!(company, key, actor: admin, expected_id: activation.id, reason: "Rehearsal finished")
      expect_every_endpoint_off(company)
    end

    it "stays off for a real company even with a stray switch row" do
      CompanyModuleSwitch.create!(company: real_company, key: key, turned_on_at: Time.current, turned_on_by: admin)
      real_admin = create(:user, company: real_company, organization: organization, role: "super_admin", clerk_id: "user_cp_real")
      get "#{base}/projects", headers: headers(real_admin, target: real_company)
      expect(response).to have_http_status(:forbidden)
      expect(response.parsed_body).to include("code" => "module_off")
      post "#{base}/projects", params: project_body, headers: headers(real_admin, target: real_company), as: :json
      expect(response).to have_http_status(:forbidden)
    end
  end

  describe "with the switch open on a demo company" do
    # Databases built from schema.rb get the version 1 rows from the seed file.
    before do
      open_switch!
      load Rails.root.join("db/seeds/certified_payroll_rule_sets.rb")
    end

    it "creates a project with the conservative line settings and no regime" do
      created = create_project!(timekeeping_site_id: nil, contracting_agency_name: "NAVFAC Marianas")

      expect(created).to include(
        "code" => "GU20260002", "name" => "NDAA Building", "status" => "active", "contractor_role" => "prime",
        "weighted_ot_floor_mode" => "per_classification_wd_floor", "excess_cash_fringe_ot_treatment" => "include_full_cash_rate",
        "ccpwr_offsets_fringe" => false, "submission_channel" => "wh347_pdf", "requires_no_work_reports" => false,
        "next_payroll_sequence_number" => 1, "regimes" => [], "contracting_agency_name" => "NAVFAC Marianas"
      )
      log = AuditLog.where(action: "certified_payroll_project#create", record_id: created["id"]).sole
      expect(log).to have_attributes(company_id: company.id, record_type: "CertifiedPayrollProject", subject_name: "NDAA Building")
      expect(log.metadata).to include("module_switch_id" => CompanyModuleSwitch.open.find_by!(company: company, key: key).id)
      expect(log.metadata["after_values"]).to include("code" => "GU20260002", "weighted_ot_floor_mode" => "per_classification_wd_floor")
      expect(AuditLog.where(action: "certified_payroll_project#create").count).to eq(1)
    end

    it "lists projects with the form options and the rule library's per-regime requirements" do
      load Rails.root.join("db/seeds/certified_payroll_rule_sets.rb")
      create_project!
      TimekeepingSite.create!(company: company, name: "Harbor Yard", created_by_user: admin)
      TimekeepingSite.create!(company: other_company, name: "Not Mine", created_by_user: admin)

      get "#{base}/projects", headers: headers(admin)

      body = response.parsed_body
      expect(response).to have_http_status(:ok)
      expect(body).to include("can_manage" => true)
      expect(body.fetch("projects").map { |row| row["code"] }).to eq([ "GU20260002" ])
      expect(body.dig("options", "sites").map { |row| row["name"] }).to eq([ "Harbor Yard" ])
      expect(body.dig("options", "defaults")).to eq(
        "weighted_ot_floor_mode" => "per_classification_wd_floor", "excess_cash_fringe_ot_treatment" => "include_full_cash_rate",
        "ccpwr_offsets_fringe" => false
      )
      regimes = body.dig("options", "regimes").to_h { |row| [ row["key"], row.slice("requires_weekly_pay", "excess_cash_offsets_fringe_allowed") ] }
      expect(regimes.fetch("federal_dbra")).to eq("requires_weekly_pay" => true, "excess_cash_offsets_fringe_allowed" => true)
      expect(regimes.fetch("govguam_5gca_5801")).to eq("requires_weekly_pay" => false, "excess_cash_offsets_fringe_allowed" => false)
    end

    it "edits a project, audits the before and after values, and records nothing for a no-op save" do
      created = create_project!
      patch "#{base}/projects/#{created['id']}", params: { weighted_ot_floor_mode: "weekly_weighted_only", requires_no_work_reports: true },
        headers: headers(admin), as: :json
      expect(response).to have_http_status(:ok)
      expect(response.parsed_body.fetch("project")).to include("weighted_ot_floor_mode" => "weekly_weighted_only", "requires_no_work_reports" => true)

      log = AuditLog.where(action: "certified_payroll_project#update").sole
      expect(log.metadata).to include("changed_fields" => %w[requires_no_work_reports weighted_ot_floor_mode])
      expect(log.metadata["before_values"]).to eq("weighted_ot_floor_mode" => "per_classification_wd_floor", "requires_no_work_reports" => false)
      expect(log.metadata["after_values"]).to eq("weighted_ot_floor_mode" => "weekly_weighted_only", "requires_no_work_reports" => true)
    end

    it "refuses a duplicate code, a bad setting, and a job site another project already uses" do
      create_project!
      post "#{base}/projects", params: project_body(code: " gu20260002 "), headers: headers(admin), as: :json
      expect(response).to have_http_status(:unprocessable_entity)
      expect(response.parsed_body.dig("details", "code").join).to include("already used")
      expect(response.parsed_body["error"]).to eq("Some values could not be saved.")

      post "#{base}/projects", params: project_body(code: "NL", name: "Two\nLines"), headers: headers(admin), as: :json
      expect(response).to have_http_status(:unprocessable_entity)
      expect(response.parsed_body.dig("details", "name").join).to include("control characters")

      post "#{base}/projects", params: project_body(code: "B", weighted_ot_floor_mode: "bogus", contractor_role: nil), headers: headers(admin), as: :json
      expect(response).to have_http_status(:unprocessable_entity)
      expect(response.parsed_body.fetch("details").keys).to include("weighted_ot_floor_mode", "contractor_role")

      site = TimekeepingSite.create!(company: company, name: "Harbor Yard", created_by_user: admin)
      create_project!(code: "SITE1", timekeeping_site_id: site.id)
      post "#{base}/projects", params: project_body(code: "SITE2", timekeeping_site_id: site.id), headers: headers(admin), as: :json
      expect(response).to have_http_status(:unprocessable_entity)
      expect(response.parsed_body.dig("details", "timekeeping_site_id").join).to include("another active project")
    end

    it "archives and restores a project, never deletes it, and refuses edits while archived" do
      created = create_project!
      patch "#{base}/projects/#{created['id']}", params: { status: "archived" }, headers: headers(admin), as: :json
      expect(response.parsed_body.fetch("project")).to include("status" => "archived")
      expect(response.parsed_body.dig("project", "archived_at")).to be_present

      patch "#{base}/projects/#{created['id']}", params: { name: "Edited while archived" }, headers: headers(admin), as: :json
      expect(response).to have_http_status(:unprocessable_entity)
      expect(response.parsed_body["error"]).to include("Restore this project")
      post "#{base}/projects/#{created['id']}/regimes", params: { regime_key: "federal_dbra", effective_on: "2026-01-02" }, headers: headers(admin), as: :json
      expect(response).to have_http_status(:unprocessable_entity)

      patch "#{base}/projects/#{created['id']}", params: { status: "active", name: "Back" }, headers: headers(admin), as: :json
      expect(response.parsed_body.fetch("project")).to include("status" => "active", "name" => "Back", "archived_at" => nil)
      expect(AuditLog.where(action: "certified_payroll_project#update").count).to eq(2)

      delete "#{base}/projects/#{created['id']}", headers: headers(admin)
      expect(response).to have_http_status(:not_found)
      expect(CertifiedPayrollProject.where(id: created["id"])).to exist
    end

    it "holds zero, one or several regimes, defaulting the GovGuam 5801 layer to ten paid holidays" do
      load Rails.root.join("db/seeds/certified_payroll_rule_sets.rb")
      created = create_project!(code: "LAYERED")
      project_id = created["id"]

      post "#{base}/projects/#{project_id}/regimes", params: { regime_key: "federal_dbra", effective_on: "2026-01-02" }, headers: headers(admin), as: :json
      expect(response).to have_http_status(:created)
      expect(response.parsed_body.fetch("regime")).to include("regime_key" => "federal_dbra", "paid_holidays_per_year_required" => 0,
        "regime_label" => "Federal Davis-Bacon (DBRA)", "ends_on" => nil)

      post "#{base}/projects/#{project_id}/regimes", params: { regime_key: "govguam_5gca_5801", effective_on: "2026-01-02" }, headers: headers(admin), as: :json
      expect(response.parsed_body.fetch("regime")).to include("paid_holidays_per_year_required" => 10)
      expect(AuditLog.where(action: "certified_payroll_project_regime#create").count).to eq(2)

      get "#{base}/projects/#{project_id}", headers: headers(admin)
      expect(response.parsed_body.dig("project", "regimes").map { |row| row["regime_key"] }).to eq(%w[federal_dbra govguam_5gca_5801])
    end

    it "refuses an overlapping layer of the same regime and a regime change, and ends or removes a layer" do
      created = create_project!
      project_id = created["id"]
      post "#{base}/projects/#{project_id}/regimes", params: { regime_key: "federal_dbra", effective_on: "2026-01-02" }, headers: headers(admin), as: :json
      layer_id = response.parsed_body.dig("regime", "id")

      post "#{base}/projects/#{project_id}/regimes", params: { regime_key: "federal_dbra", effective_on: "2026-06-01" }, headers: headers(admin), as: :json
      expect(response).to have_http_status(:unprocessable_entity)
      expect(response.parsed_body.dig("details", "effective_on").join).to include("overlaps")

      patch "#{base}/projects/#{project_id}/regimes/#{layer_id}", params: { regime_key: "govguam_ch55" }, headers: headers(admin), as: :json
      expect(response).to have_http_status(:unprocessable_entity)
      expect(response.parsed_body["error"]).to include("keeps its regime")

      patch "#{base}/projects/#{project_id}/regimes/#{layer_id}", params: { ends_on: "2026-05-31" }, headers: headers(admin), as: :json
      expect(response.parsed_body.dig("regime", "ends_on")).to eq("2026-05-31")
      post "#{base}/projects/#{project_id}/regimes", params: { regime_key: "federal_dbra", effective_on: "2026-06-01" }, headers: headers(admin), as: :json
      expect(response).to have_http_status(:created)

      delete "#{base}/projects/#{project_id}/regimes/#{layer_id}", headers: headers(admin)
      expect(response).to have_http_status(:no_content)
      log = AuditLog.where(action: "certified_payroll_project_regime#destroy").sole
      expect(log.metadata["before_values"]).to include("regime_key" => "federal_dbra", "ends_on" => "2026-05-31")
    end

    it "keeps a layer that a later record refers to" do
      created = create_project!
      post "#{base}/projects/#{created['id']}/regimes", params: { regime_key: "federal_dbra", effective_on: "2026-01-02" }, headers: headers(admin), as: :json
      layer_id = response.parsed_body.dig("regime", "id")
      allow_any_instance_of(CertifiedPayrollProjectRegime).to receive(:destroy!).and_raise(ActiveRecord::InvalidForeignKey)

      delete "#{base}/projects/#{created['id']}/regimes/#{layer_id}", headers: headers(admin)
      expect(response).to have_http_status(:conflict)
      expect(response.parsed_body["error"]).to include("Set an end date instead")
      expect(AuditLog.where(action: "certified_payroll_project_regime#destroy")).to be_empty
    end

    it "manages classifications: unique codes, a clock-in category link, archive and restore" do
      category = TimekeepingWorkCategory.create!(company: company, name: "Carpentry", created_by_user: admin)
      post "#{base}/classifications", params: { code: "CARP", name: "Carpenter (Form Work Only)", timekeeping_work_category_id: category.id },
        headers: headers(admin), as: :json
      expect(response).to have_http_status(:created)
      created = response.parsed_body.fetch("classification")
      expect(created).to include("status" => "active", "timekeeping_work_category_name" => "Carpentry")
      expect(AuditLog.where(action: "certified_payroll_classification#create").sole.metadata["after_values"]).to include("code" => "CARP")

      post "#{base}/classifications", params: { code: "carp", name: "Other" }, headers: headers(admin), as: :json
      expect(response).to have_http_status(:unprocessable_entity)
      post "#{base}/classifications", params: { code: "FRAME", name: "Framer", timekeeping_work_category_id: category.id }, headers: headers(admin), as: :json
      expect(response.parsed_body.dig("details", "timekeeping_work_category_id").join).to include("already maps")

      patch "#{base}/classifications/#{created['id']}", params: { status: "archived" }, headers: headers(admin), as: :json
      expect(response.parsed_body.fetch("classification")).to include("status" => "archived")
      patch "#{base}/classifications/#{created['id']}", params: { name: "Edited" }, headers: headers(admin), as: :json
      expect(response).to have_http_status(:unprocessable_entity)
      patch "#{base}/classifications/#{created['id']}", params: { status: "active" }, headers: headers(admin), as: :json
      expect(response.parsed_body.fetch("classification")).to include("status" => "active", "archived_at" => nil)

      get "#{base}/classifications", headers: headers(admin)
      expect(response.parsed_body.fetch("classifications").map { |row| row["code"] }).to eq([ "CARP" ])
      expect(response.parsed_body.dig("options", "work_categories").map { |row| row["name"] }).to eq([ "Carpentry" ])
    end

    it "never shows or changes another company's records" do
      other_project = CertifiedPayrollProject.create!(company: other_company, code: "THEIRS", name: "Theirs", contractor_role: "prime", created_by: admin)
      other_class = CertifiedPayrollClassification.create!(company: other_company, code: "THEIRS", name: "Theirs", created_by: admin)
      create_project!(code: "MINE")

      get "#{base}/projects", headers: headers(admin)
      expect(response.parsed_body.fetch("projects").map { |row| row["code"] }).to eq([ "MINE" ])
      get "#{base}/projects/#{other_project.id}", headers: headers(admin)
      expect(response).to have_http_status(:not_found)
      patch "#{base}/projects/#{other_project.id}", params: { name: "Taken" }, headers: headers(admin), as: :json
      expect(response).to have_http_status(:not_found)
      post "#{base}/projects/#{other_project.id}/regimes", params: { regime_key: "federal_dbra", effective_on: "2026-01-01" }, headers: headers(admin), as: :json
      expect(response).to have_http_status(:not_found)
      patch "#{base}/classifications/#{other_class.id}", params: { name: "Taken" }, headers: headers(admin), as: :json
      expect(response).to have_http_status(:not_found)
      post "#{base}/classifications", params: { code: "X", name: "X", timekeeping_work_category_id:
        TimekeepingWorkCategory.create!(company: other_company, name: "Theirs", created_by_user: admin).id }, headers: headers(admin), as: :json
      expect(response).to have_http_status(:unprocessable_entity)
      expect(other_project.reload.name).to eq("Theirs")
    end

    it "lets a manager change setup, lets an accountant read it only, and keeps clients out" do
      post "#{base}/projects", params: project_body, headers: headers(manager), as: :json
      expect(response).to have_http_status(:created), -> { response.body }
      project_id = response.parsed_body.dig("project", "id")

      get "#{base}/projects", headers: headers(accountant)
      expect(response).to have_http_status(:ok)
      expect(response.parsed_body).to include("can_manage" => false)
      get "#{base}/projects/#{project_id}", headers: headers(accountant)
      expect(response).to have_http_status(:ok)
      get "#{base}/classifications", headers: headers(accountant)
      expect(response).to have_http_status(:ok)

      post "#{base}/projects", params: project_body(code: "B"), headers: headers(accountant), as: :json
      expect(response).to have_http_status(:forbidden)
      patch "#{base}/projects/#{project_id}", params: { name: "x" }, headers: headers(accountant), as: :json
      expect(response).to have_http_status(:forbidden)
      post "#{base}/projects/#{project_id}/regimes", params: { regime_key: "federal_dbra", effective_on: "2026-01-01" }, headers: headers(accountant), as: :json
      expect(response).to have_http_status(:forbidden)
      post "#{base}/classifications", params: { code: "X", name: "X" }, headers: headers(accountant), as: :json
      expect(response).to have_http_status(:forbidden)

      get "#{base}/projects", headers: headers(client_user)
      expect(response.status).to be_in([ 401, 403 ])
      expect(response.parsed_body).not_to have_key("projects")
      expect(CertifiedPayrollProject.where(company_id: company.id).pluck(:code)).to eq([ "GU20260002" ])
    end

    it "refuses writes while a view-only support session is active" do
      allow(Current).to receive(:view_as_grant).and_return(instance_double(ViewAsGrant, company_id: company.id))
      allow(Current).to receive(:prevent_view_as_side_effects!).and_call_original
      expect { CertifiedPayroll::Setup.create_project!(company: company, actor: admin, attrs: project_body) }
        .to raise_error(ActiveRecord::ReadOnlyError)
      expect(CertifiedPayrollProject.count).to eq(0)
    end
  end

  describe "entitlement" do
    before { open_switch! }

    it "blocks writes with module_not_entitled for an enforced company without the add-on, but still reads setup" do
      create_project!
      assigner = PlatformEntitlements::InitialAssigner.new(actor: admin, reason: "Assign the spec plan")
      assigner.assign_company!(company: company, plan_key: "base", enforcement_mode: "enforced", addon_module_keys: [])

      post "#{base}/projects", params: project_body(code: "B"), headers: headers(admin), as: :json
      expect(response).to have_http_status(:forbidden)
      expect(response.parsed_body).to include("code" => "module_not_entitled", "switch_key" => key)
      patch "#{base}/projects/#{CertifiedPayrollProject.first.id}", params: { name: "x" }, headers: headers(admin), as: :json
      expect(response.parsed_body).to include("code" => "module_not_entitled")
      get "#{base}/projects", headers: headers(admin)
      expect(response).to have_http_status(:ok)
      expect(CertifiedPayrollProject.count).to eq(1)

      assigner.assign_company!(company: company, plan_key: "base", enforcement_mode: "enforced", addon_module_keys: %w[company.certified_payroll])
      post "#{base}/projects", params: project_body(code: "B"), headers: headers(admin), as: :json
      expect(response).to have_http_status(:created)
    end
  end
end
