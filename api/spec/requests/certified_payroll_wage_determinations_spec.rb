# frozen_string_literal: true

require "rails_helper"

# docs/certified-payroll/BUILD_PLAN.md CP-0.4: the staff API for wage
# determination revisions, their trade rates and PDFs. Dark: every endpoint
# answers 403 module_off until the demo-only payroll.certified_payroll switch is
# open. Also the two CP-0.3 hand-off rules, through the API.
RSpec.describe "Certified payroll wage determinations", type: :request do
  include EmployeeLinkHelpers

  let(:key) { ModuleSwitch::CERTIFIED_PAYROLL_KEY }
  let(:organization) { create(:organization) }
  let(:company) { create_live_demo_company(organization: organization) }
  let(:other_company) { create_live_demo_company(organization: organization, name: "Second Demo", fixture_key: "second-demo") }
  let(:real_company) { create(:company, organization: organization) }
  let(:admin) { create(:user, company: company, organization: organization, role: "super_admin", clerk_id: "user_wd_admin") }
  let(:manager) do
    create(:user, company: company, organization: organization, role: "manager", clerk_id: "user_wd_manager").tap do |user|
      create(:company_assignment, company: company, user: user, granted_by: admin)
    end
  end
  let(:accountant) do
    create(:user, company: company, organization: organization, role: "accountant", clerk_id: "user_wd_acct").tap do |user|
      create(:company_assignment, company: company, user: user, granted_by: admin)
    end
  end
  let(:client_user) do
    DemoEmailApproval.create!(company: company, email: "carla.client@demo-clock.example", source: "admin_added", created_by: admin)
    create(:user, role: :client, client_access_level: "manager", organization: organization, company: company,
      email: "carla.client@demo-clock.example", clerk_id: "user_wd_client")
  end
  let(:base) { "/api/v1/admin/certified_payroll" }
  let(:pdf_bytes) { "%PDF-1.4\n1 0 obj\n<< /Type /Catalog >>\nendobj\ntrailer\n<< /Root 1 0 R >>\n%%EOF\n" }

  let!(:project) { CertifiedPayrollProject.create!(company: company, code: "GU20260002", name: "NDAA Building", contractor_role: "prime", created_by: admin) }
  let!(:layer) do
    CertifiedPayrollProjectRegime.create!(company: company, project: project, regime_key: "federal_dbra", effective_on: Date.new(2026, 1, 1), created_by: admin)
  end
  let!(:laborer) { CertifiedPayrollClassification.create!(company: company, code: "LAB", name: "Laborer: Common or General", created_by: admin) }
  let!(:carpenter) { CertifiedPayrollClassification.create!(company: company, code: "CARP", name: "Carpenter (Form Work Only)", created_by: admin) }

  def headers(user, target: company)
    bearer(user.clerk_id, fva: [ 1, 1 ], two_factor_enabled: true).merge("X-Company-Id" => target.id.to_s)
  end

  def open_switch!(target = company)
    CompanyModuleSwitch.create!(company: target, key: key, turned_on_at: Time.current, turned_on_by: admin)
  end

  def wds_path(target = project)
    "#{base}/projects/#{target.id}/wage_determinations"
  end

  def wd_body(**overrides)
    { project_regime_id: layer.id, wd_number: "GU20260002", modification_number: "0", construction_type: "building",
      effective_on: "2026-01-02", change_reason: "initial_award" }.merge(overrides)
  end

  def create_wd!(**overrides)
    post wds_path, params: wd_body(**overrides), headers: headers(admin), as: :json
    expect(response).to have_http_status(:created), -> { response.body }
    response.parsed_body.fetch("wage_determination")
  end

  def pdf_upload(bytes = pdf_bytes, name: "GU20260002-mod0.pdf", type: "application/pdf")
    file = Tempfile.new([ "wd", ".pdf" ], binmode: true)
    file.write(bytes)
    file.flush
    Rack::Test::UploadedFile.new(file.path, type, true, original_filename: name)
  end

  describe "while the switch is off" do
    let!(:wd) do
      CertifiedPayrollWageDetermination.create!(company: company, project: project, project_regime: layer, wd_number: "OLD", modification_number: "0",
        wd_source_type: "sam_dba", effective_on: Date.new(2026, 1, 2), created_by: admin)
    end
    let!(:rate) { CertifiedPayrollWdRate.create!(company: company, wage_determination: wd, classification: laborer, basic_hourly_rate: "11.45", created_by: admin) }

    let(:every_endpoint) do
      wd_path = "#{wds_path}/#{wd.id}"
      [
        [ :get, wds_path ], [ :post, wds_path, wd_body(wd_number: "NEW") ], [ :patch, wd_path, { change_reason: "renewal" } ],
        [ :post, "#{wd_path}/document", {} ], [ :get, "#{wd_path}/document" ],
        [ :post, "#{wd_path}/rates", { classification_id: carpenter.id, basic_hourly_rate: "17.48" } ],
        [ :patch, "#{wd_path}/rates/#{rate.id}", { basic_hourly_rate: "12.00" } ], [ :delete, "#{wd_path}/rates/#{rate.id}" ],
        [ :post, "#{wd_path}/rates/import", { text: "CARP,17.48", commit: true } ], [ :post, "#{wd_path}/rates/import", { text: "CARP,17.48" } ]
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
      expect { expect_every_endpoint_off(company) }.not_to change {
        [ CertifiedPayrollWageDetermination.count, CertifiedPayrollWdRate.count, AuditLog.where("action LIKE 'certified_payroll%'").count, PortalUploadCleanup.count ]
      }
      expect(rate.reload.basic_hourly_rate).to eq(BigDecimal("11.45"))
      expect(wd.reload.change_reason).to eq("initial_award")
    end

    it "stays off after the switch is turned off" do
      activation = open_switch!
      ModuleSwitch.turn_off!(company, key, actor: admin, expected_id: activation.id, reason: "Rehearsal finished")
      expect_every_endpoint_off(company)
    end

    it "stays off for a real company even with a stray switch row" do
      CompanyModuleSwitch.create!(company: real_company, key: key, turned_on_at: Time.current, turned_on_by: admin)
      real_admin = create(:user, company: real_company, organization: organization, role: "super_admin", clerk_id: "user_wd_real")
      get wds_path, headers: headers(real_admin, target: real_company)
      expect(response).to have_http_status(:forbidden)
      expect(response.parsed_body).to include("code" => "module_off")
    end
  end

  describe "with the switch open on a demo company" do
    before do
      open_switch!
      load Rails.root.join("db/seeds/certified_payroll_rule_sets.rb")
    end

    it "adds Mod 0 and then Mod 1, closing the open-ended Mod 0 the day before and leaving its rates alone" do
      mod0 = create_wd!
      expect(mod0).to include("label" => "GU20260002 Mod 0", "wd_source_type" => "sam_dba", "effective_on" => "2026-01-02", "ends_on" => nil,
        "change_reason" => "initial_award", "document" => nil, "rates" => [])
      post "#{wds_path}/#{mod0['id']}/rates", params: { classification_id: carpenter.id, basic_hourly_rate: "17.48", fringe_hourly_rate: "1.25" },
        headers: headers(admin), as: :json
      expect(response).to have_http_status(:created)

      mod1 = create_wd!(modification_number: "1", effective_on: "2026-05-18", change_reason: "option_exercise")
      expect(mod1).to include("label" => "GU20260002 Mod 1", "effective_on" => "2026-05-18", "ends_on" => nil)

      get wds_path, headers: headers(admin)
      listed = response.parsed_body.fetch("wage_determinations")
      expect(listed.map { |row| [ row["label"], row["effective_on"], row["ends_on"] ] }).to eq([
        [ "GU20260002 Mod 0", "2026-01-02", "2026-05-17" ], [ "GU20260002 Mod 1", "2026-05-18", nil ]
      ])
      expect(listed.first.fetch("rates").sole).to include("classification_code" => "CARP", "basic_hourly_rate" => "17.48", "fringe_hourly_rate" => "1.25")
      expect(CertifiedPayrollWdRate.sole).to have_attributes(basic_hourly_rate: BigDecimal("17.48"), fringe_hourly_rate: BigDecimal("1.25"))

      expect(AuditLog.where(action: "certified_payroll_wage_determination#close").sole.metadata).to include(
        "changed_fields" => [ "ends_on" ], "before_values" => { "ends_on" => nil }, "after_values" => { "ends_on" => "2026-05-17" },
        "closed_by_revision" => "GU20260002 Mod 1"
      )
      created = AuditLog.where(action: "certified_payroll_wage_determination#create").order(:id).last
      expect(created).to have_attributes(subject_name: "GU20260002 Mod 1", record_type: "CertifiedPayrollWageDetermination")
      expect(created.metadata).to include("closed_revision_id" => mod0["id"], "module_switch_id" => CompanyModuleSwitch.open.find_by!(company: company, key: key).id)
    end

    it "fits a revision entered out of order between its neighbours" do
      create_wd!(modification_number: "1", effective_on: "2026-05-18")
      mod0 = create_wd!(effective_on: "2026-01-02")
      expect(mod0).to include("ends_on" => "2026-05-17")
      expect(CertifiedPayrollWageDetermination.order(:effective_on).pluck(:modification_number, :ends_on)).to eq([ [ "0", Date.new(2026, 5, 17) ], [ "1", nil ] ])
    end

    it "loads the layered J1 data set: GU20260001 Mod 1 with WD 2015-5693 Rev. 27" do
      layered = CertifiedPayrollProject.create!(company: company, code: "GU20260001", name: "Federally assisted", contractor_role: "prime", created_by: admin)
      federal = CertifiedPayrollProjectRegime.create!(company: company, project: layered, regime_key: "federal_dbra", effective_on: Date.new(2026, 1, 1), created_by: admin)
      guam = CertifiedPayrollProjectRegime.create!(company: company, project: layered, regime_key: "govguam_5gca_5801", effective_on: Date.new(2026, 1, 1), created_by: admin)

      post wds_path(layered), params: wd_body(project_regime_id: federal.id, wd_number: "GU20260001", modification_number: "1", effective_on: "2026-01-02"),
        headers: headers(admin), as: :json
      expect(response).to have_http_status(:created)
      post wds_path(layered), params: wd_body(project_regime_id: guam.id, wd_number: "2015-5693", modification_number: "Rev 27", construction_type: "service_procurement",
        effective_on: "2026-01-01", source_url: "https://sam.gov/wage-determination/2015-5693/27"), headers: headers(admin), as: :json
      expect(response).to have_http_status(:created), -> { response.body }
      expect(response.parsed_body.fetch("wage_determination")).to include("wd_source_type" => "sam_sca_govguam", "construction_type" => "service_procurement")

      get wds_path(layered), headers: headers(admin)
      expect(response.parsed_body.fetch("wage_determinations").map { |row| [ row["wd_number"], row["modification_number"], row["wd_source_type"] ] })
        .to contain_exactly(%w[GU20260001 1 sam_dba], [ "2015-5693", "Rev 27", "sam_sca_govguam" ])
    end

    it "refuses an overlap, a layer that isn't this project's, the H-2B layer, and dates outside the layer" do
      create_wd!(ends_on: "2026-05-17")
      post wds_path, params: wd_body(modification_number: "1", effective_on: "2026-05-01"), headers: headers(admin), as: :json
      expect(response).to have_http_status(:unprocessable_entity)
      expect(response.parsed_body.dig("details", "effective_on").join).to include("overlaps GU20260002 Mod 0")

      post wds_path, params: wd_body(modification_number: "9", effective_on: "2025-12-31"), headers: headers(admin), as: :json
      expect(response.parsed_body.dig("details", "effective_on").join).to include("before this regime layer starts (2026-01-01)")

      other_project = CertifiedPayrollProject.create!(company: company, code: "OTHER", name: "Other", contractor_role: "prime", created_by: admin)
      foreign_layer = CertifiedPayrollProjectRegime.create!(company: company, project: other_project, regime_key: "federal_dbra", effective_on: Date.new(2026, 1, 1), created_by: admin)
      post wds_path, params: wd_body(project_regime_id: foreign_layer.id, modification_number: "2"), headers: headers(admin), as: :json
      expect(response).to have_http_status(:unprocessable_entity)
      expect(response.parsed_body["error"]).to include("Choose one of this project's regime layers")
      post wds_path, params: wd_body(project_regime_id: nil, modification_number: "2"), headers: headers(admin), as: :json
      expect(response).to have_http_status(:unprocessable_entity)

      h2b = CertifiedPayrollProjectRegime.create!(company: company, project: project, regime_key: "guam_h2b_ccpwr", effective_on: Date.new(2026, 1, 1), created_by: admin)
      post wds_path, params: wd_body(project_regime_id: h2b.id, modification_number: "3"), headers: headers(admin), as: :json
      expect(response).to have_http_status(:unprocessable_entity)
      expect(response.parsed_body.dig("details", "project_regime").join).to include("Guam CCPWR schedule")

      expect(CertifiedPayrollWageDetermination.count).to eq(1)
    end

    it "leaves the earlier open-ended revision alone when the new one falls outside the layer, and blames the new revision's date" do
      bounded = CertifiedPayrollProjectRegime.create!(company: company, project: project, regime_key: "govguam_ch55", effective_on: Date.new(2026, 1, 1),
        ends_on: Date.new(2026, 6, 30), created_by: admin)
      post wds_path, params: wd_body(project_regime_id: bounded.id, wd_number: "CH55", effective_on: "2026-02-01"), headers: headers(admin), as: :json
      expect(response).to have_http_status(:created), -> { response.body }

      post wds_path, params: wd_body(project_regime_id: bounded.id, wd_number: "CH55", modification_number: "1", effective_on: "2026-07-15"),
        headers: headers(admin), as: :json
      expect(response).to have_http_status(:unprocessable_entity)
      expect(response.parsed_body.fetch("details").keys).to include("effective_on")
      expect(response.parsed_body.fetch("details")).not_to have_key("ends_on")
      expect(CertifiedPayrollWageDetermination.sole.ends_on).to be_nil
      expect(AuditLog.where(action: "certified_payroll_wage_determination#close")).to be_empty
    end

    it "corrects a revision's details but keeps it on its layer, and audits the before and after values" do
      created = create_wd!(wd_number: "GU2026002")
      patch "#{wds_path}/#{created['id']}", params: { wd_number: "GU20260002", change_reason: "annual_anniversary", source_url: "https://sam.gov/x" },
        headers: headers(admin), as: :json
      expect(response).to have_http_status(:ok)
      expect(response.parsed_body.fetch("wage_determination")).to include("wd_number" => "GU20260002", "change_reason" => "annual_anniversary")
      log = AuditLog.where(action: "certified_payroll_wage_determination#update").sole
      expect(log.metadata["before_values"]).to include("wd_number" => "GU2026002", "change_reason" => "initial_award")
      expect(log.metadata["after_values"]).to include("wd_number" => "GU20260002", "change_reason" => "annual_anniversary")

      other_layer = CertifiedPayrollProjectRegime.create!(company: company, project: project, regime_key: "govguam_ch55", effective_on: Date.new(2026, 1, 1), created_by: admin)
      patch "#{wds_path}/#{created['id']}", params: { project_regime_id: other_layer.id }, headers: headers(admin), as: :json
      expect(response).to have_http_status(:unprocessable_entity)
      expect(response.parsed_body["error"]).to include("stays on its regime layer")

      patch "#{wds_path}/#{created['id']}", params: { effective_on: "2025-01-01" }, headers: headers(admin), as: :json
      expect(response).to have_http_status(:unprocessable_entity)
      expect(response.parsed_body.dig("details", "effective_on").join).to include("before this regime layer starts")
      patch "#{wds_path}/#{created['id']}", params: { modification_number: "" }, headers: headers(admin), as: :json
      expect(response).to have_http_status(:unprocessable_entity)

      delete "#{wds_path}/#{created['id']}", headers: headers(admin)
      expect(response).to have_http_status(:not_found)
      expect(CertifiedPayrollWageDetermination.where(id: created["id"])).to exist
    end

    it "loads the classifications' work categories once, however many there are" do
      3.times do |index|
        category = TimekeepingWorkCategory.create!(company: company, name: "Category #{index}", created_by_user: admin)
        CertifiedPayrollClassification.create!(company: company, code: "K#{index}", name: "Trade #{index}", timekeeping_work_category_id: category.id, created_by: admin)
      end
      queries = []
      callback = ->(*, payload) { queries << payload[:sql] if payload[:sql].match?(/FROM "timekeeping_work_categories"/) }
      ActiveSupport::Notifications.subscribed(callback, "sql.active_record") { get wds_path, headers: headers(admin) }

      expect(response).to have_http_status(:ok)
      expect(response.parsed_body.fetch("classifications").filter_map { |row| row["timekeeping_work_category_name"] }.size).to eq(3)
      expect(queries.size).to eq(1)
    end

    describe "an end date that can't be read" do
      let!(:created) { create_wd!(ends_on: "2026-05-31") }

      it "is refused on edit, leaving the saved end date as it was" do
        [ "not-a-date", "2026-13-45", "05/31/2026" ].each do |text|
          patch "#{wds_path}/#{created['id']}", params: { ends_on: text }, headers: headers(admin), as: :json
          expect(response).to have_http_status(:unprocessable_entity), -> { "#{text}: #{response.status} #{response.body}" }
          expect(response.parsed_body.dig("details", "ends_on").join).to include("isn't a valid date")
          expect(CertifiedPayrollWageDetermination.find(created["id"]).ends_on).to eq(Date.new(2026, 5, 31))
        end
        expect(AuditLog.where(action: "certified_payroll_wage_determination#update")).to be_empty
      end

      it "is refused on an out-of-order create too, instead of being filled in from the next revision" do
        post wds_path, params: wd_body(modification_number: "9", effective_on: "2026-06-01", ends_on: "2026-05-31"), headers: headers(admin), as: :json
        expect(response).to have_http_status(:unprocessable_entity)

        # Mod 0 ends 2026-05-31; Mod 3 comes later, then a revision between them with an unreadable end date.
        post wds_path, params: wd_body(modification_number: "3", effective_on: "2026-10-01"), headers: headers(admin), as: :json
        expect(response).to have_http_status(:created)
        post wds_path, params: wd_body(modification_number: "2", effective_on: "2026-06-01", ends_on: "not-a-date"), headers: headers(admin), as: :json
        expect(response).to have_http_status(:unprocessable_entity)
        expect(response.parsed_body.dig("details", "ends_on").join).to include("isn't a valid date")
        expect(CertifiedPayrollWageDetermination.where(modification_number: "2")).to be_empty
        post wds_path, params: wd_body(modification_number: "2", effective_on: "2026-06-01"), headers: headers(admin), as: :json
        expect(response.parsed_body.dig("wage_determination", "ends_on")).to eq("2026-09-30")
      end

      it "is refused on create, and an explicit null or blank end date still means no end date" do
        post wds_path, params: wd_body(modification_number: "1", effective_on: "2026-06-01", ends_on: "next week"), headers: headers(admin), as: :json
        expect(response).to have_http_status(:unprocessable_entity)
        expect(CertifiedPayrollWageDetermination.count).to eq(1)

        patch "#{wds_path}/#{created['id']}", params: { ends_on: nil }, headers: headers(admin), as: :json
        expect(response).to have_http_status(:ok)
        expect(response.parsed_body.dig("wage_determination", "ends_on")).to be_nil
        patch "#{wds_path}/#{created['id']}", params: { ends_on: "2026-05-31" }, headers: headers(admin), as: :json
        patch "#{wds_path}/#{created['id']}", params: { ends_on: "" }, headers: headers(admin), as: :json
        expect(response.parsed_body.dig("wage_determination", "ends_on")).to be_nil
      end
    end

    describe "the hand-off from CP-0.3" do
      let!(:created) { create_wd!(effective_on: "2026-03-01") }

      it "refuses to remove a layer that has a wage determination" do
        delete "#{base}/projects/#{project.id}/regimes/#{layer.id}", headers: headers(admin)
        expect(response).to have_http_status(:conflict)
        expect(response.parsed_body["error"]).to include("Something already refers to this layer")
        expect(CertifiedPayrollProjectRegime.where(id: layer.id)).to exist
        expect(AuditLog.where(action: "certified_payroll_project_regime#destroy")).to be_empty
      end

      it "refuses a layer start after the determination starts, or an end before it starts, and says which" do
        patch "#{base}/projects/#{project.id}/regimes/#{layer.id}", params: { effective_on: "2026-03-02" }, headers: headers(admin), as: :json
        expect(response).to have_http_status(:unprocessable_entity)
        expect(response.parsed_body.dig("details", "effective_on").join).to include("can't be after 2026-03-01, when GU20260002 Mod 0 takes effect")

        patch "#{base}/projects/#{project.id}/regimes/#{layer.id}", params: { ends_on: "2026-02-28" }, headers: headers(admin), as: :json
        expect(response).to have_http_status(:unprocessable_entity)
        expect(response.parsed_body.dig("details", "ends_on").join).to include("can't be before GU20260002 Mod 0 is over")
        expect(layer.reload).to have_attributes(effective_on: Date.new(2026, 1, 1), ends_on: nil)
      end

      it "still lets the layer start earlier, start the same day, or end on or after the determination's start" do
        patch "#{base}/projects/#{project.id}/regimes/#{layer.id}", params: { effective_on: "2025-12-01" }, headers: headers(admin), as: :json
        expect(response).to have_http_status(:ok)
        patch "#{base}/projects/#{project.id}/regimes/#{layer.id}", params: { effective_on: "2026-03-01", ends_on: "2026-12-31" }, headers: headers(admin), as: :json
        expect(response).to have_http_status(:ok), -> { response.body }
        expect(response.parsed_body.fetch("regime")).to include("effective_on" => "2026-03-01", "ends_on" => "2026-12-31", "wage_determination_count" => 1,
          "takes_wage_determination" => true)
        expect(created).to include("ends_on" => nil)
      end

      it "reports the wage determination count on each layer so the screen can say why Remove is unavailable" do
        get "#{base}/projects/#{project.id}", headers: headers(admin)
        expect(response.parsed_body.dig("project", "regimes").sole).to include("wage_determination_count" => 1)
        get "#{base}/projects", headers: headers(admin)
        expect(response.parsed_body.dig("projects", 0, "regimes").sole).to include("wage_determination_count" => 1, "takes_wage_determination" => true)
      end
    end

    describe "trade rates" do
      let!(:wd) { create_wd! }
      let(:wd_path) { "#{wds_path}/#{wd['id']}" }

      it "adds, edits and removes a rate, keeping the audit trail, and records a conformed classification" do
        post "#{wd_path}/rates", params: { classification_id: laborer.id, basic_hourly_rate: "11.45", fringe_hourly_rate: "0" }, headers: headers(admin), as: :json
        expect(response).to have_http_status(:created), -> { response.body }
        rate = response.parsed_body.fetch("rate")
        expect(rate).to include("classification_code" => "LAB", "basic_hourly_rate" => "11.45", "fringe_hourly_rate" => "0.00", "is_conformance" => false,
          "conformance_sf1444_status" => "none")
        expect(AuditLog.where(action: "certified_payroll_wd_rate#create").sole).to have_attributes(subject_name: "GU20260002 Mod 0 / Laborer: Common or General")

        patch "#{wd_path}/rates/#{rate['id']}", params: { basic_hourly_rate: "11.50", is_conformance: true, conformance_sf1444_status: "pending_dol",
                                                           conformance_retroactive_from: "2026-01-02" }, headers: headers(admin), as: :json
        expect(response).to have_http_status(:ok), -> { response.body }
        expect(response.parsed_body.fetch("rate")).to include("basic_hourly_rate" => "11.50", "is_conformance" => true, "conformance_sf1444_status" => "pending_dol",
          "conformance_retroactive_from" => "2026-01-02")
        log = AuditLog.where(action: "certified_payroll_wd_rate#update").sole
        expect(log.metadata["before_values"]).to include("basic_hourly_rate" => "11.45")
        expect(log.metadata["after_values"]).to include("basic_hourly_rate" => "11.5", "conformance_sf1444_status" => "pending_dol")

        delete "#{wd_path}/rates/#{rate['id']}", headers: headers(admin)
        expect(response).to have_http_status(:no_content)
        expect(AuditLog.where(action: "certified_payroll_wd_rate#destroy").sole.metadata["before_values"]).to include("basic_hourly_rate" => "11.5")
        expect(CertifiedPayrollWdRate.count).to eq(0)
      end

      it "answers a validation error, not a server error, for an id that isn't a number" do
        post "#{wd_path}/rates", params: { classification_id: laborer.id, basic_hourly_rate: "11.45" }, headers: headers(admin), as: :json
        rate_id = response.parsed_body.dig("rate", "id")

        [ [ laborer.id ], { id: laborer.id }, "abc", "1; DROP", -1 ].each do |bad|
          patch "#{wd_path}/rates/#{rate_id}", params: { classification_id: bad, basic_hourly_rate: "12" }, headers: headers(admin), as: :json
          expect(response).to have_http_status(:unprocessable_entity), -> { "#{bad.inspect}: #{response.status} #{response.body}" }
          expect(response.parsed_body["error"]).to include("must be a number")
          post "#{wd_path}/rates", params: { classification_id: bad, basic_hourly_rate: "12" }, headers: headers(admin), as: :json
          expect(response).to have_http_status(:unprocessable_entity)
        end
        [ [ layer.id ], { id: layer.id }, "abc" ].each do |bad|
          patch "#{wds_path}/#{wd['id']}", params: { project_regime_id: bad, change_reason: "renewal" }, headers: headers(admin), as: :json
          expect(response).to have_http_status(:unprocessable_entity), -> { "#{bad.inspect}: #{response.status}" }
          expect(response.parsed_body["error"]).to include("must be a number")
        end
        expect(CertifiedPayrollWageDetermination.find(wd["id"]).change_reason).to eq("initial_award")
        patch "#{wds_path}/#{wd['id']}", params: { project_regime_id: layer.id.to_s, change_reason: "renewal" }, headers: headers(admin), as: :json
        expect(response).to have_http_status(:ok)

        # The rate's own classification, as an integer or a numeric string, is still accepted.
        patch "#{wd_path}/rates/#{rate_id}", params: { classification_id: laborer.id.to_s, basic_hourly_rate: "12" }, headers: headers(admin), as: :json
        expect(response).to have_http_status(:ok)
        patch "#{wd_path}/rates/#{rate_id}", params: { classification_id: laborer.id, basic_hourly_rate: "13" }, headers: headers(admin), as: :json
        expect(response).to have_http_status(:ok)
        expect(CertifiedPayrollWdRate.find(rate_id).basic_hourly_rate).to eq(BigDecimal("13"))
      end

      it "refuses a duplicate trade, bad amounts, an unknown or archived classification, and a classification change" do
        post "#{wd_path}/rates", params: { classification_id: laborer.id, basic_hourly_rate: "11.45" }, headers: headers(admin), as: :json
        rate_id = response.parsed_body.dig("rate", "id")
        post "#{wd_path}/rates", params: { classification_id: laborer.id, basic_hourly_rate: "12" }, headers: headers(admin), as: :json
        expect(response).to have_http_status(:unprocessable_entity)
        expect(response.parsed_body.dig("details", "classification_id").join).to include("already has a rate")

        [ { basic_hourly_rate: "0" }, { basic_hourly_rate: "11.45678" }, { basic_hourly_rate: "abc" }, { basic_hourly_rate: "11", fringe_hourly_rate: "-1" } ].each do |bad|
          post "#{wd_path}/rates", params: { classification_id: carpenter.id }.merge(bad), headers: headers(admin), as: :json
          expect(response).to have_http_status(:unprocessable_entity), -> { "#{bad}: #{response.status}" }
        end

        post "#{wd_path}/rates", params: { classification_id: 999_999_999, basic_hourly_rate: "11" }, headers: headers(admin), as: :json
        expect(response).to have_http_status(:unprocessable_entity)
        expect(response.parsed_body["error"]).to include("Choose one of this company's classifications")
        foreign = CertifiedPayrollClassification.create!(company: other_company, code: "X", name: "Theirs", created_by: admin)
        post "#{wd_path}/rates", params: { classification_id: foreign.id, basic_hourly_rate: "11" }, headers: headers(admin), as: :json
        expect(response).to have_http_status(:unprocessable_entity)

        carpenter.update!(status: "archived", archived_at: Time.current, archived_by: admin)
        post "#{wd_path}/rates", params: { classification_id: carpenter.id, basic_hourly_rate: "17" }, headers: headers(admin), as: :json
        expect(response).to have_http_status(:unprocessable_entity)
        expect(response.parsed_body.dig("details", "classification").join).to include("archived")

        patch "#{wd_path}/rates/#{rate_id}", params: { classification_id: carpenter.id, basic_hourly_rate: "12" }, headers: headers(admin), as: :json
        expect(response).to have_http_status(:unprocessable_entity)
        expect(response.parsed_body["error"]).to include("stays on its classification")
        patch "#{wd_path}/rates/#{rate_id}", params: { conformance_sf1444_status: "approved" }, headers: headers(admin), as: :json
        expect(response).to have_http_status(:unprocessable_entity)
        expect(CertifiedPayrollWdRate.sole.basic_hourly_rate).to eq(BigDecimal("11.45"))
      end

      it "previews a paste without saving, then imports it all at once" do
        csv = "classification,basic,fringe\nLAB,11.45,0.00\nCARP,17.48,1.25\n"
        expect do
          post "#{wd_path}/rates/import", params: { text: csv }, headers: headers(admin), as: :json
        end.not_to change { [ CertifiedPayrollWdRate.count, AuditLog.where(action: "certified_payroll_wd_rate#import").count ] }
        expect(response).to have_http_status(:ok)
        expect(response.parsed_body).to include("committed" => false)
        expect(response.parsed_body.fetch("import")).to include("can_import" => true, "counts" => { "add" => 2, "update" => 0, "unchanged" => 0 })
        expect(response.parsed_body.dig("import", "rows").map { |row| [ row["line"], row["classification_code"], row["action"], row["basic_hourly_rate"] ] })
          .to eq([ [ 2, "LAB", "add", "11.45" ], [ 3, "CARP", "add", "17.48" ] ])

        post "#{wd_path}/rates/import", params: { text: csv, commit: true }, headers: headers(admin), as: :json
        expect(response).to have_http_status(:ok), -> { response.body }
        expect(response.parsed_body).to include("committed" => true)
        expect(response.parsed_body.dig("wage_determination", "rates").map { |row| row["classification_code"] }).to eq(%w[CARP LAB])
        expect(CertifiedPayrollWdRate.count).to eq(2)
        log = AuditLog.where(action: "certified_payroll_wd_rate#import").sole
        expect(log.metadata["added"].map { |row| row["classification_code"] }).to contain_exactly("LAB", "CARP")
        expect(log).to have_attributes(subject_name: "GU20260002 Mod 0", record_type: "CertifiedPayrollWageDetermination")

        post "#{wd_path}/rates/import", params: { text: "LAB,11.45\nCARP,18.00,1.25\n", commit: true }, headers: headers(admin), as: :json
        expect(response.parsed_body.dig("import", "counts")).to eq("add" => 0, "update" => 1, "unchanged" => 1)
        expect(CertifiedPayrollWdRate.find_by!(classification: carpenter).basic_hourly_rate).to eq(BigDecimal("18.0"))
      end

      it "rejects an import with an unknown classification naming its row, and writes nothing" do
        csv = "LAB,11.45\nElectrician,30.00,5.00\nCARP,abc\n"
        post "#{wd_path}/rates/import", params: { text: csv, commit: true }, headers: headers(admin), as: :json
        expect(response).to have_http_status(:unprocessable_entity)
        body = response.parsed_body
        expect(body["error"]).to include("Nothing was changed")
        expect(body.dig("import", "can_import")).to be(false)
        expect(body.dig("import", "errors").map { |row| row["line"] }).to eq([ 2, 3 ])
        expect(body.dig("import", "errors", 0, "message")).to include("doesn't match any classification: “Electrician”")
        expect(CertifiedPayrollWdRate.count).to eq(0)
        expect(AuditLog.where(action: "certified_payroll_wd_rate#import")).to be_empty

        post "#{wd_path}/rates/import", params: { text: "   " }, headers: headers(admin), as: :json
        expect(response).to have_http_status(:unprocessable_entity)
        expect(response.parsed_body["error"]).to include("Paste the rates")
      end
    end

    describe "the incorporated PDF" do
      let!(:wd) { create_wd! }
      let(:wd_path) { "#{wds_path}/#{wd['id']}" }

      it "stores a PDF privately, records its digest, and gives the same bytes back to staff" do
        post "#{wd_path}/document", params: { file: pdf_upload }, headers: headers(admin)
        expect(response).to have_http_status(:ok), -> { response.body }
        document = response.parsed_body.dig("wage_determination", "document")
        expect(document).to include("filename" => "GU20260002-mod0.pdf", "byte_size" => pdf_bytes.bytesize, "sha256" => Digest::SHA256.hexdigest(pdf_bytes))
        expect(document.keys).not_to include("storage_key")

        record = CertifiedPayrollWageDetermination.find(wd["id"])
        expect(record.source_document_storage_key).to match(%r{\Acertified_payroll/company_#{company.id}/wage_determinations/\d{4}/\d{2}/[0-9a-f-]{36}\.pdf\z})
        expect(R2StorageService.new.exists?(record.source_document_storage_key)).to be(true)
        log = AuditLog.where(action: "certified_payroll_wage_determination#attach_document").sole
        expect(log.metadata).to include("sha256" => document["sha256"], "filename" => "GU20260002-mod0.pdf")
        expect(log.metadata).not_to have_key("replaced")

        get "#{wd_path}/document", headers: headers(admin)
        expect(response).to have_http_status(:ok)
        expect(response.body.b).to eq(pdf_bytes.b)
        expect(response.headers).to include("Content-Type" => "application/pdf", "Cache-Control" => "private, no-store", "X-Content-Type-Options" => "nosniff")
        expect(response.headers["Content-Disposition"]).to include("attachment").and include("GU20260002-mod0.pdf")
        expect(AuditLog.where(action: "certified_payroll_wage_determination#download_document").sole.metadata).to include("sha256" => document["sha256"])
      end

      it "replaces the document, keeping the earlier object in storage and naming it in the audit row" do
        post "#{wd_path}/document", params: { file: pdf_upload }, headers: headers(admin)
        first_key = CertifiedPayrollWageDetermination.find(wd["id"]).source_document_storage_key
        newer = "%PDF-1.7\nsecond edition\n%%EOF\n"
        post "#{wd_path}/document", params: { file: pdf_upload(newer, name: "mod0-rev.pdf") }, headers: headers(admin)
        expect(response).to have_http_status(:ok)

        record = CertifiedPayrollWageDetermination.find(wd["id"])
        expect(record.source_document_storage_key).not_to eq(first_key)
        expect(R2StorageService.new.exists?(first_key)).to be(true)
        expect(AuditLog.where(action: "certified_payroll_wage_determination#attach_document").order(:id).last.metadata["replaced"]).to include("storage_key" => first_key)
        get "#{wd_path}/document", headers: headers(admin)
        expect(response.body.b).to eq(newer.b)
      end

      it "refuses what isn't a PDF, an empty file, a disguised file and a missing file, and stores nothing" do
        storage = R2StorageService.new
        before = Dir.glob(File.join(storage.send(:local_storage_root).to_s, "certified_payroll", "**", "*")).size
        {
          "not a pdf at all" => { name: "wd.pdf" }, "" => { name: "wd.pdf" },
          pdf_bytes => { name: "wd.png", type: "image/png" }, "%PDF-1.4 but named txt" => { name: "wd.txt", type: "text/plain" }
        }.each do |bytes, options|
          post "#{wd_path}/document", params: { file: pdf_upload(bytes, **options) }, headers: headers(admin)
          expect(response).to have_http_status(:unprocessable_entity), -> { "#{bytes.inspect}: #{response.status} #{response.body}" }
          expect(response.parsed_body.dig("details", "file")).to be_present
        end
        post "#{wd_path}/document", params: {}, headers: headers(admin)
        expect(response).to have_http_status(:unprocessable_entity)
        expect(Dir.glob(File.join(storage.send(:local_storage_root).to_s, "certified_payroll", "**", "*")).size).to eq(before)
        expect(CertifiedPayrollWageDetermination.find(wd["id"])).not_to be_document
      end

      it "removes the stored object when the row can't be written afterwards" do
        storage = R2StorageService.new
        allow_any_instance_of(CertifiedPayrollWageDetermination).to receive(:save!).and_raise(ActiveRecord::StatementInvalid, "boom")
        deleted = []
        allow_any_instance_of(R2StorageService).to receive(:delete) { |_service, stored| deleted << stored }
        expect { post "#{wd_path}/document", params: { file: pdf_upload }, headers: headers(admin) }.to raise_error(ActiveRecord::StatementInvalid)
        expect(deleted.sole).to start_with("certified_payroll/company_#{company.id}/wage_determinations/")
        expect(storage).to be_a(R2StorageService)
      end

      it "answers 503, not a server error, when storage can't be reached for a download" do
        post "#{wd_path}/document", params: { file: pdf_upload }, headers: headers(admin)
        allow_any_instance_of(R2StorageService).to receive(:download_with_limit).and_raise(Seahorse::Client::NetworkingError.new(StandardError.new("timeout")))
        get "#{wd_path}/document", headers: headers(admin)
        expect(response).to have_http_status(:service_unavailable)
        expect(response.parsed_body["error"]).to include("could not be retrieved")
      end

      it "removes an object the upload may have stored when the upload itself raises, but never one that already existed" do
        deleted = []
        allow_any_instance_of(R2StorageService).to receive(:delete) { |_service, stored| deleted << stored }
        allow_any_instance_of(R2StorageService).to receive(:upload_immutable_private).and_raise(R2StorageService::UploadError, "File upload failed. Please try again.")
        post "#{wd_path}/document", params: { file: pdf_upload }, headers: headers(admin)
        expect(response).to have_http_status(:service_unavailable)
        expect(deleted.sole).to start_with("certified_payroll/company_#{company.id}/wage_determinations/")

        deleted.clear
        allow_any_instance_of(R2StorageService).to receive(:upload_immutable_private).and_raise(R2StorageService::ObjectAlreadyExistsError, "Storage object already exists")
        post "#{wd_path}/document", params: { file: pdf_upload }, headers: headers(admin)
        expect(response).to have_http_status(:service_unavailable)
        expect(deleted).to be_empty
        expect(CertifiedPayrollWageDetermination.find(wd["id"])).not_to be_document
      end

      it "answers 404 when there is no document, and 503 when the stored bytes no longer match their digest" do
        get "#{wd_path}/document", headers: headers(admin)
        expect(response).to have_http_status(:not_found)

        post "#{wd_path}/document", params: { file: pdf_upload }, headers: headers(admin)
        stored = CertifiedPayrollWageDetermination.find(wd["id"]).source_document_storage_key
        R2StorageService.new.upload(stored, "%PDF-1.4 tampered")
        get "#{wd_path}/document", headers: headers(admin)
        expect(response).to have_http_status(:service_unavailable)
        expect(response.parsed_body["error"]).to include("could not be verified")
        expect(AuditLog.where(action: "certified_payroll_wage_determination#download_document")).to be_empty
      end
    end

    describe "access" do
      let!(:wd) { create_wd! }
      let(:wd_path) { "#{wds_path}/#{wd['id']}" }

      before do
        post "#{wd_path}/rates", params: { classification_id: laborer.id, basic_hourly_rate: "11.45" }, headers: headers(admin), as: :json
        post "#{wd_path}/document", params: { file: pdf_upload }, headers: headers(admin)
      end

      it "lets a manager change wage determinations and rates" do
        post wds_path, params: wd_body(modification_number: "1", effective_on: "2026-05-18"), headers: headers(manager), as: :json
        expect(response).to have_http_status(:created), -> { response.body }
        post "#{wd_path}/rates/import", params: { text: "CARP,17.48", commit: true }, headers: headers(manager), as: :json
        expect(response).to have_http_status(:ok)
      end

      it "lets an accountant read and download, and refuses every change" do
        get wds_path, headers: headers(accountant)
        expect(response).to have_http_status(:ok)
        expect(response.parsed_body).to include("can_manage" => false)
        get "#{wd_path}/document", headers: headers(accountant)
        expect(response).to have_http_status(:ok)

        rate_id = CertifiedPayrollWdRate.sole.id
        [
          [ :post, wds_path, wd_body(modification_number: "9", effective_on: "2026-09-01") ], [ :patch, wd_path, { change_reason: "renewal" } ],
          [ :post, "#{wd_path}/document", {} ], [ :post, "#{wd_path}/rates", { classification_id: carpenter.id, basic_hourly_rate: "17" } ],
          [ :patch, "#{wd_path}/rates/#{rate_id}", { basic_hourly_rate: "99" } ], [ :delete, "#{wd_path}/rates/#{rate_id}" ],
          [ :post, "#{wd_path}/rates/import", { text: "CARP,17.48" } ], [ :post, "#{wd_path}/rates/import", { text: "CARP,17.48", commit: true } ]
        ].each do |verb, path, body|
          send(verb, path, params: body, headers: headers(accountant), as: :json)
          expect(response).to have_http_status(:forbidden), -> { "#{verb} #{path}: #{response.status}" }
        end
        expect(CertifiedPayrollWdRate.sole.basic_hourly_rate).to eq(BigDecimal("11.45"))
        expect(CertifiedPayrollWageDetermination.count).to eq(1)
      end

      it "keeps clients out" do
        get wds_path, headers: headers(client_user)
        expect(response.status).to be_in([ 401, 403 ])
        get "#{wd_path}/document", headers: headers(client_user)
        expect(response.status).to be_in([ 401, 403 ])
        expect(response.body).not_to include("%PDF")
      end

      it "never shows or changes another company's determinations, rates or layers" do
        theirs_project = CertifiedPayrollProject.create!(company: other_company, code: "THEIRS", name: "Theirs", contractor_role: "prime", created_by: admin)
        theirs_layer = CertifiedPayrollProjectRegime.create!(company: other_company, project: theirs_project, regime_key: "federal_dbra", effective_on: Date.new(2026, 1, 1), created_by: admin)
        theirs_class = CertifiedPayrollClassification.create!(company: other_company, code: "T", name: "Theirs", created_by: admin)
        theirs = CertifiedPayrollWageDetermination.create!(company: other_company, project: theirs_project, project_regime: theirs_layer, wd_number: "T", modification_number: "0",
          wd_source_type: "sam_dba", effective_on: Date.new(2026, 1, 2), created_by: admin)
        theirs_rate = CertifiedPayrollWdRate.create!(company: other_company, wage_determination: theirs, classification: theirs_class, basic_hourly_rate: "9", created_by: admin)

        get wds_path(theirs_project), headers: headers(admin)
        expect(response).to have_http_status(:not_found)
        post wds_path(theirs_project), params: wd_body(project_regime_id: theirs_layer.id), headers: headers(admin), as: :json
        expect(response).to have_http_status(:not_found)
        # Their determination under this company's project, and the reverse, are both missing.
        [ [ :patch, "#{wds_path}/#{theirs.id}", { change_reason: "renewal" } ], [ :get, "#{wds_path}/#{theirs.id}/document" ],
          [ :post, "#{wds_path}/#{theirs.id}/rates", { classification_id: laborer.id, basic_hourly_rate: "1" } ],
          [ :patch, "#{wds_path}/#{theirs.id}/rates/#{theirs_rate.id}", { basic_hourly_rate: "1" } ],
          [ :delete, "#{wds_path}/#{theirs.id}/rates/#{theirs_rate.id}" ], [ :post, "#{wds_path}/#{theirs.id}/rates/import", { text: "LAB,1", commit: true } ],
          [ :patch, "#{wd_path}/rates/#{theirs_rate.id}", { basic_hourly_rate: "1" } ], [ :delete, "#{wd_path}/rates/#{theirs_rate.id}" ] ].each do |verb, path, body|
          send(verb, path, params: body, headers: headers(admin), as: :json)
          expect(response).to have_http_status(:not_found), -> { "#{verb} #{path}: #{response.status} #{response.body}" }
        end
        post wds_path, params: wd_body(project_regime_id: theirs_layer.id, modification_number: "5"), headers: headers(admin), as: :json
        expect(response).to have_http_status(:unprocessable_entity)
        expect(theirs_rate.reload.basic_hourly_rate).to eq(BigDecimal("9"))
        expect(CertifiedPayrollWageDetermination.where(company_id: other_company.id).count).to eq(1)
      end
    end

    describe "an archived project" do
      let!(:wd) { create_wd! }
      let(:wd_path) { "#{wds_path}/#{wd['id']}" }

      before do
        post "#{wd_path}/rates", params: { classification_id: laborer.id, basic_hourly_rate: "11.45" }, headers: headers(admin), as: :json
        patch "#{base}/projects/#{project.id}", params: { status: "archived" }, headers: headers(admin), as: :json
      end

      it "still reads, but refuses every change until the project is restored" do
        get wds_path, headers: headers(admin)
        expect(response).to have_http_status(:ok)
        rate_id = CertifiedPayrollWdRate.sole.id
        [
          [ :post, wds_path, wd_body(modification_number: "1", effective_on: "2026-05-18") ], [ :patch, wd_path, { change_reason: "renewal" } ],
          [ :post, "#{wd_path}/document", { file: pdf_upload } ], [ :post, "#{wd_path}/rates", { classification_id: carpenter.id, basic_hourly_rate: "17" } ],
          [ :patch, "#{wd_path}/rates/#{rate_id}", { basic_hourly_rate: "99" } ], [ :delete, "#{wd_path}/rates/#{rate_id}" ],
          [ :post, "#{wd_path}/rates/import", { text: "CARP,17.48", commit: true } ]
        ].each do |verb, path, body|
          send(verb, path, params: body, headers: headers(admin))
          expect(response).to have_http_status(:unprocessable_entity), -> { "#{verb} #{path}: #{response.status} #{response.body}" }
          expect(response.parsed_body["error"]).to include("Restore this project")
        end
        expect(CertifiedPayrollWdRate.sole.basic_hourly_rate).to eq(BigDecimal("11.45"))
        expect(CertifiedPayrollWageDetermination.where(id: wd["id"]).sole).not_to be_document
      end
    end
  end

  describe "entitlement" do
    before do
      open_switch!
      load Rails.root.join("db/seeds/certified_payroll_rule_sets.rb")
    end

    it "blocks writes with module_not_entitled for an enforced company without the add-on, but still reads" do
      wd = create_wd!
      assigner = PlatformEntitlements::InitialAssigner.new(actor: admin, reason: "Assign the spec plan")
      assigner.assign_company!(company: company, plan_key: "base", enforcement_mode: "enforced", addon_module_keys: [])

      post wds_path, params: wd_body(modification_number: "1", effective_on: "2026-05-18"), headers: headers(admin), as: :json
      expect(response).to have_http_status(:forbidden)
      expect(response.parsed_body).to include("code" => "module_not_entitled", "switch_key" => key)
      post "#{wds_path}/#{wd['id']}/rates/import", params: { text: "LAB,11.45", commit: true }, headers: headers(admin), as: :json
      expect(response.parsed_body).to include("code" => "module_not_entitled")
      before = Dir.glob(File.join(R2StorageService.new.send(:local_storage_root).to_s, "certified_payroll", "**", "*.pdf")).size
      post "#{wds_path}/#{wd['id']}/document", params: { file: pdf_upload }, headers: headers(admin)
      expect(response.parsed_body).to include("code" => "module_not_entitled")
      expect(Dir.glob(File.join(R2StorageService.new.send(:local_storage_root).to_s, "certified_payroll", "**", "*.pdf")).size).to eq(before)
      get wds_path, headers: headers(admin)
      expect(response).to have_http_status(:ok)
      expect(CertifiedPayrollWageDetermination.count).to eq(1)
      expect(CertifiedPayrollWdRate.count).to eq(0)
    end
  end
end
